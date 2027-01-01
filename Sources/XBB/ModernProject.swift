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

    private func producer(_ file: Object, path: String) -> String? {
        if let id = file["id"] as? String, let target = products["id:" + id] { return target }
        return products[(path as NSString).lastPathComponent]
    }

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

    private func dependencies(_ definition: Object) throws -> (targets: [String], members: [Object]) {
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
        for member in packages {
            guard let name = member["product-name"] as? String, !name.isEmpty else {
                throw ProjectError.invalid("Missing SwiftPM product-name")
            }
        }
        return (targets, packages)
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
                if path.hasPrefix("<PRODUCTS>/"), let child = producer(file, path: path) {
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
            packageProducts: Set(declared.members.compactMap { $0["product-name"] as? String }).sorted(), phases: phases
        )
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
        let files = document["files"] as? [Object] ?? []
        let projectSettings = try ModernConfiguration(document, selecting: configuration, root: root, files: files)
        context?.stage = .product
        let language = (document["localizations"] as? Object)?["development"] as? String ?? "en"
        let embeddedProducts = entries.filter { $0.path.hasPrefix("<PRODUCTS>/") }
        let embeddedNames = Set(
            embeddedProducts.filter {
                !($0.file["target-membership"] as? [Any] ?? []).isEmpty
            }.compactMap { producer($0.file, path: $0.path) })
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

        func visit(_ name: String, platform: String) throws {
            context?.target = name
            context?.sdk = nil
            context?.stage = .product
            if built.contains(name) { return }
            guard visiting.insert(name).inserted else { throw ProjectError.invalid("Dependency cycle at \(name)") }
            guard let definition = named[name], let type = definition["product-type"] as? String,
                ["application", "app-extension", "framework", "tool", "xcode-extension"].contains(type)
            else { throw ProjectError.unsupported("Target \(name)") }
            context?.stage = .packages
            let (dependencies, packages) = try targetDependencies(definition, in: name, consent: consent)
            context?.stage = .script
            var phases = try phaseSettings(definition, consent: consent, context: context)
            if !packages.isEmpty && !phases.names.contains("frameworks") {
                throw ProjectError.invalid("Missing frameworks phase for SwiftPM products in \(name)")
            }
            context?.stage = .settings
            let targetSettings = try ModernConfiguration(
                definition, selecting: configuration, root: root, files: files, projectNames: projectSettings.names)
            context?.stage = .sdk
            let settings = try resolvedSettings(
                name: name, type: type, project: project, configuration: configuration,
                platform: platform, embedded: name != selected, language: language,
                layers: [projectSettings, targetSettings])
            if type == "xcode-extension", settings["PLATFORM_NAME"] != "macosx" {
                throw ProjectError.unsupported("Xcode extensions require a macOS destination")
            }
            context?.sdk = SDK(rawValue: settings["PLATFORM_NAME"] ?? "")
            if let script = phases.generator {
                context?.stage = .script
                guard type == "application", phases.names.contains("resources"), phases.scripts.isEmpty,
                    ["NO", "0", "false", ""].contains(settings["ENABLE_USER_SCRIPT_SANDBOXING"] ?? "")
                else { throw ProjectError.unsupported("Resource script \(script.name) in \(name)") }
                try script.validateResourceInputs(root: root)
            }
            var inputs = Inputs()
            for (file, path) in entries {
                context?.stage = .sources
                let entries = try (file["target-membership"] as? [Any] ?? []).compactMap {
                    try ModernMembership($0, target: name)
                }
                let memberships = entries.map(\.phase)
                let exceptions = (file["membership-exceptions"] as? [Object] ?? []).filter {
                    $0["target"] as? String == name
                }
                guard !memberships.isEmpty || !exceptions.isEmpty else { continue }
                if path.hasPrefix("<PRODUCTS>/") {
                    context?.stage = .embed
                    guard let child = producer(file, path: path) else {
                        throw ProjectError.invalid("No target produces \(path)")
                    }
                    for entry in entries {
                        guard phases.names.contains(entry.phase) else {
                            throw ProjectError.invalid("\(path) uses absent phase \(entry.phase)")
                        }
                        try inputs.products.add(
                            child, type: named[child]?["product-type"] as? String, membership: entry,
                            copy: phases.copies[entry.phase], host: name)
                    }
                } else if type == "xcode-extension", path == "<DEVELOPER>/Library/Frameworks/XcodeKit.framework" {
                    context?.stage = .links
                    guard memberships == ["frameworks"], phases.names.contains("frameworks") else {
                        throw ProjectError.unsupported("Framework membership for \(path)")
                    }
                    inputs.frameworks.append("XcodeKit")
                } else if let match = path.wholeMatch(
                    of: #/(?:<SDK>)?/System/Library/Frameworks/([A-Za-z_][A-Za-z0-9_]*)\.framework/#
                ) {
                    context?.stage = .links
                    guard memberships == ["frameworks"], phases.names.contains("frameworks") else {
                        throw ProjectError.unsupported("Framework membership for \(path)")
                    }
                    inputs.frameworks.append(String(match.1))
                } else {
                    guard !path.hasPrefix("/") else { throw ProjectError.unsupported("File location \(path)") }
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
                        for entry in entries {
                            guard phases.names.contains(entry.phase) else {
                                throw ProjectError.invalid("\(path) uses absent phase \(entry.phase)")
                            }
                            switch phases.copies[entry.phase] {
                            case .install: continue
                            case .resources(let destination) where !entry.sign && !entry.removeHeaders:
                                context?.stage = .copy
                                let path = BuildSettings.substitute(destination, values: settings)
                                inputs.copies.append(try ResourceCopy(url, directory: path, target: name))
                            default: try inputs.add(url, phase: entry.phase, settings: settings)
                            }
                        }
                    }
                }
            }
            if let generator = phases.generator {
                let names = Set(generator.generatedNames.map { $0.lowercased() })
                if inputs.resources.contains(where: { names.contains($0.lastPathComponent.lowercased()) }) {
                    throw ProjectError.invalid("Duplicate generated resource in \(name)")
                }
            }
            context?.stage = .dependencies
            for dependency in dependencies {
                if named[dependency]?["kind"] as? String == "aggregate", let aggregate = named[dependency] {
                    context?.stage = .packages
                    let nested = try targetDependencies(aggregate, in: dependency, consent: consent)
                    let aggregatePhases = try phaseSettings(aggregate, consent: consent, context: context)
                    context?.stage = .dependencies
                    guard aggregatePhases.scripts == [.lint], aggregatePhases.generator == nil,
                        aggregatePhases.names.isEmpty,
                        nested.targets.isEmpty, nested.packages.isEmpty
                    else {
                        throw ProjectError.unsupported("Aggregate dependency \(dependency)")
                    }
                    if !phases.scripts.contains(.lint) { phases.scripts.append(.lint) }
                } else if !inputs.products.dependencies.contains(dependency) {
                    throw ProjectError.unsupported("Non-embedded dependency \(dependency) in \(name)")
                }
            }
            for child in inputs.products.dependencies {
                try visit(child, platform: settings["PLATFORM_NAME"] ?? platform)
            }
            context?.target = name
            context?.sdk = SDK(rawValue: settings["PLATFORM_NAME"] ?? "")
            context?.stage = .embed
            try inputs.products.validate(
                host: name, type: type, settings: settings, children: result, scripts: phases.scripts)
            if type == "xcode-extension", !inputs.sources.contains(where: { $0.pathExtension == "swift" }) {
                throw ProjectError.unsupported("Xcode extensions require Swift sources in \(name)")
            }
            result.append(
                BuildTarget(
                    name: name, settings: settings, sources: inputs.sources.sorted { $0.path < $1.path },
                    resources: inputs.resources.sorted { $0.path < $1.path }, copies: inputs.copies,
                    frameworks: inputs.frameworks, scripts: phases.generator.map { [$0] } ?? [],
                    modernScripts: phases.scripts, modernProducts: inputs.products,
                    dependencies: inputs.products.dependencies, packages: packages, isApp: true,
                    isHostTool: type == "tool", isXcodeExtension: type == "xcode-extension"))
            visiting.remove(name)
            built.insert(name)
        }
        try visit(selected, platform: sdk)
        return result
    }

    private func targetDependencies(_ definition: Object, in name: String, consent: ScriptConsent) throws
        -> (targets: [String], packages: [LocalProduct])
    {
        let (targets, members) = try dependencies(definition)
        guard !members.isEmpty else { return (targets, []) }
        let scripts = try declaration(name).scriptNames
        if let script = scripts.first { try consent.checkDeclaration("Script phase \(script)", in: name) }
        guard let declared = (document["packages"] ?? []) as? [Object] else {
            throw ProjectError.invalid("Malformed package declarations in \(name)")
        }
        let root = project.deletingLastPathComponent()
        let local = try declared.filter { $0["kind"] as? String == "local" }.map { package -> URL in
            guard let path = package["path"] as? String, !path.isEmpty, !path.contains("$"),
                !path.hasPrefix("<"), !path.contains("\0")
            else { throw ProjectError.invalid("Invalid local Swift package in \(name)") }
            return URL(fileURLWithPath: path, isDirectory: true, relativeTo: root).standardizedFileURL
        }
        let remote = declared.filter { $0["kind"] as? String == "remote" }
        guard !local.isEmpty || !remote.isEmpty else {
            let products = try declaration(name).packageProducts.joined(separator: ", ")
            throw ProjectError.unsupported("Unexpanded SwiftPM products in \(name) (project.xcproj): \(products)")
        }
        var packages = [LocalProduct]()
        for member in members {
            guard let product = member["product-name"] as? String else { throw ProjectError.invalid(name) }
            let plugin = member["product-type"] as? String == "build-tool-plugin"
            if plugin {
                guard product == SwiftLintPlugin.product, member["kind"] as? String == "package",
                    (member["package"] as? String)?.lowercased() == SwiftLintPlugin.identity,
                    member.count == 4
                else { throw ProjectError.unsupported("SwiftPM plugin \(product) in \(name)") }
                try consent.checkDeclaration(product, in: name)
            } else {
                guard member["product-type"] == nil, member["kind"] == nil,
                    Set(member.keys).isSubset(of: ["product-name", "package", "build-phase"])
                else { throw ProjectError.unsupported("SwiftPM dependency or plugin \(product) in \(name)") }
            }
            if let phase = member["build-phase"] {
                guard (phase as? [String: String]) == ["build-phase": "frameworks"] else {
                    throw ProjectError.unsupported("SwiftPM product membership \(product) in \(name)")
                }
            }
            let package = member["package"] as? String
            if member["package"] != nil && package?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                throw ProjectError.invalid("Invalid package qualifier for \(product)")
            }
            let repositories = try remote.compactMap { source -> RemotePackage? in
                guard let location = source["repository"] as? String, !location.isEmpty else {
                    throw ProjectError.invalid("Missing remote Swift package repository in \(name)")
                }
                let identity = RemotePackage(location: location).identity
                if let package, identity != package.lowercased() { return nil }
                if local.contains(where: { $0.lastPathComponent.lowercased() == identity }) {
                    throw ProjectError.invalid("Ambiguous local and remote Swift package \(identity) in \(name)")
                }
                guard let fields = source["version"] as? [String: String] else {
                    throw ProjectError.invalid("Missing version requirement of \(location)")
                }
                let requirement = try RemotePackage.requirement(fields, of: location)
                return RemotePackage(location: location, requirement: requirement)
            }
            if plugin && repositories.count != 1 {
                throw ProjectError.unsupported("Expected a remote SwiftLint plugin")
            }
            if let package, repositories.count > 1 {
                throw ProjectError.invalid("Ambiguous Swift package \(package) in \(name)")
            }
            let qualifiedRemote = package != nil && !repositories.isEmpty
            var reference = LocalProduct(
                candidates: qualifiedRemote ? [] : local, remotes: repositories, product: product,
                package: qualifiedRemote ? nil : package)
            reference.checkRemoteOwners = package == nil && !repositories.isEmpty && !local.isEmpty
            reference.buildTool = plugin
            if !packages.contains(reference) { packages.append(reference) }
        }
        return (targets, packages)
    }

    private func resolvedSettings(
        name: String, type: String, project: URL, configuration: String,
        platform: String, embedded: Bool, language: String, layers: [ModernConfiguration]
    ) throws -> [String: String] {
        let owner = PBXObject(
            id: name,
            fields: [
                "name": name, "isa": "PBXNativeTarget",
                "productType": "com.apple.product-type." + (type == "xcode-extension" ? "app-extension" : type),
            ])
        var resolver = BuildSettings(
            root: project.deletingLastPathComponent(), file: project,
            target: owner, configuration: configuration, sdk: platform)
        resolver.assign(.scalar(language), to: "DEVELOPMENT_LANGUAGE")
        if type == "xcode-extension" {
            resolver.assign(.scalar("@loader_path/../Frameworks"), to: "LD_RUNPATH_SEARCH_PATHS")
        }
        for layer in layers { try layer.apply(to: &resolver, sdk: platform) }
        let declaredSettings = try resolver.resolve()
        let declared = declaredSettings["SDKROOT"] ?? platform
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
        default:
            let supported = (declaredSettings["SUPPORTED_PLATFORMS"] ?? "").split(whereSeparator: \.isWhitespace)
            let alternative =
                SDK.destination(for: declared).map {
                    supported.isEmpty || supported.contains(Substring($0.rawValue))
                } ?? false
            throw ProjectError.unsupported(
                "SDK \(declared) for destination \(platform)",
                request: !embedded && alternative && !supported.contains(Substring(platform)) ? .destination : nil)
        }
        resolver.assign(.scalar(platform), to: "SDKROOT")
        resolver.assign(.scalar(platform), to: "PLATFORM_NAME")
        var result = try resolver.resolve()
        guard !owner.isBundle || result["WRAPPER_EXTENSION"] == owner.wrapperExtension else {
            throw ProjectError.unsupported("Custom WRAPPER_EXTENSION in \(name)")
        }
        let product = try component(result["PRODUCT_NAME"] ?? name)
        let executable = try component(result["EXECUTABLE_NAME"] ?? product)
        if owner.isFramework && (executable != product || result["PRODUCT_MODULE_NAME"] != product) {
            throw ProjectError.unsupported("Framework module, executable and product must match in \(name)")
        }
        if let supported = result["SUPPORTED_PLATFORMS"], !supported.isEmpty {
            let platforms = try words(supported)
            guard platforms.contains(platform) else {
                let alternative = platforms.contains { SDK(rawValue: $0) != nil }
                throw ProjectError.unsupported(
                    "\(platform) outside \(name)'s SUPPORTED_PLATFORMS (\(supported))",
                    request: !embedded && alternative ? .destination : nil)
            }
            if declared == "auto", let raw = result["TARGETED_DEVICE_FAMILY"], !raw.isEmpty {
                result["TARGETED_DEVICE_FAMILY"] = try BundleBuilder.selectedFamilies(
                    raw, sdk: platform, supported: platforms)
            }
        }
        return result
    }

    private func phaseSettings(_ target: Object, consent: ScriptConsent, context: PlanContext?) throws
        -> (names: Set<String>, scripts: [Script], copies: [String: ModernCopyPhase], generator: ScriptPhase?)
    {
        var names: Set<String> = []
        var scripts: [Script] = []
        var copies: [String: ModernCopyPhase] = [:]
        var generator: ScriptPhase?
        for raw in target["build-phases"] as? [Any] ?? [] {
            if let phase = raw as? String, ["compile-sources", "frameworks", "resources", "headers"].contains(phase) {
                guard names.insert(phase).inserted else { throw ProjectError.invalid("Duplicate phase \(phase)") }
                continue
            }
            guard let phase = raw as? Object else {
                throw ProjectError.unsupported("Unknown build phase in \(target["name"] ?? "")")
            }
            let name = phase["name"] as? String ?? "Run Script"
            switch phase["kind"] as? String {
            case "copy":
                context?.stage = .copy
                guard phase["name"] is String, !name.isEmpty else {
                    throw ProjectError.invalid("Missing copy phase name")
                }
                let key = "copy/" + name
                guard names.insert(key).inserted else { throw ProjectError.invalid("Duplicate copy phase \(name)") }
                copies[key] = try ModernCopyPhase(phase, name: name)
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
                default:
                    guard generator == nil, names.isEmpty, scripts.isEmpty,
                        target["product-type"] as? String == "application"
                    else { throw ProjectError.unsupported("Script phase \(name) in \(target["name"] ?? "")") }
                    generator = try ScriptPhase(resourceGenerator: phase, name: name)
                }
            default: throw ProjectError.unsupported("Build phase \(name)")
            }
        }
        return (names, scripts, copies, generator)
    }

    private struct Inputs {
        var sources = Set<URL>(), resources = Set<URL>()
        var frameworks: [String] = []
        var products = ModernProducts()
        var copies = [ResourceCopy]()

        static let sourceTypes: Set<String> = ["swift", "m", "mm", "c", "cc", "cpp", "cxx", "s", "S", "metal"]
        static let ignored: Set<String> = [
            "h", "hh", "hpp", "hxx", "pch", "entitlements", "xcconfig", "docc", "modulemap",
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
