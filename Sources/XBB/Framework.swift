import Foundation

extension Project {
    static func validateFramework(
        settings: [String: String], sources: [URL], dependencies: [String], packages: [LocalProduct]
    ) throws {
        guard dependencies.isEmpty, packages.isEmpty else {
            throw ProjectError.unsupported("Framework builds require a standalone target")
        }
        guard !sources.isEmpty else {
            throw ProjectError.unsupported("Framework builds require source files")
        }
        guard let product = settings["PRODUCT_NAME"], !product.isEmpty,
            settings["PRODUCT_MODULE_NAME"] == product, settings["EXECUTABLE_NAME"] == product
        else {
            throw ProjectError.unsupported("Framework module, executable and product must have the same name")
        }
        let expected = [
            "MACH_O_TYPE": "mh_dylib", "PRODUCT_BUNDLE_PACKAGE_TYPE": "FMWK",
            "DYLIB_INSTALL_NAME_BASE": "@rpath", "LD_DYLIB_INSTALL_NAME": "@rpath/\(product).framework/\(product)",
            "CODE_SIGN_ENTITLEMENTS": "", "BUILD_LIBRARY_FOR_DISTRIBUTION": "NO",
        ]
        for key in expected.keys.sorted() where settings[key] != nil && settings[key] != expected[key] {
            throw ProjectError.unsupported("Framework setting \(key) in \(product)")
        }
    }
}

extension Compiler {
    /// Keep a private search directory per consumer. Hundreds of separate -F
    /// directories otherwise cost one failed lookup per preceding framework.
    static func frameworkSearchPaths(_ imports: [URL], in work: URL) throws -> [String] {
        guard imports.count > 8 else {
            return imports.flatMap { ["-F", $0.deletingLastPathComponent().path] }
        }
        let files = FileManager.default
        let directory = work.appending(path: "framework-imports")
        var links = [String: String]()
        var names = Set<String>()
        for url in imports {
            let name = try component(url.lastPathComponent)
            guard names.insert(name.lowercased()).inserted else {
                throw BuildError("Ambiguous framework import \(name)")
            }
            links[name] = url.path
        }
        let actual = try? files.contentsOfDirectory(atPath: directory.path)
        if (try? files.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType) != .typeDirectory
            || actual?.count != links.count
            || !links.allSatisfy({ name, path in
                (try? files.destinationOfSymbolicLink(atPath: directory.appending(path: name).path)) == path
            })
        {
            try resetDirectory(directory)
            for (name, destination) in links {
                try files.createSymbolicLink(
                    atPath: directory.appending(path: name).path, withDestinationPath: destination)
            }
        }
        return ["-F", directory.path]
    }

    var frameworkLinkFlags: [String] {
        var flags = ["-Xlinker", "-install_name", "-Xlinker", "@rpath/\(wrapper)/\(product)"]
        for (setting, flag) in [
            ("DYLIB_CURRENT_VERSION", "-current_version"), ("DYLIB_COMPATIBILITY_VERSION", "-compatibility_version"),
        ] {
            if let value = settings[setting], !value.isEmpty {
                flags += ["-Xlinker", flag, "-Xlinker", value]
            }
        }
        return flags
    }

    /// Swift framework clients look up the unversioned target triple inside the module directory.
    func installFrameworkModule(_ module: URL?, in bundle: URL) throws {
        if let headers = try moduleHeaders() {
            for entry in try FileManager.default.contentsOfDirectory(at: headers, includingPropertiesForKeys: nil) {
                try FileManager.default.copyItem(at: entry, to: bundle.appending(path: entry.lastPathComponent))
            }
        }
        guard let module else { return }
        if let header = try swiftHeader(in: module.deletingLastPathComponent()) {
            let destination = bundle.appending(path: "Headers")
            try mkdir(destination)
            try FileManager.default.copyItem(at: header, to: destination.appending(path: header.lastPathComponent))
        }
        let folder = bundle.appending(path: "Modules/\(module.lastPathComponent)")
        try mkdir(folder)
        let base = folder.appending(path: tools.sdk.triple(""))
        try FileManager.default.copyItem(at: module, to: base.appendingPathExtension("swiftmodule"))
        let doc = module.deletingPathExtension().appendingPathExtension("swiftdoc")
        if FileManager.default.fileExists(atPath: doc.path) {
            try FileManager.default.copyItem(at: doc, to: base.appendingPathExtension("swiftdoc"))
        }
    }
}
