import CryptoKit
import Darwin
import Foundation

private func hex(_ hash: SHA256.Digest) -> String {
    let digits = Array("0123456789abcdef".utf8)
    return String(decoding: hash.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
}

func executableID() throws -> String {
    guard let file = Bundle.main.executableURL else { throw BuildError("No XBB executable") }
    return try hex(SHA256.hash(data: Data(contentsOf: file)))
}

func digest<T: Encodable>(_ value: T) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return hex(SHA256.hash(data: try encoder.encode(value)))
}

func fingerprint(_ files: [URL], relativeTo base: URL? = nil) throws -> String {
    var hash = SHA256()
    func visit(_ url: URL) throws {
        let info = try FileManager.default.attributesOfItem(atPath: url.path)
        let mode = (info[.posixPermissions] as? NSNumber)?.intValue ?? 0
        let path = base.map { String(url.path.dropFirst($0.path.count)) } ?? url.path
        hash.update(data: Data("\(path)\0\(mode)\0".utf8))
        switch info[.type] as? FileAttributeType {
        case .typeDirectory:
            hash.update(data: Data([0]))
            let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            for child in children.sorted(by: { $0.path < $1.path }) { try visit(child) }
        case .typeRegular:
            hash.update(data: Data([1]))
            let contents = try Data(contentsOf: url, options: .mappedIfSafe)
            hash.update(data: Data(SHA256.hash(data: contents)))
        default:
            throw BuildError("Expected regular file or directory, found \(url.path)")
        }
    }
    for file in files { try visit(file) }
    return hex(hash.finalize())
}

func mkdir(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
}

func resetDirectory(_ url: URL) throws {
    if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    try mkdir(url)
}

struct Record: Codable {
    let input: String
    let output: String
    var generated: [URL] = []
    var sourceKeys: [String] = []
    var batchSeed: Int?
    var linkKey: String?
    var trainingKey: String?
    var embeds: [String: EmbedReceipt]?
    var framework: FrameworkSignature?

    static func read(_ url: URL) -> Self? {
        try? JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    func write(to url: URL) throws {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    func matches(_ key: String, _ files: [URL]) -> Bool {
        input == key && (try? fingerprint(files)) == output
    }
}

/// Only invocations sharing a product directory serialize. The kernel releases the
/// lock on exit, including when compilation or signing fails.
func withWorkspace<T>(_ output: URL, body: (URL) async throws -> T) async throws -> T {
    let state = output.appendingPathComponent(".xbb-state")
    try mkdir(state)
    let fd = open(state.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw BuildError("Cannot open \(state.path)") }
    defer { close(fd) }
    guard flock(fd, LOCK_EX) == 0 else { throw BuildError("Cannot lock \(state.path)") }
    return try await body(state)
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
