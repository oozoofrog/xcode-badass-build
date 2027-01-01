import Foundation

struct Header: Sendable {
    enum Visibility: String {
        case project
        case exposed = "Public"
        case hidden = "Private"
    }
    let source: URL
    let visibility: Visibility

    init(_ source: URL, attributes: [String]) throws {
        guard ["h", "hh", "hpp", "hxx", "inc", "def", "ipp", "inl"].contains(source.pathExtension.lowercased()),
            attributes.count <= 1, let visibility = Visibility(rawValue: attributes.first ?? "project")
        else { throw ProjectError.unsupported("Header or visibility for \(source.lastPathComponent)") }
        self.source = source
        self.visibility = visibility
    }

    /// Clang can accept a cached PCM when both the size and whole-second mtime
    /// match, even with content validation enabled. Advance only XBB's private
    /// or staged copies. A client may have skipped one or more intermediate edits.
    static func distinguish(_ file: URL, from previous: URL) throws {
        let manager = FileManager.default
        guard let old = try? manager.attributesOfItem(atPath: previous.path),
            old[.type] as? FileAttributeType == .typeRegular,
            let prior = old[.modificationDate] as? Date
        else { return }
        let current = try manager.attributesOfItem(atPath: file.path)
        guard current[.type] as? FileAttributeType == .typeRegular,
            let date = current[.modificationDate] as? Date,
            floor(date.timeIntervalSince1970) <= floor(prior.timeIntervalSince1970)
        else { return }
        let same = try Data(contentsOf: file) == Data(contentsOf: previous)
        let next = same ? prior : Date(timeIntervalSince1970: floor(prior.timeIntervalSince1970) + 1)
        if date != next { try manager.setAttributes([.modificationDate: next], ofItemAtPath: file.path) }
    }
}

extension Compiler {
    private var moduleName: String { settings["PRODUCT_MODULE_NAME"] ?? product }
    private var exported: [Header] { target.headers.filter { $0.visibility != .project } }

    /// Objective-C can reference declarations in the same Swift module. Emit its
    /// interface before compiling .m files, without linking a partial framework.
    func prepareSwiftHeader(name: String, sources: [URL], flags: [String], key: String?) throws -> [String] {
        let dir = work.appending(path: "objc")
        let folder = dir.appending(path: name)
        let header = try component(settings["SWIFT_OBJC_INTERFACE_HEADER_NAME"] ?? "\(name)-Swift.h")
        let output = folder.appending(path: header)
        let receipt = work.appending(path: "objc.json")
        let signature = try digest([tools.identity, key ?? "", digest(flags), header])
        if key == nil || Record.read(receipt)?.matches(signature, [output]) != true {
            try resetDirectory(dir)
            try mkdir(folder)
            let args =
                flags + [
                    "-emit-module", "-emit-module-path", dir.appending(path: name + ".swiftmodule").path,
                    "-emit-objc-header", "-emit-objc-header-path", output.path,
                ]
            let inputs = try driverInputs(sources, list: dir.appending(path: "sources.rsp"))
            try runner.run(tools.bin.appending(path: "swiftc").path, args + inputs)
            try Record(input: signature, output: fingerprint([output])).write(to: receipt)
        }
        return ["-I", dir.path, "-I", folder.path]
    }

    func swiftHeader(in directory: URL) throws -> URL? {
        let framework =
            target.isFramework && settings["SWIFT_INSTALL_OBJC_HEADER"] != "NO"
            && (settings["SWIFT_INSTALL_OBJC_HEADER"] == "YES" || settings["DEFINES_MODULE"] == "YES"
                || !target.headers.isEmpty)
        guard framework || (!target.isApp && target.scripts.contains(where: \.readsSwiftHeader))
        else { return nil }
        let file = try component(settings["SWIFT_OBJC_INTERFACE_HEADER_NAME"] ?? "\(moduleName)-Swift.h")
        guard !file.contains("\""), !file.contains("\\"), !file.contains(where: \.isNewline) else {
            throw BuildError("Invalid generated header name in \(product)")
        }
        return directory.appending(path: file)
    }

    /// Keep the compile-time and installed module layouts identical. This also supports
    /// #import <Product/File.h> from within an Objective-C implementation of Product.
    func moduleHeaders() throws -> URL? {
        guard target.isFramework || !target.isApp,
            !exported.isEmpty || !(settings["MODULEMAP_FILE"] ?? "").isEmpty
        else { return nil }
        let name = try component(moduleName)
        return work.appending(path: "interface").appending(path: target.isFramework ? wrapper : name)
    }

