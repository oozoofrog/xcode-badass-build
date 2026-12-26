import Darwin
import Foundation

/// Alternates two bounded segments. The .log symlink always names the newer one.
/// Prune all three paths together, keeping only the three newest runs
/// per directory. Every I/O failure is swallowed: logging must never break a build.
public final class RollingLogWriter: @unchecked Sendable {
    public static let defaultMaxBytes = 4 * 1024 * 1024
    public static let defaultKeepCount = 3

    public let path: String
    private let maxBytes: Int
    private let mutex = NSLock()
    private var fd: Int32
    private var size = 0
    private var active = 0
    private var failed = false

    /// Returns nil when the directory cannot be used (symlinked, not creatable, file cannot be opened).
    public init?(
        directory: String,
        runId: Int64?,
        maxBytes: Int = RollingLogWriter.defaultMaxBytes,
        keepCount: Int = RollingLogWriter.defaultKeepCount
    ) {
        guard !Paths.isSymlink(directory) else { return nil }
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let name = runId.map { String($0) } ?? "\(getpid())-\(Int(Date().timeIntervalSince1970))"
        let path = (directory as NSString).appendingPathComponent("\(name).log")
        let fd = Self.activate(path, segment: 0)
        guard fd >= 0 else { return nil }
        self.path = path
        self.fd = fd
        self.maxBytes = min(Self.defaultMaxBytes, max(1024, maxBytes)) / 2
        Self.prune(directory: directory, keeping: max(1, keepCount), current: path)
    }

    public func write(_ data: Data) {
        data.withUnsafeBytes { write($0) }
    }

    func write(_ bytes: UnsafeRawBufferPointer) {
        guard !bytes.isEmpty else { return }
        mutex.lock()
        defer { mutex.unlock() }
        guard fd >= 0, !failed else { return }
        var offset = 0
        while offset < bytes.count {
            if size == maxBytes {
                Darwin.close(fd)
                active ^= 1
                fd = Self.activate(path, segment: active)
                guard fd >= 0 else { return }
                size = 0
            }
            let count = min(maxBytes - size, bytes.count - offset)
            guard Self.writeAll(fd: fd, UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + count)])) else {
                failed = true
                return
            }
            size += count
            offset += count
        }
    }

    public func close() {
        mutex.lock()
        defer { mutex.unlock() }
        guard fd >= 0 else { return }
        Darwin.close(fd)
        fd = -1
    }

    deinit { close() }

    private static func activate(_ path: String, segment: Int) -> Int32 {
        let target = path + ".\(segment)"
        let fd = open(target, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return -1 }
        let temporary = path + ".link-\(UUID().uuidString)"
        guard symlink((target as NSString).lastPathComponent, temporary) == 0 else {
            Darwin.close(fd)
            return -1
        }
        guard rename(temporary, path) == 0 else {
            unlink(temporary)
            Darwin.close(fd)
            return -1
        }
        return fd
    }

    private static func writeAll(fd: Int32, _ bytes: UnsafeRawBufferPointer) -> Bool {
        guard let base = bytes.baseAddress else { return true }
        var offset = 0
        while offset < bytes.count {
            let written = Darwin.write(fd, base + offset, bytes.count - offset)
            if written > 0 { offset += written; continue }
            if written < 0, errno == EINTR { continue }
            return false
        }
        return true
    }

    private static func prune(directory: String, keeping: Int, current: String) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return }
        var logs: [(path: String, mtime: Double)] = []
        for name in names where name.hasSuffix(".log") {
            let full = (directory as NSString).appendingPathComponent(name)
            var st = stat()
            guard lstat(full, &st) == 0, [S_IFREG, S_IFLNK].contains(st.st_mode & S_IFMT) else { continue }
            var target = stat()
            let mtime = stat(full, &target) == 0 ? target.st_mtimespec : st.st_mtimespec
            logs.append((full, Double(mtime.tv_sec) + Double(mtime.tv_nsec) / 1e9))
        }
        logs.sort { $0.path == current ? true : $1.path == current ? false : ($0.mtime != $1.mtime ? $0.mtime > $1.mtime : $0.path > $1.path) }
        for stale in logs.dropFirst(keeping) {
            unlink(stale.path)
            unlink(stale.path + ".0")
            unlink(stale.path + ".1")
        }
    }
}
