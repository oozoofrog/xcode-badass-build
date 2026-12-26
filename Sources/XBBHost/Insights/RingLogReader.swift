import Darwin
import Foundation

public enum RingLogReader {
    private static let chunkSize = 16_384

    /// Reads the last `count` lines from a run log path.
    ///
    /// Supports M1's two-segment ring log (`<runId>.log` symlink pointing to `<runId>.log.0` or
    /// `<runId>.log.1`) by reading newer-then-older segment backwards so tails cross the rotation
    /// boundary seamlessly, joining raw bytes before UTF-8 decoding and line splitting. Falls back
    /// cleanly to reading a plain single `.log` file for legacy ledger rows.
    public static func tail(_ path: String?, count: Int) -> String {
        guard let path, !path.isEmpty else { return "log unavailable" }
        guard let segments = resolveSegments(for: path), let newest = segments.first else {
            return "log unavailable"
        }
        guard FileHandle(forReadingAtPath: newest).map({ fh in
            defer { try? fh.close() }
            return true
        }) == true else {
            return "log unavailable"
        }
        guard count > 0 else { return "" }

        var reversedChunks = [Data]()
        var newlineCount = 0

        for segmentPath in segments {
            guard newlineCount <= count else { break }
            guard let file = FileHandle(forReadingAtPath: segmentPath) else { continue }
            defer { try? file.close() }
            do {
                var offset = try file.seekToEnd()
                while offset > 0 && newlineCount <= count {
                    let size = min(offset, UInt64(chunkSize))
                    offset -= size
                    try file.seek(toOffset: offset)
                    let chunk = try file.read(upToCount: Int(size)) ?? Data()
                    guard !chunk.isEmpty else { break }
                    newlineCount += chunk.reduce(into: 0) { acc, byte in
                        if byte == 0x0A { acc += 1 }
                    }
                    reversedChunks.append(chunk)
                }
            } catch {
                if segmentPath == newest {
                    return "log unavailable"
                }
                break
            }
        }

        let totalBytes = reversedChunks.reduce(0) { $0 + $1.count }
        var combined = Data()
        combined.reserveCapacity(totalBytes)
        for chunk in reversedChunks.reversed() {
            combined.append(chunk)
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

    /// Returns segment paths ordered newest-first for backward scanning.
    static func resolveSegments(for path: String) -> [String]? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        let fileType = st.st_mode & S_IFMT

        if fileType == S_IFLNK {
            guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else {
                return nil
            }
            let dir = (path as NSString).deletingLastPathComponent
            let resolvedNewer: String
            if dest.hasPrefix("/") {
                resolvedNewer = (dest as NSString).standardizingPath
            } else {
                resolvedNewer = ((dir as NSString).appendingPathComponent(dest) as NSString).standardizingPath
            }

            if let older = siblingRingSegment(for: resolvedNewer) {
                guard isRegularFile(resolvedNewer) else { return nil }
                if isRegularFile(older) {
                    return [resolvedNewer, older]
                }
                return [resolvedNewer]
            }

            // Generic symlink pointing to a single legacy log file.
            return [path]
        }

        if fileType == S_IFREG {
            return [path]
        }

        return nil
    }

    private static func siblingRingSegment(for path: String) -> String? {
        if path.hasSuffix(".log.0") {
            return String(path.dropLast(1)) + "1"
        }
        if path.hasSuffix(".log.1") {
            return String(path.dropLast(1)) + "0"
        }
        return nil
    }

    private static func isRegularFile(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFREG
    }
}