    func prepareHeaders() throws -> String {
        let files = FileManager.default
        let maps = ["MODULEMAP_FILE", "MODULEMAP_PRIVATE_FILE"].map { key -> URL? in
            guard let path = settings[key], !path.isEmpty else { return nil }
            return URL(fileURLWithPath: path, relativeTo: runner.directory).standardizedFileURL
        }
        if target.headers.isEmpty, maps.allSatisfy({ $0 == nil }) { return "" }
        let key = try digest([
            fingerprint(target.headers.map(\.source) + maps.compactMap { $0 }),
            digest(target.headers.map { $0.visibility.rawValue }), digest(settings),
        ])
        guard let installed = try moduleHeaders() else { return key }
        let receipt = work.appending(path: "headers.json")
        if Record.read(receipt)?.matches(key, [installed]) == true { return key }
        let root = work.appending(path: "staged-headers")
        try resetDirectory(root)
        let headers = target.isFramework ? root.appending(path: "Headers") : root
        let modules = target.isFramework ? root.appending(path: "Modules") : root
        var names = Set<String>()
        var visible = [String]()
        for file in exported {
            let name = try component(file.source.lastPathComponent)
            guard !name.contains("\""), !name.contains("\\"), !name.contains(where: \.isNewline),
                names.insert(name.lowercased()).inserted
            else { throw BuildError("Invalid or duplicate exported header \(name) in \(product)") }
            let folder = file.visibility == .exposed ? headers : root.appending(path: "PrivateHeaders")
            try mkdir(folder)
            try files.copyItem(at: file.source, to: folder.appending(path: name))
            let prior = folder == root ? installed : installed.appending(path: folder.lastPathComponent)
            try Header.distinguish(folder.appending(path: name), from: prior.appending(path: name))
            if file.visibility == .exposed { visible.append(name) }
        }
        if settings["DEFINES_MODULE"] != "NO" {
            for (source, name) in zip(maps, ["module.modulemap", "module.private.modulemap"]) {
                if let source {
                    try mkdir(modules)
                    try files.copyItem(at: source, to: modules.appending(path: name))
                }
            }
            if maps[0] == nil && !visible.isEmpty {
                guard moduleName.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil else {
                    throw BuildError("Invalid Clang module name \(moduleName)")
                }
                let umbrella = moduleName + ".h"
                let entries =
                    visible.contains(umbrella)
                    ? ["umbrella header \"\(umbrella)\""] : visible.sorted().map { "header \"\($0)\"" }
                let kind = target.isFramework ? "framework " : ""
                let body = "\(kind)module \(moduleName) {\n  \(entries.joined(separator: "\n  "))\n  export *\n}\n"
                try mkdir(modules)
                try Data(body.utf8).write(to: modules.appending(path: "module.modulemap"))
            }
        }
        let previousMaps = target.isFramework ? installed.appending(path: "Modules") : installed
        for name in ["module.modulemap", "module.private.modulemap"]
        where files.fileExists(atPath: modules.appending(path: name).path) {
            try Header.distinguish(modules.appending(path: name), from: previousMaps.appending(path: name))
        }
        try resetDirectory(installed.deletingLastPathComponent())
        try files.moveItem(at: root, to: installed)
        try Record(input: key, output: fingerprint([installed])).write(to: receipt)
        return key
    }

    func headerFlags() throws -> [String] {
        var paths = Set<String>()
        var flags = [String]()
        for header in target.headers {
            let path = header.source.deletingLastPathComponent().path
            if paths.insert(path).inserted { flags += ["-I", path] }
        }
        // A Clang library may already expose its module.modulemap in a source
        // include directory. Loading the staged copy as well defines it twice.
        let visibleMap =
            !target.isApp && paths.contains { FileManager.default.fileExists(atPath: $0 + "/module.modulemap") }
        if let root = try moduleHeaders(), !visibleMap {
            flags += [target.isFramework ? "-F" : "-I", root.deletingLastPathComponent().path]
            if !target.isFramework { flags += ["-I", root.path] }
        }
        for root in moduleLibraries.compactMap(\.headers) {
            flags += ["-I", root.deletingLastPathComponent().path, "-I", root.path]
        }
        for path in binaryImports.compactMap(\.headers) { flags += ["-I", path.path] }
        return flags
    }
}
