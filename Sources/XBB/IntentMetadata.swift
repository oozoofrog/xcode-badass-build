import Foundation

func prepareSimulatorSettings(_ settings: inout [String: String], runner: Runner, buildVersion: String) throws {
    settings["XCODE_PRODUCT_BUILD_VERSION"] = buildVersion
    settings["XBB_INTENTS"] = "YES"
    if let path = settings["CODE_SIGN_ENTITLEMENTS"], !path.isEmpty {
        settings["XBB_SIMULATED_ENTITLEMENTS"] = "YES"
        settings["XBB_ENTITLEMENTS_DIGEST"] = try fingerprint([
            URL(fileURLWithPath: path, relativeTo: runner.directory)
        ])
    }
}

extension Compiler {
    func metadataFlags(dir: URL, sources: [URL], outputs: inout [String: [String: String]], whole: Bool) throws
        -> [String]
    {
        let protocols = [
            "AnyResolverProviding", "AppEntity", "AppEnum", "AppExtension", "AppIntent", "AppIntentsPackage",
            "AppShortcutProviding", "AppShortcutsProvider", "AppUnionValue", "AppUnionValueCasesProviding",
            "DynamicMigration_v1", "DynamicOptionsProvider", "EntityQuery", "ExtensionPointDefining",
            "IntentValueQuery", "Resolver", "StaticMigration_v1", "TransientEntity", "_AssistantIntentsProvider",
            "_GenerativeFunctionExtractable", "_IntentValueRepresentable",
        ]
        let list = dir.appendingPathComponent("protocols.json")
        try JSONEncoder().encode(protocols).write(to: list)
        let keys = whole ? [""] : sources.map(\.path)
        for (i, key) in keys.enumerated() {
            outputs[key, default: [:]]["const-values"] = dir.appendingPathComponent("\(i).swiftconstvalues").path
        }
        return ["-emit-const-values", "-const-gather-protocols-list", list.path]
    }

    // Regenerate embedded entitlements even when reusing the object files.
    func metadataLinkFlags(dir: URL) throws -> [String] {
        var flags = [String]()
        if let path = settings["CODE_SIGN_ENTITLEMENTS"], settings["XBB_SIMULATED_ENTITLEMENTS"] == "YES" {
            let source = URL(fileURLWithPath: path, relativeTo: runner.directory)
            guard
                let sourceValues = try PropertyListSerialization.propertyList(
                    from: Data(contentsOf: source), format: nil)
                    as? [String: Any],
                let identifier = settings["PRODUCT_BUNDLE_IDENTIFIER"], !identifier.isEmpty
            else {
                throw BuildError("Invalid simulator entitlements for \(target.name)", result: .project)
            }
            // A keychain group used in Info.plist must match the group in
            // the executable. Use the same substitutions in nested values.
            let builder = bundle(at: template)
            var content = sourceValues.mapValues(builder.expandPlistValue)
            content["application-identifier"] = builder.expandPlistValue("$(AppIdentifierPrefix)" + identifier)
            let xml = dir.appendingPathComponent("simulated.xcent")
            let der = xml.appendingPathExtension("der")
            try PropertyListSerialization.data(fromPropertyList: content, format: .xml, options: 0).write(to: xml)
            try runner.run("/usr/bin/derq", ["query", "-f", "xml", "-i", xml.path, "-o", der.path, "--raw"])
            for (section, url) in [("__entitlements", xml), ("__ents_der", der)] {
                flags += ["-sectcreate", "__TEXT", section, url.path].flatMap { ["-Xlinker", $0] }
            }
        }
        return flags
    }

    static func childIntentActions(_ child: URL) -> URL {
        let usesContents = FileManager.default.fileExists(atPath: child.appending(path: "Contents/Info.plist").path)
        let root = usesContents ? child.appending(path: "Contents/Resources") : child
        return root.appending(path: "Metadata.appintents/extract.actionsdata")
    }

