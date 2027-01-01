import Foundation

/// Workspaces validate a product once before releasing any of its consumers.
/// Imports see the headers and serialized modules. Linking consumes either
/// the dylib interface or the entire archive. Embedding needs the full product.
struct FrameworkSignature: Codable, Sendable {
    let module: String
    let link: String
    let product: String
}

extension Project {
    static func validateFramework(
        settings: [String: String], hasSources: Bool, dependencies: [String], packages: [LocalProduct],
        workspace: Bool = false
    ) throws {
        guard dependencies.isEmpty, packages.isEmpty || (workspace && settings["MACH_O_TYPE"] != "staticlib") else {
            throw ProjectError.unsupported("Framework builds require a standalone target")
        }
        guard hasSources else {
            throw ProjectError.unsupported("Framework builds require source files")
        }
        guard let product = settings["PRODUCT_NAME"], !product.isEmpty,
            settings["PRODUCT_MODULE_NAME"] == product, settings["EXECUTABLE_NAME"] == product
        else {
            throw ProjectError.unsupported("Framework module, executable and product must have the same name")
        }
        var expected = [
            "PRODUCT_BUNDLE_PACKAGE_TYPE": "FMWK",
            "CODE_SIGN_ENTITLEMENTS": "",
        ]
        if let value = settings["BUILD_LIBRARY_FOR_DISTRIBUTION"], !["YES", "NO"].contains(value) {
            throw ProjectError.unsupported("Framework setting BUILD_LIBRARY_FOR_DISTRIBUTION in \(product)")
        }
        if settings["MACH_O_TYPE"] != "staticlib" {
            expected["MACH_O_TYPE"] = "mh_dylib"
            expected["DYLIB_INSTALL_NAME_BASE"] = "@rpath"
            expected["LD_DYLIB_INSTALL_NAME"] = "@rpath/\(product).framework/\(product)"
        }
        for key in expected.keys.sorted() where settings[key] != nil && settings[key] != expected[key] {
            throw ProjectError.unsupported("Framework setting \(key) in \(product)")
        }
    }
}

extension Compiler {
    /// Darwin ld writes NUL-terminated opcode/path records. A framework visible
    /// to Swift may be autolinked, or just ordered by an install-only phase.
    /// Unknown formats must retain the full set of link dependencies.
    static func loadedFrameworks(_ data: Data, output: URL) -> Set<String>? {
        guard let loaded = linkerInputs(data, output: output) else { return nil }
        var inputs = Set<String>()
        for path in loaded {
            for component in path.split(separator: "/") where component.hasSuffix(".framework") {
                inputs.insert(component.lowercased())
            }
        }
        return inputs
    }

    static func linkerInputs(
        _ data: Data, output: URL, allowMissing: ((String) -> Bool)? = nil
    ) -> [String]? {
        guard data.first == 0, data.last == 0, let text = String(data: data, encoding: .utf8) else { return nil }
        let rows = text.utf8.dropFirst().dropLast().split(separator: 0, omittingEmptySubsequences: false)
        guard rows.first?.starts(with: "@(#)PROGRAM:ld ".utf8) == true,
            rows.last?.elementsEqual(("@" + output.path).utf8) == true
        else { return nil }
        var inputs = [String]()
        for row in rows.dropFirst().dropLast() {
            guard row.dropFirst().first == UInt8(ascii: "/") else { return nil }
            switch row.first {
            case 0x10:
                inputs.append(String(decoding: row.dropFirst(), as: UTF8.self))
            case 0x11:
                if let allowMissing, !allowMissing(String(decoding: row.dropFirst(), as: UTF8.self)) { return nil }
            default: return nil
            }
        }
        return inputs.isEmpty ? nil : inputs
    }

    func frameworkSignature(at url: URL, signature: String, shared: Bool) throws -> FrameworkSignature {
        let inputs = ["Modules", "Headers", "PrivateHeaders"].map { url.appending(path: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        let image = url.appending(path: product)
        let tapi = tools.bin.appending(path: "tapi")
        let link: String
        // Pay for a text stub only on a shared edge. Older toolchains and
        // unfamiliar formats conservatively invalidate on any image change.
        if shared, !target.isStaticFramework, FileManager.default.isExecutableFile(atPath: tapi.path),
            let stub = try? runner.execute(tapi.path, ["stubify", image.path, "-o", "-"], capture: true),
            let document = try? JSONSerialization.jsonObject(with: Data(stub.utf8)) as? [String: Any],
            document["tapi_tbd_version"] as? Int == 5, let library = document["main_library"] as? [String: Any],
            library["install_names"] != nil, library["target_info"] != nil
        {
            link = try digest([image.path, stub])
        } else {
            link = try fingerprint([image])
        }
        return try FrameworkSignature(module: fingerprint(inputs), link: link, product: signature)
    }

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

    // Swift's executable plugin sandbox loads dylibs. The framework spelling
    // remains available to the compiler and linker via -F and -framework.
    static func hostLibraryName(_ name: String) -> String { "lib\(name).dylib" }

    var frameworkLinkFlags: [String] {
        let image: String
        if tools.sdk == .macosx {
            image = target.modernProducts == nil ? Self.hostLibraryName(product) : "Versions/A/" + product
        } else {
            image = product
        }
        var flags = ["-Xlinker", "-install_name", "-Xlinker", "@rpath/\(wrapper)/\(image)"]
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
    func installFrameworkModule(_ module: URL?, in bundle: URL, replacing previous: URL, standalone: Bool) throws {
        if let headers = try moduleHeaders() {
            for entry in try FileManager.default.contentsOfDirectory(at: headers, includingPropertiesForKeys: nil) {
                try FileManager.default.copyItem(at: entry, to: bundle.appending(path: entry.lastPathComponent))
            }
        }
        guard let module else { return }
        let folder = bundle.appending(path: "Modules/\(module.lastPathComponent)")
        try mkdir(folder)
        if let header = try swiftHeader(in: module.deletingLastPathComponent()) {
            let destination = bundle.appending(path: "Headers")
            try mkdir(destination)
            let installed = destination.appending(path: header.lastPathComponent)
            try FileManager.default.copyItem(at: header, to: installed)
            try Header.distinguish(installed, from: previous.appending(path: "Headers/\(header.lastPathComponent)"))
            let map = bundle.appending(path: "Modules/module.modulemap")
            if settings["DEFINES_MODULE"] != "NO", !FileManager.default.fileExists(atPath: map.path) {
                guard product.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil else {
                    throw BuildError("Invalid framework module name \(product)")
                }
                let content = "framework module \(product) {\n  header \"\(header.lastPathComponent)\"\n}\n"
                try Data(content.utf8).write(to: map)
            }
        }
        let base = folder.appending(path: tools.sdk.triple(""))
        try FileManager.default.copyItem(at: module, to: base.appendingPathExtension("swiftmodule"))
        if distributesModule {
            for ext in ["swiftinterface", "private.swiftinterface"] {
                try FileManager.default.copyItem(
                    at: module.deletingPathExtension().appendingPathExtension(ext),
                    to: base.appendingPathExtension(ext))
            }
        }
        // The source index includes timestamps. Keep it out of private import
        // products so implementation edits don't recompile unrelated clients.
        for ext in standalone ? ["swiftdoc", "abi.json", "swiftsourceinfo"] : ["swiftdoc"] {
            let source = module.deletingPathExtension().appendingPathExtension(ext)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            let parent = ext == "swiftsourceinfo" ? folder.appending(path: "Project") : folder
            try mkdir(parent)
            try FileManager.default.copyItem(at: source, to: parent.appending(path: base.lastPathComponent + "." + ext))
        }
    }
}
