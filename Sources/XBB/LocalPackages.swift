import Foundation

/// SwiftPM evaluates local manifests only. Only reachable, static Swift products
/// enter the same dependency graph as the Xcode targets that consume them.
final class LocalPackages {
    let tools: Toolchain
    let runner: Runner
    let scratch: URL
    let options: Options
    private var manifests = [URL: PackageManifest]()
    private var owners = [LocalProduct: URL]()
    private var platforms: [SDK: Toolchain]

    init(tools: Toolchain, runner: Runner, scratch: URL, options: Options) {
        self.tools = tools
        self.runner = runner
        self.scratch = scratch
        self.options = options
        self.platforms = [tools.sdk: tools]
    }

    static var deferred: ProjectError {
        .unsupported(
            "Preflight does not evaluate SwiftPM manifests by default. "
                + "Use --evaluate-packages for trusted local packages or inspect --project to expand products.")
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
        let temporary =
            options.preflight ? FileManager.default.temporaryDirectory.appending(path: UUID().uuidString) : nil
        defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
        var graph = [BuildTarget]()
        var names = Set(targets.map(\.name))
        var origins = [String: Module]()
        var done = [Module: String]()
        var visiting = Set<Module>()
        let debug = options.configuration == "Debug"

        func manifest(at directory: URL) throws -> PackageManifest {
            if let value = manifests[directory] { return value }
            let file = directory.appending(path: "Package.swift")
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            else { throw BuildError("Package.swift missing in \(directory.path)") }
            let args = [
                "--package-path", directory.path, "--scratch-path", (temporary ?? scratch).path, "dump-package",
            ]
            let json = try runner.execute(
                tools.bin.appendingPathComponent("swift-package").path, args, capture: true,
                suppressDiagnostics: options.preflight && options.summaryOnly)
            let value = try JSONDecoder().decode(PackageManifest.self, from: Data(json.utf8))
            manifests[directory] = value
            return value
        }

        func owner(of reference: LocalProduct) throws -> URL {
            if let cached = owners[reference] { return cached }
            let candidates = Set(reference.candidates.map { $0.resolvingSymlinksInPath().standardizedFileURL })
            let matches = try candidates.sorted { $0.path < $1.path }.filter { directory in
                let value = try manifest(at: directory)
                if let qualifier = reference.package?.lowercased(),
                    ![directory.lastPathComponent.lowercased(), value.name.lowercased()].contains(qualifier)
                {
                    return false
                }
                return value.products.contains { $0.name == reference.product }
            }
            guard let directory = matches.first, matches.count == 1 else {
                let reason = matches.isEmpty ? "No local owner" : "Ambiguous local owners"
                let paths = matches.map(\.path).joined(separator: ", ")
                throw BuildError(
                    "\(reason) for Swift package product \(reference.product)" + (paths.isEmpty ? "" : ": " + paths))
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
            else { throw BuildError("Expected a static Swift package library: \(reference.product)") }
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
            guard visiting.insert(module).inserted else { throw BuildError("Package dependency cycle at \(name)") }
            defer { visiting.remove(module) }
            let manifest = try manifest(at: directory)
            try validate(manifest, for: destination)
            guard let target = manifest.targets.first(where: { $0.name == name }), target.type == "regular",
                target.pluginUsages?.isEmpty != false
            else { throw BuildError("Expected a local Swift library target without plugins: \(name)") }
            var dependencies = [String]()
            for edge in target.dependencies {
                guard try edge.condition?.matches(sdk.packagePlatform, debug: debug) != false else { continue }
                guard edge.aliases == nil else { throw BuildError("Unsupported module aliases in \(name)") }
                let resolved: [String]
                if edge.kind == .target || (edge.kind == .byName && manifest.targets.contains { $0.name == edge.name })
                {
                    resolved = [try visit(Module(directory: directory, name: edge.name, destination: destination))]
                } else {
                    let local = manifest.dependencies.flatMap { $0.fileSystem ?? [] }.filter { package in
                        guard let qualifier = edge.package?.lowercased() else { return true }
                        return (package.nameForTargetDependencyResolutionOnly ?? package.identity).lowercased()
                            == qualifier
                    }
                    guard !local.isEmpty else {
                        throw BuildError("Remote or unresolved Swift package product \(edge.name) in \(name)")
                    }
                    let directories = try local.map { package -> URL in
                        guard package.traits?.contains(where: { $0.name != "default" }) != true else {
                            throw BuildError("Unsupported dependency traits for \(edge.name)")
                        }
                        return URL(fileURLWithPath: package.path, isDirectory: true, relativeTo: directory)
                    }
                    resolved = try resolve(LocalProduct(candidates: directories, product: edge.name), for: destination)
                }
                for dependency in resolved where !dependencies.contains(dependency) { dependencies.append(dependency) }
            }
            // ID and work directory must differ for the same library in a phone and a watch app.
            let settings = try PackageSettings(
                target: target, manifest: manifest, directory: directory, sdk: sdk, minimumOS: destination.minimumOS,
                debug: debug)
            let moduleName = settings.values["PRODUCT_MODULE_NAME"] ?? name
            let previous = origins.updateValue(module, forKey: moduleName)
            if let previous, previous.directory != directory || previous.name != name {
                throw BuildError("Duplicate package module \(moduleName)")
            }
            let id = previous == nil ? name : "\(name) [\(sdk.rawValue) \(destination.minimumOS)]"
            guard names.insert(id).inserted else { throw BuildError("Duplicate target \(id)") }
            let inputs = try PackageInputs(target, in: directory, manifest: manifest)
            var linkage = Linkage()
            for framework in settings.frameworks { linkage.record(framework + ".framework", weak: false) }
            for library in settings.libraries { linkage.record("-l" + library, weak: false) }
            graph.append(
                BuildTarget(
                    name: id, settings: settings.values, sources: inputs.sources,
                    resources: inputs.resources?.inputs ?? [],
                    packageResources: inputs.resources, packageManifest: directory.appending(path: "Package.swift"),
                    frameworks: settings.frameworks, sdkLibraries: settings.libraries, linkage: linkage,
                    dependencies: dependencies, packages: [], isApp: false))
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
                for dependency in try resolve(reference, for: destination)
                where !target.dependencies.contains(dependency) {
                    target.dependencies.append(dependency)
                }
            }
            target.packages = []
            consumers.append(target)
        }
        let result = graph + consumers
        _ = try BuildTarget.libraryClosures(result)
        return result
    }

    private func validate(_ manifest: PackageManifest, for destination: Destination) throws {
        guard manifest.traits?.isEmpty != false else {
            throw BuildError("Unsupported Swift package traits in \(manifest.name)")
        }
        let platform = destination.sdk.packagePlatform
        func components(_ version: String) -> [Int] {
            let numbers = version.split(separator: ".").compactMap { Int($0) }
            return Array((numbers + [0, 0, 0]).prefix(3))
        }
        if let version = manifest.platforms.first(where: { $0.platformName == platform })?.version,
            components(destination.minimumOS).lexicographicallyPrecedes(components(version))
        {
            throw BuildError("\(manifest.name) requires \(platform) \(version), app targets \(destination.minimumOS)")
        }
    }
}
