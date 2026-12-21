import Foundation

/// SwiftPM evaluates Package.swift only. XBB compiles the selected modules in
/// the same dependency graph as the PBX targets, without a second build system.
struct LocalPackages {
    let tools: Toolchain
    let runner: Runner
    let scratch: URL
    let configuration: String
    let minimumOS: String

    func expand(_ targets: [BuildTarget]) throws -> [BuildTarget] {
        let requested = Dictionary(grouping: targets.flatMap(\.packages), by: \.directory)
        guard !requested.isEmpty else { return targets }
        var graph = [BuildTarget]()
        var products = [LocalProduct: [String]]()
        var names = Set(targets.map(\.name))
        for directory in requested.keys.sorted(by: { $0.path < $1.path }) {
            let manifest = try load(directory)
            var done = Set<String>()
            var visiting = Set<String>()
            func visit(_ name: String) throws {
                if done.contains(name) { return }
                guard visiting.insert(name).inserted else { throw BuildError("Package dependency cycle at \(name)") }
                guard names.insert(name).inserted else { throw BuildError("Duplicate target \(name)") }
                let target = try resolve(name, in: directory, manifest: manifest)
                for dependency in target.dependencies { try visit(dependency) }
                graph.append(target)
                visiting.remove(name)
                done.insert(name)
            }
            for ref in requested[directory] ?? [] {
                guard let product = manifest.products.first(where: { $0.name == ref.product }),
                    let linkage = product.type.library?.first, ["automatic", "static"].contains(linkage),
                    !product.targets.isEmpty
                else { throw BuildError("Expected a static Swift package library: \(ref.product)") }
                for target in product.targets { try visit(target) }
                products[ref] = product.targets
            }
        }
        for target in targets {
            let deps = target.dependencies + target.packages.flatMap { products[$0] ?? [] }
            graph.append(
                BuildTarget(
                    name: target.name, settings: target.settings, sources: target.sources,
                    resources: target.resources, frameworks: target.frameworks, sdkLibraries: target.sdkLibraries,
                    dependencies: deps, packages: [], isApp: target.isApp))
        }
        return graph
    }

    private func load(_ directory: URL) throws -> PackageManifest {
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("Package.swift").path)
        else { throw BuildError("Package.swift missing in \(directory.path)") }
        let args = ["--package-path", directory.path, "--scratch-path", scratch.path, "dump-package"]
        let json = try runner.execute(tools.bin.appendingPathComponent("swift-package").path, args, capture: true)
        let manifest = try JSONDecoder().decode(PackageManifest.self, from: Data(json.utf8))
        let platform =
            tools.sdk.platform.os == "macosx"
            ? "macos" : tools.sdk.platform.os == "xros" ? "visionos" : tools.sdk.platform.os
        func components(_ version: String) -> [Int] {
            let numbers = version.split(separator: ".").compactMap { Int($0) }
            return Array((numbers + [0, 0, 0]).prefix(3))
        }
        if let version = manifest.platforms.first(where: { $0.platformName == platform })?.version,
            components(minimumOS).lexicographicallyPrecedes(components(version))
        {
            throw BuildError("\(manifest.name) requires \(platform) \(version), app targets \(minimumOS)")
        }
        return manifest
    }

    private func resolve(_ name: String, in directory: URL, manifest: PackageManifest) throws -> BuildTarget {
        guard let target = manifest.targets.first(where: { $0.name == name }), target.type == "regular",
            target.resources.isEmpty, target.pluginUsages?.isEmpty != false
        else {
            throw BuildError("Expected a local Swift library target without plugins or resources: \(name)")
        }
        let dependencies = try target.dependencies.map { edge -> String in
            guard let parts = edge.byName ?? edge.target, let first = parts.first, let dependency = first,
                parts.dropFirst().allSatisfy({ $0 == nil })
            else {
                throw BuildError("Unsupported external or conditional dependency in \(name)")
            }
            return dependency
        }
        let root = try directory.appendingPathComponent(target.path ?? "Sources/\(component(name))").standardizedFileURL
        let excluded = Set(target.exclude.map { root.appendingPathComponent($0).standardizedFileURL.path })
        var files = [URL]()
        func include(_ url: URL) throws {
            let path = url.standardizedFileURL.path
            if excluded.contains(path) { return }
            guard path.hasPrefix(directory.standardizedFileURL.path + "/") else {
                throw BuildError("Source outside package: \(path)")
            }
            let attrs = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard attrs.isSymbolicLink != true else {
                throw BuildError("Symlinks in packages are unsupported: \(path)")
            }
            if attrs.isDirectory == true {
                for child in try FileManager.default.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
                {
                    try include(child)
                }
            } else if url.pathExtension == "swift" {
                files.append(url)
            } else if ["m", "mm", "c", "cc", "cpp", "s", "cxx", "h", "modulemap"].contains(
                url.pathExtension.lowercased())
            {
                throw BuildError("Non-Swift package source: \(path)")
            }
        }
        for path in target.sources ?? [""] { try include(root.appendingPathComponent(path)) }
        let language =
            manifest.swiftLanguageVersions?.last ?? (manifest.toolsVersion._version.hasPrefix("6.") ? "6" : "5")
        let defines = try target.settings.map { setting in
            guard setting.tool == "swift", let value = setting.kind.define?._0, setting.condition == nil
            else { throw BuildError("Unsupported package build setting on \(name)") }
            return value
        }
        let conditions = ["SWIFT_PACKAGE"] + (configuration == "Debug" ? ["DEBUG"] : []) + defines
        let settings = [
            "PRODUCT_MODULE_NAME": name.replacingOccurrences(of: "-", with: "_"),
            "SWIFT_VERSION": language, "SWIFT_ACTIVE_COMPILATION_CONDITIONS": conditions.joined(separator: " "),
            "XBB_PACKAGE_NAME": directory.lastPathComponent.replacingOccurrences(
                of: "[^a-zA-Z0-9_]", with: "_", options: .regularExpression),
            tools.sdk.platform.deployment: minimumOS,
        ]
        return BuildTarget(
            name: name, settings: settings, sources: files.sorted { $0.path < $1.path },
            resources: [], frameworks: [], dependencies: dependencies, packages: [], isApp: false)
    }
}

private struct PackageManifest: Decodable {
    struct Product: Decodable {
        struct Kind: Decodable { let library: [String]? }
        let name: String
        let type: Kind
        let targets: [String]
    }
    struct Entry: Decodable {}
    struct Target: Decodable {
        struct Dependency: Decodable { let byName, target: [String?]? }
        struct Setting: Decodable {
            struct Kind: Decodable {
                struct Define: Decodable { let _0: String }
                let define: Define?
            }
            let kind: Kind
            let condition: Entry?
            let tool: String
        }
        let type, name: String
        let path: String?
        let sources: [String]?
        let exclude: [String]
        let dependencies: [Dependency]
        let resources: [Entry]
        let pluginUsages: [Entry]?
        let settings: [Setting]
    }
    struct Platform: Decodable { let platformName, version: String }
    struct ToolsVersion: Decodable { let _version: String }
    let name: String
    let targets: [Target]
    let products: [Product]
    let toolsVersion: ToolsVersion
    let platforms: [Platform]
    let swiftLanguageVersions: [String]?
}
