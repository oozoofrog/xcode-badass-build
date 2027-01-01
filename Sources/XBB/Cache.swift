import CryptoKit
import Darwin
import Foundation
import XBBHost

func hex(_ hash: SHA256.Digest) -> String {
    let digits = Array("0123456789abcdef".utf8)
    return String(decoding: hash.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
}

func executableID() throws -> String {
    guard let file = Bundle.main.executableURL else { throw BuildError("No XBB executable") }
    return try hex(SHA256.hash(data: Data(contentsOf: file)))
}

func digest<T: Encodable>(_ value: T) throws -> String {
    let key = try rawDigest(value)
    try NativeCache.current?.record(value, for: key)
    return key
}

func rawDigest<T: Encodable>(_ value: T) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return hex(SHA256.hash(data: try encoder.encode(value)))
}

/// Packaged frameworks compare link text. Only explicitly listed project inputs
/// can follow a link, and must also compare the bytes the compiler will see.
func fingerprint(
    _ files: [URL], relativeTo base: URL? = nil, links: Bool = false,
    project: (root: URL, files: [URL])? = nil, onProjectLink: (() -> Void)? = nil
) throws -> String {
    let cache = NativeCache.current
    let root = cache?.sourceRoot
    var portable: SHA256?
    if base == nil, let root, !files.isEmpty, files.allSatisfy({ $0.path.hasPrefix(root + "/") }) {
        portable = SHA256()
    }
    var hash = SHA256()
    func update(_ data: Data) {
        hash.update(data: data)
        portable?.update(data: data)
    }
    func visit(_ url: URL, top: URL) throws {
        // The same no-follow read supplies type, permissions and the cache key.
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
        }
        let mode = info.st_mode & 0o7777
        let path = base.map { String(url.path.dropFirst($0.path.count)) } ?? url.path
        hash.update(data: Data("\(path)\0\(mode)\0".utf8))
        if let root, portable != nil {
            let relative = path.dropFirst(root.count)
            portable?.update(data: Data("\(relative)\0\(mode)\0".utf8))
        }
        switch info.st_mode & S_IFMT {
        case S_IFLNK where links:
            update(Data([2]))
            update(Data(try FileManager.default.destinationOfSymbolicLink(atPath: url.path).utf8))
        case S_IFLNK:
            guard let project else {
                throw BuildError("Expected regular file or directory, found \(url.path)")
            }
            guard project.files.contains(top) else {
                throw ProjectError.unsupported("Unsupported project link \(url.path)")
            }
            let link = try projectLink(url, top: top, root: project.root)
            update(Data([3]))
            update(Data(try rawDigest(link.paths).utf8))
            update(Data(try fingerprint([link.file], relativeTo: link.file).utf8))
            onProjectLink?()
        case S_IFDIR:
            update(Data([0]))
            let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            for child in children.sorted(by: { $0.path < $1.path }) { try visit(child, top: top) }
        case S_IFREG:
            update(Data([1]))
            func read() throws -> Data { try Data(contentsOf: url, options: .mappedIfSafe) }
            try update(cache?.stat.hash(url, before: info, read: read) ?? Data(SHA256.hash(data: read())))
        default:
            throw BuildError("Expected regular file or directory, found \(url.path)")
        }
    }
    for file in files { try visit(file, top: file) }
    let result = hex(hash.finalize())
    if let portable { cache?.remember(result, as: hex(portable.finalize())) }
    return result
}

func mkdir(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
}

func resetDirectory(_ url: URL) throws {
    if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    try mkdir(url)
}

struct Record: Codable {
    private let localInput: String
    private let localOutput: String
    private let localGenerated: [URL]
    private var action: NativeAction?
    var input: String { action?.restored?.localInput ?? localInput }
    var output: String { action?.restored?.localOutput ?? localOutput }
    var generated: [URL] { action?.restored?.localGenerated ?? localGenerated }
    var sourceKeys: [String] = []
    var batchSeed: Int?
    var linkKey: String?
    private let localTrainingKey: String?
    var trainingKey: String? {
        if let restored = action?.restored { return restored.localTrainingKey }
        return localTrainingKey
    }
    var embeds: [String: EmbedReceipt]?
    var framework: FrameworkSignature?

    enum CodingKeys: String, CodingKey {
        case localInput = "input"
        case localOutput = "output"
        case localGenerated = "generated"
        case localTrainingKey = "trainingKey"
        case sourceKeys, batchSeed, linkKey, embeds, framework
    }

