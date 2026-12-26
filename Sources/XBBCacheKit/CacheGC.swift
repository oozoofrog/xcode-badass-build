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
                var before = stat()
                var after = stat()
                guard lstat(file.path, &before) == 0 else { continue }
                _ = Self.whileIdle(file.path, allowMissing: false) {
                    guard let current = existing(), !current.contains(name), layout.safe(file),
                        lstat(file.path, &after) == 0, before.st_dev == after.st_dev, before.st_ino == after.st_ino,
                        !remove || unlink(file.path) == 0
                    else { return }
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
        selectedXcodeBuild: String? = CachePlan.xcodeBuildVersion(),
        lastSeen: (String) -> Double? = { _ in nil }, seed: (String, Double) -> Void = { _, _ in },
        report: (String, String) -> Void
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
                if let selectedXcodeBuild, !selectedXcodeBuild.isEmpty {
                    let cutoff = now.timeIntervalSince1970 - Double(keepDays) * 86400
                    let roots = [layout.version.appending(path: "cas"), layout.root.appending(path: ".pools/xcode")]
                    let builds = Dictionary(grouping: roots.flatMap(entries), by: \.lastPathComponent)
                    for (build, paths) in builds {
                        guard build.caseInsensitiveCompare(selectedXcodeBuild) != .orderedSame,
                            build.first?.isNumber == true, CachePlan.isSafePathComponent(build)
                        else { continue }
                        let times = paths.compactMap(lastModified)
                        guard times.count == paths.count, let newest = times.max() else { continue }
                        let seen = lastSeen(build)
                        if seen == nil, !dryRun { seed(build, newest) }
                        guard max(seen ?? newest, newest) < cutoff else { continue }
                        for path in paths {
                            guard let updated = lastModified(path), updated < cutoff,
                                (lastSeen(build) ?? newest) < cutoff, !inUse()
                            else { continue }
                            if dryRun || (try? FileManager.default.removeItem(at: path)) != nil {
                                report(path.path, "Xcode cache unused for more than \(keepDays) days")
                            }
                        }
                    }
                }
                var files = [(url: URL, size: Int64, time: timespec)]()
                var total: Int64 = 0
                for tool in toolchains {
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
                defer { if !dryRun { pruneReceipts(report: report) } }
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

    // Old eyebuild writes inside the pool without touching its root or our ledger.
    // A partial scan cannot establish that a toolchain has been retired.
    private func lastModified(_ build: URL) -> Double? {
        var info = stat()
        guard layout.safe(build), lstat(build.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        func time(_ s: stat) -> Double { Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) / 1e9 }
        var newest = time(info)
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: build, includingPropertiesForKeys: nil) else { return nil }
        for child in children {
            guard lstat(child.path, &info) == 0 else { return nil }
            newest = max(newest, time(info))
            guard info.st_mode & S_IFMT == S_IFDIR else { continue }
            guard let files = try? fm.contentsOfDirectory(at: child, includingPropertiesForKeys: nil) else {
                return nil
            }
            for file in files {
                guard lstat(file.path, &info) == 0 else { return nil }
                newest = max(newest, time(info))
            }
        }
        return newest
    }

    public func cacheBytes(measure: (String) -> Int64) -> Int64 {
        let cas = layout.version.appending(path: "cas")
        var size: Int64 = layout.safe(cas) ? measure(cas.path) : 0
        for tool in toolchains {
            let blobs = tool.appending(path: "blobs")
            if layout.safe(blobs) { size += measure(blobs.path) }
        }
        return size
    }

    private var toolchains: [URL] {
        entries(layout.version.appending(path: "xbb")).filter {
            $0.lastPathComponent.count == 16 && $0.lastPathComponent.allSatisfy(\.isHexDigit)
        }
    }

    private func pruneReceipts(report: (String, String) -> Void) {
        for tool in toolchains {
            for shard in entries(tool.appending(path: "actions")) where shard.lastPathComponent.count == 2 {
                for url in entries(shard) where url.pathExtension == "json" {
                    let hash = url.deletingPathExtension().lastPathComponent
                    var original = stat()
                    var current = stat()
                    guard hash.count == 64, hash.hasPrefix(shard.lastPathComponent), hash.allSatisfy(\.isHexDigit),
                        layout.safe(url), lstat(url.path, &original) == 0, original.st_mode & S_IFMT == S_IFREG,
                        ActionCache.hasMissingBlob(receipt: url, base: tool, layout: layout),
                        lstat(url.path, &current) == 0, current.st_dev == original.st_dev,
                        current.st_ino == original.st_ino,
                        unlink(url.path) == 0
                    else { continue }
                    report(url.path, "action references a missing blob")
                }
            }
        }
    }
}
