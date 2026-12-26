import Darwin
import Foundation

/// A single file or directory tree. No absolute paths or symbolic links are replayed.
public struct ActionCache: Sendable {
    private struct Entry: Codable {
        let path: String
        let mode: mode_t
        let blob: String?
    }

    private struct Action: Codable {
        let key: String
        let entries: [Entry]
        let metadata: Data
    }

    let layout: CacheLayout
    let base: URL

    public init(layout: CacheLayout, identity: String) {
        self.layout = layout
        base = layout.native(identity)
    }

    func receipt(_ key: String) -> URL {
        let sha = CacheLayout.sha(Data(key.utf8))
        return base.appending(path: "actions/\(sha.prefix(2))/\(sha).json")
    }

    func blob(_ sha: String) -> URL { base.appending(path: "blobs/\(sha.prefix(2))/\(sha)") }

    static func hasMissingBlob(receipt: URL, base: URL, layout: CacheLayout) -> Bool {
        guard let data = try? Data(contentsOf: receipt),
            let action = try? JSONDecoder().decode(Action.self, from: data)
        else { return false }
        for entry in action.entries {
            guard let hash = entry.blob, hash.count == 64, hash.allSatisfy(\.isHexDigit) else { continue }
            let file = base.appending(path: "blobs/\(hash.prefix(2))/\(hash)")
            var info = stat()
            if layout.safe(file), lstat(file.path, &info) != 0, errno == ENOENT { return true }
        }
        return false
    }

    private func digest(_ url: URL) throws -> String {
        CacheLayout.sha(try Data(contentsOf: url, options: .mappedIfSafe))
    }

    public func store(_ key: String, from output: URL, metadata: Data = Data()) throws {
        var entries = [Entry]()
        let fm = FileManager.default
        func visit(_ file: URL, _ path: String) throws {
            var s = stat()
            guard lstat(file.path, &s) == 0 else { throw CocoaError(.fileReadUnknown) }
            let mode = s.st_mode & 0o777
            switch s.st_mode & S_IFMT {
            case S_IFDIR:
                entries.append(Entry(path: path, mode: mode, blob: nil))
                for child in try fm.contentsOfDirectory(atPath: file.path).sorted() {
                    try visit(file.appending(path: child), path.isEmpty ? child : path + "/" + child)
                }
            case S_IFREG:
                let hash = try digest(file)
                let destination = blob(hash)
                let parent = destination.deletingLastPathComponent()
                try layout.prepare(parent)
                guard layout.safe(destination) else { throw CocoaError(.fileWriteNoPermission) }
                if (try? digest(destination)) != hash {
                    let temporary = parent.appending(path: UUID().uuidString)
                    try Clone.file(file, to: temporary)
                    defer { unlink(temporary.path) }
                    guard try digest(temporary) == hash, chmod(temporary.path, 0o400) == 0,
                        rename(temporary.path, destination.path) == 0
                    else { throw CocoaError(.fileWriteUnknown) }
                }
                entries.append(Entry(path: path, mode: mode, blob: hash))
            default: throw CocoaError(.fileReadUnsupportedScheme)
            }
        }
        try visit(output, "")
        let target = receipt(key)
        try layout.prepare(target.deletingLastPathComponent())
        let action = Action(key: key, entries: entries, metadata: metadata)
        try JSONEncoder().encode(action).write(to: target, options: .atomic)
    }

    /// Publish only after validating every clone and the caller's relative fingerprint.
    public func restore(_ key: String, to output: URL, validate: (URL, Data) throws -> Bool) -> Bool {
        do {
            let url = receipt(key)
            guard layout.safe(url) else { return false }
            let action = try JSONDecoder().decode(Action.self, from: Data(contentsOf: url))
            guard action.key == key, action.entries.first?.path == "" else { return false }
            let parent = output.deletingLastPathComponent()
            let fm = FileManager.default
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            let stage = parent.appending(path: UUID().uuidString)
            defer { try? fm.removeItem(at: stage) }
            var dirs = [(URL, mode_t)]()
            for entry in action.entries {
                let path = entry.path
                guard
                    path.isEmpty
                        || (!path.contains("\0")
                            && path.split(separator: "/", omittingEmptySubsequences: false)
                                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }))
                else { return false }
                let file = path.isEmpty ? stage : stage.appending(path: path)
                guard entry.mode <= 0o777 else { return false }
                if let hash = entry.blob {
                    guard hash.utf8.count == 64, hash.allSatisfy(\.isHexDigit) else { return false }
                    let source = blob(hash)
                    var s = stat()
                    guard layout.safe(source), lstat(source.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG else {
                        return false
                    }
                    try Clone.file(source, to: file)
                    guard chmod(file.path, entry.mode) == 0, try digest(file) == hash else { return false }
                    _ = utimes(source.path, nil)
                } else {
                    guard mkdir(file.path, 0o700) == 0 else { return false }
                    dirs.append((file, entry.mode))
                }
            }
            for (dir, mode) in dirs.reversed() where chmod(dir.path, mode) != 0 { return false }
            guard try validate(stage, action.metadata) else { return false }
            if fm.fileExists(atPath: output.path) {
                return renameatx_np(AT_FDCWD, stage.path, AT_FDCWD, output.path, UInt32(RENAME_SWAP)) == 0
            }
            try fm.moveItem(at: stage, to: output)
            return true
        } catch { return false }
    }
}
