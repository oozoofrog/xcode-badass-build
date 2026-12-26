import CryptoKit
import Darwin
import Foundation
import SQLite3

/// A hit only replaces the file-content hash. Path, mode and directory
/// enumeration remain the responsibility of the caller.
public final class StatCache: @unchecked Sendable {
    private let layout: CacheLayout
    private let lock = NSLock()
    private var databases: [dev_t: OpaquePointer] = [:]

    public init(layout: CacheLayout) { self.layout = layout }
    deinit { for db in databases.values { sqlite3_close(db) } }

    private func database(_ file: URL, device: dev_t) -> OpaquePointer? {
        if let db = databases[device] { return db }
        guard let uuid = try? file.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
            UUID(uuidString: uuid) != nil
        else { return nil }
        let path = layout.statDatabase(uuid)
        guard layout.safe(path), (try? layout.prepare(path.deletingLastPathComponent())) != nil else { return nil }
        var db: OpaquePointer?
        let schema = """
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS hashes(dev INTEGER, ino INTEGER, size INTEGER,
                mtime_ns INTEGER, ctime_ns INTEGER, sha BLOB, PRIMARY KEY(dev,ino));
            """
        guard
            sqlite3_open_v2(
                path.resolvingSymlinksInPath().path, &db,
                SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
            sqlite3_busy_timeout(db, 2000) == SQLITE_OK,
            sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK
        else {
            sqlite3_close(db)
            return nil
        }
        databases[device] = db
        return db
    }

    private func key(_ s: stat) -> [Int64] {
        func ns(_ t: timespec) -> Int64 { Int64(t.tv_sec) &* 1_000_000_000 &+ Int64(t.tv_nsec) }
        return [Int64(s.st_dev), Int64(bitPattern: s.st_ino), s.st_size, ns(s.st_mtimespec), ns(s.st_ctimespec)]
    }

    private func query(_ db: OpaquePointer, _ key: [Int64], _ data: Data? = nil) -> Data? {
        let sql =
            data == nil
            ? "SELECT sha FROM hashes WHERE dev=? AND ino=? AND size=? AND mtime_ns=? AND ctime_ns=?"
            : "INSERT OR REPLACE INTO hashes VALUES(?,?,?,?,?,?)"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        for (i, value) in key.enumerated() { sqlite3_bind_int64(statement, Int32(i + 1), value) }
        if let data {
            _ = data.withUnsafeBytes {
                sqlite3_bind_blob(statement, 6, $0.baseAddress, 32, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
        }
        guard sqlite3_step(statement) == SQLITE_ROW, sqlite3_column_bytes(statement, 0) == 32,
            let bytes = sqlite3_column_blob(statement, 0)
        else { return nil }
        return Data(bytes: bytes, count: 32)
    }

    public func hash(_ file: URL, read: () throws -> Data) rethrows -> Data {
        var before = stat()
        var after = stat()
        guard lstat(file.path, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
            let db = lock.withLock({ database(file, device: before.st_dev) })
        else {
            return Data(SHA256.hash(data: try read()))
        }
        let fields = key(before)
        if let hit = lock.withLock({ query(db, fields) }) { return hit }
        let digest = Data(SHA256.hash(data: try read()))
        if lstat(file.path, &after) == 0, fields == key(after) {
            _ = lock.withLock { query(db, fields, digest) }
        }
        return digest
    }
}
