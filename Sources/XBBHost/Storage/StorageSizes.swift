import Darwin
import Foundation
import SQLite3
import XBBCacheKit

struct StorageSizes {
    private struct FileID: Hashable {
        let dev: dev_t
        let ino: ino_t
    }

    static func walk(_ path: String) -> Int64 {
        guard let first = strdup(path) else { return 0 }
        defer { free(first) }
        var paths: [UnsafeMutablePointer<CChar>?] = [first, nil]
        guard let tree = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return 0 }
        defer { fts_close(tree) }
        var total: Int64 = 0
        var linked = Set<FileID>()
        while let entry = fts_read(tree)?.pointee {
            guard entry.fts_info != FTS_DP, entry.fts_info != FTS_ERR, entry.fts_info != FTS_NS,
                let info = entry.fts_statp?.pointee
            else { continue }
            if info.st_nlink > 1, info.st_mode & S_IFMT != S_IFDIR,
                !linked.insert(FileID(dev: info.st_dev, ino: info.st_ino)).inserted
            {
                continue
            }
            total += info.st_blocks * 512
        }
        return total
    }

    // The M1 ledger owns schema migration and writes. Use a read-only snapshot
    // to avoid changing the frozen Ledger interface or issuing N SQL lookups.
    static func read(_ config: EyebuildConfig, sql: String, row: (OpaquePointer) -> Void) {
        guard !Paths.isSymlink(config.stateDir), !Paths.isSymlink(config.sqlitePath) else { return }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard
            sqlite3_open_v2(
                Paths.realpathOrStandardized(config.sqlitePath), &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil)
                == SQLITE_OK
        else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW { row(stmt) }
    }

    let ledger: Ledger?
    private var cached: [String: (Int64, Double)] = [:]

    init(config: EyebuildConfig) {
        ledger = Ledger.openBestEffort(config: config)
        guard ledger != nil else { return }
        Self.read(
            config,
            sql: "SELECT path,size_bytes,size_at FROM purposes WHERE size_bytes IS NOT NULL AND size_at IS NOT NULL"
        ) {
            guard let name = sqlite3_column_text($0, 0) else { return }
            cached[String(cString: name)] = (sqlite3_column_int64($0, 1), sqlite3_column_double($0, 2))
        }
    }

    func bytes(_ dir: ManagedDirectory, walker: (String) -> Int64 = Self.walk) -> Int64 {
        let time = dir.marker.mtime.timeIntervalSince1970
        if let (bytes, at) = cached[dir.path], time <= at { return bytes }
        let bytes = walker(dir.path)
        if Paths.readMarker(at: dir.markerPath)?.mtime == dir.marker.mtime {
            ledger?.upsertPurpose(
                PurposeRecord(
                    project: dir.project, purpose: dir.purpose, path: dir.path,
                    createdAt: time, lastUsed: time, source: dir.marker.source, sizeBytes: bytes, sizeAt: time))
        }
        return bytes
    }

    static func shared(_ config: EyebuildConfig) -> [String: Int64] {
        [".cache": walk(config.rootPath + "/.cache"), ".pools": walk(config.poolsDir)]
    }
}
