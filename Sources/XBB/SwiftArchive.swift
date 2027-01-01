import Darwin
import Foundation
import XBBHost

/// A prebuilt Swift library may expose several binary modules in one search
/// directory. Only reuse a complete executable. Never reuse its driver graph.
struct SwiftArchive: Equatable {
    let root: URL
    let binary: URL
    let modules: Set<String>
    let key: String
    private let platformMacros: Set<String>

    init?(
        settings: [String: String], flags: [String], sdkRoot: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        guard flags.count == 1 || (flags.count == 2 && flags[1] == "-Wl,-export_dynamic"),
            let flag = flags.first, flag.wholeMatch(of: /-l[A-Za-z_][A-Za-z0-9_]*/) != nil,
            Toolchain.searchEnvironment.allSatisfy({
                (environment[$0] ?? "").isEmpty
            }),
            (settings["HEADER_SEARCH_PATHS"] ?? "").isEmpty,
            (settings["SWIFT_OBJC_BRIDGING_HEADER"] ?? "").isEmpty,
            let path = settings["SWIFT_INCLUDE_PATHS"], let link = settings["LIBRARY_SEARCH_PATHS"]
        else { return nil }
        let imports = try words(path)
        guard imports.count == 1, imports == (try words(link)), imports[0].hasPrefix("/"), !imports[0].contains("**")
        else { return nil }
        let folder = URL(fileURLWithPath: imports[0], isDirectory: true)
        var volume = statfs()
        guard folder.path != "/", Paths.realpathOrStandardized(folder.path) == imports[0],
            statfs(folder.path, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
            withUnsafeBytes(of: volume.f_fstypename, { $0.starts(with: "apfs\0".utf8) })
        else { return nil }

        let library = "lib" + String(flag.dropFirst(2)) + ".a"
        let archive = folder.appending(path: library)
        var contents = Set<String>()
        var stamps: [String] = []
        // Include inode and change times as well as content. Replacing a
        // library and restoring it during compilation must invalidate the run.
        func inspect(_ url: URL, _ name: String) throws -> Bool {
            var s = stat()
            guard lstat(url.path, &s) == 0 else { return false }
            let modified = s.st_mtimespec
            let changed = s.st_ctimespec
            stamps.append(
                "\(name):\(s.st_dev):\(s.st_ino):\(s.st_size):\(modified.tv_sec):\(modified.tv_nsec):\(changed.tv_sec):\(changed.tv_nsec)"
            )
            switch s.st_mode & S_IFMT {
            case S_IFDIR:
                guard name.isEmpty || name.wholeMatch(of: #/[A-Za-z_][A-Za-z0-9_]*\.swiftmodule(/Project)?/#) != nil
                else { return false }
                let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                for child in children {
                    let relative = (name.isEmpty ? "" : name + "/") + child.lastPathComponent
                    if try !inspect(child, relative) { return false }
                }
            case S_IFREG where name == library:
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                guard try file.read(upToCount: 8) == Data("!<arch>\n".utf8) else { return false }
            case S_IFREG:
                guard
                    name.wholeMatch(
                        of:
                            #/[A-Za-z_][A-Za-z0-9_]*\.swiftmodule/([A-Za-z0-9_-]+\.(swiftmodule|swiftdoc|abi\.json)|(Project/)?[A-Za-z0-9_-]+\.swiftsourceinfo)/#
                    ) != nil
                else { return false }
                if url.pathExtension == "swiftmodule" { contents.insert(url.path) }
            default: return false
            }
            return true
        }
        guard try inspect(folder, ""), !contents.isEmpty, FileManager.default.fileExists(atPath: archive.path)
        else { return nil }
        root = folder
        binary = archive
        modules = contents
        // Xcode ships some compiler macros alongside SDKs, outside both the
        // SDK root and swiftc's toolchain. Include the full plugin directory.
        var macros = Set<String>()
        if let sdkRoot {
            let sdks = URL(fileURLWithPath: sdkRoot).deletingLastPathComponent()
            let platform = sdks.deletingLastPathComponent().deletingLastPathComponent()
            // Simulator SDKs use the macros of the corresponding device SDK.
            let host = platform.lastPathComponent.replacingOccurrences(of: "Simulator.platform", with: "OS.platform")
            let plugins = platform.deletingLastPathComponent()
                .appending(path: host + "/Developer/usr/lib/swift/host/plugins")
            if sdks.lastPathComponent == "SDKs", FileManager.default.fileExists(atPath: plugins.path) {
                stamps.append(try fingerprint([plugins]))
                let files = try FileManager.default.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil)
                macros = Set(files.filter { $0.pathExtension == "dylib" }.map(\.path))
            }
        }
        platformMacros = macros
        key = try rawDigest([fingerprint([folder])] + stamps.sorted())
    }

    // Both the Swift frontend and ld must confirm that no other user
    // files entered the build. An incomplete or new format means a miss.
    func verified(
        sources: [URL], libraries: [Artifact], tools: Toolchain, module: URL, executable: URL, receipts: URL
    ) throws -> Bool {
        let sdk = tools.root + "/"
        let toolchain = tools.bin.deletingLastPathComponent().path + "/"
        func system(_ path: String) -> Bool {
            (path.hasPrefix(sdk) || path.hasPrefix(toolchain)) && !path.contains("/../")
        }
        let objects = executable.deletingLastPathComponent()
        let sourceSet = Set(sources.map(\.path))
        let imports = Set(libraries.compactMap { $0.module?.path }).union(modules)
        var inputs = Set<String>()
        var rules = Set<Substring>()
        let names = sources.indices.map { "swift-\($0)" }
        let objectPaths = Set(names.map { objects.appending(path: $0 + ".o").path })
        for name in names + ["module"] {
            let data = try String(contentsOf: receipts.appending(path: name + ".d"), encoding: .utf8)
            let expected =
                name == "module"
                ? Set(
                    ["swiftmodule", "swiftdoc", "swiftsourceinfo"].map {
                        module.deletingPathExtension().appendingPathExtension($0).path
                    }) : [objects.appending(path: name + ".o").path]
            var targets = Set<String>()
            for line in data.split(separator: "\n") {
                guard let marker = line.range(of: " : ") else { return false }
                guard targets.insert(String(line[..<marker.lowerBound])).inserted else { return false }
                let deps = line[marker.upperBound...]
                if !rules.insert(deps).inserted { continue }
                let files = try Compiler.dependencyPaths("xbb: " + deps)
                guard sourceSet.isSubset(of: files) else { return false }
                inputs.formUnion(files)
            }
            guard targets == expected else { return false }
        }
        guard sourceSet.isSubset(of: inputs), !inputs.isDisjoint(with: modules),
            inputs.allSatisfy({
                sourceSet.contains($0) || imports.contains($0) || system($0) || platformMacros.contains($0)
            })
        else { return false }

        let data = try Data(contentsOf: objects.appending(path: "dependencies.dat"))
        guard
            let linked = Compiler.linkerInputs(
                data, output: executable,
                allowMissing: { path in
                    system(path) || (path.hasPrefix(root.path + "/") && !path.contains("/../"))
                }), linked.contains(binary.path), objectPaths.isSubset(of: linked)
        else { return false }
        let known =
            objectPaths
            .union([binary.path, module.path]).union(libraries.map { $0.binary.path })
        let unresolved = Set(linked.filter { !known.contains($0) && !system($0) })
        return try Self.sdkInstallNames(unresolved, linked: linked, sdk: tools.root)
    }

    // ld records the install names of sublibraries contained in SDK stubs
    // as absolute runtime paths. Require a declaration in a stub ld loaded.
    static func sdkInstallNames(_ paths: Set<String>, linked: [String], sdk: String) throws -> Bool {
        if paths.isEmpty { return true }
        guard
            paths.allSatisfy({
                ($0.hasPrefix("/usr/lib/system/") || $0.hasPrefix("/System/Library/")) && !$0.contains("/../")
            })
        else { return false }
        var missing = paths
        let canonicalSDK = Paths.realpathOrStandardized(sdk) + "/"
        let marker = Data("\ninstall-name:".utf8)
        for path in linked where path.hasPrefix(sdk + "/") && path.hasSuffix(".tbd") && !path.contains("/../") {
            let file = URL(fileURLWithPath: path)
            guard Paths.realpathOrStandardized(path).hasPrefix(canonicalSDK) else { continue }
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            guard data.starts(with: "--- !tapi-tbd\n".utf8) else { continue }
            var start = data.startIndex
            while let match = data.range(of: marker, in: start..<data.endIndex) {
                let line = data[match.upperBound...].prefix(1024)
                guard let end = line.firstIndex(of: 10) else { break }
                let value = String(decoding: line[..<end], as: UTF8.self).trimmingCharacters(in: .whitespaces)
                if value.hasPrefix("'"), value.hasSuffix("'") {
                    missing.remove(String(value.dropFirst().dropLast()))
                    if missing.isEmpty { return true }
                }
                start = end
            }
        }
        return false
    }
}
