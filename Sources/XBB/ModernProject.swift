import Foundation

/// Reads Xcode's JSON5 project format. File membership names the target or one of its phases.
struct ModernProject {
    private typealias Object = [String: Any]

    enum Script: String, Sendable {
        case lint = "SwiftLint"
        case clips = "Pack Mate Clips"
        case provenance = "Embed Internal Build Provenance"
    }

    let project: URL
    private let document: Object
    private let named: [String: Object]
    private let products: [String: String]
    private let entries: [(file: Object, path: String)]
    var names: [String] { named.keys.sorted() }

    static func exists(at project: URL) -> Bool {
        FileManager.default.fileExists(atPath: project.appending(path: "project.xcproj").path)
    }

    init(_ project: URL) throws {
        let project = project.standardizedFileURL
        let file = project.appending(path: "project.xcproj")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file), options: .json5Allowed)
        guard let document = json as? Object, let targets = document["targets"] as? [Object],
            let files = document["files"] as? [Object]
        else { throw ProjectError.invalid(file.path) }
        var named: [String: Object] = [:]
        var products: [String: String] = [:]
        for definition in targets {
            guard let name = definition["name"] as? String, named.updateValue(definition, forKey: name) == nil else {
                throw ProjectError.invalid("Missing or duplicate target name in \(file.path)")
            }
            if let product = definition["product"] as? String {
                let basename = (product as NSString).lastPathComponent
                guard products.updateValue(name, forKey: basename) == nil else {
                    throw ProjectError.invalid("Duplicate product \(basename)")
                }
            }
        }
        var entries: [(file: Object, path: String)] = []
        func flatten(_ files: [Object], prefix: String) throws {
            for file in files {
                let path = file["path"] as? String ?? ""
                let joined =
                    path.hasPrefix("<") || prefix.isEmpty ? path : (prefix as NSString).appendingPathComponent(path)
                if file["kind"] as? String == "group" {
                    try flatten(file["children"] as? [Object] ?? [], prefix: joined)
                } else {
                    guard !path.isEmpty else { throw ProjectError.invalid("Missing file path") }
                    entries.append((file, joined))
                }
            }
        }
        try flatten(files, prefix: "")
        self.project = project
        self.document = document
        self.named = named
        self.products = products
        self.entries = entries
    }

    private func dependencies(_ definition: Object) throws -> (targets: [String], products: [String]) {
        guard let members = (definition["package-product-members"] ?? []) as? [Object],
            let dependencies = (definition["dependencies"] ?? []) as? [Any]
        else { throw ProjectError.invalid("Malformed modern target dependencies") }
        var packages = members
        var targets = [String]()
        for dependency in dependencies {
            if let name = dependency as? String {
                targets.append(name)
            } else if let member = dependency as? Object, member["kind"] as? String == "package" {
                packages.append(member)
            } else {
                throw ProjectError.unsupported("Modern dependency in \(definition["name"] ?? "")")
            }
        }
        let products = try packages.map { member in
            guard let name = member["product-name"] as? String, !name.isEmpty else {
                throw ProjectError.invalid("Missing SwiftPM product-name")
            }
            return name
        }
        return (targets, Set(products).sorted())
    }

    func declaration(_ name: String) throws -> Project.DeclaredTarget {
        guard let definition = named[name] else { throw ProjectError.target(name) }
        let declared = try dependencies(definition)
        var dependencies = Set(declared.targets)
        var counts = [String: Int]()
        for (file, path) in entries {
            for entry in file["target-membership"] as? [Any] ?? [] {
                guard let value = entry as? String ?? (entry as? Object)?["build-phase"] as? String,
                    value.hasPrefix(name + "/")
                else { continue }
                counts[String(value.dropFirst(name.count + 1)), default: 0] += 1
                if path.hasPrefix("<PRODUCTS>/"), let child = products[(path as NSString).lastPathComponent] {
                    dependencies.insert(child)
                }
            }
        }
        let phases = try (definition["build-phases"] as? [Any] ?? []).map { raw -> Project.DeclaredTarget.Phase in
            let phase = raw as? Object
            guard let kind = raw as? String ?? phase?["kind"] as? String else {
                throw ProjectError.invalid("Missing build phase kind in \(name)")
            }
            let label = phase?["name"] as? String
            let key = label.map { kind + "/" + $0 } ?? kind
            return .init(kind: kind, name: label, explicitFileCount: counts[key, default: 0])
        }
        return .init(
            name: name,
            productType: definition["product-type"] as? String
                ?? definition["kind"] as? String ?? "(none)", dependencies: dependencies.sorted(),
            packageProducts: declared.products, phases: phases)
    }

    func declaredScripts(in name: String) throws -> [String] {
        let target = try declaration(name)
        var scripts = target.scriptNames
        for dependency in target.dependencies where named[dependency]?["kind"] as? String == "aggregate" {
            guard let aggregate = try? declaration(dependency) else { continue }
            for script in aggregate.scriptNames where !scripts.contains(script) { scripts.append(script) }
        }
        return scripts
    }

    func inventory(target: String?) throws -> [Project.DeclaredTarget] {
        var pending = target.map { [$0] } ?? names
        var rows = [String: Project.DeclaredTarget]()
        while let name = pending.popLast() {
            guard rows[name] == nil else { continue }
            let row = try declaration(name)
            rows[name] = row
            pending += row.dependencies.filter { named[$0] != nil }
        }
        return rows.values.sorted { $0.name < $1.name }
    }

    static func load(
        _ project: URL, target: String?, configuration: String, sdk: String,
        consent: ScriptConsent = .denied
    ) throws -> [BuildTarget] {
        try ModernProject(project).plan(target: target, configuration: configuration, sdk: sdk, consent: consent)
    }

    func plan(
        target: String?, configuration: String, sdk: String, consent: ScriptConsent,
        context: PlanContext? = nil
    ) throws -> [BuildTarget] {
        let root = project.deletingLastPathComponent()
        context?.stage = .settings
        guard (document["configurations"] as? [String])?.contains(configuration) == true else {
            if document["configurations"] is [Object] {
                throw ProjectError.configuration(
                    "Object-valued project.xcproj configurations are unsupported (\(configuration))")
            }
            throw ProjectError.configuration(configuration)
        }
        context?.stage = .product
        let projectSettings = document["build-settings"] as? Object ?? [:]
        let language = (document["localizations"] as? Object)?["development"] as? String ?? "en"
        let embeddedProducts = entries.filter { $0.path.hasPrefix("<PRODUCTS>/") }
        let embeddedNames = Set(
            embeddedProducts.filter {
                !($0.file["target-membership"] as? [Any] ?? []).isEmpty
            }.compactMap { products[($0.path as NSString).lastPathComponent] })
        let roots = named.keys.filter {
            named[$0]?["product-type"] as? String == "application" && !embeddedNames.contains($0)
        }
        guard let selected = target ?? (roots.count == 1 ? roots[0] : nil),
            named[selected]?["product-type"] as? String == "application"
        else {
            throw ProjectError.target("Requested \(target ?? "application"). Root applications: \(roots.sorted())")
        }
        var built: Set<String> = []
        var visiting: Set<String> = []
        var result: [BuildTarget] = []
        // Shared folders have one listing but different membership rules per target.
        var listings: [URL: [URL]] = [:]
        func contents(_ directory: URL) throws -> [URL] {
            if let files = listings[directory] { return files }
            let files = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
                options: .skipsHiddenFiles)
            listings[directory] = files
            return files
        }

        func visit(_ name: String) throws {
            context?.target = name
            context?.sdk = nil
            context?.stage = .product
            if built.contains(name) { return }
            guard visiting.insert(name).inserted else { throw ProjectError.invalid("Dependency cycle at \(name)") }
            guard let definition = named[name], let type = definition["product-type"] as? String,
                ["application", "app-extension"].contains(type)
            else { throw ProjectError.unsupported("Target \(name)") }
            context?.stage = .packages
            let dependencies = try targetDependencies(definition, in: name, consent: consent)
            context?.stage = .script
            var phases = try phaseSettings(definition, consent: consent, context: context)
            context?.stage = .sdk
            let targetSettings = definition["build-settings"] as? Object ?? [:]
            let settings = try resolvedSettings(
                name: name, type: type, project: project, configuration: configuration,
                platform: sdk, embedded: name != selected, language: language,
                layers: [projectSettings, targetSettings])
            context?.sdk = SDK(rawValue: settings["PLATFORM_NAME"] ?? "")
            var inputs = Inputs()
            for (file, path) in entries {
                context?.stage = .sources
                let memberships = try memberships(file, target: name)
                let exceptions = (file["membership-exceptions"] as? [Object] ?? []).filter {
                    $0["target"] as? String == name
                }
                guard !memberships.isEmpty || !exceptions.isEmpty else { continue }
                if path.hasPrefix("<PRODUCTS>/") {
                    context?.stage = .embed
                    guard let child = products[(path as NSString).lastPathComponent] else {
                        throw ProjectError.invalid("No target produces \(path)")
                    }
                    for membership in memberships {
                        let expected: String
                        switch named[child]?["product-type"] as? String {
                        case "application": expected = "copy/Embed Watch Content"
                        case "app-extension": expected = "copy/Embed Foundation Extensions"
                        default: throw ProjectError.unsupported("Embedded product \(path)")
                        }
                        guard membership == expected, phases.names.contains(expected) else {
                            throw ProjectError.unsupported("\(path) membership in \(name)/\(membership)")
                        }
                    }
                    inputs.children.append(child)
                } else if path.hasPrefix("<SDK>/System/Library/Frameworks/") && path.hasSuffix(".framework") {
                    guard memberships == ["frameworks"], phases.names.contains("frameworks") else {
                        throw ProjectError.unsupported("Framework membership for \(path)")
                    }
                    inputs.frameworks.append(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent)
                } else {
                    let local = path.hasPrefix("<PROJECT>/") ? String(path.dropFirst(10)) : path
                    guard !local.hasPrefix("<") else { throw ProjectError.unsupported("File location \(path)") }
                    let url = root.appending(path: local).standardizedFileURL
                    if file["kind"] as? String == "folder" {
                        guard memberships.allSatisfy(\.isEmpty) else {
                            throw ProjectError.unsupported("Folder phase for \(path)")
                        }
                        try inputs.scan(
                            url, member: !memberships.isEmpty, exceptions: exceptions, settings: settings,
                            phases: phases.names, contents: contents)
                    } else {
                        for membership in memberships {
                            guard phases.names.contains(membership) else {
                                throw ProjectError.invalid("\(path) uses absent phase \(membership)")
                            }
                            try inputs.add(url, phase: membership, settings: settings)
                        }
                    }
                }
            }
            context?.stage = .dependencies
            for dependency in dependencies {
                if named[dependency]?["kind"] as? String == "aggregate", let aggregate = named[dependency] {
                    context?.stage = .packages
                    let nested = try targetDependencies(aggregate, in: dependency, consent: consent)
                    let aggregatePhases = try phaseSettings(aggregate, consent: consent, context: context)
                    context?.stage = .dependencies
                    guard aggregatePhases.scripts == [.lint], aggregatePhases.names.isEmpty,
                        nested.isEmpty
                    else {
                        throw ProjectError.unsupported("Aggregate dependency \(dependency)")
                    }
                    if !phases.scripts.contains(.lint) { phases.scripts.append(.lint) }
                } else if !inputs.children.contains(dependency) {
                    throw ProjectError.unsupported("Non-embedded dependency \(dependency) in \(name)")
                }
            }
            for child in inputs.children { try visit(child) }
            result.append(
                BuildTarget(
                    name: name, settings: settings, sources: inputs.sources.sorted { $0.path < $1.path },
                    resources: inputs.resources.sorted { $0.path < $1.path }, frameworks: inputs.frameworks,
                    modernScripts: phases.scripts, dependencies: inputs.children, packages: [], isApp: true))
            visiting.remove(name)
            built.insert(name)
        }
        try visit(selected)
        return result
    }

    private func targetDependencies(_ definition: Object, in name: String, consent: ScriptConsent) throws -> [String] {
        let (targets, packages) = try dependencies(definition)
        guard packages.isEmpty else {
            let scripts = try declaration(name).scriptNames
            if let script = scripts.first { try consent.checkDeclaration("Script phase \(script)", in: name) }
            let note = scripts.isEmpty ? "" : ". Declared script phases: " + scripts.joined(separator: ", ")
            throw ProjectError.unsupported(
                "Unexpanded SwiftPM products in \(name) (project.xcproj): " + packages.joined(separator: ", ") + note)
        }
        return targets
    }

    private func resolvedSettings(
        name: String, type: String, project: URL, configuration: String,
        platform: String, embedded: Bool, language: String, layers: [Object]
    ) throws -> [String: String] {
        let wrapper = type == "application" ? "app" : "appex"
        let owner = PBXObject(
            id: name,
            fields: [
                "name": name, "isa": "PBXNativeTarget",
                "productType": "com.apple.product-type.application",
            ])
        var resolver = BuildSettings(
            root: project.deletingLastPathComponent(), file: project,
            target: owner, configuration: configuration, sdk: platform)
        resolver.assign(.scalar(wrapper), to: "WRAPPER_EXTENSION")
        resolver.assign(.scalar("$(PRODUCT_NAME).$(WRAPPER_EXTENSION)"), to: "FULL_PRODUCT_NAME")
        resolver.assign(.scalar(language), to: "DEVELOPMENT_LANGUAGE")
        if type == "app-extension" { resolver.assign(.scalar("YES"), to: "APPLICATION_EXTENSION_API_ONLY") }
        let config = "[config=\(configuration)]"
        for layer in layers {
            var plain: Object = [:]
            var matched: Object = [:]
            for (key, value) in layer {
                if key.contains("[config=") {
                    if key.contains(config) { matched[key.replacingOccurrences(of: config, with: "")] = value }
                } else {
                    plain[key] = value
                }
            }
            try resolver.apply(plain, sdk: platform)
            try resolver.apply(matched, sdk: platform)
        }
        let declared = try resolver.resolve()["SDKROOT"] ?? platform
        switch (declared, platform) {
        case ("watchos", "iphonesimulator") where embedded:
            return try resolvedSettings(
                name: name, type: type, project: project, configuration: configuration,
                platform: "watchsimulator", embedded: true, language: language, layers: layers)
        case ("iphoneos", "iphonesimulator"), ("watchos", "watchsimulator"),
            ("appletvos", "appletvsimulator"), ("xros", "xrsimulator"):
            break
        case ("auto", _) where SDK(rawValue: platform) != nil: break
        case _ where declared == platform: break
        default: throw ProjectError.unsupported("SDK \(declared) for destination \(platform)")
        }
        resolver.assign(.scalar(platform), to: "SDKROOT")
        resolver.assign(.scalar(platform), to: "PLATFORM_NAME")
        var result = try resolver.resolve()
        if let supported = result["SUPPORTED_PLATFORMS"], !supported.isEmpty {
            let platforms = try words(supported)
            guard platforms.contains(platform) else {
                throw ProjectError.unsupported("\(platform) outside \(name)'s SUPPORTED_PLATFORMS (\(supported))")
            }
            if declared == "auto", let raw = result["TARGETED_DEVICE_FAMILY"], !raw.isEmpty {
                result["TARGETED_DEVICE_FAMILY"] = try BundleBuilder.selectedFamilies(
                    raw, sdk: platform, supported: platforms)
            }
        }
        return result
    }

    private func memberships(_ file: Object, target: String) throws -> [String] {
        try (file["target-membership"] as? [Any] ?? []).compactMap { item in
            let attributes = item as? Object
            guard let membership = item as? String ?? attributes?["build-phase"] as? String else {
                throw ProjectError.invalid("Malformed membership on \(file["path"] ?? "")")
            }
            let parts = membership.split(separator: "/", maxSplits: 1)
            guard parts.first.map(String.init) == target else { return nil }
            if let attributes, !Set(attributes.keys).isSubset(of: ["build-phase", "header-preservation"]) {
                throw ProjectError.unsupported("Build-file attributes for \(membership)")
            }
            return parts.count == 2 ? String(parts[1]) : ""
        }
    }

    private func phaseSettings(_ target: Object, consent: ScriptConsent, context: PlanContext?) throws
        -> (names: Set<String>, scripts: [Script])
    {
        var names: Set<String> = []
        var scripts: [Script] = []
        for raw in target["build-phases"] as? [Any] ?? [] {
            if let phase = raw as? String, ["compile-sources", "frameworks", "resources"].contains(phase) {
                names.insert(phase)
                continue
            }
            guard let phase = raw as? Object else {
                throw ProjectError.unsupported("Unknown build phase in \(target["name"] ?? "")")
            }
            let name = phase["name"] as? String ?? "Run Script"
            switch phase["kind"] as? String {
            case "copy":
                context?.stage = .copy
                let destination = phase["bundle-base-path"] as? String
                let subpath = phase["relative-path"] as? String ?? ""
                switch (name, destination, subpath) {
                case ("Embed Frameworks", "frameworks-directory", ""),
                    ("Embed Foundation Extensions", "plugins-directory", ""),
                    ("Embed Watch Content", "build-products-directory", "$(CONTENTS_FOLDER_PATH)/Watch"):
                    names.insert("copy/" + name)
                default: throw ProjectError.unsupported("Copy phase \(name) to \(destination ?? "")/\(subpath)")
                }
            case "script":
                context?.stage = .script
                try consent.checkDeclaration("Script phase \(name)", in: target["name"] as? String ?? "")
                guard phase["shell"] as? String == "/bin/sh" else {
                    throw ProjectError.unsupported("Shell for \(name)")
                }
                let script = (phase["script"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                switch (name, script) {
                case ("SwiftLint", #""$SRCROOT/Scripts/run_swiftlint.sh" --reporter xcode"#):
                    scripts.append(.lint)
                case ("Pack Mate Clips", #""${PROJECT_DIR}/Scripts/pack_mate_clips.sh""#):
                    scripts.append(.clips)
                case (
                    "Embed Internal Build Provenance", #""${PROJECT_DIR}/Scripts/embed_internal_build_provenance.sh""#
                ):
                    scripts.append(.provenance)
                default: throw ProjectError.unsupported("Script phase \(name) in \(target["name"] ?? "")")
                }
            default: throw ProjectError.unsupported("Build phase \(name)")
            }
        }
        return (names, scripts)
    }

    private struct Inputs {
        var sources = Set<URL>(), resources = Set<URL>()
        var frameworks: [String] = [], children: [String] = []

        static let sourceTypes: Set<String> = ["swift", "m", "mm", "c", "cc", "cpp", "cxx", "s", "S", "metal"]
        static let ignored: Set<String> = [
            "h", "hh", "hpp", "hxx", "pch", "entitlements", "xcconfig", "md", "docc", "modulemap",
        ]
        static let packages: Set<String> = ["xcassets", "icon", "bundle", "mlmodelc"]

        mutating func add(_ url: URL, phase: String, settings: [String: String]) throws {
            let excluded = try words(settings["EXCLUDED_SOURCE_FILE_NAMES"] ?? "")
            if excluded.contains(where: { fnmatch($0, url.lastPathComponent, 0) == 0 }) { return }
            switch phase {
            case "compile-sources" where Metal.isSource(url): resources.insert(url)
            case "compile-sources": sources.insert(url)
            case "resources": resources.insert(url)
            default: throw ProjectError.unsupported("File phase \(phase) for \(url.path)")
            }
        }

        mutating func scan(
            _ directory: URL, member: Bool, exceptions: [Object], settings: [String: String], phases: Set<String>,
            contents: (URL) throws -> [URL]
        ) throws {
            let excludes = Set(exceptions.flatMap { $0["exclusions"] as? [String] ?? [] })
            let includes = Set(exceptions.flatMap { $0["inclusions"] as? [String] ?? [] })
            guard let sourceRoot = settings["SRCROOT"] else { throw ProjectError.invalid("Missing SRCROOT") }
            let root = URL(fileURLWithPath: sourceRoot, isDirectory: true)
            let info = settings["INFOPLIST_FILE"].map {
                URL(fileURLWithPath: $0, relativeTo: root).standardizedFileURL.path
            }
            func walk(_ current: URL, prefix: String, into inputs: inout Inputs) throws {
                for url in try contents(current) {
                    let relative = prefix + url.lastPathComponent
                    let ext = url.pathExtension
                    guard !excludes.contains(relative), !Self.ignored.contains(ext), url.path != info else { continue }
                    let metadata = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    if metadata.isDirectory == true && !Self.packages.contains(ext) {
                        guard metadata.isSymbolicLink != true else {
                            throw ProjectError.unsupported("Symlinked directory \(url.path)")
                        }
                        try walk(url, prefix: relative + "/", into: &inputs)
                    } else if member || includes.contains(relative) {
                        let phase = Self.sourceTypes.contains(ext) ? "compile-sources" : "resources"
                        if phases.contains(phase) { try inputs.add(url, phase: phase, settings: settings) }
                    }
                }
            }
            try walk(directory, prefix: "", into: &self)
        }
    }
}
