import CryptoKit
import Foundation
import MachO
import Security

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
        case "framework":
            // A versioned framework's top-level executable is a symlink to the declared binary.
            image = try member(library.deletingPathExtension().lastPathComponent, in: library).resolvingSymlinksInPath()
        case "a", "dylib": image = library
        default: throw ProjectError.unsupported("XCFramework library \(entry.libraryPath)")
        }
        if let path = entry.binaryPath {
            let declared = try member(path, in: directory)
            let binary = library.pathExtension == "framework" ? declared.resolvingSymlinksInPath() : declared
            guard binary.path == image.path else { throw ProjectError.unsupported("Custom binary path in \(name)") }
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
        var directories = [URL]()
        for slice in frameworks {
            let framework = slice.library.resolvingSymlinksInPath()
            for name in ["Modules", "Headers", "PrivateHeaders"] {
                let directory = framework.appending(path: name)
                guard FileManager.default.fileExists(atPath: directory.path) else { continue }
                let resolved = directory.resolvingSymlinksInPath()
                guard resolved.path.hasPrefix(framework.path + "/") else {
                    throw ProjectError.invalid("Unsafe \(name) in \(slice.container.lastPathComponent)")
                }
                directories.append(resolved)
            }
        }
        directories += headers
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

/// Xcode records the signer of the whole XCFramework, separately from any signatures on its slices.
private enum XCFrameworkSignature {
    case appleDeveloperProgram(String)
    case selfSigned(String)

    init(_ value: String, for name: String) throws {
        // The optional display name after the identifier is not part of the signing identity.
        let parts = value.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        let malformed = ProjectError.invalid("Malformed expectedSignature for \(name)")
        guard parts.count >= 2 else { throw malformed }
        switch parts[0] {
        case "AppleDeveloperProgram" where parts[1].wholeMatch(of: /[A-Z0-9]{10}/) != nil:
            self = .appleDeveloperProgram(String(parts[1]))
        case "SelfSigned" where parts[1].wholeMatch(of: /[A-Fa-f0-9]{64}/) != nil:
            self = .selfSigned(parts[1].lowercased())
        default:
            throw malformed
        }
    }

    func verify(_ container: URL) throws {
        let name = container.lastPathComponent
        let mismatch = ProjectError.invalid("\(name) is not signed with the expected identity")
        var requirement: SecRequirement?
        if case .appleDeveloperProgram(let team) = self {
            let rule = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
            guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
                requirement != nil
            else { throw ProjectError.invalid("Cannot create signing requirement for \(name)") }
        }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(container.resolvingSymlinksInPath() as CFURL, [], &code) == errSecSuccess,
            let code
        else { throw ProjectError.invalid("Cannot read signature of \(name)") }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSRestrictSymlinks)
        let status = SecStaticCodeCheckValidity(code, flags, requirement)
        if status == errSecCSReqFailed || status == errSecCSUnsigned { throw mismatch }
        guard status == errSecSuccess else {
            let reason = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
            throw ProjectError.invalid("Cannot verify signature of \(name): \(reason)")
        }
        var info: CFDictionary?
        let signing = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(code, signing, &info) == errSecSuccess,
            let info = info as NSDictionary?, let leaf = (info[kSecCodeInfoCertificates] as? [SecCertificate])?.first
        else { throw mismatch }
        switch self {
        case .appleDeveloperProgram(let team):
            guard info[kSecCodeInfoTeamIdentifier] as? String == team else { throw mismatch }
        case .selfSigned(let fingerprint):
            guard info[kSecCodeInfoTeamIdentifier] == nil else { throw mismatch }
            let hash = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
            guard hex(hash) == fingerprint else { throw mismatch }
        }
    }
}

extension Project {
    func binarySlice(_ ref: PBXObject, settings: [String: String]) throws -> BinarySlice? {
        guard ref.isa == "PBXFileReference", try ref.string("path")?.hasSuffix(".xcframework") == true,
            let sdk = SDK(rawValue: settings["PLATFORM_NAME"] ?? "")
        else { return nil }
        let container = try fileURL(ref, settings: settings)
        if let expected = try ref.string("expectedSignature") {
            try XCFrameworkSignature(expected, for: container.lastPathComponent).verify(container)
        }
        return try BinarySlice(container, sdk: sdk)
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
            guard !path.contains("**") else {
                throw BuildError("Recursive FRAMEWORK_SEARCH_PATHS is unsupported", result: .unsupported)
            }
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
        guard Set(names).count == names.count else {
            throw BuildError("Ambiguous binary dependency in \(target.name)", result: .project)
        }
        guard settings["WRAPPER_EXTENSION"] == "app" else { return }
        let required = Set(binaryLinks.filter(\.dynamic).map(\.library))
        guard
            try required.isEmpty
                || (required.isSubset(of: Set(target.embeddedFrameworks.map(\.source)))
                    && list("LD_RUNPATH_SEARCH_PATHS").contains("@executable_path/Frameworks"))
        else {
            throw BuildError("Missing dynamic XCFramework embed or runpath in \(target.name)", result: .project)
        }
    }
}
