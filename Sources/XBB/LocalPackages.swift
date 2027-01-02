import Darwin
import Foundation

/// SwiftPM evaluates manifests only. Remote packages come from the commits in Package.resolved.
/// Only reachable, static Swift products enter the same dependency graph as the Xcode targets
/// that consume them.
final class LocalPackages {
    let tools: Toolchain
    let runner: Runner
    let scratch: URL
    let options: Options
    private let remotes: RemotePackages
    private let prior: (folders: [URL], locks: [FileHandle])?
    private var manifests = [URL: PackageManifest]()
    private var owners = [LocalProduct: URL]()
    private var platforms: [SDK: Toolchain]
    private var lintTool: URL?

    private func lint(
        _ package: RemotePackage, in name: String, root: URL, target: URL? = nil, sources: [URL]
    ) throws -> SwiftLintPlugin {
        try options.scriptConsent.checkDeclaration(SwiftLintPlugin.product, in: name)
        let pin = try remotes.pin(package)
        try SwiftLintPlugin.validate(location: pin.location, revision: pin.revision)
        let tool =
            try lintTool
            ?? SwiftLintPlugin.tool(in: scratch, runner: runner, planning: options.command == .inspect)
        lintTool = tool
        return try SwiftLintPlugin(executable: tool, root: root, targetDirectory: target, sources: sources)
    }

    // A trusted preflight can read an idle build, but never waits for one or
    // creates its state. Lock in withWorkspace's order so cleanup also sees us.
    private static func borrow(_ folder: URL, for options: Options) -> ([URL], [FileHandle])? {
        guard options.preflight, options.evaluatePackages else { return nil }
        let state = stateDirectory(for: options.output)
        guard folder.path.hasPrefix(state.path + "/"), folder.lastPathComponent == "manifests" else { return nil }
        var locks = [FileHandle]()
        let purpose = options.output.appending(path: ".eyebuild.lock")
        for path in [purpose, state] {
            let directory = path == state
            let fd = open(path.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | (directory ? O_DIRECTORY : 0))
            if fd < 0, !directory, errno == ENOENT { continue }  // Custom output.
            guard fd >= 0 else { return nil }
            locks.append(FileHandle(fileDescriptor: fd, closeOnDealloc: true))
            var opened = stat()
            var current = stat()
            guard fstat(fd, &opened) == 0, opened.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
                flock(fd, LOCK_SH | LOCK_NB) == 0, lstat(path.path, &current) == 0,
                opened.st_dev == current.st_dev, opened.st_ino == current.st_ino
            else { return nil }
        }
        // PBX preflight uses the workspace graph even for apps handled by
        // buildSingle. Both build paths can share one output across targets.
        var candidates = [folder]
        if folder.deletingLastPathComponent().deletingLastPathComponent().path == state.path {
            candidates.append(state.appending(path: "manifests"))
        }
        let root = state.resolvingSymlinksInPath().path
        var folders = [URL]()
        for source in candidates {
            var current = stat()
            let expected = root + source.path.dropFirst(state.path.count)
            guard lstat(source.path, &current) == 0, current.st_mode & S_IFMT == S_IFDIR,
                source.resolvingSymlinksInPath().path == expected
            else { continue }
            folders.append(URL(fileURLWithPath: expected, isDirectory: true))
        }
        return folders.isEmpty ? nil : (folders, locks)
    }

    init(tools: Toolchain, runner: Runner, scratch: URL, options: Options, modernTargets: [BuildTarget]? = nil) {
        self.tools = tools
        self.runner = runner
        // Preflight leaves nothing behind. Keep its checkouts while the planner reads them.
        self.scratch =
            options.preflight ? FileManager.default.temporaryDirectory.appending(path: UUID().uuidString) : scratch
        prior = Self.borrow(scratch, for: options)
        self.options = options
        // Limit package-root pins to a single explicitly referenced enclosing
        // local package. Never search arbitrary parents or combine lockfiles.
        let products = modernTargets?.flatMap(\.packages) ?? []
        var enclosing: URL?
        if (options.packageContainer ?? options.project).pathExtension == "xcodeproj",
            !products.isEmpty, products.allSatisfy({ $0.remotes.isEmpty })
        {
            let project = runner.directory.resolvingSymlinksInPath().path
            let roots = Set(products.flatMap(\.candidates).map { $0.resolvingSymlinksInPath().path })
                .filter { project.hasPrefix($0 + "/") }
            if roots.count == 1, let path = roots.first { enclosing = URL(fileURLWithPath: path, isDirectory: true) }
        }
        self.remotes = RemotePackages(
            project: options.packageContainer ?? options.project, directory: self.scratch.appending(path: "checkouts"),
            trace: options.trace ?? runner.trace ?? Runner.fallbackTrace, enclosingPackage: enclosing)
        self.platforms = [tools.sdk: tools]
    }

