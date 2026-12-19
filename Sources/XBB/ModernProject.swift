import Foundation

/// Reads Xcode's JSON5 project format. File membership names the target or one of its phases.
enum ModernProject {
    private typealias Object = [String: Any]

    static func load(_ project: URL, target: String?, configuration: String, sdk: String) throws -> [BuildTarget] {
        let project = project.standardizedFileURL
        let file = project.appending(path: "project.xcproj")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file), options: .json5Allowed)
        guard let document = json as? Object, let targets = document["targets"] as? [Object],
            let files = document["files"] as? [Object]
        else { throw ProjectError.invalid(file.path) }
        guard (document["configurations"] as? [String])?.contains(configuration) == true else {
            throw ProjectError.configuration(configuration)
        }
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
        let root = project.deletingLastPathComponent()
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
            if built.contains(name) { return }
            guard visiting.insert(name).inserted else { throw ProjectError.invalid("Dependency cycle at \(name)") }
            guard let definition = named[name], let type = definition["product-type"] as? String,
                ["application", "app-extension"].contains(type)
            else { throw ProjectError.unsupported("Target \(name)") }
            let targetSettings = definition["build-settings"] as? Object ?? [:]
            let declared = targetSettings["SDKROOT"] as? String ?? projectSettings["SDKROOT"] as? String ?? sdk
            let platform = try platformName(declared, destination: sdk)
            var settings = try resolvedSettings(
                name: name, type: type, project: project, configuration: configuration,
                platform: platform, language: language, layers: [projectSettings, targetSettings])
            let phases = try phaseSettings(definition)
            settings.merge(phases.flags) { _, flag in flag }
            var inputs = Inputs()
            for (file, path) in entries {
                let memberships = try memberships(file, target: name)
                let exceptions = (file["membership-exceptions"] as? [Object] ?? []).filter {
                    $0["target"] as? String == name
                }
                guard !memberships.isEmpty || !exceptions.isEmpty else { continue }
                if path.hasPrefix("<PRODUCTS>/") {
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
            for dependency in try PBXObject(id: name, fields: definition).ids("dependencies") {
                if named[dependency]?["kind"] as? String == "aggregate", let aggregate = named[dependency] {
                    let aggregatePhases = try phaseSettings(aggregate)
                    guard aggregatePhases.flags == ["XBB_SWIFTLINT": "YES"], aggregatePhases.names.isEmpty,
                        (try PBXObject(id: dependency, fields: aggregate).ids("dependencies")).isEmpty
                    else {
                        throw ProjectError.unsupported("Aggregate dependency \(dependency)")
                    }
                    settings["XBB_SWIFTLINT"] = "YES"
                } else if !inputs.children.contains(dependency) {
                    throw ProjectError.unsupported("Non-embedded dependency \(dependency) in \(name)")
                }
            }
            for child in inputs.children { try visit(child) }
            result.append(
                BuildTarget(
                    name: name, settings: settings, sources: inputs.sources.sorted { $0.path < $1.path },
                    resources: inputs.resources.sorted { $0.path < $1.path }, frameworks: inputs.frameworks,
                    dependencies: inputs.children, packages: [], isApp: true))
            visiting.remove(name)
            built.insert(name)
        }
        try visit(selected)
        return result
    }

    private static func platformName(_ declared: String, destination: String) throws -> String {
        switch (declared, destination) {
        case ("watchos", "iphonesimulator"), ("watchos", "watchsimulator"): return "watchsimulator"
        case ("watchos", "iphoneos"): return "watchos"
        case ("iphoneos", "iphonesimulator"): return "iphonesimulator"
        case _ where declared == destination: return destination
        default: throw ProjectError.unsupported("SDK \(declared) for destination \(destination)")
        }
    }

    private static func resolvedSettings(
        name: String, type: String, project: URL, configuration: String,
        platform: String, language: String, layers: [Object]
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
        resolver.assign(.scalar(platform), to: "SDKROOT")
        let result = try resolver.resolve()
        if let supported = result["SUPPORTED_PLATFORMS"], !supported.isEmpty,
            !(try words(supported)).contains(platform)
        {
            throw ProjectError.unsupported("\(platform) outside \(name)'s SUPPORTED_PLATFORMS (\(supported))")
        }
        return result
    }

    private static func memberships(_ file: Object, target: String) throws -> [String] {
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

    private static func phaseSettings(_ target: Object) throws -> (names: Set<String>, flags: [String: String]) {
        var names: Set<String> = []
        var flags: [String: String] = [:]
        for raw in target["build-phases"] as? [Any] ?? [] {
            if let phase = raw as? String, ["compile-sources", "frameworks", "resources"].contains(phase) {
                names.insert(phase)
                continue
            }
            guard let phase = raw as? Object, let name = phase["name"] as? String else {
                throw ProjectError.unsupported("Build phase \(raw)")
            }
            switch phase["kind"] as? String {
            case "copy":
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
                guard phase["shell"] as? String == "/bin/sh" else {
                    throw ProjectError.unsupported("Shell for \(name)")
                }
                let script = (phase["script"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                switch (name, script) {
                case ("SwiftLint", #""$SRCROOT/Scripts/run_swiftlint.sh" --reporter xcode"#):
                    flags["XBB_SWIFTLINT"] = "YES"
                case ("Pack Mate Clips", #""${PROJECT_DIR}/Scripts/pack_mate_clips.sh""#):
                    flags["XBB_MATE_CLIPS"] = "YES"
                case (
                    "Embed Internal Build Provenance", #""${PROJECT_DIR}/Scripts/embed_internal_build_provenance.sh""#
                ):
                    flags["XBB_PROVENANCE"] = "YES"
                default: throw ProjectError.unsupported("Script phase \(name) in \(target["name"] ?? "")")
                }
            default: throw ProjectError.unsupported("Build phase \(name)")
            }
        }
        return (names, flags)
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
