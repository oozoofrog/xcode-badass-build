import Foundation
import MachO

/// One selected binary from a vendor XCFramework. An arm64 device library is not a simulator library.
struct BinarySlice: Hashable, Sendable {
    let container: URL
    let library: URL
    let binary: URL
    let headers: URL?
    let dynamic: Bool
    var framework: Bool { library.pathExtension == "framework" }

    private struct Manifest: Decodable {
        enum CodingKeys: String, CodingKey { case availableLibraries = "AvailableLibraries" }
        let availableLibraries: [Entry]
        struct Entry: Decodable {
            enum CodingKeys: String, CodingKey {
                case libraryIdentifier = "LibraryIdentifier"
                case libraryPath = "LibraryPath"
                case binaryPath = "BinaryPath"
                case headersPath = "HeadersPath"
                case supportedArchitectures = "SupportedArchitectures"
                case supportedPlatformVariant = "SupportedPlatformVariant"
                case supportedPlatform = "SupportedPlatform"
            }
            let libraryIdentifier: String
            let libraryPath: String
            let binaryPath: String?
            let headersPath: String?
            let supportedArchitectures: [String]
            let supportedPlatform: String
            let supportedPlatformVariant: String?
        }
    }

    init(_ url: URL, sdk: SDK) throws {
        let root = url.standardizedFileURL
        let name = root.lastPathComponent
        func member(_ path: String, in directory: URL) throws -> URL {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.contains("\0") }) else {
                throw ProjectError.invalid("Unsafe XCFramework path in \(name)")
            }
            let file = directory.appending(path: path)
            guard file.resolvingSymlinksInPath().path.hasPrefix(directory.resolvingSymlinksInPath().path + "/"),
                FileManager.default.fileExists(atPath: file.path)
            else {
                throw ProjectError.invalid("Missing or unsafe XCFramework member \(path) in \(name)")
            }
            return file
        }
        let info = try member("Info.plist", in: root)
        let manifest = try PropertyListDecoder().decode(Manifest.self, from: Data(contentsOf: info))
        let platform = sdk == .macosx ? "macos" : sdk.platform.os
        let arch = String(sdk.triple("").prefix(while: { $0 != "-" }))
        let matches = manifest.availableLibraries.filter {
            $0.supportedPlatform == platform && $0.supportedPlatformVariant == (sdk == .macosx ? nil : "simulator")
                && $0.supportedArchitectures.contains(arch)
        }
        guard matches.count == 1, let entry = matches.first else {
            throw ProjectError.unsupported(
                "Expected one \(sdk.rawValue) \(arch) slice in \(name), found \(matches.count)")
        }
        let directory = try member(component(entry.libraryIdentifier), in: root)
        let library = try member(entry.libraryPath, in: directory)
        let image: URL
        switch library.pathExtension {
        case "framework": image = try member(library.deletingPathExtension().lastPathComponent, in: library)
        case "a", "dylib": image = library
        default: throw ProjectError.unsupported("XCFramework library \(entry.libraryPath)")
        }
        if let path = entry.binaryPath, try member(path, in: directory).path != image.path {
            throw ProjectError.unsupported("Custom binary path in \(name)")
        }
        self.container = root
        self.library = library
        self.binary = image
        self.headers = try entry.headersPath.map { try member($0, in: directory) }
        self.dynamic = try Self.isDynamic(image)
        guard library.pathExtension == "framework" || dynamic == (library.pathExtension == "dylib") else {
            throw ProjectError.invalid("Unexpected linkage in \(name)")
        }
    }

    /// A .framework may wrap either an archive or a dynamic image, including in a universal file.
    static func isDynamic(_ url: URL) throws -> Bool {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let invalid = ProjectError.invalid("Invalid or incompatible binary \(url.lastPathComponent)")
        func read(_ offset: Int) throws -> UInt32 {
            guard offset >= 0, offset <= data.count - 4 else { throw invalid }
            return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
        }
        var start = 0
        let magic = try read(0)
        if magic == FAT_CIGAM || magic == FAT_CIGAM_64 {
            let count = Int(try read(4).bigEndian)
            let stride = magic == FAT_CIGAM ? 20 : 32
            guard count <= (data.count - 8) / stride else { throw invalid }
            #if arch(arm64)
                let cpu = UInt32(CPU_TYPE_ARM64)
            #else
                let cpu = UInt32(CPU_TYPE_X86_64)
            #endif
            guard let entry = try (0..<count).first(where: { try read(8 + $0 * stride).bigEndian == cpu }) else {
                throw invalid
            }
            let pointer = 8 + entry * stride + 8
            if stride == 32, try read(pointer) != 0 { throw invalid }
            start = Int(try read(pointer + (stride == 32 ? 4 : 0)).bigEndian)
        }
        guard start <= data.count - 8 else { throw invalid }
        if data[start..<(start + 8)].elementsEqual("!<arch>\n".utf8) { return false }
        guard try read(start) == MH_MAGIC_64, try read(start + 12) == MH_DYLIB else { throw invalid }
        return true
    }
}

