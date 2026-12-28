import Foundation

struct LocalPackageResources: Sendable {
    let name: String
    let language: String
    let processed: [URL]
    let copied: [URL]

    var inputs: [URL] { processed + copied }
}

struct PackageInputs {
    let sources: [URL]
    let resources: LocalPackageResources?

    init(_ target: PackageManifest.Target, in directory: URL, manifest: PackageManifest) throws {
        let files = FileManager.default
        let name = try component(target.name)
        func input(_ relative: String, under base: URL) throws -> URL {
            let url = base.appending(path: relative).standardizedFileURL
            guard !relative.hasPrefix("/"), !relative.contains("\0"),
                url.path == base.path || url.path.hasPrefix(base.path + "/")
            else { throw BuildError("Invalid package input \(relative) in \(name)") }
            return url
        }
        let root = try input(target.path ?? "Sources/\(name)", under: directory)
        let excluded = try Set(target.exclude.map { try input($0, under: root).path })
        var resourcePaths = Set<String>()
        var processed = [URL]()
        var copied = [URL]()
        var swift = Set<URL>()

        func walk(_ url: URL, resources: Bool) throws {
            let path = url.path
            if excluded.contains(path) || (!resources && resourcePaths.contains(path)) { return }
            guard path.hasPrefix(directory.path + "/") || path == directory.path,
                url.resolvingSymlinksInPath().path == path
            else { throw BuildError("Source outside package or symlink: \(path)") }
            let metadata = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard metadata.isSymbolicLink != true, metadata.isDirectory == true || metadata.isRegularFile == true
            else { throw BuildError("Unsupported package input: \(path)") }
            let ext = url.pathExtension.lowercased()
            let processWhole = resources && ["xcassets", "xcdatamodeld", "xcdatamodel", "bundle"].contains(ext)
            if metadata.isDirectory == true && !processWhole {
                for child in try files.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
                {
                    // Enumeration may return /private/var for a /var root. Keep the
                    // root spelling used by the containment and exclusion checks.
                    try walk(url.appending(path: child.lastPathComponent), resources: resources)
                }
            } else if resources {
                processed.append(url)
            } else if ext == "swift" {
                if url.deletingLastPathComponent().path == directory.path,
                    url.lastPathComponent == "Package.swift" || url.lastPathComponent.hasPrefix("Package@")
                {
                    return
                }
                swift.insert(url)
            } else if ["m", "mm", "c", "cc", "cpp", "s", "cxx", "h", "modulemap"].contains(ext) {
                throw BuildError("Non-Swift package source: \(path)")
            }
        }

        for resource in target.resources {
            let url = try input(resource.path, under: root)
            guard url.path != root.path, !excluded.contains(url.path),
                url.resolvingSymlinksInPath().path == url.path, resourcePaths.insert(url.path).inserted,
                files.fileExists(atPath: url.path)
            else { throw BuildError("Invalid package resource: \(url.path)") }
            if resource.rule.copy != nil {
                copied.append(url)
            } else if let process = resource.rule.process, process.localization == nil {
                try walk(url, resources: true)
            } else {
                throw BuildError("Unsupported Swift package resource rule for \(url.path)")
            }
        }
        let ignored = excluded.union(resourcePaths)
        for path in target.sources ?? [""] {
            let url = try input(path, under: root)
            if !ignored.contains(where: { url.path.hasPrefix($0 + "/") }) {
                try walk(url, resources: false)
            }
        }
        sources = swift.sorted { $0.path < $1.path }
        guard !sources.isEmpty || !target.resources.isEmpty else {
            throw BuildError("No Swift sources or resources in package target \(name)")
        }
        if target.resources.isEmpty {
            resources = nil
        } else {
            let bundle = (manifest.name + "_" + name).replacingOccurrences(
                of: "[^a-zA-Z0-9_]", with: "_", options: .regularExpression)
            resources = LocalPackageResources(
                name: bundle, language: manifest.defaultLocalization ?? "en",
                processed: processed.sorted { $0.path < $1.path }, copied: copied)
        }
    }
}

extension Compiler {
    /// Resources are inputs to bundle assembly, not to the archive's Swift compilation.
    /// Keep the accessor stable when only the resource bytes change.
    func packageBundle(_ resources: LocalPackageResources) throws -> (accessor: URL, bundle: URL) {
        let accessor = work.appending(path: "resource_bundle_accessor.swift")
        let source = """
            import Foundation
            private final class XBBResourceBundleFinder {}
            extension Foundation.Bundle {
                static let module: Bundle = {
                    for owner in [Bundle(for: XBBResourceBundleFinder.self), Bundle.main] {
                        if let url = owner.url(forResource: "\(resources.name)", withExtension: "bundle"),
                           let bundle = Bundle(url: url) { return bundle }
                    }
                    fatalError("Missing resource bundle \(resources.name)")
                }()
            }
            """
        let data = Data(source.utf8)
        if (try? Data(contentsOf: accessor)) != data { try data.write(to: accessor, options: .atomic) }
        let output = work.appending(path: "package-resources")
        let bundle = output.appending(path: resources.name + ".bundle")
        let receipt = work.appending(path: "package-resources.json")
        let minimum = settings[tools.sdk.platform.deployment] ?? tools.version
        let input = try fingerprint(resources.inputs)
        let key = try digest([
            tools.identity, tools.sdk.rawValue, minimum, resources.name, resources.language, input,
            String(resources.copied.count),
        ])
        if Record.read(receipt)?.matches(key, [bundle]) == true { return (accessor, bundle) }
        try resetDirectory(output)
        let builder = BundleBuilder(
            sdk: tools.sdk.rawValue, minimumOS: minimum, product: resources.name,
            settings: [
                "WRAPPER_EXTENSION": "bundle", "DEVELOPMENT_LANGUAGE": resources.language,
                "PRODUCT_BUNDLE_IDENTIFIER": "org.swiftpm." + resources.name.replacingOccurrences(of: "_", with: "-"),
            ],
            resources: resources.processed, app: bundle, work: output.appending(path: "generated"), run: runner.run)
        try builder.prepareResources()
        for file in resources.copied {
            try builder.copyResource(file, to: builder.resourceRoot.appending(path: file.lastPathComponent))
        }
        try builder.finish(executable: nil)
        guard try fingerprint(resources.inputs) == input else {
            throw BuildError("Package resources changed while building \(resources.name)")
        }
        try Record(input: key, output: fingerprint([bundle])).write(to: receipt)
        return (accessor, bundle)
    }
}
