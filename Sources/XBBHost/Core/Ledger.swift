import Foundation
import SQLite3

/// Each connection serializes complete operations, including transactions and
/// last_insert_rowid. Other processes and Ledger instances coordinate via WAL.
public final class Ledger: @unchecked Sendable {
    private let db: OpaquePointer
    private let mutex = NSLock()
    private let debug: Bool
    private typealias Statement = OpaquePointer

    private init(db: OpaquePointer, debug: Bool) {
        self.db = db
        self.debug = debug
    }

    deinit { sqlite3_close(db) }

    public var databasePath: String? {
        mutex.withLock {
            guard let path = sqlite3_db_filename(db, "main"), path.pointee != 0 else { return nil }
            return String(cString: path)
        }
    }

    public static func openBestEffort(config: EyebuildConfig) -> Ledger? {
        do {
            _ = try Paths.requireRoot(config)
            guard !Paths.isSymlink(config.stateDir), !Paths.isSymlink(config.sqlitePath) else {
                throw EyebuildError.unsafeOperation("symlink in ledger path")
            }
            try FileManager.default.createDirectory(atPath: config.stateDir, withIntermediateDirectories: true)
            var handle: OpaquePointer?
            let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
            guard sqlite3_open_v2(config.sqlitePath, &handle, flags, nil) == SQLITE_OK, let handle else {
                let message = String(cString: sqlite3_errmsg(handle))
                sqlite3_close(handle)
                throw EyebuildError.message(message)
            }
            let ledger = Ledger(db: handle, debug: config.debug)
            try ledger.migrate()
            return ledger
        } catch {
            if config.debug { log(error) }
            return nil
        }
    }

    private static func log(_ error: Error) {
        FileHandle.standardError.write(Data("eyebuild: ledger: \(error)\n".utf8))
    }

    private func bestEffort<T>(_ work: () throws -> T) -> T? {
        mutex.lock()
        defer { mutex.unlock() }
        do { return try work() }
        catch {
            if debug { Self.log(error) }
            return nil
        }
    }

