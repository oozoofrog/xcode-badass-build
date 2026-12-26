import Darwin
import Foundation

public enum RingLogReader {
    static let chunkSize = 16_384
    public static let maxTailScanBytes = 4 * 1024 * 1024
    private static let maxRotationRetries = 2

    typealias ChunkReader = (_ fd: Int32, _ buffer: inout [UInt8], _ count: Int, _ offset: off_t) -> Int

    /// Reads the last `count` lines from a run log path inside `allowedRoot`.
    ///
    /// - Strictly validates that `expectedRunId > 0` and that `path` is either
    ///   `<root>/<project>/<purpose>/.eyebuild-runs/<expectedRunId>.log` or
    ///   `<root>/.state/logs/<expectedRunId>.log` with no `..` segments or symlinked parents.
    /// - Opens verified targets directly via `openat(..., O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)`
    ///   and confirms `S_IFREG` via `fstat` on the same descriptor (zero probe-then-reopen TOCTOU).
    /// - Supports M1's two-segment ring log (symlink or hard-linked alias to `.log.0`/`.log.1`),
    ///   reading newer-then-older segment backwards within `maxTailScanBytes`, distinguishing
    ///   non-`EINTR` `pread` errors from EOF, normalizing newlines to match `eyebuild`, and
    ///   re-checking the active symlink if rotation occurs mid-read.
    public static func tail(
        _ path: String?,
        count: Int,
        allowedRoot: String,
        expectedRunId: Int64
    ) -> String {
        guard expectedRunId > 0, !allowedRoot.isEmpty else { return "log unavailable" }
        return tailInternal(
            path,
            count: count,
            allowedRoot: allowedRoot,
            expectedRunId: expectedRunId,
            readChunk: readExact
        )
    }

    /// Internal helper for unit tests that exercise tail mechanics directly or inject `pread` errors.
    static func tailInternal(
        _ path: String?,
        count: Int,
        allowedRoot: String?,
        expectedRunId: Int64?,
        readChunk: ChunkReader = readExact
    ) -> String {
        guard let path, !path.isEmpty else { return "log unavailable" }
        guard let (dirFD, fileName) = openApprovedParentDirectory(
            for: path,
            allowedRoot: allowedRoot,
            expectedRunId: expectedRunId
        ) else {
            return "log unavailable"
        }
        defer { Darwin.close(dirFD) }

        for _ in 0...maxRotationRetries {
            switch openVerifiedSegments(dirFD: dirFD, fileName: fileName) {
            case .unavailable:
                return "log unavailable"

            case .single(let fd):
                defer { Darwin.close(fd) }
                guard count > 0 else { return "" }
                return readTail(from: [fd], count: count, readChunk: readChunk) ?? "log unavailable"

            case .hardLinkedRing(let newerFD, let olderFD):
                defer {
                    Darwin.close(newerFD)
                    Darwin.close(olderFD)
                }
                guard count > 0 else { return "" }
                return readTail(from: [newerFD, olderFD], count: count, readChunk: readChunk) ?? "log unavailable"

            case .symlinkRing(let activeTarget, let newerFD, let olderFD):
                defer {
                    Darwin.close(newerFD)
                    if olderFD >= 0 { Darwin.close(olderFD) }
                }
                guard count > 0 else { return "" }
                let fds = olderFD >= 0 ? [newerFD, olderFD] : [newerFD]
                let result = readTail(from: fds, count: count, readChunk: readChunk)
                // Re-check active symlink in case rotation flipped it mid-read.
                if let currentTarget = readSameDirectoryRingTarget(dirFD: dirFD, fileName: fileName),
                   currentTarget == activeTarget {
                    return result ?? "log unavailable"
                }
                // Rotation occurred mid-read: retry cleanly against the new active segment.
                continue
            }
        }
        return "log unavailable"
    }

    // MARK: - Containment & Descriptor Verification

    private enum OpenedSegments {
        case unavailable
        case single(Int32)
        case hardLinkedRing(newer: Int32, older: Int32)
        case symlinkRing(activeTarget: String, newer: Int32, older: Int32)
    }

    private struct VerifiedFile {
        let fd: Int32
        let dev: dev_t
        let ino: ino_t
    }

