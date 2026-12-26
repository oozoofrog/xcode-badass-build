import Foundation
import SQLite3

/// Read-only SQLite reader over the eyebuild/xbb ledger.
///
/// Opens the database with `SQLITE_OPEN_READONLY`, validates `PRAGMA user_version` without
/// migrating, caps page cache (`cache_size = -2048`) with disk-backed temp sorting
/// (`temp_store = FILE`), wraps multi-statement historical reads in `BEGIN DEFERRED`, and
/// discards failed query results atomically.
final class InsightLedgerReader {
    private let db: OpaquePointer
    private let debug: Bool
    private typealias Statement = OpaquePointer

    private init(db: OpaquePointer, debug: Bool) {
        self.db = db
        self.debug = debug
    }

    deinit {
        sqlite3_close(db)
    }

    static func open(config: EyebuildConfig) -> InsightLedgerReader? {
        guard !Paths.isSymlink(config.stateDir), !Paths.isSymlink(config.sqlitePath) else {
            return nil
        }
        return open(path: config.sqlitePath, debug: config.debug)
    }

    static func open(path: String, debug: Bool) -> InsightLedgerReader? {
        guard !Paths.isSymlink(path) else {
            return nil
        }
        guard FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if debug {
                let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
                Self.log("open \(path): \(message)")
            }
            if let handle { sqlite3_close(handle) }
            return nil
        }
        let reader = InsightLedgerReader(db: handle, debug: debug)
        do {
            try reader.exec("PRAGMA busy_timeout=2000; PRAGMA cache_size=-2048; PRAGMA mmap_size=0; PRAGMA temp_store=FILE;")
            let version = try reader.readUserVersion()
            if version == 0 {
                return nil
            }
            guard version == 1 else {
                throw EyebuildError.message("unsupported ledger version \(version)")
            }
            guard try reader.tableExists("runs") else {
                return nil
            }
            return reader
        } catch {
            if debug { Self.log("\(error)") }
            return nil
        }
    }

    static func databasePath(of ledger: Ledger) -> String? {
        for child in Mirror(reflecting: ledger).children where child.label == "db" {
            if let db = child.value as? OpaquePointer,
               let cPath = sqlite3_db_filename(db, "main") {
                let path = String(cString: cPath)
                return path.isEmpty ? nil : path
            }
        }
        return nil
    }

    // MARK: - Error Handling & Transactions

    private static func log(_ message: String) {
        FileHandle.standardError.write(Data("eyebuild: ledger: \(message)\n".utf8))
    }

    private func exec(_ sql: String) throws {
        var errmsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errmsg)
        if let errmsg {
            let msg = String(cString: errmsg)
            sqlite3_free(errmsg)
            if rc != SQLITE_OK {
                throw EyebuildError.message(msg)
            }
        } else if rc != SQLITE_OK {
            throw EyebuildError.message(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func bestEffort<T>(_ work: () throws -> T) -> T? {
        do {
            return try work()
        } catch {
            if debug { Self.log("\(error)") }
            return nil
        }
    }

    /// Runs multiple historical reads inside a single `BEGIN DEFERRED` snapshot.
    /// Ends with `ROLLBACK` before callers perform filesystem walks or live PID checks.
    func withReadSnapshot<T>(_ work: () throws -> T) -> T? {
        bestEffort {
            try exec("BEGIN DEFERRED")
            defer { _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
            return try work()
        }
    }

    private func readUserVersion() throws -> Int32 {
        var version: Int32 = 0
        try step("PRAGMA user_version") { s in
            version = sqlite3_column_int(s, 0)
        }
        return version
    }

    func tableExists(_ name: String) throws -> Bool {
        var found = false
        try step("SELECT 1 FROM sqlite_master WHERE type='table' AND name=? LIMIT 1", [name]) { _ in
            found = true
        }
        return found
    }

    private func step(_ sql: String, _ values: [Any?] = [], row: (Statement) -> Void) throws {
        var raw: Statement?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &raw, nil)
        guard prepRC == SQLITE_OK, let stmt = raw else {
            throw EyebuildError.message(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        for (offset, value) in values.enumerated() {
            let idx = Int32(offset + 1)
            let rc: Int32
            switch value {
            case nil:
                rc = sqlite3_bind_null(stmt, idx)
            case let v as String:
                rc = sqlite3_bind_text(
                    stmt,
                    idx,
                    v,
                    Int32(v.utf8.count),
                    unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                )
            case let v as Int64:
                rc = sqlite3_bind_int64(stmt, idx, v)
            case let v as Int:
                rc = sqlite3_bind_int64(stmt, idx, Int64(v))
            case let v as Int32:
                rc = sqlite3_bind_int(stmt, idx, v)
            case let v as Double:
                rc = sqlite3_bind_double(stmt, idx, v)
            default:
                throw EyebuildError.message("invalid bind value")
            }
            guard rc == SQLITE_OK else {
                throw EyebuildError.message(String(cString: sqlite3_errmsg(db)))
            }
        }

        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return }
            guard rc == SQLITE_ROW else {
                throw EyebuildError.message(String(cString: sqlite3_errmsg(db)))
            }
            row(stmt)
        }
    }

    private func text(_ s: Statement, _ i: Int32) -> String? {
        guard let bytes = sqlite3_column_text(s, i) else { return nil }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(s, i))), as: UTF8.self)
    }

    private func string(_ s: Statement, _ i: Int32) -> String { text(s, i) ?? "" }

    private func number(_ s: Statement, _ i: Int32) -> Int64? {
        sqlite3_column_type(s, i) == SQLITE_NULL ? nil : sqlite3_column_int64(s, i)
    }

    private func optionalDouble(_ s: Statement, _ i: Int32) -> Double? {
        sqlite3_column_type(s, i) == SQLITE_NULL ? nil : sqlite3_column_double(s, i)
    }

    private func array<T: Decodable>(_ s: Statement, _ i: Int32) -> [T] {
        guard let raw = text(s, i), !raw.isEmpty, raw != "[]" else { return [] }
        return (try? JSONDecoder().decode([T].self, from: Data(raw.utf8))) ?? []
    }

    private static let runColumns = """
        parent_id,kind,project,purpose,label,sig,argv_summary,cwd,agent,session,pid,pid_start,
        git_head,git_branch,git_dirty,warm,started_at,lock_wait_ms,duration_ms,exit_code,signal,
        warnings,errors,top_codes_json,fp_set,free_gb_before,free_gb_after,log_path,env_hash,pools_json,slow_steps_json
        """

    // MARK: - Bounded Readers (`last` / `history`)

    func lastRunWithFailures(project: String, purpose: String?) -> (run: RunRecord?, failures: [FailureRecord]) {
        withReadSnapshot {
            guard let run = try recentRunsThrowing(project: project, purpose: purpose, limit: 1).first else {
                return (nil, [])
            }
            let failures = try failuresForRunThrowing(id: run.id)
            return (run, failures)
        } ?? (nil, [])
    }

    func recentRuns(project: String?, purpose: String?, limit: Int) -> [RunRecord] {
        bestEffort { try recentRunsThrowing(project: project, purpose: purpose, limit: limit) } ?? []
    }

    func recentRunsThrowing(project: String?, purpose: String?, limit: Int) throws -> [RunRecord] {
        var sql = "SELECT id,\(Self.runColumns) FROM runs WHERE 1"
        var values: [Any?] = []
        if let project { sql += " AND project=?"; values.append(project) }
        if let purpose { sql += " AND purpose=?"; values.append(purpose) }
        values.append(max(0, limit))
        var rows = [RunRecord]()
        try step(sql + " ORDER BY started_at DESC,id DESC LIMIT ?", values) { s in
            rows.append(RunRecord(
                id: sqlite3_column_int64(s, 0),
                parentId: number(s, 1),
                kind: RunKind(rawValue: string(s, 2)) ?? .run,
                project: string(s, 3),
                purpose: text(s, 4),
                label: text(s, 5),
                signature: string(s, 6),
                argvSummary: string(s, 7),
                cwd: string(s, 8),
                agent: text(s, 9),
                session: text(s, 10),
                pid: sqlite3_column_int(s, 11),
                pidStart: sqlite3_column_int64(s, 12),
                gitHead: text(s, 13),
                gitBranch: text(s, 14),
                gitDirty: number(s, 15).map { $0 != 0 },
                warm: sqlite3_column_int(s, 16) != 0,
                startedAt: sqlite3_column_double(s, 17),
                lockWaitMs: Int(sqlite3_column_int64(s, 18)),
                durationMs: number(s, 19).map(Int.init),
                exitCode: number(s, 20).flatMap(Int32.init(exactly:)),
                signal: number(s, 21).flatMap(Int32.init(exactly:)),
                warnings: Int(sqlite3_column_int64(s, 22)),
                errors: Int(sqlite3_column_int64(s, 23)),
                topWarningCodes: array(s, 24),
                fingerprintSet: text(s, 25),
                freeGBBefore: number(s, 26).map(Int.init),
                freeGBAfter: number(s, 27).map(Int.init),
                logPath: text(s, 28),
                envHash: text(s, 29),
                poolsUsed: array(s, 30),
                slowSteps: array(s, 31)
            ))
        }
        return rows
    }

    func failuresForRun(id: Int64) -> [FailureRecord] {
        bestEffort { try failuresForRunThrowing(id: id) } ?? []
    }

    func failuresForRunThrowing(id: Int64) throws -> [FailureRecord] {
        guard try tableExists("failures") else { return [] }
        var rows = [FailureRecord]()
        try step("SELECT fp,sample,n FROM failures WHERE run_id=? ORDER BY n DESC,fp", [id]) { s in
            rows.append(FailureRecord(
                runId: id,
                fingerprint: string(s, 0),
                sample: string(s, 1),
                count: Int(sqlite3_column_int64(s, 2))
            ))
        }
        return rows
    }

    // MARK: - Cached Purpose Sizes

    struct CachedPurposeSize {
        let path: String
        let sizeBytes: Int64
        let sizeAt: Double?
    }

    func cachedPurposeSizes(projectFilter: String?) -> [String: CachedPurposeSize] {
        bestEffort { try cachedPurposeSizesThrowing(projectFilter: projectFilter) } ?? [:]
    }

    func cachedPurposeSizesThrowing(projectFilter: String?) throws -> [String: CachedPurposeSize] {
        guard try tableExists("purposes") else { return [:] }
        var sizes = [String: CachedPurposeSize]()
        let sql: String
        let values: [Any?]
        if let projectFilter {
            sql = "SELECT project, purpose, path, size_bytes, size_at FROM purposes WHERE project=? AND size_bytes IS NOT NULL AND size_bytes > 0"
            values = [projectFilter]
        } else {
            sql = "SELECT project, purpose, path, size_bytes, size_at FROM purposes WHERE size_bytes IS NOT NULL AND size_bytes > 0"
            values = []
        }
        try step(sql, values) { s in
            let project = string(s, 0)
            let purpose = string(s, 1)
            let path = string(s, 2)
            let bytes = sqlite3_column_int64(s, 3)
            let sizeAt = optionalDouble(s, 4)
            if bytes > 0 {
                sizes["\(project)/\(purpose)"] = CachedPurposeSize(path: path, sizeBytes: bytes, sizeAt: sizeAt)
            }
        }
        return sizes
    }

    // MARK: - Bounded Insertion Helper

    /// Inserts `item` into `buffer` keeping it sorted ascending by `precedes` and bounded to `limit`.
    static func insertBounded<T>(_ item: T, into buffer: inout [T], limit: Int?, precedes: (T, T) -> Bool) {
        if let limit {
            guard limit > 0 else { return }
            if buffer.count == limit, let last = buffer.last, !precedes(item, last) {
                return
            }
            var idx = buffer.count
            while idx > 0 && precedes(item, buffer[idx - 1]) {
                idx -= 1
            }
            buffer.insert(item, at: idx)
            if buffer.count > limit {
                buffer.removeLast()
            }
        } else {
            buffer.append(item)
        }
    }

    // MARK: - Streamed / SQL-Aggregated `insights` Queries

    struct ProjectStats {
        let project: String
        let runCount: Int
        let lockWaitTotal: Int
        let buildCount: Int
        let coldCount: Int
        let warmCount: Int
    }

    struct ThrashHit {
        let project: String
        let fp: String
        let count: Int
        let spanMinutes: Int
        let purpose: String?

        var evidence: String { "\(count)× in \(spanMinutes)m, fp=\(fp)" }
    }

    struct RegressionHit {
        let project: String
        let signature: String
        let baselineCount: Int
        let baselineMedian: Int
        let currentCount: Int
        let currentMedian: Int

        var evidence: String { "median \(baselineMedian)ms → \(currentMedian)ms (n=\(baselineCount)/\(currentCount))" }
    }

    struct TopEntry {
        let name: String
        let total: Int
    }

    struct HistoricalSnapshot {
        let projectStats: [String: ProjectStats]
        let coldMedians: [String: Int]
        let warmMedians: [String: Int]
        let lockWaitP95: [String: Int]
        let topLockWaitAgents: [String: [TopEntry]]
        let thrashByProject: [String: [ThrashHit]]
        let regressionsByProject: [String: [RegressionHit]]
        let topWarningsByProject: [String: [TopEntry]]
        let topStepsByProject: [String: [TopEntry]]
        let cachedSizes: [String: CachedPurposeSize]
        let liveWaiterCandidates: [(lockName: String, pid: Int32, pidStart: Int64, since: Double)]
        let liveLeaseCandidates: [(pid: Int32, pidStart: Int64, seat: String, jobs: Int)]
    }

    func readHistoricalSnapshot(
        projectFilter: String?,
        since: Double,
        cutoff: Double,
        now: Double,
        includeCachedSizes: Bool,
        maxFindings: Int? = nil,
        onAfterCountsBeforeMedians: (() -> Void)? = nil
    ) -> HistoricalSnapshot? {
        withReadSnapshot {
            let stats = try projectStatsThrowing(projectFilter: projectFilter, since: since, now: now)
            onAfterCountsBeforeMedians?()

            var coldMedians = [String: Int]()
            var warmMedians = [String: Int]()
            var p95ByProject = [String: Int]()
            var topAgents = [String: [TopEntry]]()

            for (project, s) in stats {
                if s.coldCount > 0, let m = try medianDurationThrowing(project: project, since: since, now: now, warm: false, count: s.coldCount) {
                    coldMedians[project] = m
                }
                if s.warmCount > 0, let m = try medianDurationThrowing(project: project, since: since, now: now, warm: true, count: s.warmCount) {
                    warmMedians[project] = m
                }
                if s.runCount > 0 {
                    let p95 = try lockWaitP95Throwing(project: project, since: since, now: now, runCount: s.runCount)
                    p95ByProject[project] = p95
                    if s.lockWaitTotal > 30_000 || p95 > 15_000 {
                        topAgents[project] = try topLockWaitAgentsThrowing(project: project, since: since, now: now)
                    }
                }
            }

            var thrashByProject = [String: [ThrashHit]]()
            for hit in try thrashHitsThrowing(projectFilter: projectFilter, since: since, now: now, maxFindings: maxFindings) {
                thrashByProject[hit.project, default: []].append(hit)
            }

            var regressionsByProject = [String: [RegressionHit]]()
            for hit in try regressionHitsThrowing(projectFilter: projectFilter, since: since, cutoff: cutoff, now: now, maxFindings: maxFindings) {
                regressionsByProject[hit.project, default: []].append(hit)
            }

            let topWarnings = try topRecurringWarningsThrowing(projectFilter: projectFilter, since: since, now: now)
            let topSteps = try topSlowStepsThrowing(projectFilter: projectFilter, since: since, now: now)
            let cachedSizes = includeCachedSizes ? (try cachedPurposeSizesThrowing(projectFilter: projectFilter)) : [:]
            let waiterCandidates = try waiterCandidatesThrowing()
            let leaseCandidates = try leaseCandidatesThrowing()

            return HistoricalSnapshot(
                projectStats: stats,
                coldMedians: coldMedians,
                warmMedians: warmMedians,
                lockWaitP95: p95ByProject,
                topLockWaitAgents: topAgents,
                thrashByProject: thrashByProject,
                regressionsByProject: regressionsByProject,
                topWarningsByProject: topWarnings,
                topStepsByProject: topSteps,
                cachedSizes: cachedSizes,
                liveWaiterCandidates: waiterCandidates,
                liveLeaseCandidates: leaseCandidates
            )
        }
    }

    func projectStatsThrowing(projectFilter: String?, since: Double, now: Double) throws -> [String: ProjectStats] {
        var stats = [String: ProjectStats]()
        let sql = """
            SELECT project,
              COUNT(*),
              SUM(COALESCE(lock_wait_ms, 0)),
              SUM(CASE WHEN kind NOT IN ('query', 'lock') AND duration_ms IS NOT NULL THEN 1 ELSE 0 END),
              SUM(CASE WHEN kind NOT IN ('query', 'lock') AND duration_ms IS NOT NULL AND COALESCE(warm, 0) = 0 THEN 1 ELSE 0 END),
              SUM(CASE WHEN kind NOT IN ('query', 'lock') AND duration_ms IS NOT NULL AND COALESCE(warm, 0) <> 0 THEN 1 ELSE 0 END)
            FROM runs
            WHERE started_at >= ? AND started_at <= ?
              AND (? IS NULL OR project = ?)
            GROUP BY project
            """
        try step(sql, [since, now, projectFilter, projectFilter]) { s in
            let project = string(s, 0)
            stats[project] = ProjectStats(
                project: project,
                runCount: Int(sqlite3_column_int64(s, 1)),
                lockWaitTotal: Int(sqlite3_column_int64(s, 2)),
                buildCount: Int(sqlite3_column_int64(s, 3)),
                coldCount: Int(sqlite3_column_int64(s, 4)),
                warmCount: Int(sqlite3_column_int64(s, 5))
            )
        }
        return stats
    }

    func medianDurationThrowing(
        project: String,
        since: Double,
        now: Double,
        warm: Bool,
        count: Int
    ) throws -> Int? {
        guard count > 0 else { return nil }
        let offset = (count - 1) / 2
        let limit = count.isMultiple(of: 2) ? 2 : 1
        let warmClause = warm ? "AND COALESCE(warm, 0) <> 0" : "AND COALESCE(warm, 0) = 0"
        let sql = """
            SELECT duration_ms FROM runs
            WHERE started_at >= ? AND started_at <= ?
              AND project = ?
              AND kind NOT IN ('query', 'lock')
              AND duration_ms IS NOT NULL
              \(warmClause)
            ORDER BY duration_ms
            LIMIT ? OFFSET ?
            """
        var valuesOut = [Int]()
        try step(sql, [since, now, project, limit, offset]) { s in
            valuesOut.append(Int(sqlite3_column_int64(s, 0)))
        }
        guard let a = valuesOut.first else { return nil }
        let b = valuesOut.count > 1 ? valuesOut[1] : a
        return a + (b - a) / 2
    }

    func lockWaitP95Throwing(project: String, since: Double, now: Double, runCount: Int) throws -> Int {
        guard runCount > 0 else { return 0 }
        let index = runCount - 1 - runCount / 20
        var result = 0
        let sql = """
            SELECT COALESCE(lock_wait_ms, 0) FROM runs
            WHERE started_at >= ? AND started_at <= ?
              AND project = ?
            ORDER BY COALESCE(lock_wait_ms, 0)
            LIMIT 1 OFFSET ?
            """
        try step(sql, [since, now, project, index]) { s in
            result = Int(sqlite3_column_int64(s, 0))
        }
        return result
    }

    /// Selects only the top 3 agents by summed lock wait directly in SQLite (`temp_store=FILE`),
    /// preserving exact `eyebuild` tie order (`total_wait DESC, agent ASC`).
    func topLockWaitAgentsThrowing(project: String, since: Double, now: Double) throws -> [TopEntry] {
        var entries = [TopEntry]()
        let sql = """
            WITH agent_totals AS (
              SELECT
                COALESCE(agent, 'unknown') AS agent_name,
                SUM(COALESCE(lock_wait_ms, 0)) AS total_wait
              FROM runs
              WHERE started_at >= ? AND started_at <= ?
                AND project = ?
              GROUP BY COALESCE(agent, 'unknown')
            )
            SELECT agent_name, total_wait
            FROM (
              SELECT
                agent_name,
                total_wait,
                ROW_NUMBER() OVER (ORDER BY total_wait DESC, agent_name ASC) AS rn
              FROM agent_totals
            )
            WHERE rn <= 3
            ORDER BY rn
            """
        try step(sql, [since, now, project]) { s in
            entries.append(TopEntry(name: string(s, 0), total: Int(sqlite3_column_int64(s, 1))))
        }
        return entries
    }

    /// Streams qualifying thrash candidates ordered by `(project, fp_set, started_at DESC, id DESC)`
    /// using O(1) active tracker memory. When `maxFindings` is set (text mode), retains only the
    /// top `maxFindings` hits matching the final sort order. Discards incomplete hits if `step` throws.
    func thrashHitsThrowing(
        projectFilter: String?,
        since: Double,
        now: Double,
        maxFindings: Int? = nil
    ) throws -> [ThrashHit] {
        let sql = """
            SELECT r.project, r.fp_set, r.started_at, r.purpose
            FROM runs r
            INNER JOIN (
              SELECT project, fp_set
              FROM runs
              WHERE started_at >= ? AND started_at <= ?
                AND COALESCE(exit_code, 0) <> 0
                AND fp_set IS NOT NULL AND fp_set <> ''
                AND (? IS NULL OR project = ?)
              GROUP BY project, fp_set
              HAVING COUNT(*) >= 3
            ) c ON r.project = c.project AND r.fp_set = c.fp_set
            WHERE r.started_at >= ? AND r.started_at <= ?
              AND COALESCE(r.exit_code, 0) <> 0
              AND r.fp_set IS NOT NULL AND r.fp_set <> ''
              AND (? IS NULL OR r.project = ?)
            ORDER BY r.project, r.fp_set, r.started_at DESC, r.id DESC
            """
        let values: [Any?] = [since, now, projectFilter, projectFilter, since, now, projectFilter, projectFilter]

        var hits = [ThrashHit]()
        var currentProject: String?
        var currentFP: String?
        var candidates = [(startedAt: Double, purpose: String?)]()
        var lockedCount = 0
        var lockedOldest = 0.0
        var resolved = false

        func flush() {
            guard !resolved, lockedCount >= 3, let proj = currentProject, let fp = currentFP,
                  let front = candidates.first else {
                return
            }
            let minutes = Int((front.startedAt - lockedOldest) / 60)
            let hit = ThrashHit(project: proj, fp: fp, count: lockedCount, spanMinutes: minutes, purpose: front.purpose)
            Self.insertBounded(hit, into: &hits, limit: maxFindings) { lhs, rhs in
                (lhs.project, lhs.evidence) < (rhs.project, rhs.evidence)
            }
            resolved = true
            candidates.removeAll(keepingCapacity: true)
        }

        try step(sql, values) { s in
            let proj = string(s, 0)
            let fp = string(s, 1)
            let t = sqlite3_column_double(s, 2)
            let purpose = text(s, 3)

            if currentProject != proj || currentFP != fp {
                flush()
                currentProject = proj
                currentFP = fp
                candidates.removeAll(keepingCapacity: true)
                lockedCount = 0
                lockedOldest = 0
                resolved = false
            }

            guard !resolved else { return }

            if lockedCount >= 3 {
                let front = candidates[0]
                if front.startedAt - t <= 1800 {
                    lockedCount += 1
                    lockedOldest = t
                } else {
                    flush()
                }
                return
            }

            while let first = candidates.first, first.startedAt - t > 1800 {
                candidates.removeFirst()
            }
            candidates.append((t, purpose))
            if candidates.count >= 3 {
                let front = candidates[0]
                candidates = [front]
                lockedCount = 3
                lockedOldest = t
            }
        }
        flush()
        return hits
    }

    /// Computes all per-signature baseline and current medians in a single window-function pass
    /// and returns only regressions exceeding 1.3× baseline (bounded to `maxFindings` for text mode).
    func regressionHitsThrowing(
        projectFilter: String?,
        since: Double,
        cutoff: Double,
        now: Double,
        maxFindings: Int? = nil
    ) throws -> [RegressionHit] {
        let sql = """
            WITH ranked AS (
              SELECT
                project,
                sig,
                CASE WHEN started_at < ? THEN 0 ELSE 1 END AS bucket,
                duration_ms,
                ROW_NUMBER() OVER (
                  PARTITION BY project, sig, CASE WHEN started_at < ? THEN 0 ELSE 1 END
                  ORDER BY duration_ms ASC
                ) AS rn,
                COUNT(*) OVER (
                  PARTITION BY project, sig, CASE WHEN started_at < ? THEN 0 ELSE 1 END
                ) AS cnt
              FROM runs
              WHERE started_at >= ? AND started_at <= ?
                AND kind NOT IN ('query', 'lock')
                AND duration_ms IS NOT NULL
                AND sig IS NOT NULL AND sig <> ''
                AND (? IS NULL OR project = ?)
            ),
            medians AS (
              SELECT
                project,
                sig,
                bucket,
                cnt,
                MIN(duration_ms) AS lo,
                MAX(duration_ms) AS hi
              FROM ranked
              WHERE rn IN ((cnt + 1) / 2, (cnt + 2) / 2)
              GROUP BY project, sig, bucket, cnt
            )
            SELECT
              b.project,
              b.sig,
              b.cnt,
              b.lo + (b.hi - b.lo) / 2,
              c.cnt,
              c.lo + (c.hi - c.lo) / 2
            FROM medians b
            INNER JOIN medians c ON b.project = c.project AND b.sig = c.sig
            WHERE b.bucket = 0 AND c.bucket = 1
              AND b.cnt >= 3 AND c.cnt >= 1
              AND CAST((c.lo + (c.hi - c.lo) / 2) AS REAL) > CAST((b.lo + (b.hi - b.lo) / 2) AS REAL) * 1.3
            ORDER BY b.project, b.sig
            """
        var hits = [RegressionHit]()
        try step(sql, [cutoff, cutoff, cutoff, since, now, projectFilter, projectFilter]) { s in
            let hit = RegressionHit(
                project: string(s, 0),
                signature: string(s, 1),
                baselineCount: Int(sqlite3_column_int64(s, 2)),
                baselineMedian: Int(sqlite3_column_int64(s, 3)),
                currentCount: Int(sqlite3_column_int64(s, 4)),
                currentMedian: Int(sqlite3_column_int64(s, 5))
            )
            Self.insertBounded(hit, into: &hits, limit: maxFindings) { lhs, rhs in
                (lhs.project, lhs.evidence) < (rhs.project, rhs.evidence)
            }
        }
        return hits
    }

    /// Aggregates recurring warning codes directly in SQLite (`json_each`, disk-backed `temp_store=FILE`)
    /// with strict lazy `CASE` object and field type guards so malformed JSON or primitive arrays never
    /// abort the snapshot. Returns only the top 3 per project.
    func topRecurringWarningsThrowing(
        projectFilter: String?,
        since: Double,
        now: Double
    ) throws -> [String: [TopEntry]] {
        let sql = """
            WITH parsed_codes AS (
              SELECT
                r.project AS project,
                r.id AS run_id,
                CASE WHEN j.type = 'object' THEN
                  CASE WHEN json_type(j.value, '$.code') = 'text' THEN
                    CASE WHEN json_type(j.value, '$.count') = 'integer' THEN
                      json_extract(j.value, '$.code')
                    END
                  END
                END AS code,
                CASE WHEN j.type = 'object' THEN
                  CASE WHEN json_type(j.value, '$.code') = 'text' THEN
                    CASE WHEN json_type(j.value, '$.count') = 'integer' THEN
                      json_extract(j.value, '$.count')
                    END
                  END
                END AS cnt
              FROM runs r, json_each(
                CASE
                  WHEN json_valid(r.top_codes_json) = 1 AND json_type(r.top_codes_json) = 'array'
                  THEN r.top_codes_json
                  ELSE '[]'
                END
              ) j
              WHERE r.started_at >= ? AND r.started_at <= ?
                AND (? IS NULL OR r.project = ?)
                AND r.top_codes_json IS NOT NULL
                AND r.top_codes_json <> ''
                AND r.top_codes_json <> '[]'
            ),
            run_codes AS (
              SELECT project, run_id, code, SUM(cnt) AS run_total
              FROM parsed_codes
              WHERE code IS NOT NULL AND cnt IS NOT NULL AND cnt >= 0
              GROUP BY project, run_id, code
            ),
            code_totals AS (
              SELECT
                project,
                code,
                SUM(run_total) AS total_count,
                COUNT(*) AS run_freq
              FROM run_codes
              GROUP BY project, code
              HAVING run_freq > 1
            )
            SELECT project, code, total_count
            FROM (
              SELECT
                project, code, total_count,
                ROW_NUMBER() OVER (
                  PARTITION BY project
                  ORDER BY total_count DESC, code ASC
                ) AS rn
              FROM code_totals
            )
            WHERE rn <= 3
            ORDER BY project, rn
            """
        var result = [String: [TopEntry]]()
        try step(sql, [since, now, projectFilter, projectFilter]) { s in
            let project = string(s, 0)
            result[project, default: []].append(TopEntry(name: string(s, 1), total: Int(sqlite3_column_int64(s, 2))))
        }
        return result
    }

    /// Aggregates slow build phases directly in SQLite (`json_each`, disk-backed `temp_store=FILE`)
    /// with strict lazy `CASE` object and field type guards so malformed JSON or primitive arrays never
    /// abort the snapshot. Returns only the top 3 per project.
    func topSlowStepsThrowing(
        projectFilter: String?,
        since: Double,
        now: Double
    ) throws -> [String: [TopEntry]] {
        let sql = """
            WITH parsed_steps AS (
              SELECT
                r.project AS project,
                CASE WHEN j.type = 'object' THEN
                  CASE WHEN json_type(j.value, '$.name') = 'text' THEN
                    CASE WHEN json_type(j.value, '$.durationMs') = 'integer' THEN
                      json_extract(j.value, '$.name')
                    END
                  END
                END AS step_name,
                CASE WHEN j.type = 'object' THEN
                  CASE WHEN json_type(j.value, '$.name') = 'text' THEN
                    CASE WHEN json_type(j.value, '$.durationMs') = 'integer' THEN
                      json_extract(j.value, '$.durationMs')
                    END
                  END
                END AS duration_ms
              FROM runs r, json_each(
                CASE
                  WHEN json_valid(r.slow_steps_json) = 1 AND json_type(r.slow_steps_json) = 'array'
                  THEN r.slow_steps_json
                  ELSE '[]'
                END
              ) j
              WHERE r.started_at >= ? AND r.started_at <= ?
                AND (? IS NULL OR r.project = ?)
                AND r.slow_steps_json IS NOT NULL
                AND r.slow_steps_json <> ''
                AND r.slow_steps_json <> '[]'
            ),
            step_totals AS (
              SELECT
                project,
                step_name,
                SUM(duration_ms) AS total_ms
              FROM parsed_steps
              WHERE step_name IS NOT NULL AND duration_ms IS NOT NULL AND duration_ms >= 0
              GROUP BY project, step_name
            )
            SELECT project, step_name, total_ms
            FROM (
              SELECT
                project,
                step_name,
                total_ms,
                ROW_NUMBER() OVER (
                  PARTITION BY project
                  ORDER BY total_ms DESC, step_name ASC
                ) AS rn
              FROM step_totals
            )
            WHERE rn <= 3
            ORDER BY project, rn
            """
        var result = [String: [TopEntry]]()
        try step(sql, [since, now, projectFilter, projectFilter]) { s in
            let project = string(s, 0)
            result[project, default: []].append(TopEntry(name: string(s, 1), total: Int(sqlite3_column_int64(s, 2))))
        }
        return result
    }

    // MARK: - Additive `contention` Candidates (verified outside the SQLite snapshot)

    private func waiterCandidatesThrowing() throws -> [(lockName: String, pid: Int32, pidStart: Int64, since: Double)] {
        guard try tableExists("lock_events") else { return [] }
        var rows = [(lockName: String, pid: Int32, pidStart: Int64, since: Double)]()
        try step("SELECT lock_name, pid, pid_start, since FROM lock_events WHERE state = 'waiting'") { s in
            rows.append((
                lockName: string(s, 0),
                pid: sqlite3_column_int(s, 1),
                pidStart: sqlite3_column_int64(s, 2),
                since: sqlite3_column_double(s, 3)
            ))
        }
        return rows
    }

    private func leaseCandidatesThrowing() throws -> [(pid: Int32, pidStart: Int64, seat: String, jobs: Int)] {
        guard try tableExists("xbb_leases") else { return [] }
        var rows = [(pid: Int32, pidStart: Int64, seat: String, jobs: Int)]()
        try step("SELECT pid, pid_start, seat, jobs FROM xbb_leases WHERE jobs > 0") { s in
            rows.append((
                pid: sqlite3_column_int(s, 0),
                pidStart: sqlite3_column_int64(s, 1),
                seat: string(s, 2),
                jobs: Int(sqlite3_column_int64(s, 3))
            ))
        }
        return rows
    }

    /// Evaluates contention findings outside any SQLite transaction.
    /// Requires positive `pid` and positive `pid_start` so reused PIDs never trigger false alerts,
    /// and excludes `0`-job leases (sessions/queries) from concurrent-build warnings.
    static func contentionFindings(
        waiters: [(lockName: String, pid: Int32, pidStart: Int64, since: Double)],
        leases: [(pid: Int32, pidStart: Int64, seat: String, jobs: Int)],
        now: Double
    ) -> [InsightItem] {
        var items = [InsightItem]()

        var waiterCount = 0
        var waiterLocks = Set<String>()
        var earliestSince: Double?
        for w in waiters {
            guard w.pid > 0, w.pidStart > 0,
                  ProcessInspect.isProcessAlive(pid: w.pid, expectedStartTime: w.pidStart) else {
                continue
            }
            waiterCount += 1
            waiterLocks.insert(w.lockName)
            if let current = earliestSince {
                if w.since < current { earliestSince = w.since }
            } else {
                earliestSince = w.since
            }
        }
        if waiterCount > 0 {
            let lockList = waiterLocks.sorted().joined(separator: ", ")
            let maxWait = max(0, Int(now - (earliestSince ?? now)))
            items.append(InsightItem(
                category: "contention",
                severity: .warn,
                project: nil,
                summary: "Active lock contention",
                evidence: "\(waiterCount) waiting on \(lockList), max wait \(maxWait)s",
                action: "eyebuild lock status"
            ))
        }

        var leaseCount = 0
        var totalJobs = 0
        var seats = Set<String>()
        for l in leases {
            guard l.jobs > 0, l.pid > 0, l.pidStart > 0,
                  ProcessInspect.isProcessAlive(pid: l.pid, expectedStartTime: l.pidStart) else {
                continue
            }
            leaseCount += 1
            totalJobs += l.jobs
            seats.insert(l.seat)
        }
        if leaseCount >= 2 {
            let seatList = seats.sorted().joined(separator: ", ")
            items.append(InsightItem(
                category: "contention",
                severity: .warn,
                project: nil,
                summary: "Concurrent active leases",
                evidence: "\(leaseCount) leases (\(totalJobs) jobs) across \(seatList)",
                action: "eyebuild status"
            ))
        }

        return items
    }
}