    private func check(_ code: Int32) throws {
        if code != SQLITE_OK { throw EyebuildError.message(String(cString: sqlite3_errmsg(db))) }
    }

    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }

    private func transaction(_ work: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try work()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func migrate() throws {
        try execute("PRAGMA busy_timeout=2000")
        let mode = try query("PRAGMA journal_mode=WAL") { string($0, 0) }
        guard mode.first == "wal", sqlite3_db_readonly(db, "main") == 0 else {
            throw EyebuildError.message("writable WAL unavailable")
        }
        try execute("PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON")
        try transaction {
            let version = try query("PRAGMA user_version") { sqlite3_column_int($0, 0) }.first
            guard version == 0 || version == 1 else { throw EyebuildError.message("unsupported ledger version") }
            try execute("""
                CREATE TABLE IF NOT EXISTS xbb_leases(
                  pid INTEGER PRIMARY KEY, pid_start INTEGER NOT NULL, seat TEXT NOT NULL,
                  kind TEXT NOT NULL, jobs INTEGER NOT NULL);
                CREATE TABLE IF NOT EXISTS xbb_sessions(
                  pid INTEGER PRIMARY KEY REFERENCES xbb_leases(pid) ON DELETE CASCADE,
                  destination TEXT NOT NULL);
                """)
            if version == 1 { return }
            try execute("""
                CREATE TABLE runs(
                  id INTEGER PRIMARY KEY AUTOINCREMENT, parent_id INTEGER, kind TEXT NOT NULL,
                  project TEXT NOT NULL, purpose TEXT, label TEXT, sig TEXT, argv_summary TEXT,
                  cwd TEXT, agent TEXT, session TEXT, pid INTEGER, pid_start INTEGER,
                  git_head TEXT, git_branch TEXT, git_dirty INTEGER, warm INTEGER,
                  started_at REAL NOT NULL, lock_wait_ms INTEGER, duration_ms INTEGER,
                  exit_code INTEGER, signal INTEGER, warnings INTEGER, errors INTEGER,
                  top_codes_json TEXT, fp_set TEXT, free_gb_before INTEGER, free_gb_after INTEGER,
                  log_path TEXT, env_hash TEXT, pools_json TEXT, slow_steps_json TEXT);
                CREATE INDEX runs_started ON runs(project, started_at);
                CREATE INDEX runs_fp ON runs(project, fp_set);
                CREATE TABLE failures(run_id INTEGER REFERENCES runs(id) ON DELETE CASCADE,
                  fp TEXT, sample TEXT, n INTEGER, PRIMARY KEY(run_id,fp));
                CREATE TABLE purposes(project TEXT, purpose TEXT, path TEXT, created_at REAL,
                  last_used REAL, source TEXT, size_bytes INTEGER, size_at REAL, PRIMARY KEY(project,purpose));
                CREATE TABLE lock_events(lock_name TEXT, pid INTEGER, pid_start INTEGER, state TEXT,
                  run_id INTEGER, label TEXT, since REAL, PRIMARY KEY(lock_name,pid));
                CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);
                PRAGMA user_version=1;
                """)
        }
    }

    @discardableResult
    private func query<T>(_ sql: String, _ values: [Any?] = [], row: (Statement) -> T) throws -> [T] {
        var raw: Statement?
        try check(sqlite3_prepare_v2(db, sql, -1, &raw, nil))
        guard let stmt = raw else { throw EyebuildError.message("empty statement") }
        defer { sqlite3_finalize(stmt) }
        for (offset, value) in values.enumerated() {
            let i = Int32(offset + 1)
            switch value {
            case nil: try check(sqlite3_bind_null(stmt, i))
            case let v as String:
                try check(sqlite3_bind_text(stmt, i, v, Int32(v.utf8.count),
                                            unsafeBitCast(-1, to: sqlite3_destructor_type.self)))
            case let v as Int64: try check(sqlite3_bind_int64(stmt, i, v))
            case let v as Int: try check(sqlite3_bind_int64(stmt, i, Int64(v)))
            case let v as Int32: try check(sqlite3_bind_int(stmt, i, v))
            case let v as Bool: try check(sqlite3_bind_int(stmt, i, v ? 1 : 0))
            case let v as Double: try check(sqlite3_bind_double(stmt, i, v))
            default: throw EyebuildError.message("invalid ledger value")
            }
        }
        var results = [T]()
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return results }
            guard rc == SQLITE_ROW else { try check(rc); return results }
            results.append(row(stmt))
        }
    }

    private func write(_ sql: String, _ values: [Any?]) throws {
        try query(sql, values) { _ in () }
    }

    private func text(_ s: Statement, _ i: Int32) -> String? {
        guard let bytes = sqlite3_column_text(s, i) else { return nil }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(s, i))), as: UTF8.self)
    }

    private func string(_ s: Statement, _ i: Int32) -> String { text(s, i) ?? "" }

    private func number(_ s: Statement, _ i: Int32) -> Int64? {
        sqlite3_column_type(s, i) == SQLITE_NULL ? nil : sqlite3_column_int64(s, i)
    }

    private func array<T: Decodable>(_ s: Statement, _ i: Int32) -> [T] {
        (try? JSONDecoder().decode([T].self, from: Data(string(s, i).utf8))) ?? []
    }

    private static let columns = """
        parent_id,kind,project,purpose,label,sig,argv_summary,cwd,agent,session,pid,pid_start,
        git_head,git_branch,git_dirty,warm,started_at,lock_wait_ms,duration_ms,exit_code,signal,
        warnings,errors,top_codes_json,fp_set,free_gb_before,free_gb_after,log_path,env_hash,pools_json,slow_steps_json
        """

    public func recordRunStart(_ r: RunRecord) -> Int64? {
        bestEffort {
            let values: [Any?] = [
                r.parentId, r.kind.rawValue, r.project, r.purpose, r.label, r.signature, r.argvSummary,
                r.cwd, r.agent, r.session, r.pid, r.pidStart, r.gitHead, r.gitBranch, r.gitDirty,
                r.warm, r.startedAt, r.lockWaitMs, r.durationMs, r.exitCode, r.signal, r.warnings,
                r.errors, CompactJSON.encode(r.topWarningCodes), r.fingerprintSet, r.freeGBBefore,
                r.freeGBAfter, r.logPath, r.envHash, CompactJSON.encode(r.poolsUsed), CompactJSON.encode(r.slowSteps)
            ]
            let placeholders = Array(repeating: "?", count: values.count).joined(separator: ",")
            try write("INSERT INTO runs(\(Self.columns)) VALUES(\(placeholders))", values)
            return sqlite3_last_insert_rowid(db)
        }
    }

    public func updateRunLogPath(id: Int64, logPath: String) {
        _ = bestEffort {
            try write("UPDATE runs SET log_path=? WHERE id=?", [logPath, id])
        }
    }

    public func recordRunFinish(id: Int64, durationMs: Int, exitCode: Int32, signal: Int32?,
                                summary: ScanSummary, freeGBAfter: Int?, logPath: String?, git: GitContext?) {
        _ = bestEffort {
            try transaction {
                try write("""
                    UPDATE runs SET duration_ms=?,exit_code=?,signal=?,warnings=?,errors=?,top_codes_json=?,
                    fp_set=?,slow_steps_json=?,free_gb_after=?,log_path=COALESCE(?,log_path),
                    git_head=COALESCE(?,git_head),git_branch=COALESCE(?,git_branch),
                    git_dirty=COALESCE(?,git_dirty) WHERE id=?
                    """, [durationMs, exitCode, signal, summary.warnings, summary.errors,
                          CompactJSON.encode(summary.topWarningCodes), summary.fingerprintSet,
                          CompactJSON.encode(summary.slowSteps), freeGBAfter, logPath,
                          git?.head, git?.branch, git?.dirty, id])
                try write("DELETE FROM failures WHERE run_id=?", [id])
                for f in summary.failures {
                    try write("""
                        INSERT INTO failures VALUES(?,?,?,?)
                        ON CONFLICT(run_id,fp) DO UPDATE SET n=n+excluded.n
                        """, [id, f.fingerprint, f.sample, f.count])
                }
            }
        }
    }

    public func recentRuns(project: String?, purpose: String?, limit: Int, sinceTimestamp: Double? = nil) -> [RunRecord] {
        var sql = "SELECT id,\(Self.columns) FROM runs WHERE 1"
        var values: [Any?] = []
        if let project { sql += " AND project=?"; values.append(project) }
        if let purpose { sql += " AND purpose=?"; values.append(purpose) }
        if let sinceTimestamp { sql += " AND started_at>=?"; values.append(sinceTimestamp) }
        values.append(max(0, limit))
        return bestEffort {
            try query(sql + " ORDER BY started_at DESC,id DESC LIMIT ?", values) { s in
                RunRecord(id: sqlite3_column_int64(s, 0), parentId: number(s, 1),
                          kind: RunKind(rawValue: string(s, 2)) ?? .run, project: string(s, 3),
                          purpose: text(s, 4), label: text(s, 5), signature: string(s, 6),
                          argvSummary: string(s, 7), cwd: string(s, 8), agent: text(s, 9),
                          session: text(s, 10), pid: sqlite3_column_int(s, 11), pidStart: sqlite3_column_int64(s, 12),
                          gitHead: text(s, 13), gitBranch: text(s, 14), gitDirty: number(s, 15).map { $0 != 0 },
                          warm: sqlite3_column_int(s, 16) != 0, startedAt: sqlite3_column_double(s, 17),
                          lockWaitMs: Int(sqlite3_column_int64(s, 18)), durationMs: number(s, 19).map(Int.init),
                          exitCode: number(s, 20).flatMap(Int32.init(exactly:)), signal: number(s, 21).flatMap(Int32.init(exactly:)),
                          warnings: Int(sqlite3_column_int64(s, 22)), errors: Int(sqlite3_column_int64(s, 23)),
                          topWarningCodes: array(s, 24), fingerprintSet: text(s, 25),
                          freeGBBefore: number(s, 26).map(Int.init), freeGBAfter: number(s, 27).map(Int.init),
                          logPath: text(s, 28), envHash: text(s, 29), poolsUsed: array(s, 30), slowSteps: array(s, 31))
            }
        } ?? []
    }

    public func failuresForRun(id: Int64) -> [FailureRecord] {
        bestEffort {
            try query("SELECT fp,sample,n FROM failures WHERE run_id=? ORDER BY n DESC,fp", [id]) {
                FailureRecord(runId: id, fingerprint: string($0, 0), sample: string($0, 1),
                              count: Int(sqlite3_column_int64($0, 2)))
            }
        } ?? []
    }

    public func upsertPurpose(_ r: PurposeRecord) {
        _ = bestEffort {
            try write("""
                INSERT INTO purposes VALUES(?,?,?,?,?,?,?,?)
                ON CONFLICT(project,purpose) DO UPDATE SET path=excluded.path,
                last_used=max(last_used,excluded.last_used),source=COALESCE(excluded.source,source),
                size_bytes=COALESCE(excluded.size_bytes,size_bytes),size_at=COALESCE(excluded.size_at,size_at)
                """, [r.project,r.purpose,r.path,r.createdAt,r.lastUsed,r.source,r.sizeBytes,r.sizeAt])
        }
    }

    public func deletePurpose(project: String, purpose: String) {
        _ = bestEffort { try write("DELETE FROM purposes WHERE project=? AND purpose=?", [project,purpose]) }
    }

    public func purposeLastUsed(project: String, purpose: String) -> Double? {
        bestEffort {
            try query("SELECT last_used FROM purposes WHERE project=? AND purpose=?", [project,purpose]) {
                sqlite3_column_double($0, 0)
            }
        }?.first
    }

    public func getMeta(_ key: String) -> String? {
        bestEffort { try query("SELECT value FROM meta WHERE key=?", [key]) { string($0, 0) } }?.first
    }

    public func setMeta(_ key: String, value: String) {
        _ = bestEffort { try write("INSERT OR REPLACE INTO meta VALUES(?,?)", [key,value]) }
    }

    public func recordLockEvent(_ event: LockEventRecord) {
        _ = bestEffort {
            try write("INSERT OR REPLACE INTO lock_events VALUES(?,?,?,?,?,?,?)",
                      [event.lockName,event.pid,event.pidStart,event.state,event.runId,event.label,event.since])
        }
    }

    public func removeLockEvent(lockName: String, pid: Int32) {
        _ = bestEffort { try write("DELETE FROM lock_events WHERE lock_name=? AND pid=?", [lockName,pid]) }
    }

    public func activeLockEvents(lockName: String, isAlive: (Int32, Int64) -> Bool) -> [LockEventRecord] {
        let events = bestEffort {
            try query("SELECT pid,pid_start,state,run_id,label,since FROM lock_events WHERE lock_name=? ORDER BY since", [lockName]) {
                LockEventRecord(lockName: lockName, pid: sqlite3_column_int($0, 0), pidStart: sqlite3_column_int64($0, 1),
                                state: string($0, 2), runId: number($0, 3), label: string($0, 4), since: sqlite3_column_double($0, 5))
            }
        } ?? []
        return events.filter { event in
            if isAlive(event.pid, event.pidStart) { return true }
            _ = bestEffort {
                try write("DELETE FROM lock_events WHERE lock_name=? AND pid=? AND pid_start=?",
                          [lockName,event.pid,event.pidStart])
            }
            return false
        }
    }

    func register(_ lease: ManagedLease) {
        _ = bestEffort {
            try transaction {
                try write("INSERT OR REPLACE INTO xbb_leases(pid,pid_start,seat,kind,jobs) VALUES(?,?,?,?,?)",
                          [lease.pid, lease.pidStart, lease.seat, lease.kind.rawValue, lease.jobs])
                if lease.kind == .session {
                    try write("INSERT INTO xbb_sessions(pid,destination) VALUES(?,?)", [lease.pid, lease.destination ?? ""])
                }
            }
        }
    }

    func unregister(pid: Int32, start: Int64) {
        _ = bestEffort { try write("DELETE FROM xbb_leases WHERE pid=? AND pid_start=?", [pid, start]) }
    }

    func liveLeases() -> [ManagedLease] {
        let leases = bestEffort {
            try query("""
                SELECT l.pid,l.pid_start,l.seat,l.kind,l.jobs,s.destination
                FROM xbb_leases l LEFT JOIN xbb_sessions s ON s.pid=l.pid ORDER BY l.pid
                """) {
                ManagedLease(pid: sqlite3_column_int($0, 0), pidStart: sqlite3_column_int64($0, 1),
                             seat: string($0, 2), kind: RunKind(rawValue: string($0, 3)) ?? .run,
                             jobs: Int(sqlite3_column_int($0, 4)), destination: text($0, 5))
            }
        } ?? []
        return leases.filter {
            if ProcessInspect.isProcessAlive(pid: $0.pid, expectedStartTime: $0.pidStart) { return true }
            unregister(pid: $0.pid, start: $0.pidStart)
            return false
        }
    }

    func removeLockEvents(pid: Int32) {
        _ = bestEffort { try write("DELETE FROM lock_events WHERE pid=?", [pid]) }
    }

    public func detectThrash(project: String, fingerprintSet: String, windowSeconds: Double = 1800,
                             minOccurrences: Int = 3, now: Double = Date().timeIntervalSince1970) -> ThrashAlert? {
        alerts(project: project, fp: fingerprintSet, window: windowSeconds, minimum: minOccurrences, now: now).first
    }

    public func recentThrashAlerts(windowSeconds: Double = 3600, minOccurrences: Int = 3,
                                   now: Double = Date().timeIntervalSince1970) -> [ThrashAlert] {
        alerts(project: nil, fp: nil, window: windowSeconds, minimum: minOccurrences, now: now)
    }

    private func alerts(project: String?, fp: String?, window: Double, minimum: Int, now: Double) -> [ThrashAlert] {
        bestEffort {
            try query("""
                WITH recent AS (
                  SELECT project,fp_set,id,started_at,
                    row_number() OVER (PARTITION BY project,fp_set ORDER BY started_at DESC,id DESC) AS pos,
                    count(*) OVER (PARTITION BY project,fp_set) AS n,
                    min(started_at) OVER (PARTITION BY project,fp_set) AS earliest
                  FROM runs WHERE started_at BETWEEN ? AND ? AND exit_code<>0 AND fp_set<>''
                    AND (? IS NULL OR project=?) AND (? IS NULL OR fp_set=?)
                )
                SELECT project,fp_set,n,CAST((started_at-earliest)/60 AS INTEGER),id,
                  (SELECT sample FROM failures WHERE run_id=recent.id ORDER BY n DESC,fp LIMIT 1)
                FROM recent WHERE pos=1 AND n>=? ORDER BY started_at DESC,id DESC
                """, [now-window,now,project,project,fp,fp,minimum]) {
                ThrashAlert(project: string($0, 0), fingerprintSet: string($0, 1),
                            occurrences: Int(sqlite3_column_int64($0, 2)), spanMinutes: Int(sqlite3_column_int64($0, 3)),
                            sample: string($0, 5), lastRunId: sqlite3_column_int64($0, 4))
            }
        } ?? []
    }

    public func pruneOldRuns(olderThanDays: Int = 30) {
        let cutoff = Date().timeIntervalSince1970 - Double(max(0, olderThanDays)) * 86400
        _ = bestEffort { try write("DELETE FROM runs WHERE started_at<?", [cutoff]) }
    }
}
