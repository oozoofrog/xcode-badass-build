import Foundation

struct TrialVerifier {
    private var reference: [String: Data]?

    /// Compare signatures, metadata and resource inventory across the whole graph.
    /// Linked images and per-build provenance must be checked separately.
    mutating func check(_ app: URL, graph: TuningGraph, probeTarget: Int, probe: TrialProbe, edited: Bool) throws
        -> Bool
    {
        let manager = FileManager.default
        var products = [app]
        guard let enumerator = manager.enumerator(at: app, includingPropertiesForKeys: [.isRegularFileKey]) else {
            throw TrialFailure.missingExecutable
        }
        var files = [URL]()
        var frameworks = [URL]()
        for case let path as URL in enumerator {
            if ["app", "appex"].contains(path.pathExtension) { products.append(path) }
            if path.pathExtension == "framework" { frameworks.append(path) }
            if (try path.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true { files.append(path) }
        }
        var skip = Set<String>()
        var inventory = [String: Data]()
        let selected = graph.targets[probeTarget]
        let selectedName = selected.settings["PRODUCT_NAME"] ?? selected.name
        let wrapper = selectedName + "." + (selected.settings["WRAPPER_EXTENSION"] ?? "app")
        let rootProbe = probeTarget == graph.targets.count - 1
        var matches: Bool?
        func checkMarker(in image: URL) throws {
            matches = try probe.verify(Data(contentsOf: image, options: .mappedIfSafe), edited: edited)
        }
        let bundles = graph.targets.filter {
            $0.isApp && !$0.isHostTool && !$0.isResourceBundle && (!graph.isWorkspace || !$0.isFramework)
        }
        guard products.count == bundles.count else { throw TrialFailure.bundleMismatch }
        if graph.isWorkspace {
            let embedded = graph.targets.flatMap(\.embeddedFrameworks).map(\.source).filter {
                $0.pathExtension == "framework"
            }
            guard frameworks.map(\.lastPathComponent).sorted() == embedded.map(\.lastPathComponent).sorted() else {
                throw TrialFailure.bundleMismatch
            }
            for framework in frameworks {
                let image = framework.appending(path: framework.deletingPathExtension().lastPathComponent)
                guard manager.isExecutableFile(atPath: image.path) else { throw TrialFailure.missingExecutable }
                if !rootProbe, selected.isFramework, framework.lastPathComponent == wrapper {
                    try checkMarker(in: image)
                }
                skip.insert(image.path)
            }
        }
        for product in products {
            let mac = product.appendingPathComponent("Contents/Info.plist")
            let isMac = manager.fileExists(atPath: mac.path)
            let plist = isMac ? mac : product.appendingPathComponent("Info.plist")
            guard
                let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil)
                    as? [String: Any],
                let executable = info["CFBundleExecutable"] as? String,
                let target = bundles.first(where: {
                    ($0.settings["PRODUCT_NAME"] ?? $0.name) == product.deletingPathExtension().lastPathComponent
                })
            else { throw TrialFailure.missingExecutable }
            let image = product.appendingPathComponent(isMac ? "Contents/MacOS/" + executable : executable)
            if target.isStaticFramework {
                guard try !BinarySlice.isDynamic(image) else { throw TrialFailure.bundleMismatch }
            } else if !manager.isExecutableFile(atPath: image.path) {
                throw TrialFailure.missingExecutable
            }
            if rootProbe ? product == app : product.lastPathComponent == wrapper {
                try checkMarker(in: image)
            }
            if !target.isStaticFramework && target.settings["CODE_SIGNING_ALLOWED"] != "NO" {
                let flags = graph.isWorkspace && product == app ? ["--deep"] : []
                do {
                    try graph.runner.run("/usr/bin/codesign", ["--verify", "--strict"] + flags + [product.path])
                } catch {
                    throw TrialFailure.invalidSignature
                }
            }
            skip.insert(image.path)
            if target.isFramework {
                // Module bytes vary with the probe. Check the API a downstream Swift client sees.
                let module = product.appending(path: "Modules/\(executable).swiftmodule")
                    .appending(path: graph.tools.sdk.triple("") + ".swiftmodule")
                guard manager.fileExists(atPath: module.path),
                    executable.wholeMatch(of: /[a-zA-Z_][a-zA-Z0-9_]*/) != nil
                else { throw TrialFailure.bundleMismatch }
                let dir = product.deletingLastPathComponent()
                let client = dir.appending(path: "import-\(UUID()).swift")
                defer { try? manager.removeItem(at: client) }
                let check = edited || probe.kind == .body ? "let _ = \(probe.function)()" : ""
                try Data("import \(executable)\n\(check)\n".utf8).write(to: client)
                let sdk = graph.tools.sdk
                let minimum = target.settings[sdk.platform.deployment] ?? graph.tools.version
                try graph.runner.run(
                    graph.tools.bin.appending(path: "swiftc").path,
                    [
                        "-sdk", graph.tools.root, "-target", sdk.triple(minimum), "-F", dir.path, "-typecheck",
                        client.path,
                    ])
                skip.insert(module.path)
                skip.insert(module.deletingPathExtension().appendingPathExtension("swiftdoc").path)
                skip.insert(module.deletingPathExtension().appendingPathExtension("abi.json").path)
                skip.insert(
                    module.deletingLastPathComponent().appending(path: "Project")
                        .appending(path: sdk.triple("") + ".swiftsourceinfo").path)
            }
            if target.settings["XBB_PROVENANCE"] == "YES" {
                let source = product.appendingPathComponent("InternalBuildProvenance.plist")
                let head = try graph.runner.execute("/usr/bin/git", ["rev-parse", "HEAD"], capture: true)
                guard
                    let doc = try PropertyListSerialization.propertyList(from: Data(contentsOf: source), format: nil)
                        as? [String: Any],
                    doc["sourceGitCommit"] as? String == head, doc["sourceGitDirty"] as? Bool == false
                else { throw TrialFailure.invalidProvenance }
                skip.insert(source.path)
            }
        }
        for url in files where !skip.contains(url.path) && !url.pathComponents.contains("_CodeSignature") {
            let key = String(url.path.dropFirst(app.path.count))
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard !["Assets.car", "nlu.lzfse", "root.ssu.yaml"].contains(url.lastPathComponent) else {
                guard !data.isEmpty else { throw TrialFailure.bundleMismatch }
                inventory[key] = Data()
                continue
            }
            if url.pathExtension == "plist" || url.pathExtension == "strings" || url.pathExtension == "stringsdict",
                let doc = try? PropertyListSerialization.propertyList(from: data, format: nil)
            {
                inventory[key] = try PropertyListSerialization.data(fromPropertyList: doc, format: .xml, options: 0)
            } else if ["json", "actionsdata"].contains(url.pathExtension),
                let doc = try? JSONSerialization.jsonObject(with: data)
            {
                inventory[key] = try JSONSerialization.data(withJSONObject: doc, options: .sortedKeys)
            } else {
                inventory[key] = data
            }
        }
        if let reference {
            guard reference == inventory else { throw TrialFailure.bundleMismatch }
        } else {
            reference = inventory
        }
        guard let matches else { throw TrialFailure.missingExecutable }
        return matches
    }
}
