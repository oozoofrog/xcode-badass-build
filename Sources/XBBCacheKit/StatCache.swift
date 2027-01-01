import CryptoKit
import Darwin
import Foundation
import SQLite3

/// A hit only replaces the file-content hash. Path, mode and directory
/// enumeration remain the responsibility of the caller.
public final class StatCache: @unchecked Sendable {
    private let layout: CacheLayout
    private let lock = NSLock()
    // Statements and their bindings never leave the lock. A warm build
    // can look up thousands of inputs on the same volume.
    private struct Database {
        let connection, lookup, insert: OpaquePointer
    }
    private var databases: [dev_t: Database] = [:]

    public init(layout: CacheLayout) { self.layout = layout }
    deinit {
        for db in databases.values {
            sqlite3_finalize(db.lookup)
            sqlite3_finalize(db.insert)
            sqlite3_close(db.connection)
        }
    }

    private func database(_ file: URL, device: dev_t) -> Database? {
        if let db = databases[device] { return db }
        guard let uuid = try? file.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
            UUID(uuidString: uuid) != nil
        else { return nil }
        let path = layout.statDatabase(uuid)
        guard layout.safe(path), (try? layout.prepare(path.deletingLastPathComponent())) != nil else { return nil }
        var db: OpaquePointer?
        var lookup: OpaquePointer?
        var insert: OpaquePointer?
        let query = "SELECT sha FROM hashes WHERE dev=? AND ino=? AND size=? AND mtime_ns=? AND ctime_ns=?"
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
            sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK,
            sqlite3_prepare_v2(db, query, -1, &lookup, nil) == SQLITE_OK,
            sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO hashes VALUES(?,?,?,?,?,?)", -1, &insert, nil) == SQLITE_OK,
            let db, let lookup, let insert
        else {
            sqlite3_finalize(lookup)
            sqlite3_finalize(insert)
            sqlite3_close(db)
            return nil
        }
        let handles = Database(connection: db, lookup: lookup, insert: insert)
        databases[device] = handles
        return handles
    }

    private func key(_ s: stat) -> [Int64] {
        func ns(_ t: timespec) -> Int64 { Int64(t.tv_sec) &* 1_000_000_000 &+ Int64(t.tv_nsec) }
        return [Int64(s.st_dev), Int64(bitPattern: s.st_ino), s.st_size, ns(s.st_mtimespec), ns(s.st_ctimespec)]
    }

    private func query(_ db: Database, _ key: [Int64], _ data: Data? = nil) -> Data? {
        let statement = data == nil ? db.lookup : db.insert
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (i, value) in key.enumerated() {
            guard sqlite3_bind_int64(statement, Int32(i + 1), value) == SQLITE_OK else { return nil }
        }
        if let data {
            let result = data.withUnsafeBytes {
                sqlite3_bind_blob(statement, 6, $0.baseAddress, 32, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            if result == SQLITE_OK { sqlite3_step(statement) }
            return nil
        }
        guard sqlite3_step(statement) == SQLITE_ROW, sqlite3_column_bytes(statement, 0) == 32,
            let bytes = sqlite3_column_blob(statement, 0)
        else { return nil }
        return Data(bytes: bytes, count: 32)
    }

    public func hash(_ file: URL, read: () throws -> Data) rethrows -> Data {
        var before = stat()
        guard lstat(file.path, &before) == 0 else { return Data(SHA256.hash(data: try read())) }
        return try hash(file, before: before, read: read)
    }

    /// The fingerprint walk has just called lstat on this exact path.
    package func hash(_ file: URL, before: stat, read: () throws -> Data) rethrows -> Data {
        var after = stat()
        guard before.st_mode & S_IFMT == S_IFREG,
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