    private static func openApprovedParentDirectory(
        for rawPath: String,
        allowedRoot: String?,
        expectedRunId: Int64?
    ) -> (dirFD: Int32, fileName: String)? {
        guard !rawPath.contains("\0") else { return nil }
        if rawPath.split(separator: "/").contains("..") {
            return nil
        }

        if let allowedRoot {
            return openContainedDirectory(rawPath: rawPath, allowedRoot: allowedRoot, expectedRunId: expectedRunId)
        }

        let nsPath = rawPath as NSString
        let fileName = nsPath.lastPathComponent
        guard hasValidLogFilename(fileName, expectedRunId: expectedRunId) else { return nil }
        let parentPath = nsPath.deletingLastPathComponent
        guard !parentPath.isEmpty else { return nil }
        let dirFD = open(parentPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dirFD >= 0 else { return nil }
        return (dirFD, fileName)
    }

    private static func openContainedDirectory(
        rawPath: String,
        allowedRoot: String,
        expectedRunId: Int64?
    ) -> (dirFD: Int32, fileName: String)? {
        guard !allowedRoot.isEmpty, rawPath.hasPrefix("/") else { return nil }
        let realRoot = Paths.realpathOrStandardized(allowedRoot)
        let stdRoot = (allowedRoot as NSString).standardizingPath
        let stdPath = (rawPath as NSString).standardizingPath

        let relative: String?
        if let stripped = stripPrefix(realRoot, from: stdPath) {
            relative = stripped
        } else if let stripped = stripPrefix(stdRoot, from: stdPath) {
            relative = stripped
        } else {
            relative = nil
        }
        guard let relative else { return nil }

        let parts = relative.split(separator: "/").map(String.init)
        guard !parts.isEmpty else { return nil }

        let dirParts: [String]
        let fileName: String
        if parts.count == 4, parts[2] == ".eyebuild-runs" {
            guard (try? Paths.validateName(parts[0])) != nil,
                  (try? Paths.validateName(parts[1])) != nil else {
                return nil
            }
            dirParts = Array(parts[0..<3])
            fileName = parts[3]
        } else if parts.count == 3, parts[0] == ".state", parts[1] == "logs" {
            dirParts = Array(parts[0..<2])
            fileName = parts[2]
        } else {
            return nil
        }

        guard hasValidLogFilename(fileName, expectedRunId: expectedRunId) else { return nil }

        var currentFD = open(realRoot, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard currentFD >= 0 else { return nil }
        for part in dirParts {
            let nextFD = openat(currentFD, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            Darwin.close(currentFD)
            guard nextFD >= 0 else { return nil }
            currentFD = nextFD
        }
        return (currentFD, fileName)
    }

    private static func stripPrefix(_ root: String, from path: String) -> String? {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard path.hasPrefix(prefix), path.count > prefix.count else { return nil }
        return String(path.dropFirst(prefix.count))
    }

    private static func hasValidLogFilename(_ fileName: String, expectedRunId: Int64?) -> Bool {
        guard fileName.hasSuffix(".log"), !fileName.contains("/"), fileName != ".log" else {
            return false
        }
        let stem = String(fileName.dropLast(4))
        guard !stem.isEmpty, stem != ".", stem != ".." else { return false }
        if let expectedRunId {
            guard expectedRunId > 0 else { return false }
            return stem == String(expectedRunId)
        }
        return true
    }

    private static func openVerifiedSegments(dirFD: Int32, fileName: String) -> OpenedSegments {
        var lst = stat()
        guard fstatat(dirFD, fileName, &lst, AT_SYMLINK_NOFOLLOW) == 0 else {
            return .unavailable
        }
        let mode = lst.st_mode & S_IFMT

        if mode == S_IFLNK {
            guard let activeTarget = readSameDirectoryRingTarget(dirFD: dirFD, fileName: fileName),
                  let olderTarget = siblingSegmentName(for: activeTarget, baseFileName: fileName) else {
                return .unavailable
            }
            guard let newer = openRegularFile(dirFD: dirFD, name: activeTarget) else {
                return .unavailable
            }
            let olderFD = openRegularFile(dirFD: dirFD, name: olderTarget)?.fd ?? -1
            return .symlinkRing(activeTarget: activeTarget, newer: newer.fd, older: olderFD)
        }

        if mode == S_IFREG {
            guard let primary = openRegularFile(dirFD: dirFD, name: fileName) else {
                return .unavailable
            }
            let seg0Name = fileName + ".0"
            let seg1Name = fileName + ".1"
            if let seg0 = openRegularFile(dirFD: dirFD, name: seg0Name) {
                let isSeg0 = (seg0.dev == primary.dev && seg0.ino == primary.ino)
                Darwin.close(seg0.fd)
                if isSeg0, let seg1 = openRegularFile(dirFD: dirFD, name: seg1Name) {
                    return .hardLinkedRing(newer: primary.fd, older: seg1.fd)
                }
            }
            if let seg1 = openRegularFile(dirFD: dirFD, name: seg1Name) {
                let isSeg1 = (seg1.dev == primary.dev && seg1.ino == primary.ino)
                Darwin.close(seg1.fd)
                if isSeg1, let seg0 = openRegularFile(dirFD: dirFD, name: seg0Name) {
                    return .hardLinkedRing(newer: primary.fd, older: seg0.fd)
                }
            }
            return .single(primary.fd)
        }

        return .unavailable
    }

    private static func readSameDirectoryRingTarget(dirFD: Int32, fileName: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = readlinkat(dirFD, fileName, &buffer, buffer.count - 1)
        guard length > 0, length < buffer.count - 1 else { return nil }
        let target = String(decoding: buffer[..<length].map(UInt8.init(bitPattern:)), as: UTF8.self)
        guard !target.contains("/") else { return nil }
        guard target == "\(fileName).0" || target == "\(fileName).1" else { return nil }
        return target
    }

    private static func siblingSegmentName(for activeTarget: String, baseFileName: String) -> String? {
        if activeTarget == "\(baseFileName).0" { return "\(baseFileName).1" }
        if activeTarget == "\(baseFileName).1" { return "\(baseFileName).0" }
        return nil
    }

    private static func openRegularFile(dirFD: Int32, name: String) -> VerifiedFile? {
        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            return nil
        }
        return VerifiedFile(fd: fd, dev: st.st_dev, ino: st.st_ino)
    }

    // MARK: - Bounded Backward Tail Reader with Newline Parity

    /// Reads up to `maxTailScanBytes` backwards from `fds` (newest-first).
    /// Returns `nil` when `lseek` or a non-`EINTR` `pread` fails on any segment.
    static func readTail(
        from fds: [Int32],
        count: Int,
        readChunk: ChunkReader = readExact
    ) -> String? {
        var remainingBudget = maxTailScanBytes
        var reversedChunks = [Data]()
        var scratch = [UInt8](repeating: 0, count: chunkSize)
        var checkedTerminal = false
        var targetBreaks = count
        var breaksSeen = 0
        var stopScanning = false

        // Backward newline state (tracks CRLF, U+0085, U+2028, U+2029 across chunk/segment edges).
        var pendingLF = false
        var pendingNEL = false
        var pendingSepTail = false
        var pendingSepMid = false

        for fd in fds {
            guard !stopScanning, remainingBudget > 0 else { break }
            var offset = lseek(fd, 0, SEEK_END)
            guard offset >= 0 else { return nil }

            while offset > 0 && remainingBudget > 0 && !stopScanning {
                let toRead = Int(min(offset, off_t(chunkSize), off_t(remainingBudget)))
                offset -= off_t(toRead)
                let bytesRead = readChunk(fd, &scratch, toRead, offset)
                if bytesRead < 0 {
                    return nil
                }
                guard bytesRead > 0 else { break }
                remainingBudget -= bytesRead

                if !checkedTerminal {
                    checkedTerminal = true
                    let last = scratch[bytesRead - 1]
                    if last == 0x0A || last == 0x0D || last == 0x85 || last == 0xA8 || last == 0xA9 {
                        targetBreaks = count == Int.max ? count : count + 1
                    }
                }

                var scanIndex = bytesRead - 1
                var sliceStart = 0
                while scanIndex >= 0 {
                    let b = scratch[scanIndex]

                    if pendingSepMid {
                        pendingSepMid = false
                        if b == 0xE2 {
                            breaksSeen += 1
                            pendingLF = false
                            pendingNEL = false
                            pendingSepTail = false
                            if breaksSeen >= targetBreaks {
                                sliceStart = scanIndex
                                stopScanning = true
                                break
                            }
                            scanIndex -= 1
                            continue
                        }
                    }

                    if pendingSepTail {
                        pendingSepTail = false
                        if b == 0x80 {
                            pendingSepMid = true
                            pendingLF = false
                            pendingNEL = false
                            scanIndex -= 1
                            continue
                        }
                    }

                    if pendingNEL {
                        pendingNEL = false
                        if b == 0xC2 {
                            breaksSeen += 1
                            pendingLF = false
                            if breaksSeen >= targetBreaks {
                                sliceStart = scanIndex
                                stopScanning = true
                                break
                            }
                            scanIndex -= 1
                            continue
                        }
                    }

                    if b == 0x0A {
                        breaksSeen += 1
                        pendingLF = true
                        if breaksSeen >= targetBreaks {
                            sliceStart = scanIndex + 1
                            stopScanning = true
                            break
                        }
                    } else if b == 0x0D {
                        if !pendingLF {
                            breaksSeen += 1
                            if breaksSeen >= targetBreaks {
                                sliceStart = scanIndex + 1
                                stopScanning = true
                                break
                            }
                        }
                        pendingLF = false
                    } else {
                        pendingLF = false
                        if b == 0x85 {
                            pendingNEL = true
                        } else if b == 0xA8 || b == 0xA9 {
                            pendingSepTail = true
                        }
                    }

                    scanIndex -= 1
                }

                if sliceStart < bytesRead {
                    reversedChunks.append(Data(scratch[sliceStart..<bytesRead]))
                }
            }
        }

        let totalBytes = reversedChunks.reduce(0) { $0 + $1.count }
        var combined = Data()
        combined.reserveCapacity(totalBytes)
        for idx in reversedChunks.indices.reversed() {
            combined.append(reversedChunks[idx])
            reversedChunks[idx] = Data()
        }

        var text = String(decoding: combined, as: UTF8.self)
        if text.last?.isNewline == true {
            text.removeLast()
        }
        return text
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .suffix(count)
            .joined(separator: "\n")
    }

    /// Reads up to `count` bytes from `offset` via `pread`.
    /// Returns `-1` on non-`EINTR` I/O errors; returns `>= 0` (`0` = EOF) otherwise.
    static func readExact(fd: Int32, buffer: inout [UInt8], count: Int, offset: off_t) -> Int {
        var total = 0
        while total < count {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return pread(fd, base + total, count - total, offset + off_t(total))
            }
            if n > 0 {
                total += n
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return -1
            }
        }
        return total
    }
}