    init(
        input: String, output: String, generated: [URL] = [], sourceKeys: [String] = [],
        batchSeed: Int? = nil, linkKey: String? = nil, trainingKey: String? = nil,
        embeds: [String: EmbedReceipt]? = nil, framework: FrameworkSignature? = nil
    ) {
        localInput = input
        localOutput = output
        localGenerated = generated
        self.sourceKeys = sourceKeys
        self.batchSeed = batchSeed
        self.linkKey = linkKey
        localTrainingKey = trainingKey
        self.embeds = embeds
        self.framework = framework
    }

    static func read(_ url: URL) -> Self? {
        var local = try? JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        if let action = NativeAction(url) {
            if local == nil { local = Record(input: "", output: "") }
            local?.action = action
        }
        return local
    }

    func write(to url: URL) throws {
        try writeLocal(to: url)
        try? NativeAction(url)?.save(self)
    }

    func writeLocal(to url: URL) throws {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    func matches(_ key: String, _ files: [URL], links: Bool = false) -> Bool {
        if input == key && (try? fingerprint(files, links: links)) == output { return true }
        return action?.restore(key, files: files) == true
    }
}

/// Only invocations sharing a product directory serialize. The kernel releases the
/// lock on exit, including when compilation or signing fails.
func withWorkspace<T>(_ output: URL, body: (URL) async throws -> T) async throws -> T {
    let config = nativeConfig()
    let parent = output.deletingLastPathComponent()
    var purposeFD: Int32 = -1
    defer {
        if purposeFD >= 0 {
            Paths.touchMarker(in: output.path)
            close(purposeFD)
        }
    }
    if output.lastPathComponent.hasPrefix("xbb-"),
        parent.deletingLastPathComponent().resolvingSymlinksInPath().path
            == URL(fileURLWithPath: config.rootPath).resolvingSymlinksInPath().path
    {
        _ = try Paths.ensurePurposeDirectory(
            config: config, projectOverride: parent.lastPathComponent,
            purpose: output.lastPathComponent)
        let lockPath = output.appending(path: ".eyebuild.lock").path
        let lock = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        var opened = stat()
        var current = stat()
        guard lock >= 0, fstat(lock, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG,
            flock(lock, LOCK_EX) == 0, lstat(lockPath, &current) == 0,
            opened.st_dev == current.st_dev, opened.st_ino == current.st_ino
        else {
            if lock >= 0 { close(lock) }
            throw BuildError("Cannot lock " + output.path)
        }
        defer { if purposeFD < 0 { close(lock) } }
        try Paths.assertStrictContainment(rootPath: config.rootPath, projectPath: parent.path, purposePath: output.path)
        // .eyebuild is the authoritative watermark. Copies can split its hard link.
        let marker = output.appending(path: EyebuildConfig.markerFilename).path
        let alias = output.appending(path: ".eyebuild-purpose").path
        guard lstat(marker, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG else {
            throw BuildError("Invalid purpose marker in " + output.path)
        }
        let exists = lstat(alias, &current) == 0
        guard exists || errno == ENOENT else { throw BuildError("Cannot inspect " + alias) }
        if !exists || opened.st_dev != current.st_dev || opened.st_ino != current.st_ino {
            if exists && unlink(alias) != 0 { throw BuildError("Cannot replace " + alias) }
            if link(marker, alias) != 0 && errno != EXDEV && errno != ENOTSUP {
                throw BuildError("Cannot link " + alias)
            }
        }
        purposeFD = lock
        Paths.touchMarker(in: output.path)
    }
    let state = stateDirectory(for: output)
    try mkdir(state)
    let fd = open(state.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw BuildError("Cannot open \(state.path)") }
    defer { close(fd) }
    guard flock(fd, LOCK_EX) == 0 else { throw BuildError("Cannot lock \(state.path)") }
    return try await NativeCache.$current.withValue(NativeCache.open()) { try await body(state) }
}

/// Preserve the last good app until the new bundle has been signed.
func publish(_ staged: URL, as product: URL, owner: URL) throws {
    let existing = FileManager.default.fileExists(atPath: product.path)
    let tag = Data(product.path.utf8)
    if existing {
        guard (try? Data(contentsOf: owner)) == tag else {
            throw BuildError("Refusing to replace an unowned product at \(product.path). Use another --build-dir.")
        }
        guard renameatx_np(AT_FDCWD, staged.path, AT_FDCWD, product.path, UInt32(RENAME_SWAP)) == 0 else {
            throw BuildError("Cannot atomically replace \(product.path), errno \(errno)")
        }
    } else {
        try tag.write(to: owner, options: .atomic)
        try FileManager.default.moveItem(at: staged, to: product)
    }
}