/// Prebuilt slices are read-only. The binary can change independently of the
/// module maps and headers used by Swift's Clang importer and Objective-C.
struct BinaryModules {
    let key: String
    let maps: Set<String>

    init(_ slices: [BinarySlice]) throws {
        let frameworks = slices.filter(\.framework)
        let headers = slices.compactMap(\.headers)
        let directories =
            frameworks.flatMap { slice in
                ["Modules", "Headers", "PrivateHeaders"].map { slice.library.appending(path: $0) }
                    .filter { FileManager.default.fileExists(atPath: $0.path) }
            } + headers
        key = directories.isEmpty ? "" : try fingerprint(directories)
        let roots = frameworks.map { $0.library.appending(path: "Modules") } + headers
        maps = Set(
            roots.flatMap { directory in
                ["module.modulemap", "module.private.modulemap"].compactMap { name in
                    let file = directory.appending(path: name)
                    return FileManager.default.fileExists(atPath: file.path) ? ModuleMaps.prefix + file.path : nil
                }
            })
    }
}

extension Project {
    func binarySlice(_ ref: PBXObject, settings: [String: String]) throws -> BinarySlice? {
        guard ref.isa == "PBXFileReference", try ref.string("path")?.hasSuffix(".xcframework") == true,
            let sdk = SDK(rawValue: settings["PLATFORM_NAME"] ?? "")
        else { return nil }
        guard !ref.hasContent("expectedSignature") else {
            throw ProjectError.unsupported("XCFramework requires signature verification")
        }
        return try BinarySlice(fileURL(ref, settings: settings), sdk: sdk)
    }
}

extension Compiler {
    var binaryLinks: [BinarySlice] {
        var seen = Set<URL>()
        let links =
            target.binaryLinks + linkedStaticFrameworks.flatMap(\.binaryLinks) + libraries.flatMap(\.binaryLinks)
        return links.filter { seen.insert($0.library).inserted }
    }

    var binaryImports: [BinarySlice] {
        Set(binaryLinks + inheritedBinaries).sorted { $0.library.path < $1.library.path }
    }

    func unmanagedFrameworkPaths() throws -> [String] {
        let managed = Set(binaryImports.map { $0.container.deletingLastPathComponent().standardizedFileURL.path })
        return try list("FRAMEWORK_SEARCH_PATHS").flatMap { path -> [String] in
            guard !path.contains("**") else { throw BuildError("Recursive FRAMEWORK_SEARCH_PATHS is unsupported") }
            let dir = URL(fileURLWithPath: path, relativeTo: runner.directory).standardizedFileURL
            // Tuist adds the parent of every XCFramework. Its selected slice has a
            // narrower -F path, so this extra directory often contains no frameworks.
            if managed.contains(dir.path),
                let entries = try? FileManager.default.contentsOfDirectory(atPath: dir.path),
                !entries.contains(where: { $0.lowercased().hasSuffix(".framework") })
            {
                return []
            }
            return ["-F", path]
        }
    }

    func validateBinaryLinks() throws {
        let binaries = binaryImports
        guard !binaries.isEmpty else { return }
        let names = (binaries.map(\.library) + importedFrameworks).map { $0.lastPathComponent.lowercased() }
        guard Set(names).count == names.count else { throw BuildError("Ambiguous binary dependency in \(target.name)") }
        guard settings["WRAPPER_EXTENSION"] == "app" else { return }
        let required = Set(binaries.filter(\.dynamic).map(\.library))
        guard
            try required.isEmpty
                || (required.isSubset(of: Set(target.embeddedFrameworks.map(\.source)))
                    && list("LD_RUNPATH_SEARCH_PATHS").contains("@executable_path/Frameworks"))
        else {
            throw BuildError("Missing dynamic XCFramework embed or runpath in \(target.name)")
        }
    }
}
