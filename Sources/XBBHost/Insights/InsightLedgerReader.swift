import Foundation
import SQLite3

/// Read-only SQLite reader over the eyebuild/xbb ledger.
///
/// Opens the database with `SQLITE_OPEN_READONLY` and bounded internal page cache so `insights`
/// streams aggregations directly from SQLite without materializing all `RunRecord` rows in memory
/// and without mutating legacy v1 ledgers.
final class InsightLedgerReader {
    private let db: OpaquePointer
    private typealias Statement = OpaquePointer

    private init(db: OpaquePointer) {
        self.db = db
    }

    deinit {
        sqlite3_close(db)
    }

    static func open(config: EyebuildConfig) -> InsightLedgerReader? {
        guard !Paths.isSymlink(config.stateDir), !Paths.isSymlink(config.sqlitePath) else {
            return nil
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: config.sqlitePath) else {
            return nil
        }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(config.sqlitePath, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        let reader = InsightLedgerReader(db: handle)
        _ = sqlite3_exec(handle, "PRAGMA busy_timeout=2000; PRAGMA cache_size=-2048; PRAGMA mmap_size=0;", nil, nil, nil)
        guard reader.tableExists("runs") else {
            return nil
        }
        return reader
    }

    // MARK: - Helpers

    private func tableExists(_ name: String) -> Bool {
        var found = false
        _ = try? step(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name=? LIMIT 1",
            [name]
        ) { _ in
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
                rc = sqlite3_bind_text(stmt, idx, v, Int32(v.utf8.count),
                                       unsafeBitCast(-1, to: sqlite3_destructor_type.self))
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

    func recentRuns(project: String?, purpose: String?, limit: Int) -> [RunRecord] {
        var sql = "SELECT id,\(Self.runColumns) FROM runs WHERE 1"
        var values: [Any?] = []
        if let project { sql += " AND project=?"; values.append(project) }
        if let purpose { sql += " AND purpose=?"; values.append(purpose) }
        values.append(max(0, limit))
        var rows = [RunRecord]()
        _ = try? step(sql + " ORDER BY started_at DESC,id DESC LIMIT ?", values) { s in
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
        guard tableExists("failures") else { return [] }
        var rows = [FailureRecord]()
        _ = try? step("SELECT fp,sample,n FROM failures WHERE run_id=? ORDER BY n DESC,fp", [id]) { s in
            rows.append(FailureRecord(
                runId: id,
                fingerprint: string(s, 0),
                sample: string(s, 1),
                count: Int(sqlite3_column_int64(s, 2))
            ))
        }
        return rows
    }

    func cachedPurposeSizes(projectFilter: String?) -> [String: Int64] {
        guard tableExists("purposes") else { return [:] }
        var sizes = [String: Int64]()
        let sql: String
        let values: [Any?]
        if let projectFilter {
            sql = "SELECT project, purpose, size_bytes FROM purposes WHERE project=? AND size_bytes IS NOT NULL AND size_bytes > 0"
            values = [projectFilter]
        } else {
            sql = "SELECT project, purpose, size_bytes FROM purposes WHERE size_bytes IS NOT NULL AND size_bytes > 0"
            values = []
        }
        _ = try? step(sql, values) { s in
            let project = string(s, 0)
            let purpose = string(s, 1)
            let bytes = sqlite3_column_int64(s, 2)
            if bytes > 0 {
                sizes["\(project)/\(purpose)"] = bytes
            }
        }
        return sizes
    }

    // MARK: - Streamed `insights` Queries

    struct ProjectStats {
        let project: String
        let runCount: Int
        let lockWaitTotal: Int
        let buildCount: Int
        let coldCount: Int
        let warmCount: Int
    }

    func projectStats(projectFilter: String?, since: Double, now: Double) -> [String: ProjectStats] {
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
        _ = try? step(sql, [since, now, projectFilter, projectFilter]) { s in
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

    func medianDuration(
        project: String,
        since: Double,
        now: Double,
        warm: Bool? = nil,
        signature: String? = nil,
        beforeCutoff: Double? = nil,
        atOrAfterCutoff: Double? = nil,
        count: Int
    ) -> Int? {
        guard count > 0 else { return nil }
        let offset = (count - 1) / 2
        let limit = count.isMultiple(of: 2) ? 2 : 1
        var sql = """
            SELECT duration_ms FROM runs
            WHERE started_at >= ? AND started_at <= ?
              AND project = ?
              AND kind NOT IN ('query', 'lock')
              AND duration_ms IS NOT NULL
            """
        var values: [Any?] = [since, now, project]
        if let warm {
            sql += warm ? " AND COALESCE(warm, 0) <> 0" : " AND COALESCE(warm, 0) = 0"
        }
        if let signature {
            sql += " AND sig = ?"
            values.append(signature)
        }
        if let beforeCutoff {
            sql += " AND started_at < ?"
            values.append(beforeCutoff)
        }
        if let atOrAfterCutoff {
            sql += " AND started_at >= ?"
            values.append(atOrAfterCutoff)
        }
        sql += " ORDER BY duration_ms LIMIT ? OFFSET ?"
        values.append(limit)
        values.append(offset)

        var valuesOut = [Int]()
        _ = try? step(sql, values) { s in
            valuesOut.append(Int(sqlite3_column_int64(s, 0)))
        }
        guard let a = valuesOut.first else { return nil }
        let b = valuesOut.count > 1 ? valuesOut[1] : a
        return a + (b - a) / 2
    }

    func lockWaitP95(project: String, since: Double, now: Double, runCount: Int) -> Int {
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
        _ = try? step(sql, [since, now, project, index]) { s in
            result = Int(sqlite3_column_int64(s, 0))
        }
        return result
    }

    func lockWaitByAgent(project: String, since: Double, now: Double) -> [String: Int] {
        var totals = [String: Int]()
        let sql = """
            SELECT COALESCE(agent, 'unknown'), SUM(COALESCE(lock_wait_ms, 0))
            FROM runs
            WHERE started_at >= ? AND started_at <= ?
              AND project = ?
            GROUP BY COALESCE(agent, 'unknown')
            """
        _ = try? step(sql, [since, now, project]) { s in
            totals[string(s, 0)] = Int(sqlite3_column_int64(s, 1))
        }
        return totals
    }

    struct ThrashHit {
        let project: String
        let fp: String
        let count: Int
        let spanMinutes: Int
        let purpose: String?
    }

    /// Streams qualifying thrash candidates ordered by `(project, fp_set, started_at DESC, id DESC)`
    /// using O(1) memory per stream (single active tracker).
    func thrashHits(projectFilter: String?, since: Double, now: Double) -> [ThrashHit] {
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
            hits.append(ThrashHit(project: proj, fp: fp, count: lockedCount, spanMinutes: minutes, purpose: front.purpose))
            resolved = true
            candidates.removeAll(keepingCapacity: true)
        }

        _ = try? step(sql, values) { s in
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

    struct RegressionCandidate {
        let project: String
        let signature: String
        let baselineCount: Int
        let currentCount: Int
    }

    func regressionCandidates(projectFilter: String?, since: Double, cutoff: Double, now: Double) -> [RegressionCandidate] {
        var candidates = [RegressionCandidate]()
        let sql = """
            SELECT project, sig,
              SUM(CASE WHEN started_at < ? THEN 1 ELSE 0 END) AS base_n,
              SUM(CASE WHEN started_at >= ? THEN 1 ELSE 0 END) AS curr_n
            FROM runs
            WHERE started_at >= ? AND started_at <= ?
              AND kind NOT IN ('query', 'lock')
              AND duration_ms IS NOT NULL
              AND sig IS NOT NULL AND sig <> ''
              AND (? IS NULL OR project = ?)
            GROUP BY project, sig
            HAVING base_n >= 3 AND curr_n >= 1
            """
        _ = try? step(sql, [cutoff, cutoff, since, now, projectFilter, projectFilter]) { s in
            candidates.append(RegressionCandidate(
                project: string(s, 0),
                signature: string(s, 1),
                baselineCount: Int(sqlite3_column_int64(s, 2)),
                currentCount: Int(sqlite3_column_int64(s, 3))
            ))
        }
        return candidates
    }

    struct WarningAndStepTotals {
        var codes = [String: Int]()
        var frequency = [String: Int]()
        var steps = [String: Int]()
    }

    func warningsAndSteps(projectFilter: String?, since: Double, now: Double) -> [String: WarningAndStepTotals] {
        var byProject = [String: WarningAndStepTotals]()
        let sql = """
            SELECT project, top_codes_json, slow_steps_json
            FROM runs
            WHERE started_at >= ? AND started_at <= ?
              AND (? IS NULL OR project = ?)
              AND (
                (top_codes_json IS NOT NULL AND top_codes_json <> '' AND top_codes_json <> '[]')
                OR (slow_steps_json IS NOT NULL AND slow_steps_json <> '' AND slow_steps_json <> '[]')
              )
            """
        let decoder = JSONDecoder()
        _ = try? step(sql, [since, now, projectFilter, projectFilter]) { s in
            autoreleasepool {
                let project = string(s, 0)
                let codesRaw = text(s, 1)
                let stepsRaw = text(s, 2)
                var totals = byProject[project] ?? WarningAndStepTotals()
                var changed = false

                if let codesRaw, !codesRaw.isEmpty, codesRaw != "[]",
                   let decoded = try? decoder.decode([WarningCodeCount].self, from: Data(codesRaw.utf8)),
                   !decoded.isEmpty {
                    var seen = Set<String>()
                    for entry in decoded {
                        totals.codes[entry.code, default: 0] += entry.count
                        if seen.insert(entry.code).inserted {
                            totals.frequency[entry.code, default: 0] += 1
                        }
                    }
                    changed = true
                }

                if let stepsRaw, !stepsRaw.isEmpty, stepsRaw != "[]",
                   let decoded = try? decoder.decode([SlowStepRecord].self, from: Data(stepsRaw.utf8)),
                   !decoded.isEmpty {
                    for step in decoded {
                        totals.steps[step.name, default: 0] += step.durationMs
                    }
                    changed = true
                }

                if changed {
                    byProject[project] = totals
                }
            }
        }
        return byProject
    }

    // MARK: - Additive `contention` Findings (`lock_events` / `xbb_leases`)

    func contentionFindings(now: Double) -> [InsightItem] {
        var items = [InsightItem]()

        if tableExists("lock_events") {
            var waiterCount = 0
            var waiterLocks = Set<String>()
            var earliestSince: Double?

            _ = try? step(
                "SELECT lock_name, pid, pid_start, since FROM lock_events WHERE state = 'waiting'"
            ) { s in
                let lockName = string(s, 0)
                let pid = sqlite3_column_int(s, 1)
                let pidStart = sqlite3_column_int64(s, 2)
                let since = sqlite3_column_double(s, 3)
                guard ProcessInspect.isProcessAlive(pid: pid, expectedStartTime: pidStart > 0 ? pidStart : nil) else {
                    return
                }
                waiterCount += 1
                waiterLocks.insert(lockName)
                if let current = earliestSince {
                    if since < current { earliestSince = since }
                } else {
                    earliestSince = since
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
        }

        if tableExists("xbb_leases") {
            var leaseCount = 0
            var totalJobs = 0
            var seats = Set<String>()

            _ = try? step("SELECT pid, pid_start, seat, jobs FROM xbb_leases") { s in
                let pid = sqlite3_column_int(s, 0)
                let pidStart = sqlite3_column_int64(s, 1)
                let seat = string(s, 2)
                let jobs = Int(sqlite3_column_int64(s, 3))
                guard ProcessInspect.isProcessAlive(pid: pid, expectedStartTime: pidStart > 0 ? pidStart : nil) else {
                    return
                }
                leaseCount += 1
                totalJobs += jobs
                seats.insert(seat)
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
        }

        return items
    }
}
