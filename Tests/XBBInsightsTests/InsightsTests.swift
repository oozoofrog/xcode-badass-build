import Darwin
import Foundation
import SQLite3
@testable import XBBHost
import XCTest

final class InsightsTests: XCTestCase {
    private let fm = FileManager.default
    private var sandbox = ""
    private var config: EyebuildConfig!
    private let now = Date()

    override func setUpWithError() throws {
        sandbox = fm.temporaryDirectory.appendingPathComponent(".xbb-insights-tests-" + UUID().uuidString).path
        config = EyebuildConfig(environment: ["EYEBUILD_ROOT": sandbox + "/root", "EYEBUILD_MIN_FREE_GB": "0"])
        try mkdir(config.rootPath)
    }

    override func tearDownWithError() throws {
        if !sandbox.isEmpty {
            try? fm.removeItem(atPath: sandbox)
        }
    }

    private func mkdir(_ path: String) throws {
        try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    private func write(_ text: String, _ path: String) throws {
        try text.write(toFile: path, atomically: false, encoding: .utf8)
    }

    private func ledger() throws -> Ledger {
        try XCTUnwrap(Ledger.openBestEffort(config: config))
    }

    private func record(_ age: Double = 0, project: String = "Demo", purpose: String = "dev") -> RunRecord {
        RunRecord(
            kind: .swift,
            project: project,
            purpose: purpose,
            signature: "build",
            argvSummary: "swift build",
            cwd: sandbox,
            agent: "codex",
            pid: 42,
            pidStart: 123,
            startedAt: now.timeIntervalSince1970 - age,
            envHash: "abc",
            poolsUsed: ["go"]
        )
    }

    private func managed(_ name: String, project: String = "Demo") throws -> ManagedDirectory {
        let created = try Paths.ensurePurposeDirectory(
            config: config,
            projectOverride: project,
            purpose: name,
            cwd: sandbox
        )
        let dirs = try Paths.managedDirectories(config: config, projectFilter: project)
        return try XCTUnwrap(dirs.first { $0.path == Paths.realpathOrStandardized(created.path) || $0.key == "\(project)/\(name)" })
    }

    private func verifyView(_ text: String, _ json: String, limit: Int) throws {
        XCTAssertFalse(text.isEmpty)
        XCTAssertLessThanOrEqual(text.split(separator: "\n").count, limit)
        XCTAssertFalse(json.contains("\n"))
        XCTAssertNotEqual(json, "{}")
        _ = try JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
    }

    private func captureStdout(_ body: () -> Int32) throws -> (exitCode: Int32, stdout: String) {
        let pipe = Pipe()
        fflush(stdout)
        let savedStdout = dup(STDOUT_FILENO)
        guard savedStdout >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        dup2(pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        let code = body()
        fflush(stdout)
        dup2(savedStdout, STDOUT_FILENO)
        close(savedStdout)
        try pipe.fileHandleForWriting.close()
        let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
        try pipe.fileHandleForReading.close()
        var text = String(decoding: data, as: UTF8.self)
        if text.hasSuffix("\n") { text.removeLast() }
        return (code, text)
    }

    private func runExternal(_ executable: String, args: [String], env: [String: String], cwd: String) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.environment = env
        proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        var outText = String(decoding: outData, as: UTF8.self)
        if outText.hasSuffix("\n") { outText.removeLast() }
        var errText = String(decoding: errData, as: UTF8.self)
        if errText.hasSuffix("\n") { errText.removeLast() }
        return (proc.terminationStatus, outText, errText)
    }

    private func physicalFootprintBytes() throws -> UInt64 {
        var info = rusage_info_v6()
        let rc = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rusagePtr in
                proc_pid_rusage(getpid(), RUSAGE_INFO_V6, rusagePtr)
            }
        }
        guard rc == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return info.ri_phys_footprint
    }

    // MARK: - Ported from eyebuild LedgerAndAgenticTests.swift:294-338

    func testRankedInsightsAndViews() throws {
        let l = try ledger()
        let log = sandbox + "/build.log"
        try write(String(repeating: "old\n", count: 10000) + "one\n\ntwo\n", log)
        for i in 0..<6 {
            var r = record(i < 3 ? Double(i * 60) : Double(i * 86400 + 1))
            r.lockWaitMs = 6000
            r.warm = i >= 3
            r.durationMs = i < 3 ? 200 : 100
            r.exitCode = i < 3 ? 1 : 0
            r.fingerprintSet = i < 3 ? "same" : nil
            r.topWarningCodes = [WarningCodeCount(code: "W1", count: 1)]
            r.slowSteps = [SlowStepRecord(name: "Link", durationMs: 90)]
            r.logPath = log
            XCTAssertNotNil(l.recordRunStart(r))
        }
        for name in ["a", "b", "c", "d"] { _ = try managed(name) }
        let dirs = try Paths.managedDirectories(config: config)
        let items = AgenticViews.computeInsights(
            config: config,
            ledger: l,
            projectFilter: "Demo",
            days: 14,
            managedDirs: dirs,
            dirSizes: [dirs[0].path: 1073741824],
            now: now.timeIntervalSince1970
        )
        XCTAssertEqual(items.first?.severity, .fail)
        XCTAssertEqual(Set(items.map(\.category)), ["thrash", "cold_cache", "lock_contention", "duration_regression", "warnings", "slow_steps"])
        XCTAssertTrue(items.allSatisfy { $0.action.contains("eyebuild ") && !$0.evidence.isEmpty })
        XCTAssertTrue(items.contains { $0.evidence.contains("1.00GB") })
        try verifyView(AgenticViews.formatInsights(items, json: false), AgenticViews.formatInsights(items, json: true), limit: 15)
        let runs = l.recentRuns(project: "Demo", purpose: nil, limit: 10)
        try verifyView(AgenticViews.formatHistory(runs: runs, json: false), AgenticViews.formatHistory(runs: runs, json: true), limit: 6)
        let failures = Array(repeating: FailureRecord(fingerprint: "bad", sample: "a\nb", count: 2), count: 2)
        func last(_ mode: LastViewMode, _ json: Bool = false) -> String {
            AgenticViews.formatLast(run: runs.first, failures: failures, mode: mode, logLines: 3, json: json)
        }
        for mode in [LastViewMode.summary, .errors, .warnings, .log] {
            try verifyView(last(mode), last(mode, true), limit: 12)
        }
        XCTAssertEqual(last(.errors), "4× [bad] a b")
        XCTAssertEqual(last(.log), "one\n\ntwo")
        XCTAssertTrue(last(.warnings).contains("W1"))
        try fm.removeItem(atPath: log)
        XCTAssertTrue(last(.log).contains("unavailable"))
    }

    // MARK: - Two-Segment Ring Log & Legacy Single-File Fallback

    func testRingLogTailCrossesRotationBoundaryAndLegacyFallback() throws {
        let logDir = sandbox + "/logs"
        // maxBytes = 1024 -> 512 bytes per segment (.0 / .1).
        let writer = try XCTUnwrap(RollingLogWriter(directory: logDir, runId: 77, maxBytes: 1024))
        // Write enough data to rotate multiple times and split a line + UTF-8 char across boundary.
        var allLines = [String]()
        var payload = ""
        for i in 1...80 {
            let line = String(format: "line-%03d-abcdef-가나다라", i)
            allLines.append(line)
            payload += line + "\n"
        }
        writer.write(Data(payload.utf8))
        writer.close()

        // Confirm both segments exist and rotation actually occurred.
        XCTAssertTrue(fm.fileExists(atPath: writer.path + ".0"))
        XCTAssertTrue(fm.fileExists(atPath: writer.path + ".1"))

        // Read enough lines to cross the rotation boundary (512 bytes fits ~16 lines).
        let tailCross = RingLogReader.tail(writer.path, count: 25)
        let expectedCross = allLines.suffix(25).joined(separator: "\n")
        XCTAssertEqual(tailCross, expectedCross)

        // Small tail strictly within newer segment.
        XCTAssertEqual(RingLogReader.tail(writer.path, count: 3), allLines.suffix(3).joined(separator: "\n"))

        // Zero-line tail on readable log returns empty string.
        XCTAssertEqual(RingLogReader.tail(writer.path, count: 0), "")

        // Explicit mid-line + multi-byte UTF-8 boundary split across .0 (older) and .1 (newer).
        let splitBase = logDir + "/88.log"
        let koreanBytes = Array("boundary-한글-end\n".utf8)
        let splitPoint = 11 // inside multi-byte UTF-8 character '한' (bytes 9..11)
        let olderData = Data("older-1\nolder-2\n".utf8) + Data(koreanBytes[..<splitPoint])
        let newerData = Data(koreanBytes[splitPoint...]) + Data("newer-last\n".utf8)
        try olderData.write(to: URL(fileURLWithPath: splitBase + ".0"))
        try newerData.write(to: URL(fileURLWithPath: splitBase + ".1"))
        if fm.fileExists(atPath: splitBase) { try fm.removeItem(atPath: splitBase) }
        try fm.createSymbolicLink(atPath: splitBase, withDestinationPath: "88.log.1")
        XCTAssertEqual(
            RingLogReader.tail(splitBase, count: 3),
            "older-2\nboundary-한글-end\nnewer-last"
        )

        // Empty newer segment immediately after rotation falls back seamlessly to older segment.
        try Data().write(to: URL(fileURLWithPath: splitBase + ".1"))
        let emptyNewerTail = RingLogReader.tail(splitBase, count: 2)
        XCTAssertTrue(emptyNewerTail.contains("older-2"))

        // Single-segment ring log (no older sibling yet).
        let singleRing = try XCTUnwrap(RollingLogWriter(directory: sandbox + "/single-ring", runId: 9, maxBytes: 4096))
        singleRing.write(Data("alpha\nbeta\ngamma\n".utf8))
        singleRing.close()
        XCTAssertEqual(RingLogReader.tail(singleRing.path, count: 2), "beta\ngamma")

        // Legacy single plain .log file fallback.
        let legacyLog = sandbox + "/legacy.log"
        try write("legacy-1\nlegacy-2\nlegacy-3\nlegacy-4\n", legacyLog)
        XCTAssertEqual(RingLogReader.tail(legacyLog, count: 2), "legacy-3\nlegacy-4")

        // End-to-end `last --log N` command against ring log path.
        let l = try ledger()
        var r = record(0, project: "Demo", purpose: "ring")
        r.logPath = writer.path
        XCTAssertNotNil(l.recordRunStart(r))
        let result = try captureStdout {
            CommandRunner.run(
                arguments: ["-p", "Demo", "last", "ring", "--log", "25"],
                environment: ["EYEBUILD_ROOT": config.rootPath],
                cwd: sandbox
            )
        }
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout, expectedCross)

        // Missing log returns "log unavailable".
        try fm.removeItem(atPath: legacyLog)
        XCTAssertEqual(RingLogReader.tail(legacyLog, count: 5), "log unavailable")
    }

    // MARK: - Cached `purposes.size_bytes`

    func testCachedPurposeSizesAvoidWalkAndFallbackWhenZeroOrMissing() throws {
        let dirCached = try managed("cached")
        let dirZero = try managed("zero")
        let dirMissing = try managed("missing")
        var walked = [String]()
        let resolved = AgenticViews.resolveDirectorySizes(
            dirs: [dirCached, dirZero, dirMissing],
            cachedSizes: [dirCached.key: 512_000, dirZero.key: 0]
        ) { path in
            walked.append(path)
            return 123_456
        }
        XCTAssertEqual(resolved[dirCached.key], 512_000)
        XCTAssertEqual(resolved[dirZero.key], 123_456)
        XCTAssertEqual(resolved[dirMissing.key], 123_456)
        XCTAssertEqual(Set(walked), Set([dirZero.path, dirMissing.path]))

        // Verify InsightCommands reads cached `purposes.size_bytes` directly from SQLite.
        let l = try ledger()
        let giB: Int64 = 1_073_741_824
        for name in ["p1", "p2", "p3", "p4"] {
            let d = try managed(name)
            l.upsertPurpose(PurposeRecord(
                project: "Demo",
                purpose: name,
                path: d.path,
                createdAt: now.timeIntervalSince1970,
                lastUsed: now.timeIntervalSince1970,
                source: sandbox,
                sizeBytes: name == "p1" ? giB : 0,
                sizeAt: now.timeIntervalSince1970
            ))
        }
        let out = try captureStdout {
            CommandRunner.run(
                arguments: ["-p", "Demo", "insights", "--json"],
                environment: ["EYEBUILD_ROOT": config.rootPath],
                cwd: sandbox
            )
        }
        XCTAssertEqual(out.exitCode, 0)
        let items = try JSONDecoder().decode([InsightItem].self, from: Data(out.stdout.utf8))
        let cold = try XCTUnwrap(items.first { $0.category == "cold_cache" })
        XCTAssertTrue(cold.evidence.contains("1.00GB"), "Expected cached 1.00GB in \(cold.evidence)")
    }

    // MARK: - Additive `contention` Findings

    func testAdditiveContentionFindingsFromLockEventsAndLeases() throws {
        let l = try ledger()

        // Spawn two real short-lived processes so ProcessInspect.isProcessAlive succeeds.
        func spawnSleeper() throws -> (Process, Int64) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sleep")
            p.arguments = ["30"]
            try p.run()
            let start = ProcessInspect.processStartTime(pid: p.processIdentifier) ?? 0
            return (p, start)
        }
        let (p1, s1) = try spawnSleeper()
        let (p2, s2) = try spawnSleeper()
        defer {
            p1.terminate(); p2.terminate()
            p1.waitUntilExit(); p2.waitUntilExit()
        }

        // Insert active waiter + stale dead waiter in lock_events.
        l.recordLockEvent(LockEventRecord(
            lockName: "seat-cydeck.lock",
            pid: p1.processIdentifier,
            pidStart: s1,
            state: "waiting",
            runId: nil,
            label: "eyebuild swift a",
            since: now.timeIntervalSince1970 - 42
        ))
        l.recordLockEvent(LockEventRecord(
            lockName: "global-build.lock",
            pid: 999_999,
            pidStart: 1,
            state: "waiting",
            runId: nil,
            label: "dead",
            since: now.timeIntervalSince1970 - 999
        ))

        // Insert 2 live leases + 1 dead lease in xbb_leases.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(config.sqlitePath, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let insertSQL = """
            INSERT INTO xbb_leases(pid, pid_start, seat, kind, jobs) VALUES
              (\(p1.processIdentifier), \(s1), 'cydeck', 'swift', 4),
              (\(p2.processIdentifier), \(s2), 'gesturehub', 'xcodebuild', 6),
              (999998, 1, 'deadseat', 'swift', 8);
            """
        XCTAssertEqual(sqlite3_exec(db, insertSQL, nil, nil, nil), SQLITE_OK)

        let items = AgenticViews.computeInsights(
            config: config,
            ledger: l,
            projectFilter: nil,
            days: 14,
            managedDirs: [],
            dirSizes: [:],
            now: now.timeIntervalSince1970
        )
        let contention = items.filter { $0.category == "contention" }
        XCTAssertEqual(contention.count, 2)
        XCTAssertTrue(contention.contains { $0.summary == "Active lock contention" && $0.evidence.contains("1 waiting on seat-cydeck.lock") })
        XCTAssertTrue(contention.contains { $0.summary == "Concurrent active leases" && $0.evidence.contains("2 leases (10 jobs) across cydeck, gesturehub") })
        XCTAssertTrue(contention.allSatisfy { $0.severity == .warn })
    }

    // MARK: - Parity Against Installed `/Users/oozoofrog/.local/bin/eyebuild`

    func testParityAgainstInstalledEyebuild() throws {
        let eyebuildBin = "/Users/oozoofrog/.local/bin/eyebuild"
        try XCTSkipUnless(fm.isExecutableFile(atPath: eyebuildBin), "installed eyebuild not available")

        let l = try ledger()
        let log = sandbox + "/parity.log"
        try write(String(repeating: "prefix\n", count: 500) + "alpha\nbeta\ngamma\n", log)

        let baseNow = Date().timeIntervalSince1970
        // Seed well away from window boundaries so subprocess timing never flips a bucket.
        let ages: [Double] = [600, 900, 1200, 4 * 86400, 5 * 86400, 6 * 86400]
        for (i, age) in ages.enumerated() {
            var r = RunRecord(
                kind: .swift,
                project: "Demo",
                purpose: "dev",
                signature: "swift build",
                argvSummary: "swift build",
                cwd: sandbox,
                agent: i < 3 ? "codex" : "claude",
                pid: 42,
                pidStart: 123,
                gitHead: "abcdef1234",
                gitBranch: "main",
                gitDirty: false,
                warm: i >= 3,
                startedAt: baseNow - age,
                lockWaitMs: 6000,
                durationMs: i < 3 ? 200 : 100,
                exitCode: i < 3 ? 1 : 0,
                warnings: 2,
                errors: i < 3 ? 1 : 0,
                topWarningCodes: [WarningCodeCount(code: "W1", count: 2)],
                fingerprintSet: i < 3 ? "fp-parity" : nil,
                logPath: log,
                envHash: "env1",
                poolsUsed: ["go"],
                slowSteps: [SlowStepRecord(name: "Link", durationMs: 90)]
            )
            r.label = "run-\(i)"
            let id = try XCTUnwrap(l.recordRunStart(r))
            if i < 3 {
                l.recordRunFinish(
                    id: id,
                    durationMs: 200,
                    exitCode: 1,
                    signal: nil,
                    summary: ScanSummary(
                        warnings: 2,
                        errors: 1,
                        topWarningCodes: [WarningCodeCount(code: "W1", count: 2)],
                        failures: [FailureRecord(fingerprint: "err-fp", sample: "error: boom", count: 1)],
                        fingerprintSet: "fp-parity",
                        slowSteps: [SlowStepRecord(name: "Link", durationMs: 90)]
                    ),
                    freeGBAfter: 100,
                    logPath: log,
                    git: nil
                )
            }
        }
        // Add a second project row so `--all` differs from scoped output.
        var other = record(3600, project: "Other", purpose: "ci")
        other.durationMs = 500
        other.exitCode = 0
        other.warm = true
        XCTAssertNotNil(l.recordRunStart(other))

        for name in ["p1", "p2", "p3", "p4"] {
            _ = try managed(name, project: "Demo")
        }

        let env = ["EYEBUILD_ROOT": config.rootPath, "PATH": "/usr/bin:/bin"]
        let cases: [[String]] = [
            ["-p", "Demo", "last"],
            ["-p", "Demo", "last", "--json"],
            ["-p", "Demo", "last", "dev", "--errors"],
            ["-p", "Demo", "last", "dev", "--errors", "--json"],
            ["-p", "Demo", "last", "dev", "--warnings"],
            ["-p", "Demo", "last", "dev", "--warnings", "--json"],
            ["-p", "Demo", "last", "dev", "--log", "3"],
            ["-p", "Demo", "last", "dev", "--log", "3", "--json"],
            ["-p", "Demo", "last", "missing"],
            ["-p", "Demo", "last", "missing", "--json"],
            ["-p", "Demo", "history"],
            ["-p", "Demo", "history", "--json"],
            ["history", "--all", "-n", "4"],
            ["history", "--all", "-n", "4", "--json"],
            ["-p", "Demo", "insights", "--days", "14"],
            ["-p", "Demo", "insights", "--days", "14", "--json"],
            ["insights", "--all", "--days", "14"],
            ["insights", "--all", "--days", "14", "--json"],
        ]

        for args in cases {
            let expected = try runExternal(eyebuildBin, args: args, env: env, cwd: sandbox)
            let actual = try captureStdout {
                CommandRunner.run(arguments: args, environment: env, cwd: sandbox)
            }
            XCTAssertEqual(actual.exitCode, expected.exitCode, "exit code mismatch for \(args)")

            if args.contains("insights") && args.contains("--json") {
                let expItems = try JSONDecoder().decode([InsightItem].self, from: Data(expected.stdout.utf8))
                let actItems = try JSONDecoder().decode([InsightItem].self, from: Data(actual.stdout.utf8))
                    .filter { $0.category != "contention" }
                XCTAssertEqual(actItems, expItems, "insights JSON mismatch for \(args)")
            } else {
                XCTAssertEqual(actual.stdout, expected.stdout, "stdout mismatch for \(args)")
            }
        }
    }

    // MARK: - 100,000-Row Streamed `insights` Memory Footprint Test

    func testStreamedInsights100kRowsBoundedMemory() throws {
        let totalRows = 100_000
        let baseNow = Date().timeIntervalSince1970

        // Seed schema via Ledger, then close Ledger and bulk-insert 100k rows with sqlite3.
        _ = try ledger()
        autoreleasepool {
            var raw: OpaquePointer?
            XCTAssertEqual(sqlite3_open(config.sqlitePath, &raw), SQLITE_OK)
            guard let db = raw else { return }
            defer { sqlite3_close(db) }

            XCTAssertEqual(sqlite3_exec(db, "PRAGMA synchronous=OFF; PRAGMA journal_mode=WAL; BEGIN IMMEDIATE;", nil, nil, nil), SQLITE_OK)
            let sql = """
                INSERT INTO runs(
                  kind, project, purpose, label, sig, argv_summary, cwd, agent, session, pid, pid_start,
                  git_head, git_branch, git_dirty, warm, started_at, lock_wait_ms, duration_ms,
                  exit_code, signal, warnings, errors, top_codes_json, fp_set, free_gb_before,
                  free_gb_after, log_path, env_hash, pools_json, slow_steps_json
                ) VALUES(
                  'swift', ?, 'dev', 'bench', ?, 'swift build', '/tmp', ?, NULL, 100, 100,
                  'abc1234567', 'main', 0, ?, ?, ?, ?,
                  ?, NULL, ?, ?, ?, ?, 100,
                  100, NULL, 'env', '[]', ?
                );
                """
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

            for i in 0..<totalRows {
                sqlite3_reset(stmt)
                let project = i.isMultiple(of: 2) ? "ProjA" : "ProjB"
                let sig = i % 3 == 0 ? "swift build" : "swift test"
                let agent = i % 4 == 0 ? "codex" : "claude"
                let warm: Int32 = i.isMultiple(of: 3) ? 0 : 1
                // Spread across 10 days; first 4 rows of ProjA fail with same fp inside 10 minutes.
                let age: Double = i < 10 ? Double(i * 60) : Double((i % 10) * 86400 + (i % 3600))
                let startedAt = baseNow - age
                let lockWait = Int64(i % 2000)
                let duration: Int64 = age < 3 * 86400 ? 1500 : 800
                let isThrash = i < 6 && project == "ProjA"
                let exitCode: Int32 = isThrash ? 1 : 0
                let warnings: Int32 = i % 5 == 0 ? 1 : 0
                let errors: Int32 = isThrash ? 1 : 0
                let codes = i % 5 == 0 ? #"[{"code":"W1","count":1}]"# : "[]"
                let steps = i % 10 == 0 ? #"[{"durationMs":120,"name":"Link"}]"# : "[]"
                let fp: String? = isThrash ? "fp-thrash" : (i % 50 == 0 ? "fp-\(i)" : nil)

                sqlite3_bind_text(stmt, 1, project, Int32(project.utf8.count), transient)
                sqlite3_bind_text(stmt, 2, sig, Int32(sig.utf8.count), transient)
                sqlite3_bind_text(stmt, 3, agent, Int32(agent.utf8.count), transient)
                sqlite3_bind_int(stmt, 4, warm)
                sqlite3_bind_double(stmt, 5, startedAt)
                sqlite3_bind_int64(stmt, 6, lockWait)
                sqlite3_bind_int64(stmt, 7, duration)
                sqlite3_bind_int(stmt, 8, exitCode)
                sqlite3_bind_int(stmt, 9, warnings)
                sqlite3_bind_int(stmt, 10, errors)
                sqlite3_bind_text(stmt, 11, codes, Int32(codes.utf8.count), transient)
                if let fp {
                    sqlite3_bind_text(stmt, 12, fp, Int32(fp.utf8.count), transient)
                } else {
                    sqlite3_bind_null(stmt, 12)
                }
                sqlite3_bind_text(stmt, 13, steps, Int32(steps.utf8.count), transient)

                XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
            }
            XCTAssertEqual(sqlite3_exec(db, "COMMIT;", nil, nil, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil), SQLITE_OK)
        }

        // Measure footprint delta strictly around streamed insights aggregation.
        let beforeBytes = try physicalFootprintBytes()
        var items = [InsightItem]()
        autoreleasepool {
            let reader = InsightLedgerReader.open(config: config)
            XCTAssertNotNil(reader)
            items = AgenticViews.computeInsights(
                config: config,
                reader: reader,
                projectFilter: nil,
                days: 14,
                managedDirs: [],
                dirSizes: [:],
                now: baseNow
            )
        }
        let afterBytes = try physicalFootprintBytes()
        let deltaBytes = Int64(afterBytes) - Int64(beforeBytes)
        let deltaMiB = Double(deltaBytes) / (1024.0 * 1024.0)
        print(String(format: "[XBBInsightsTests] 100k rows footprint: before=%llu after=%llu delta=%lld bytes (%.2f MiB), items=%d",
                     beforeBytes, afterBytes, deltaBytes, deltaMiB, items.count))

        XCTAssertLessThan(deltaBytes, 16 * 1024 * 1024, "Expected < 16 MiB footprint growth, got \(deltaMiB) MiB")
        XCTAssertTrue(items.contains { $0.category == "thrash" && $0.project == "ProjA" })
        XCTAssertTrue(items.contains { $0.category == "lock_contention" })
        XCTAssertTrue(items.contains { $0.category == "duration_regression" })
        XCTAssertTrue(items.contains { $0.category == "warnings" })
        XCTAssertTrue(items.contains { $0.category == "slow_steps" })
    }
}
