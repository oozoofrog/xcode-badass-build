import Darwin
import Foundation

public struct CacheGC {
    public let layout: CacheLayout
    public init(layout: CacheLayout) { self.layout = layout }

    /// Keep the checked inode locked through the operation. Opening a symlink,
    /// FIFO, or a lock that has been replaced is never evidence of idleness.
    public static func whileIdle(_ lock: String, allowMissing: Bool, work: () throws -> Void) rethrows -> Bool {
        let fd = open(lock, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            guard allowMissing && errno == ENOENT else { return false }
            try work()
            return true
        }
        defer { close(fd) }
        var opened = stat()
        var current = stat()
        guard fstat(fd, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG,
            flock(fd, LOCK_EX | LOCK_NB) == 0, lstat(lock, &current) == 0,
            opened.st_dev == current.st_dev, opened.st_ino == current.st_ino
        else { return false }
        try work()
        return true
    }

    private var locks: URL { layout.root.appending(path: ".locks") }
    private func entries(_ directory: URL) -> [URL] {
        guard layout.safe(directory) else { return [] }
        return (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    }

    private func serialized(_ body: () -> Void) {
        guard layout.safe(locks) else { return }
        try? FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
        let file = locks.appending(path: "cache-gc.lock")
        let fd = open(file.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return }
        close(fd)
        _ = Self.whileIdle(file.path, allowMissing: false, work: body)
    }

    public func orphanLocks(existing: () -> Set<String>?, remove: Bool) -> [String] {
        var found = [String]()
        serialized {
            guard let live = existing() else { return }
            for file in entries(locks) {
                let name = file.lastPathComponent
                guard name.hasPrefix("purpose-"), name.hasSuffix(".lock"), name.count == 29,
                    name.dropFirst(8).dropLast(5).allSatisfy(\.isHexDigit), !live.contains(name)
                else { continue }
                _ = Self.whileIdle(file.path, allowMissing: false) {
                    guard layout.safe(file), !remove || unlink(file.path) == 0 else { return }
                    found.append(file.path)
                }
            }
        }
        return found.sorted()
    }

    /// Freeze existing seat locks during eviction. Skip the entire pass if any
    /// seat is busy, including a global lock without an owner record.
    public func trim(
        keepDays: Int, now: Date, dryRun: Bool, inUse: () -> Bool,
        lastSeen: (String) -> Double? = { _ in nil }, report: (String, String) -> Void
    ) {
        serialized {
            let seats = entries(locks).filter {
                let name = $0.lastPathComponent
                return name == "global-build.lock" || (name.hasPrefix("seat-") && name.hasSuffix(".lock"))
            }
            func acquire(_ remaining: ArraySlice<URL>) {
                if let first = remaining.first {
                    _ = Self.whileIdle(first.path, allowMissing: false) { acquire(remaining.dropFirst()) }
                    return
                }
                guard !inUse() else { return }
                let cutoff = now.timeIntervalSince1970 - Double(keepDays) * 86400
                for path in [layout.version.appending(path: "cas"), layout.root.appending(path: ".pools/xcode")] {
                    for build in entries(path) {
                        var s = stat()
                        guard build.lastPathComponent.first?.isNumber == true,
                            build.lastPathComponent.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
                            layout.safe(build), lstat(build.path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR,
                            max(Double(s.st_mtimespec.tv_sec), lastSeen(build.lastPathComponent) ?? 0) < cutoff
                        else { continue }
                        if dryRun || (try? FileManager.default.removeItem(at: build)) != nil {
                            report(build.path, "Xcode cache unused for more than \(keepDays) days")
                        }
                    }
                }
                var files = [(url: URL, size: Int64, time: timespec)]()
                var total: Int64 = 0
                for tool in entries(layout.version.appending(path: "xbb")) {
                    guard tool.lastPathComponent.count == 16, tool.lastPathComponent.allSatisfy(\.isHexDigit) else {
                        continue
                    }
                    for shard in entries(tool.appending(path: "blobs")) where shard.lastPathComponent.count == 2 {
                        for file in entries(shard) {
                            let sha = file.lastPathComponent
                            var s = stat()
                            guard sha.count == 64, sha.allSatisfy(\.isHexDigit), sha.hasPrefix(shard.lastPathComponent),
                                lstat(file.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG
                            else { continue }
                            files.append((file, s.st_size, s.st_atimespec))
                            total += s.st_size
                        }
                    }
                }
                guard total > layout.limitBytes else { return }
                files.sort { ($0.time.tv_sec, $0.time.tv_nsec) < ($1.time.tv_sec, $1.time.tv_nsec) }
                for file in files {
                    if total <= layout.limitBytes { break }
                    if layout.safe(file.url), dryRun || unlink(file.url.path) == 0 {
                        report(file.url.path, "shared cache size limit")
                        total -= file.size
                    }
                }
            }
            acquire(seats[...])
        }
    }
}
