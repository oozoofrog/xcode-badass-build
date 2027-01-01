import Foundation

struct LocalPackageResources: Sendable {
    struct Copy: Sendable {
        let source: URL
        let path: String
        let directory: Bool
    }
    let name: String
    let language: String
    let processed: [URL]
    let copied: [Copy]
    let modelVersions: [URL: String]

    var inputs: [URL] { processed + copied.filter { !$0.directory }.map(\.source) }
    var layout: [String] { copied.map { $0.path + ($0.directory ? "/" : "") } }

    func bundle(in work: URL) -> URL {
        work.appending(path: "package-resources").appending(path: name + ".bundle")
    }
}

struct PackageInputs {
    let sources: [URL]
    let headers: [Header]
    let resources: LocalPackageResources?

    init(_ target: PackageManifest.Target, in directory: URL, manifest: PackageManifest) throws {
        let files = FileManager.default
        let name = try component(target.name)
        func input(_ relative: String, under base: URL) throws -> URL {
            let url = base.appending(path: relative).standardizedFileURL
            guard !relative.hasPrefix("/"), !relative.contains("\0"),
                url.path == base.path || url.path.hasPrefix(base.path + "/")
            else { throw BuildError("Invalid package input \(relative) in \(name)", result: .project) }
            return url
        }
        let root = try input(target.path ?? "Sources/\(name)", under: directory)
        let excluded = try Set(target.exclude.map { try input($0, under: root).path })
        var resourcePaths = Set<String>()
        var processed = [URL]()
        var copied = [LocalPackageResources.Copy]()
        var swift = Set<URL>()
        var clang = Set<URL>()
        var includes = Set<URL>()

        // Asset catalogs, model packages and bundles are handed to a tool
        // intact. Check their contents without flattening or selecting files.
        func validateContents(_ folder: URL) throws {
            for child in try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                guard !excluded.contains(child.path) else {
                    throw BuildError("Cannot exclude part of a processed resource: \(child.path)", result: .unsupported)
                }
                let type = try files.attributesOfItem(atPath: child.path)[.type] as? FileAttributeType
                switch type {
                case .typeDirectory: try validateContents(child)
                case .typeRegular: break
                default: throw BuildError("Unsupported package input or symlink: \(child.path)", result: .unsupported)
                }
            }
        }