    deinit {
        if options.preflight { try? FileManager.default.removeItem(at: scratch) }
    }

    static var deferred: ProjectError {
        .unsupported(
            "Preflight does not evaluate SwiftPM manifests by default. "
                + "Use --evaluate-packages for trusted packages or inspect --project to expand products.",
            request: .packageConsent)
    }

    private struct Destination: Hashable {
        let sdk: SDK
        let minimumOS: String
    }

    private struct Module: Hashable {
        let directory: URL
        let name: String
        let destination: Destination
    }

    func expand(_ targets: [BuildTarget], context: PlanContext? = nil) throws -> [BuildTarget] {
        guard targets.contains(where: { !$0.packages.isEmpty }) else { return targets }
        if options.preflight && !options.evaluatePackages { throw Self.deferred }
        var graph = [BuildTarget]()
        var names = Set(targets.map(\.name))
        var origins = [String: Module]()
        var done = [Module: String]()
        var visiting = Set<Module>()
        var binaryTargets = [Module: BinarySlice]()
        let debug = options.configuration == "Debug"

        func manifestInput(at directory: URL) throws -> (key: String, stamps: [String])? {
            let file = directory.appending(path: "Package.swift")
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            else { throw BuildError("Package.swift missing in \(directory.path)", result: .project) }
            // SwiftPM starts slowly. A manifest that only describes its package gives the same answer until its text,
            // its place or the tools change. Any other import, and `Context`, can read something else.
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("Package") && $0.pathExtension == "swift" }
                .sorted { $0.path < $1.path }
            var inputs = [tools.identity, directory.path]
            var stamps = [String]()
            for source in files {
                var info = stat()
                guard lstat(source.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
                let changed = info.st_ctimespec
                stamps.append("\(info.st_dev):\(info.st_ino):\(changed.tv_sec):\(changed.tv_nsec)")
                let text = try String(contentsOf: source, encoding: .utf8)
                // An executable can be named "CommandLine". Ignore only that exact quoted spelling.
                // Keep checking the rest of the file, including expressions inside string interpolations.
                if text.contains("CommandLine"),
                    text.replacingOccurrences(of: #""CommandLine""#, with: " ").contains("CommandLine")
                {
                    return nil
                }
                guard !text.contains("Context"),
                    !text.replacing(/\bimport\s+PackageDescription\b/, with: "").contains(/\bimport\b/)
                else { return nil }
                inputs += [source.lastPathComponent, text]
            }
            return (try digest(inputs) + ".manifest.json", stamps)
        }

        let folders = options.preflight ? prior?.folders ?? [] : [scratch]
        let priorCheckouts = prior?.folders.map { $0.appending(path: "checkouts") } ?? []
        func cached(_ key: String, at directory: URL, remote: Bool = false) -> PackageManifest? {
            for folder in folders {
                if remote, !directory.path.hasPrefix(folder.path + "/checkouts/") { continue }
                let saved = folder.appending(path: key)
                var info = stat()
                guard lstat(saved.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                    let data = try? Data(contentsOf: saved),
                    let value = try? JSONDecoder().decode(PackageManifest.self, from: data),
                    !remote || !value.dependencies.contains(where: { $0.fileSystem?.isEmpty == false })
                else { continue }
                manifests[directory] = value
                return value
            }
            return nil
        }

        func manifest(at directory: URL) throws -> PackageManifest {
            if let value = manifests[directory] { return value }
            let input = try manifestInput(at: directory)
            if let input, let value = cached(input.key, at: directory) { return value }
            let args = [
                "--package-path", directory.path, "--scratch-path", scratch.path, "dump-package",
            ]
            let json = try runner.execute(
                tools.bin.appendingPathComponent("swift-package").path, args, capture: true,
                suppressDiagnostics: options.preflight && options.summaryOnly)
            let value = try JSONDecoder().decode(PackageManifest.self, from: Data(json.utf8))
            if let input {
                // Include file identity and change time in this comparison only.
                // A change and restoration during dump-package can invalidate its answer.
                guard let current = try manifestInput(at: directory), current == input else {
                    throw BuildError(
                        "Package manifest changed during evaluation at \(directory.path). Retry the build.")
                }
                if !options.preflight {
                    try mkdir(scratch)
                    try Data(json.utf8).write(to: scratch.appending(path: input.key), options: .atomic)
                }
            }
            manifests[directory] = value
            return value
        }

        func owner(of reference: LocalProduct) throws -> URL {
            if let cached = owners[reference] { return cached }
            func packages(in directories: [URL]) throws -> [URL] {
                // The same checkout can be referenced both directly by PBX
                // and via a SwiftPM fileSystem edge with a trailing slash.
                let candidates = Set(
                    directories.map {
                        URL(fileURLWithPath: $0.resolvingSymlinksInPath().standardizedFileURL.path, isDirectory: true)
                    })
                return try candidates.sorted { $0.path < $1.path }.filter { directory in
                    let value = try manifest(at: directory)
                    if let qualifier = reference.package?.lowercased(),
                        ![directory.lastPathComponent.lowercased(), value.name.lowercased()].contains(qualifier)
                    {
                        return false
                    }
                    return value.products.contains { $0.name == reference.product }
                }
            }
            // An unqualified project member must identify one product across all
            // declared packages. A local manifest can have unused remote test dependencies.
            var matches = try packages(in: reference.candidates)
            if matches.isEmpty || reference.checkRemoteOwners {
                let checkouts = try reference.remotes.map { package in
                    try remotes.checkout(package, borrowing: priorCheckouts) { path in
                        // Never run a manifest inside a borrowed checkout.
                        guard let input = try? manifestInput(at: path) else { return false }
                        return cached(input.key, at: path, remote: true) != nil
                    }
                }
                matches += try packages(in: checkouts)
            }
            guard let directory = matches.first, matches.count == 1 else {
                let reason =
                    reference.remotes.isEmpty
                    ? (matches.isEmpty ? "No local owner" : "Ambiguous local owners")
                    : (matches.isEmpty ? "No owner" : "Ambiguous owners")
                let paths = matches.map(\.path).joined(separator: ", ")
                throw BuildError(
                    "\(reason) for Swift package product \(reference.product)" + (paths.isEmpty ? "" : ": " + paths),
                    result: .project)
            }
            owners[reference] = directory
            return directory
        }

        func resolve(_ reference: LocalProduct, for destination: Destination) throws -> [String] {
            let directory = try owner(of: reference)
            let value = try manifest(at: directory)
            guard let product = value.products.first(where: { $0.name == reference.product }),
                let linkage = product.type.library?.first, ["automatic", "static"].contains(linkage),
                !product.targets.isEmpty
            else {
                throw BuildError("Expected a static Swift package library: \(reference.product)", result: .unsupported)
            }
            return try product.targets.map {
                try visit(Module(directory: directory, name: $0, destination: destination))
            }
        }

        func visit(_ module: Module) throws -> String {
            if let name = done[module] { return name }
            let directory = module.directory
            let name = module.name
            let destination = module.destination
            let sdk = destination.sdk
            guard visiting.insert(module).inserted else {
                throw BuildError("Package dependency cycle at \(name)", result: .project)
            }
            defer { visiting.remove(module) }
            let manifest = try manifest(at: directory)
            try validate(manifest, for: destination)
            guard let target = manifest.targets.first(where: { $0.name == name }), target.type == "regular"
            else {
                throw BuildError("Expected a regular Swift library target: \(name)", result: .unsupported)
            }
            var dependencies = [String]()
            var binaries = [BinarySlice]()
            for edge in target.dependencies {
                guard try edge.condition?.matches(sdk.packagePlatform, debug: debug) != false else { continue }
                guard edge.aliases == nil else {
                    throw BuildError("Unsupported module aliases in \(name)", result: .unsupported)
                }
                let resolved: [String]
                if edge.kind == .target || (edge.kind == .byName && manifest.targets.contains { $0.name == edge.name })
                {
                    let child = Module(directory: directory, name: edge.name, destination: destination)
                    if let binary = manifest.targets.first(where: { $0.name == edge.name && $0.type == "binary" }) {
                        guard debug, sdk == .iphonesimulator, targets.count == 1, let app = targets.first,
                            app.modernProducts != nil, app.reportKind == "app"
                        else { throw ProjectError.unsupported("SwiftPM binary target \(edge.name) in \(name)") }
                        if binaryTargets[child] == nil {
                            let slice = try binary.staticFramework(in: directory, scratch: scratch, runner: runner)
                            guard
                                !binaryTargets.values.contains(where: {
                                    $0.library.lastPathComponent.lowercased()
                                        == slice.library.lastPathComponent.lowercased()
                                })
                            else { throw ProjectError.unsupported("Ambiguous package framework \(edge.name)") }
                            binaryTargets[child] = slice
                        }
                        if let slice = binaryTargets[child], !binaries.contains(slice) { binaries.append(slice) }
                        continue
                    }
                    resolved = [try visit(child)]
                } else {
                    let sources = manifest.dependencies.flatMap(\.sources).filter { package in
                        guard let qualifier = edge.package?.lowercased() else { return true }
                        return (package.nameForTargetDependencyResolutionOnly ?? package.identity).lowercased()
                            == qualifier
                    }
                    guard !sources.isEmpty else {
                        throw BuildError("Unresolved Swift package product \(edge.name) in \(name)", result: .project)
                    }
                    guard !sources.contains(where: { $0.traits?.contains { $0.name != "default" } == true }) else {
                        throw BuildError("Unsupported dependency traits for \(edge.name)", result: .unsupported)
                    }
                    let reference = LocalProduct(
                        candidates: sources.compactMap(\.path).map {
                            URL(fileURLWithPath: $0, isDirectory: true, relativeTo: directory)
                        },
                        remotes: try sources.filter { $0.path == nil }.map { source in
                            guard let root = remotes.enclosingPackage else { return RemotePackage(source) }
                            // The enclosing lock is authoritative for its own
                            // manifest, never for an unrelated local product.
                            let location =
                                source.location?.remote?.first?.urlString
                                ?? source.location?.local?.first.map { URL(fileURLWithPath: $0).absoluteString }
                            guard directory.path == root.path, let location,
                                let requirement = source.requirement?.versions
                            else {
                                throw ProjectError.unsupported("Expected Xcode package pins for \(source.identity)")
                            }
                            let remote = RemotePackage(location: location, requirement: requirement)
                            guard remote.identity == source.identity.lowercased() else {
                                throw ProjectError.unsupported("Unexpected package identity \(source.identity)")
                            }
                            return remote
                        },
                        product: edge.name)
                    resolved = try resolve(reference, for: destination)
                }
                for dependency in resolved where !dependencies.contains(dependency) { dependencies.append(dependency) }
            }
            // ID and work directory must differ for the same library in a phone and a watch app.
            var settings = try PackageSettings(
                target: target, manifest: manifest, directory: directory, sdk: sdk, minimumOS: destination.minimumOS,
                debug: debug)
            let moduleName = settings.values["PRODUCT_MODULE_NAME"] ?? name
            let previous = origins.updateValue(module, forKey: moduleName)
            if let previous, previous.directory != directory || previous.name != name {
                throw BuildError("Duplicate package module \(moduleName)", result: .project)
            }
            let id = previous == nil ? name : "\(name) [\(sdk.rawValue) \(destination.minimumOS)]"
            guard names.insert(id).inserted else { throw BuildError("Duplicate target \(id)", result: .project) }
            let inputs = try PackageInputs(target, in: directory, manifest: manifest)
            if !inputs.headers.isEmpty {
                guard debug else { throw ProjectError.unsupported("Clang package \(name) requires Debug") }
                settings.values["CLANG_ENABLE_MODULES"] = "YES"
                settings.values["CLANG_ENABLE_OBJC_ARC"] = "YES"
                settings.values["GCC_PREPROCESSOR_DEFINITIONS"] =
                    "SWIFT_PACKAGE DEBUG=1 OBJC_OLD_DISPATCH_PROTOTYPES=1 Xcode"
                settings.values["GCC_OPTIMIZATION_LEVEL"] = "0"
            }
            var plugin: SwiftLintPlugin?
            if let usages = target.pluginUsages, !usages.isEmpty {
                let sources = manifest.dependencies.flatMap(\.sources).filter {
                    ($0.nameForTargetDependencyResolutionOnly ?? $0.identity).lowercased() == SwiftLintPlugin.identity
                }
                guard usages.count == 1, let parts = usages[0].plugin, parts.count == 2,
                    parts[0] == SwiftLintPlugin.product, parts[1]?.lowercased() == SwiftLintPlugin.identity,
                    sources.count == 1, let source = sources.first, source.path == nil,
                    source.identity.lowercased() == SwiftLintPlugin.identity
                else { throw ProjectError.unsupported("SwiftPM build tool plugin in \(name)") }
                let folder = directory.appending(path: target.path ?? "Sources/\(name)")
                plugin = try lint(
                    RemotePackage(source), in: name, root: directory, target: folder, sources: inputs.sources)
            }
            var linkage = Linkage()
            for framework in settings.frameworks { linkage.record(framework + ".framework", weak: false) }
            for library in settings.libraries { linkage.record("-l" + library, weak: false) }
            graph.append(
                BuildTarget(
                    name: id, settings: settings.values, sources: inputs.sources,
                    resources: inputs.resources?.inputs ?? [],
                    packageResources: inputs.resources, packageManifest: directory.appending(path: "Package.swift"),
                    frameworks: settings.frameworks, sdkLibraries: settings.libraries, binaryLinks: binaries,
                    linkage: linkage,
                    swiftLint: plugin, headers: inputs.headers, dependencies: dependencies, packages: [], isApp: false))
            done[module] = id
            return id
        }

        var consumers = [BuildTarget]()
        for var target in targets {
            guard !target.packages.isEmpty else {
                consumers.append(target)
                continue
            }
            let sdk = SDK(rawValue: target.settings["PLATFORM_NAME"] ?? "") ?? tools.sdk
            context?.stage = .packages
            context?.target = target.name
            context?.sdk = sdk
            if platforms[sdk] == nil { platforms[sdk] = try Toolchain(sdk, bin: tools.bin, runner: runner) }
            guard let platform = platforms[sdk] else { throw BuildError("Missing SDK \(sdk.rawValue)") }
            let minimum = platform.minimumOS(target.settings)
            let destination = Destination(sdk: sdk, minimumOS: minimum)
            for reference in target.packages {
                if reference.buildTool {
                    guard reference.product == SwiftLintPlugin.product, target.swiftLint == nil,
                        let package = reference.remotes.first, package.identity == SwiftLintPlugin.identity
                    else { throw ProjectError.unsupported("SwiftPM build tool plugin in \(target.name)") }
                    target.swiftLint = try lint(
                        package, in: target.name, root: runner.directory, sources: target.sources)
                    continue
                }
                for dependency in try resolve(reference, for: destination)
                where !target.dependencies.contains(dependency) {
                    target.dependencies.append(dependency)
                }
            }
            target.packages = []
            consumers.append(target)
        }
        let closures = try BuildTarget.libraryClosures(graph + consumers)
        let linted = Set(graph.filter { $0.swiftLint != nil }.map(\.name))
        let modules = Dictionary(uniqueKeysWithValues: graph.map { ($0.name, $0.settings["PRODUCT_MODULE_NAME"]) })
        var contents = [String: Set<String>]()
        for index in consumers.indices {
            let consumer = consumers[index]
            consumers[index].packageScripts = (closures[consumer.name] ?? []).filter(linted.contains).sorted().map {
                "\(SwiftLintPlugin.product) (\($0))"
            }
            let own = Set((closures[consumer.name] ?? []).compactMap { modules[$0] ?? nil })
            let links = Set(consumer.modernProducts?.links ?? [])
            for other in consumers.indices where links.contains(consumers[other].name) {
                let shared = own.intersection(contents[consumers[other].name] ?? [])
                consumers[other].sharedPackages.formUnion(shared)
                consumers[index].importedPackages.formUnion(shared)
            }
            contents[consumer.name] = own.subtracting(consumers[index].importedPackages)
        }
        for consumer in consumers {
            var images = [consumer.name]
            var pending = consumer.modernProducts?.links ?? []
            while let name = pending.popLast() {
                guard !images.contains(name) else { continue }
                images.append(name)
                pending += consumers.first { $0.name == name }?.modernProducts?.links ?? []
            }
            try Self.requireSingleCopies(images.map { ($0, contents[$0] ?? []) })
        }
        return graph + consumers
    }

    /// One process must not load a package twice. Each copy would have its own types and static state.
    /// Xcode makes a dynamic framework of a shared package. XBB lets an image use the copy in a framework
    /// that it links. It refuses the images that still have a copy each.
    static func requireSingleCopies(_ images: [(name: String, modules: Set<String>)]) throws {
        var owners = [String: String]()
        for image in images {
            for module in image.modules.sorted() {
                guard let other = owners.updateValue(image.name, forKey: module) else { continue }
                throw ProjectError.unsupported(
                    "Swift package module \(module) in both \(other) and \(image.name) in one process")
            }
        }
    }

    private func validate(_ manifest: PackageManifest, for destination: Destination) throws {
        guard manifest.traits?.isEmpty != false else {
            throw BuildError("Unsupported Swift package traits in \(manifest.name)", result: .unsupported)
        }
        let platform = destination.sdk.packagePlatform
        func components(_ version: String) -> [Int] {
            let numbers = version.split(separator: ".").compactMap { Int($0) }
            return Array((numbers + [0, 0, 0]).prefix(3))
        }
        if let version = manifest.platforms.first(where: { $0.platformName == platform })?.version,
            components(destination.minimumOS).lexicographicallyPrecedes(components(version))
        {
            throw BuildError(
                "\(manifest.name) requires \(platform) \(version), app targets \(destination.minimumOS)",
                result: .project)
        }
    }
}