    func prepareIntents(in app: URL, built: PreparedBundle, children: [URL]) throws {
        // UUIDs and build dates change on each packaging pass. Intent metadata
        // depends on the executable, plist, resources and child actions instead.
        let files = FileManager.default
        let bundle = bundle(at: app)
        let dependencies = children.map(Self.childIntentActions)
        let actions = dependencies.filter { files.fileExists(atPath: $0.path) }
        // Binary property lists have unstable dictionary ordering.
        let info = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: bundle.infoPlistURL), format: nil)
        let canonical = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        var keys = try [built.resources.output, built.resourceKey, digest(canonical), fingerprint(actions)]
        // Older macOS receipts omitted training assets written at the bundle
        // root, including when a later signing failure prevented publication.
        if tools.sdk == .macosx { keys.append("mac-intent-resources-v2") }
        let context = try digest(keys)
        let input = try digest([built.code.signature, context])
        let cache = work.appendingPathComponent("intent-products")
        let stamp = work.appendingPathComponent("intents.json")
        func copy(from source: URL, to destination: URL) throws {
            let localizations = try files.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "lproj" }
            let products =
                [source.appendingPathComponent("Metadata.appintents")]
                + localizations.map { $0.appendingPathComponent("nlu.appintents") }
            for product in products where files.fileExists(atPath: product.path) {
                let parent =
                    product.lastPathComponent == "Metadata.appintents"
                    ? destination
                    : destination.appendingPathComponent(product.deletingLastPathComponent().lastPathComponent)
                try mkdir(parent)
                try files.copyItem(at: product, to: parent.appendingPathComponent(product.lastPathComponent))
            }
        }
        let saved = Record.read(stamp)
        if saved?.matches(input, [cache]) == true {
            try copy(from: cache, to: bundle.resourceRoot)
            if runner.verbose { print("[reuse intents] \(target.name)") }
            return
        }
        try extractIntents(in: app, generated: built.resources.generated, dependencies: dependencies)
        let metadata = bundle.resourceRoot.appendingPathComponent("Metadata.appintents")
        var trainingKey: String?
        if tools.sdk != .watchsimulator, files.fileExists(atPath: metadata.path) {
            // Always extract from the new executable. Training consumes the
            // extracted actions, localization resources, plist and child actions.
            trainingKey = try digest([context, fingerprint([metadata])])
            if let saved, saved.trainingKey == trainingKey, (try? fingerprint([cache])) == saved.output {
                try files.removeItem(at: metadata)
                try copy(from: cache, to: bundle.resourceRoot)
                try Record(input: input, output: saved.output, trainingKey: trainingKey).write(to: stamp)
                if runner.verbose { print("[reuse intent training] \(target.name)") }
                return
            }
            try trainIntents(in: app, metadata: metadata)
        }
        try resetDirectory(cache)
        try copy(from: bundle.resourceRoot, to: cache)
        try Record(input: input, output: fingerprint([cache]), trainingKey: trainingKey).write(to: stamp)
    }

    private func extractIntents(in app: URL, generated: [URL], dependencies: [URL]) throws {
        let dir = work.appendingPathComponent("objects")
        let scratch = work.appendingPathComponent("intent-metadata")
        try resetDirectory(scratch)
        func list(_ name: String, _ files: [URL]) throws -> String {
            let url = scratch.appendingPathComponent(name)
            let text = files.map { $0.path + "\n" }.joined()
            try Data(text.utf8).write(to: url)
            return url.path
        }
        let inputs = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter {
            $0.pathExtension == "swiftconstvalues"
        }
        guard !inputs.isEmpty else { throw BuildError("Missing AppIntents compiler output for \(target.name)") }
        let refs = try list("metadata.txt", dependencies)
        let id = settings["PRODUCT_BUNDLE_IDENTIFIER"] ?? ""
        let bundle = bundle(at: app)
        let family =
            switch tools.sdk {
            case .macosx: "macOS"
            case .iphonesimulator: "iOS"
            case .watchsimulator: "watchOS"
            case .appletvsimulator: "tvOS"
            case .xrsimulator: "xrOS"
            }
        let args = try [
            "--toolchain-dir", tools.bin.deletingLastPathComponent().deletingLastPathComponent().path,
            "--module-name", settings["PRODUCT_MODULE_NAME"] ?? target.name, "--sdk-root", tools.root,
            "--xcode-version", settings["XCODE_PRODUCT_BUILD_VERSION"] ?? "",
            "--platform-family", family,
            "--deployment-target", settings[tools.sdk.platform.deployment] ?? tools.version,
            "--bundle-identifier", id, "--output", bundle.resourceRoot.path, "--target-triple", triple,
            "--binary-file", bundle.executableURL.path,
            "--dependency-file", dir.appendingPathComponent("dependencies.dat").path,
            "--stringsdata-file", scratch.appendingPathComponent("Shortcuts.stringsdata").path,
            "--source-file-list",
            list("sources.txt", target.sources.filter { $0.pathExtension == "swift" } + generated),
            "--metadata-file-list", refs, "--static-metadata-file-list", list("static.txt", []),
            "--swift-const-vals-list", list("constants.txt", inputs), "--compile-time-extraction",
            "--deployment-aware-processing", "--no-app-shortcuts-localization",
        ]
        try runner.run(tools.bin.appendingPathComponent("appintentsmetadataprocessor").path, args)
    }

    private func trainIntents(in app: URL, metadata: URL) throws {
        let scratch = work.appendingPathComponent("intent-metadata")
        let training = scratch.appendingPathComponent("ssu")
        let product = bundle(at: app)
        let info = product.infoPlistURL.path
        try mkdir(training)
        try runner.run(
            tools.bin.appendingPathComponent("appintentsnltrainingprocessor").path,
            [
                "--infoplist-path", info, "--temp-dir-path", training.path,
                "--bundle-id", settings["PRODUCT_BUNDLE_IDENTIFIER"] ?? "", "--product-path", product.resourceRoot.path,
                "--extracted-metadata-path", metadata.path,
                "--metadata-file-list", scratch.appendingPathComponent("metadata.txt").path,
                "--source-file", info, "--archive-ssu-assets",
            ])
    }
}