        func walk(_ url: URL, resources: Bool, copy: String? = nil) throws {
            let path = url.path
            if excluded.contains(path) || (!resources && resourcePaths.contains(path)) { return }
            guard path.hasPrefix(directory.path + "/") || path == directory.path,
                url.resolvingSymlinksInPath().path == path
            else { throw BuildError("Source outside package or symlink: \(path)", result: .unsupported) }
            let metadata = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard metadata.isSymbolicLink != true, metadata.isDirectory == true || metadata.isRegularFile == true
            else { throw BuildError("Unsupported package input: \(path)", result: .unsupported) }
            let ext = url.pathExtension.lowercased()
            let process =
                resources
                || [
                    "xcassets", "xcstrings", "lproj", "metal", "xcdatamodeld", "xcdatamodel", "storyboard", "xib",
                ].contains(ext)
            if let copy {
                copied.append(.init(source: url, path: copy, directory: metadata.isDirectory == true))
                if metadata.isDirectory != true { return }
            }
            let processWhole =
                copy == nil && process && ["xcassets", "xcdatamodeld", "xcdatamodel", "bundle"].contains(ext)
            if metadata.isDirectory == true && !processWhole {
                let children = try files.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: nil, options: copy == nil ? .skipsHiddenFiles : [])
                for child in children.sorted(by: { $0.path < $1.path }) {
                    // Enumeration may return /private/var for a /var root. Keep the
                    // root spelling used by the containment and exclusion checks.
                    let name = child.lastPathComponent
                    try walk(url.appending(path: name), resources: process, copy: copy.map { $0 + "/" + name })
                }
            } else if process {
                if processWhole && metadata.isDirectory == true { try validateContents(url) }
                processed.append(url)
            } else if ext == "swift" {
                if url.deletingLastPathComponent().path == directory.path,
                    url.lastPathComponent == "Package.swift" || url.lastPathComponent.hasPrefix("Package@")
                {
                    return
                }
                swift.insert(url)
            } else if ["c", "m"].contains(url.pathExtension) {
                clang.insert(url)
            } else if url.pathExtension == "h" {
                includes.insert(url)
            } else if ["m", "mm", "c", "cc", "cpp", "s", "cxx", "h", "hh", "hpp", "hxx", "modulemap"].contains(ext) {
                throw BuildError("Unsupported Clang package input: \(path)", result: .unsupported)
            }
        }

        for resource in target.resources {
            let url = try input(resource.path, under: root)
            guard url.path != root.path, !excluded.contains(where: { url.path == $0 || url.path.hasPrefix($0 + "/") }),
                url.resolvingSymlinksInPath().path == url.path, resourcePaths.insert(url.path).inserted,
                files.fileExists(atPath: url.path)
            else { throw BuildError("Invalid package resource: \(url.path)", result: .project) }
            if resource.rule.copy != nil {
                try walk(url, resources: true, copy: url.lastPathComponent)
            } else if let process = resource.rule.process, process.localization == nil {
                try walk(url, resources: true)
            } else {
                throw BuildError("Unsupported Swift package resource rule for \(url.path)", result: .unsupported)
            }
        }
        let ignored = excluded.union(resourcePaths)
        for path in target.sources ?? [""] {
            let url = try input(path, under: root)
            if !ignored.contains(where: { url.path.hasPrefix($0 + "/") }) {
                try walk(url, resources: false)
            }
        }
        // Only the flat public include layout maps directly to the existing
        // static-library header staging and generated Clang module map.
        if !clang.isEmpty || !includes.isEmpty {
            let folder = root.appending(path: "include")
            guard !clang.isEmpty, swift.isEmpty, processed.isEmpty, copied.isEmpty, !includes.isEmpty,
                manifest.cLanguageStandard == nil, target.sources == nil, target.exclude.isEmpty,
                target.pluginUsages?.isEmpty != false,
                target.dependencies.allSatisfy({ edge in
                    edge.kind != .product && manifest.targets.contains { $0.name == edge.name && $0.type == "binary" }
                }),
                target.publicHeadersPath == nil || target.publicHeadersPath == "include",
                target.settings.allSatisfy({ $0.tool == "linker" }),
                includes.allSatisfy({ $0.deletingLastPathComponent().path == folder.path }),
                clang.allSatisfy({ !$0.path.hasPrefix(folder.path + "/") })
            else {
                throw BuildError("Unsupported Clang package layout or settings in \(name)", result: .unsupported)
            }
            headers = try includes.sorted { $0.path < $1.path }.map { try Header($0, attributes: ["Public"]) }
            sources = clang.sorted { $0.path < $1.path }
            resources = nil
            return
        }
        headers = []
        sources = swift.sorted { $0.path < $1.path }
        guard !sources.isEmpty || !processed.isEmpty || !copied.isEmpty else {
            throw BuildError("No Swift sources or resources in package target \(name)", result: .project)
        }
        if processed.isEmpty && copied.isEmpty {
            resources = nil
        } else {
            let bundle = (manifest.name + "_" + name).replacingOccurrences(
                of: "[^a-zA-Z0-9_]", with: "_", options: .regularExpression)
            var versions = [URL: String]()
            for model in processed where CoreDataModel.accepts(model) {
                versions[model] = try CoreDataModel.validate(model)
            }
            resources = LocalPackageResources(
                name: bundle, language: manifest.defaultLocalization ?? "en",
                processed: processed.sorted { $0.path < $1.path }, copied: copied, modelVersions: versions)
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
        let bundle = resources.bundle(in: work)
        let receipt = work.appending(path: "package-resources.json")
        let minimum = tools.minimumOS(settings)
        let input = try fingerprint(resources.inputs)
        let builder = BundleBuilder(
            sdk: tools.sdk.rawValue, minimumOS: minimum, product: resources.name,
            settings: [
                "WRAPPER_EXTENSION": "bundle", "DEVELOPMENT_LANGUAGE": resources.language,
                "SDKROOT": tools.root, "SWIFT_VERSION": settings["SWIFT_VERSION"] ?? "5",
                "PRODUCT_MODULE_NAME": settings["PRODUCT_MODULE_NAME"] ?? target.name,
                "PRODUCT_BUNDLE_IDENTIFIER": "org.swiftpm." + resources.name.replacingOccurrences(of: "_", with: "-"),
            ],
            resources: resources.processed, app: bundle, work: output.appending(path: "generated"), run: runner.run,
            modelVersions: resources.modelVersions, toolIdentity: tools.identity,
            shaderWork: work.appending(path: "package-metal"))
        func key() throws -> String {
            try digest([
                tools.identity, tools.sdk.rawValue, minimum, resources.name, resources.language, input,
                digest(resources.layout), digest(settings), builder.metal?.signature() ?? "",
            ])
        }
        if let current = try? key(), Record.read(receipt)?.matches(current, [bundle]) == true {
            return (accessor, bundle)
        }
        try resetDirectory(output)
        try builder.prepareResources()
        try mkdir(builder.resourceRoot)
        for file in resources.copied {
            let destination = builder.resourceRoot.appending(path: file.path)
            if file.directory {
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            } else {
                try builder.copyResource(file.source, to: destination)
            }
        }
        try builder.finish(executable: nil)
        guard try fingerprint(resources.inputs) == input else {
            throw BuildError("Package resources changed while building \(resources.name)")
        }
        try Record(input: key(), output: fingerprint([bundle])).write(to: receipt)
        return (accessor, bundle)
    }
}
