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
        try mkdir((path as NSString).deletingLastPathComponent)
        try text.write(toFile: path, atomically: false, encoding: .utf8)
    }

    private func ledger(root: String? = nil) throws -> Ledger {
        let cfg = root.map { EyebuildConfig(environment: ["EYEBUILD_ROOT": $0, "EYEBUILD_MIN_FREE_GB": "0"]) } ?? config!
        return try XCTUnwrap(Ledger.openBestEffort(config: cfg))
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
        return try XCTUnwrap(dirs.first {
            $0.path == Paths.realpathOrStandardized(created.path) || $0.key == "\(project)/\(name)"
        })
    }

    private func managedLogPath(project: String = "Demo", purpose: String = "dev", runId: Int64) throws -> String {
        let dir = ((config.rootPath as NSString)
            .appendingPathComponent(project) as NSString)
            .appendingPathComponent(purpose)
        let runsDir = (dir as NSString).appendingPathComponent(".eyebuild-runs")
        try mkdir(runsDir)
        return (runsDir as NSString).appendingPathComponent("\(runId).log")
    }

    private func verifyView(_ text: String, _ json: String, limit: Int) throws {
        XCTAssertFalse(text.isEmpty)
        XCTAssertLessThanOrEqual(text.split(separator: "\n").count, limit)
        XCTAssertFalse(json.contains("\n"))
        XCTAssertNotEqual(json, "{}")
        _ = try JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
    }

    private final class DataBox: @unchecked Sendable {
        var data = Data()
    }

    private func captureStdStreams(_ body: () -> Int32) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let outPipe = Pipe()
        let errPipe = Pipe()
        fflush(stdout)
        fflush(stderr)
        let savedOut = dup(STDOUT_FILENO)
        let savedErr = dup(STDERR_FILENO)
        guard savedOut >= 0, savedErr >= 0 else {
            if savedOut >= 0 { close(savedOut) }
            if savedErr >= 0 { close(savedErr) }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        dup2(outPipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        dup2(errPipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO)

        let outBox = DataBox()
        let errBox = DataBox()
        let group = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: group) {
            outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
        }
        DispatchQueue.global(qos: .userInitiated).async(group: group) {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
        }

        let code = body()
        fflush(stdout)
        fflush(stderr)
        dup2(savedOut, STDOUT_FILENO)
        dup2(savedErr, STDERR_FILENO)
        close(savedOut)
        close(savedErr)
        try outPipe.fileHandleForWriting.close()
        try errPipe.fileHandleForWriting.close()
        group.wait()

        var outText = String(decoding: outBox.data, as: UTF8.self)
        if outText.hasSuffix("\n") { outText.removeLast() }
        var errText = String(decoding: errBox.data, as: UTF8.self)
        if errText.hasSuffix("\n") { errText.removeLast() }
        return (code, outText, errText)
    }

    private func runExternal(
        _ executable: String,
        args: [String],
        env: [String: String],
        cwd: String
    ) throws -> (exitCode: Int32, stdout: String, stderr: String) {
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

        // Drain stdout and stderr concurrently to avoid pipe-buffer deadlocks.
        let outBox = DataBox()
        let errBox = DataBox()
        let group = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: group) {
            outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
        }
        DispatchQueue.global(qos: .userInitiated).async(group: group) {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
        }
        group.wait()
        proc.waitUntilExit()

        var outText = String(decoding: outBox.data, as: UTF8.self)
        if outText.hasSuffix("\n") { outText.removeLast() }
        var errText = String(decoding: errBox.data, as: UTF8.self)
        if errText.hasSuffix("\n") { errText.removeLast() }
        return (proc.terminationStatus, outText, errText)
    }

    private func lifetimeMaxFootprintBytes() throws -> UInt64 {
        var info = rusage_info_v6()
        let rc = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rusagePtr in
                proc_pid_rusage(getpid(), RUSAGE_INFO_V6, rusagePtr)
            }
        }
        guard rc == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return info.ri_lifetime_max_phys_footprint
    }

    private func createLegacyV1Database(at path: String, userVersion: Int32 = 1) throws {
        try mkdir((path as NSString).deletingLastPathComponent)
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &raw), SQLITE_OK)
        let db = try XCTUnwrap(raw)
        defer { sqlite3_close(db) }
        let schema = """
            PRAGMA journal_mode=WAL;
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
            PRAGMA user_version=\(userVersion);
            """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
    }

    private func spawnSleeper() throws -> (Process, Int64) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        try p.run()
        let start = ProcessInspect.processStartTime(pid: p.processIdentifier) ?? 0
        return (p, start)
    }

    // MARK: - Ported from eyebuild LedgerAndAgenticTests.swift:294-330

    func testRankedInsightsAndViews() throws {
        let l = try ledger()
        var lastId: Int64 = 0
        var lastLog = ""
        for i in 0..<6 {
            var r = record(i < 3 ? Double(i * 60) : Double(i * 86400 + 1))
            r.lockWaitMs = 6000
            r.warm = i >= 3
            r.durationMs = i < 3 ? 200 : 100
            r.exitCode = i < 3 ? 1 : 0
            r.fingerprintSet = i < 3 ? "same" : nil
            r.topWarningCodes = [WarningCodeCount(code: "W1", count: 1)]
            r.slowSteps = [SlowStepRecord(name: "Link", durationMs: 90)]
            let id = try XCTUnwrap(l.recordRunStart(r))
            if i == 0 {
                lastId = id
                lastLog = try managedLogPath(runId: id)
                try write(String(repeating: "old\n", count: 10000) + "one\n\ntwo\n", lastLog)
                l.updateRunLogPath(id: id, logPath: lastLog)
            }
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
        XCTAssertEqual(runs.first?.id, lastId)
        try verifyView(AgenticViews.formatHistory(runs: runs, json: false), AgenticViews.formatHistory(runs: runs, json: true), limit: 6)
        let failures = Array(repeating: FailureRecord(fingerprint: "bad", sample: "a\nb", count: 2), count: 2)
        func last(_ mode: LastViewMode, _ json: Bool = false) -> String {
            AgenticViews.formatLast(run: runs.first, failures: failures, mode: mode, logLines: 3, json: json, allowedRoot: config.rootPath)
        }
        for mode in [LastViewMode.summary, .errors, .warnings, .log] {
            try verifyView(last(mode), last(mode, true), limit: 12)
        }
        XCTAssertEqual(last(.errors), "4× [bad] a b")
        XCTAssertEqual(last(.log), "one\n\ntwo")
        XCTAssertTrue(last(.warnings).contains("W1"))
        try fm.removeItem(atPath: lastLog)
        XCTAssertTrue(last(.log).contains("unavailable"))
    }

    // MARK: - H1: Coherent Read Snapshot

    func testCoherentReadSnapshotAcrossConcurrentFinish() throws {
        let l = try ledger()
        let baseNow = Date().timeIntervalSince1970

        var r1 = record(600)
        r1.warm = false
        r1.durationMs = 100
        r1.exitCode = 0
        r1.startedAt = baseNow - 600
        XCTAssertNotNil(l.recordRunStart(r1))

        var r2 = record(500)
        r2.warm = false
        r2.durationMs = 300
        r2.exitCode = 0
        r2.startedAt = baseNow - 500
        XCTAssertNotNil(l.recordRunStart(r2))

        // In-flight build (duration_ms = NULL) that finishes between count and median reads.
        var inFlight = record(400)
        inFlight.warm = false
        inFlight.durationMs = nil
        inFlight.exitCode = nil
        inFlight.startedAt = baseNow - 400
        let inFlightId = try XCTUnwrap(l.recordRunStart(inFlight))

        // Add one warm run so cold_cache finding includes the median cold/warm string.
        var warmRun = record(300)
        warmRun.warm = true
        warmRun.durationMs = 50
        warmRun.exitCode = 0
        warmRun.startedAt = baseNow - 300
        XCTAssertNotNil(l.recordRunStart(warmRun))

        let reader = try XCTUnwrap(InsightLedgerReader.open(config: config))
        var completed = false
        let itemsDuringRace = AgenticViews.computeInsights(
            reader: reader,
            projectFilter: "Demo",
            days: 14,
            managedDirs: [],
            dirSizes: [:],
            now: baseNow,
            onAfterCountsBeforeMedians: {
                guard !completed else { return }
                completed = true
                // Complete the in-flight row on a second SQLite connection mid-read!
                var writer: OpaquePointer?
                XCTAssertEqual(sqlite3_open(self.config.sqlitePath, &writer), SQLITE_OK)
                if let writer {
                    defer { sqlite3_close(writer) }
                    let sql = "UPDATE runs SET duration_ms=50, exit_code=0 WHERE id=\(inFlightId);"
                    XCTAssertEqual(sqlite3_exec(writer, sql, nil, nil, nil), SQLITE_OK)
                }
            }
        )
        XCTAssertTrue(completed)

        // Coherent snapshot before the update: cold durations {100, 300} -> median 200ms (NOT 75ms!).
        let coldDuring = try XCTUnwrap(itemsDuringRace.first { $0.category == "cold_cache" })
        XCTAssertTrue(coldDuring.evidence.contains("median cold/warm 200ms/50ms"), "Incoherent snapshot: \(coldDuring.evidence)")

        // Next read sees all 3 completed cold durations {50, 100, 300} -> median 100ms.
        let itemsAfter = AgenticViews.computeInsights(
            reader: reader,
            projectFilter: "Demo",
            days: 14,
            managedDirs: [],
            dirSizes: [:],
            now: baseNow
        )
        let coldAfter = try XCTUnwrap(itemsAfter.first { $0.category == "cold_cache" })
        XCTAssertTrue(coldAfter.evidence.contains("median cold/warm 100ms/50ms"), "Expected updated median 100ms: \(coldAfter.evidence)")
    }

    // MARK: - H2 & Low: Log Containment, O_NOFOLLOW, Hard-Link Alias, Rotation

    func testRingLogTailCrossesRotationBoundaryAndLegacyFallback() throws {
        let logDir = ((config.rootPath as NSString).appendingPathComponent("Demo/ring") as NSString).appendingPathComponent(".eyebuild-runs")
        try mkdir(logDir)

        let writer = try XCTUnwrap(RollingLogWriter(directory: logDir, runId: 77, maxBytes: 1024))
        var allLines = [String]()
        var payload = ""
        for i in 1...80 {
            let line = String(format: "line-%03d-abcdef-가나다라", i)
            allLines.append(line)
            payload += line + "\n"
        }
        writer.write(Data(payload.utf8))
        writer.close()

        XCTAssertTrue(fm.fileExists(atPath: writer.path + ".0"))
        XCTAssertTrue(fm.fileExists(atPath: writer.path + ".1"))

        let expectedCross = allLines.suffix(25).joined(separator: "\n")
        XCTAssertEqual(RingLogReader.tail(writer.path, count: 25, allowedRoot: config.rootPath, expectedRunId: 77), expectedCross)
        XCTAssertEqual(RingLogReader.tail(writer.path, count: 3, allowedRoot: config.rootPath, expectedRunId: 77), allLines.suffix(3).joined(separator: "\n"))
        XCTAssertEqual(RingLogReader.tail(writer.path, count: 0, allowedRoot: config.rootPath, expectedRunId: 77), "")

        // Explicit mid-line + multi-byte UTF-8 boundary split across .0 (older) and .1 (newer).
        let splitBase = logDir + "/88.log"
        let koreanBytes = Array("boundary-한글-end\n".utf8)
        let splitPoint = 11
        let olderData = Data("older-1\nolder-2\n".utf8) + Data(koreanBytes[..<splitPoint])
        let newerData = Data(koreanBytes[splitPoint...]) + Data("newer-last\n".utf8)
        try olderData.write(to: URL(fileURLWithPath: splitBase + ".0"))
        try newerData.write(to: URL(fileURLWithPath: splitBase + ".1"))
        try fm.createSymbolicLink(atPath: splitBase, withDestinationPath: "88.log.1")
        XCTAssertEqual(
            RingLogReader.tail(splitBase, count: 3, allowedRoot: config.rootPath, expectedRunId: 88),
            "older-2\nboundary-한글-end\nnewer-last"
        )

        // Empty newer segment immediately after rotation falls back seamlessly to older segment.
        try Data().write(to: URL(fileURLWithPath: splitBase + ".1"))
        XCTAssertTrue(RingLogReader.tail(splitBase, count: 2, allowedRoot: config.rootPath, expectedRunId: 88).contains("older-2"))

        // Hard-linked `.log` alias matching `.log.1` with older `.log.0`.
        let hardBase = logDir + "/89.log"
        try Data("hard-old-1\nhard-old-2\n".utf8).write(to: URL(fileURLWithPath: hardBase + ".0"))
        try Data("hard-new-1\nhard-new-2\n".utf8).write(to: URL(fileURLWithPath: hardBase + ".1"))
        XCTAssertEqual(link(hardBase + ".1", hardBase), 0)
        XCTAssertEqual(
            RingLogReader.tail(hardBase, count: 3, allowedRoot: config.rootPath, expectedRunId: 89),
            "hard-old-2\nhard-new-1\nhard-new-2"
        )

        // End-to-end `last --log N` command using exact runId path inside `.eyebuild-runs`.
        let l = try ledger()
        var r = record(0, project: "Demo", purpose: "ring")
        let insertedId = try XCTUnwrap(l.recordRunStart(r))
        let runLog = try managedLogPath(project: "Demo", purpose: "ring", runId: insertedId)
        try write(payload, runLog)
        l.updateRunLogPath(id: insertedId, logPath: runLog)
        r.id = insertedId
        let out = try captureStdStreams {
            CommandRunner.run(
                arguments: ["-p", "Demo", "last", "ring", "--log", "25"],
                environment: ["EYEBUILD_ROOT": config.rootPath],
                cwd: sandbox
            )
        }
        XCTAssertEqual(out.exitCode, 0)
        XCTAssertEqual(out.stdout, expectedCross)

        // Explicit lock log location `<root>/.state/logs/<runId>.log` is approved.
        let lockLogDir = (config.stateDir as NSString).appendingPathComponent("logs")
        try mkdir(lockLogDir)
        let lockLog = (lockLogDir as NSString).appendingPathComponent("42.log")
        try write("lock-1\nlock-2\n", lockLog)
        XCTAssertEqual(RingLogReader.tail(lockLog, count: 1, allowedRoot: config.rootPath, expectedRunId: 42), "lock-2")
    }

    func testRingLogContainmentRejectsUnsafeTargets() throws {
        let secret = sandbox + "/secret.log"
        try write("TOP_SECRET\n", secret)

        let runsDir = ((config.rootPath as NSString).appendingPathComponent("Demo/sec") as NSString).appendingPathComponent(".eyebuild-runs")
        try mkdir(runsDir)

        // 1. Outside absolute symlink target.
        let absLink = runsDir + "/1.log"
        try fm.createSymbolicLink(atPath: absLink, withDestinationPath: secret)
        XCTAssertEqual(RingLogReader.tail(absLink, count: 5, allowedRoot: config.rootPath, expectedRunId: 1), "log unavailable")

        // 2. Parent-relative symlink target (`../`).
        let relLink = runsDir + "/2.log"
        try fm.createSymbolicLink(atPath: relLink, withDestinationPath: "../../../../secret.log")
        XCTAssertEqual(RingLogReader.tail(relLink, count: 5, allowedRoot: config.rootPath, expectedRunId: 2), "log unavailable")

        // 3. FIFO target (must return immediately without blocking).
        let fifoPath = runsDir + "/3.log"
        XCTAssertEqual(mkfifo(fifoPath, 0o600), 0)
        XCTAssertEqual(RingLogReader.tail(fifoPath, count: 5, allowedRoot: config.rootPath, expectedRunId: 3), "log unavailable")

        // 4. Directory target.
        let dirPath = runsDir + "/4.log"
        try mkdir(dirPath)
        XCTAssertEqual(RingLogReader.tail(dirPath, count: 5, allowedRoot: config.rootPath, expectedRunId: 4), "log unavailable")

        // 5. Mismatched stem.
        let wrongStem = runsDir + "/999.log"
        try write("wrong-run\n", wrongStem)
        XCTAssertEqual(RingLogReader.tail(wrongStem, count: 5, allowedRoot: config.rootPath, expectedRunId: 5), "log unavailable")

        // 6. Dangling symlink to expected segment name.
        let dangling = runsDir + "/6.log"
        try fm.createSymbolicLink(atPath: dangling, withDestinationPath: "6.log.1")
        XCTAssertEqual(RingLogReader.tail(dangling, count: 5, allowedRoot: config.rootPath, expectedRunId: 6), "log unavailable")

        // 7. Raw `..` traversal component.
        let traversal = config.rootPath + "/Demo/sec/.eyebuild-runs/../../sec/.eyebuild-runs/999.log"
        XCTAssertEqual(RingLogReader.tail(traversal, count: 5, allowedRoot: config.rootPath, expectedRunId: 999), "log unavailable")

        // 8. Symlinked `.eyebuild-runs` directory.
        let fakeDir = sandbox + "/outside-runs"
        try mkdir(fakeDir)
        try write("escape\n", fakeDir + "/7.log")
        let symRunsParent = ((config.rootPath as NSString).appendingPathComponent("Demo/sym") as NSString).appendingPathComponent(".eyebuild-runs")
        try mkdir((symRunsParent as NSString).deletingLastPathComponent)
        try fm.createSymbolicLink(atPath: symRunsParent, withDestinationPath: fakeDir)
        XCTAssertEqual(RingLogReader.tail(symRunsParent + "/7.log", count: 5, allowedRoot: config.rootPath, expectedRunId: 7), "log unavailable")
    }

    // MARK: - M2: Bounded Byte Cap, 16 KiB Chunk Split, Long Single Line, No Final LF

    func testRingLogTailChunkBoundaryLongLinesAndByteBudget() throws {
        let logDir = ((config.rootPath as NSString).appendingPathComponent("Demo/m2") as NSString).appendingPathComponent(".eyebuild-runs")
        try mkdir(logDir)

        // 1. Split right across a 16 KiB chunk boundary including a multi-byte UTF-8 scalar.
        let chunkLog = logDir + "/1.log"
        let prefix = String(repeating: "a", count: RingLogReader.chunkSize - 2)
        let line1 = prefix + "가나다" // '가' spans byte 16382..16384
        let content1 = line1 + "\ntail-after-16k"
        try write(content1, chunkLog)
        XCTAssertEqual(
            RingLogReader.tail(chunkLog, count: 2, allowedRoot: config.rootPath, expectedRunId: 1),
            content1
        )
        XCTAssertEqual(
            RingLogReader.tail(chunkLog, count: 1, allowedRoot: config.rootPath, expectedRunId: 1),
            "tail-after-16k"
        )

        // 2. Multi-megabyte preceding line followed by short final line -> exact delimiter stop.
        let bigPreceding = logDir + "/2.log"
        let fd2 = open(bigPreceding, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        XCTAssertGreaterThanOrEqual(fd2, 0)
        let oneMB = Data(repeating: 0x41, count: 1024 * 1024)
        for _ in 0..<5 { _ = oneMB.withUnsafeBytes { Darwin.write(fd2, $0.baseAddress, $0.count) } }
        let suffix = Data("\nshort-last\n".utf8)
        _ = suffix.withUnsafeBytes { Darwin.write(fd2, $0.baseAddress, $0.count) }
        Darwin.close(fd2)
        XCTAssertEqual(
            RingLogReader.tail(bigPreceding, count: 1, allowedRoot: config.rootPath, expectedRunId: 2),
            "short-last"
        )

        // 3. Multi-megabyte single line without LF -> bounded to maxTailScanBytes (4 MiB).
        let hugeNoLF = logDir + "/3.log"
        let fd3 = open(hugeNoLF, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        XCTAssertGreaterThanOrEqual(fd3, 0)
        for _ in 0..<5 { _ = oneMB.withUnsafeBytes { Darwin.write(fd3, $0.baseAddress, $0.count) } }
        Darwin.close(fd3)
        let boundedResult = RingLogReader.tail(hugeNoLF, count: 1, allowedRoot: config.rootPath, expectedRunId: 3)
        XCTAssertEqual(boundedResult.utf8.count, RingLogReader.maxTailScanBytes)

        // 4. > 4 MiB legacy plain file with normal trailing lines.
        let largeLegacy = logDir + "/4.log"
        let fd4 = open(largeLegacy, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        XCTAssertGreaterThanOrEqual(fd4, 0)
        let chunkLine = Data((String(repeating: "x", count: 127) + "\n").utf8)
        for _ in 0..<(40_000) { // ~5.12 MB
            _ = chunkLine.withUnsafeBytes { Darwin.write(fd4, $0.baseAddress, $0.count) }
        }
        let endLines = Data("penultimate\nultimate\nfinal-no-lf".utf8)
        _ = endLines.withUnsafeBytes { Darwin.write(fd4, $0.baseAddress, $0.count) }
        Darwin.close(fd4)
        XCTAssertEqual(
            RingLogReader.tail(largeLegacy, count: 3, allowedRoot: config.rootPath, expectedRunId: 4),
            "penultimate\nultimate\nfinal-no-lf"
        )
    }

    // MARK: - M1: Cached `purposes.size_bytes` Freshness & Canonical Path

    func testCachedPurposeSizesFreshnessAndCanonicalPath() throws {
        let dirFresh = try managed("fresh")
        let dirEqual = try managed("equal")
        let dirMissing = try managed("missing")
        let dirStale = try managed("stale")
        let dirMismatch = try managed("mismatch")

        let cached: [String: InsightLedgerReader.CachedPurposeSize] = [
            dirFresh.key: .init(path: dirFresh.path, sizeBytes: 111, sizeAt: dirFresh.marker.mtime.timeIntervalSince1970 + 10),
            dirEqual.key: .init(path: dirEqual.path, sizeBytes: 222, sizeAt: dirEqual.marker.mtime.timeIntervalSince1970),
            dirMissing.key: .init(path: dirMissing.path, sizeBytes: 333, sizeAt: nil),
            dirStale.key: .init(path: dirStale.path, sizeBytes: 444, sizeAt: dirStale.marker.mtime.timeIntervalSince1970 - 10),
            dirMismatch.key: .init(path: sandbox + "/elsewhere", sizeBytes: 555, sizeAt: dirMismatch.marker.mtime.timeIntervalSince1970 + 10),
        ]

        var walked = [String]()
        let resolved = AgenticViews.resolveDirectorySizes(
            dirs: [dirFresh, dirEqual, dirMissing, dirStale, dirMismatch],
            cachedSizes: cached
        ) { path in
            walked.append(path)
            return 999
        }
        XCTAssertEqual(resolved[dirFresh.key], 111)
        XCTAssertEqual(resolved[dirEqual.key], 222)
        XCTAssertEqual(resolved[dirMissing.key], 999)
        XCTAssertEqual(resolved[dirStale.key], 999)
        XCTAssertEqual(resolved[dirMismatch.key], 999)
        XCTAssertEqual(Set(walked), Set([dirMissing.path, dirStale.path, dirMismatch.path]))

        // End-to-end check via InsightCommands reading fresh size_at from SQLite.
        let l = try ledger()
        let giB: Int64 = 1_073_741_824
        for name in ["p1", "p2", "p3", "p4"] {
            let d = try managed(name)
            l.upsertPurpose(PurposeRecord(
                project: "Demo",
                purpose: name,
                path: d.path,
                createdAt: d.marker.mtime.timeIntervalSince1970,
                lastUsed: d.marker.mtime.timeIntervalSince1970,
                source: sandbox,
                sizeBytes: name == "p1" ? giB : 0,
                sizeAt: name == "p1" ? d.marker.mtime.timeIntervalSince1970 + 5 : d.marker.mtime.timeIntervalSince1970 - 5
            ))
        }
        let freshOut = try captureStdStreams {
            CommandRunner.run(
                arguments: ["-p", "Demo", "insights", "--json"],
                environment: ["EYEBUILD_ROOT": config.rootPath],
                cwd: sandbox
            )
        }
        XCTAssertEqual(freshOut.exitCode, 0)
        let freshItems = try JSONDecoder().decode([InsightItem].self, from: Data(freshOut.stdout.utf8))
        let coldFresh = try XCTUnwrap(freshItems.first { $0.category == "cold_cache" })
        XCTAssertTrue(coldFresh.evidence.contains("1.00GB"), "Expected cached 1.00GB in \(coldFresh.evidence)")

        // Touch p1 marker forward so the cached size becomes stale -> falls back to walk (near 0GB).
        let p1 = try XCTUnwrap(try Paths.managedDirectories(config: config, projectFilter: "Demo").first { $0.purpose == "p1" })
        let future = Int(p1.marker.mtime.timeIntervalSince1970) + 60
        var times = [timeval(tv_sec: future, tv_usec: 0), timeval(tv_sec: future, tv_usec: 0)]
        XCTAssertEqual(utimes(p1.markerPath, &times), 0)

        let staleOut = try captureStdStreams {
            CommandRunner.run(
                arguments: ["-p", "Demo", "insights", "--json"],
                environment: ["EYEBUILD_ROOT": config.rootPath],
                cwd: sandbox
            )
        }
        XCTAssertEqual(staleOut.exitCode, 0)
        let staleItems = try JSONDecoder().decode([InsightItem].self, from: Data(staleOut.stdout.utf8))
        let coldStale = try XCTUnwrap(staleItems.first { $0.category == "cold_cache" })
        XCTAssertFalse(coldStale.evidence.contains("1.00GB"), "Stale cache should have fallen back to walk: \(coldStale.evidence)")
    }

    // MARK: - M3: Genuine v1 Schema Preservation, Unsupported Version, Atomic Query Error

    func testLegacyV1PreservedUnsupportedVersionAndAtomicErrors() throws {
        // 1. Genuine 5-table v1-only SQLite DB (no xbb_leases / xbb_sessions).
        let v1Root = sandbox + "/v1root"
        let v1DB = v1Root + "/.state/eyebuild.sqlite"
        try createLegacyV1Database(at: v1DB, userVersion: 1)

        let (sleeper, sleeperStart) = try spawnSleeper()
        defer { sleeper.terminate(); sleeper.waitUntilExit() }

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(v1DB, &db), SQLITE_OK)
        let sql = """
            INSERT INTO runs(kind, project, purpose, sig, started_at, lock_wait_ms, duration_ms, exit_code, warm)
            VALUES('swift', 'LegacyProj', 'dev', 'build', \(now.timeIntervalSince1970 - 60), 0, 120, 0, 1);
            INSERT INTO lock_events(lock_name, pid, pid_start, state, run_id, label, since)
            VALUES('global-build.lock', \(sleeper.processIdentifier), \(sleeperStart), 'waiting', NULL, 'legacy', \(now.timeIntervalSince1970 - 15));
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let v1Out = try captureStdStreams {
            CommandRunner.run(
                arguments: ["insights", "--all", "--json"],
                environment: ["EYEBUILD_ROOT": v1Root],
                cwd: sandbox
            )
        }
        XCTAssertEqual(v1Out.exitCode, 0)
        let v1Items = try JSONDecoder().decode([InsightItem].self, from: Data(v1Out.stdout.utf8))
        XCTAssertTrue(v1Items.contains { $0.category == "contention" && $0.summary == "Active lock contention" })

        // Verify xbb_leases was NOT migrated into the v1-only database.
        var verifyDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(v1DB, &verifyDB, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(verifyDB, "SELECT name FROM sqlite_master WHERE type='table' AND name='xbb_leases'", -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE, "xbb_leases must remain absent on v1-only DB")
        sqlite3_finalize(stmt)
        sqlite3_close(verifyDB)

        // 2. Unsupported user_version = 99 -> empty output, exit 0, debug diagnostic on stderr.
        let v99Root = sandbox + "/v99root"
        try createLegacyV1Database(at: v99Root + "/.state/eyebuild.sqlite", userVersion: 99)
        let v99Out = try captureStdStreams {
            CommandRunner.run(
                arguments: ["insights", "--all"],
                environment: ["EYEBUILD_ROOT": v99Root, "EYEBUILD_DEBUG": "1"],
                cwd: sandbox
            )
        }
        XCTAssertEqual(v99Out.exitCode, 0)
        XCTAssertEqual(v99Out.stdout, "no actionable findings")
        XCTAssertTrue(v99Out.stderr.contains("unsupported ledger version 99"), "stderr was: \(v99Out.stderr)")

        // 3. Broken schema (missing `duration_ms` column) -> discards partial aggregates atomically & logs debug error.
        let badRoot = sandbox + "/badroot"
        let badDB = badRoot + "/.state/eyebuild.sqlite"
        try mkdir((badDB as NSString).deletingLastPathComponent)
        var badHandle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(badDB, &badHandle), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(badHandle, "CREATE TABLE runs(id INTEGER PRIMARY KEY, project TEXT, started_at REAL); INSERT INTO runs VALUES(1, 'Broken', 1); PRAGMA user_version=1;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(badHandle)

        let badReader = try XCTUnwrap(InsightLedgerReader.open(path: badDB, debug: true))
        let badErrOut = try captureStdStreams {
            XCTAssertTrue(badReader.recentRuns(project: nil, purpose: nil, limit: 10).isEmpty)
            return 0
        }
        XCTAssertFalse(badErrOut.stderr.isEmpty, "Expected debug diagnostic for failed query")
    }

    // MARK: - M4: `contention` Signal Quality (0-job leases, zero/reused PID start)

    func testAdditiveContentionFiltersZeroJobLeasesAndZeroPidStart() throws {
        let l = try ledger()
        let (p1, s1) = try spawnSleeper()
        let (p2, s2) = try spawnSleeper()
        defer {
            p1.terminate(); p2.terminate()
            p1.waitUntilExit(); p2.waitUntilExit()
        }

        // Case 1: Two live 0-job session/query leases + zero pid_start waiter -> NO contention findings.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(config.sqlitePath, &db), SQLITE_OK)
        let zeroSQL = """
            DELETE FROM lock_events;
            DELETE FROM xbb_leases;
            INSERT INTO lock_events(lock_name, pid, pid_start, state, run_id, label, since)
            VALUES('global-build.lock', \(p1.processIdentifier), 0, 'waiting', NULL, 'no-start', \(now.timeIntervalSince1970 - 30));
            INSERT INTO xbb_leases(pid, pid_start, seat, kind, jobs) VALUES
              (\(p1.processIdentifier), \(s1), 'cydeck', 'session', 0),
              (\(p2.processIdentifier), \(s2), 'gesturehub', 'query', 0);
            """
        XCTAssertEqual(sqlite3_exec(db, zeroSQL, nil, nil, nil), SQLITE_OK)

        let zeroItems = AgenticViews.computeInsights(
            config: config, ledger: l, projectFilter: nil, days: 14, managedDirs: [], dirSizes: [:], now: now.timeIntervalSince1970
        )
        XCTAssertTrue(zeroItems.filter { $0.category == "contention" }.isEmpty, "Expected no contention for 0-job leases / 0 pid_start: \(zeroItems)")

        // Case 2: One real jobs>0 lease + one zero pid_start lease + one wrong pid_start (reused PID) lease -> still < 2 valid.
        let reusedSQL = """
            DELETE FROM xbb_leases;
            INSERT INTO xbb_leases(pid, pid_start, seat, kind, jobs) VALUES
              (\(p1.processIdentifier), \(s1), 'cydeck', 'swift', 4),
              (\(p2.processIdentifier), 0, 'gesturehub', 'swift', 4),
              (\(getpid()), 123456789, 'other', 'swift', 4);
            """
        XCTAssertEqual(sqlite3_exec(db, reusedSQL, nil, nil, nil), SQLITE_OK)
        let oneValidItems = AgenticViews.computeInsights(
            config: config, ledger: l, projectFilter: nil, days: 14, managedDirs: [], dirSizes: [:], now: now.timeIntervalSince1970
        )
        XCTAssertTrue(oneValidItems.filter { $0.category == "contention" }.isEmpty)

        // Case 3: Two valid jobs>0 leases with positive matching pid_start + valid live waiter -> both emit.
        let validSQL = """
            DELETE FROM lock_events;
            DELETE FROM xbb_leases;
            INSERT INTO lock_events(lock_name, pid, pid_start, state, run_id, label, since)
            VALUES('seat-cydeck.lock', \(p1.processIdentifier), \(s1), 'waiting', NULL, 'real-wait', \(now.timeIntervalSince1970 - 42));
            INSERT INTO xbb_leases(pid, pid_start, seat, kind, jobs) VALUES
              (\(p1.processIdentifier), \(s1), 'cydeck', 'swift', 4),
              (\(p2.processIdentifier), \(s2), 'gesturehub', 'xcodebuild', 6);
            """
        XCTAssertEqual(sqlite3_exec(db, validSQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let validItems = AgenticViews.computeInsights(
            config: config, ledger: l, projectFilter: nil, days: 14, managedDirs: [], dirSizes: [:], now: now.timeIntervalSince1970
        )
        let contention = validItems.filter { $0.category == "contention" }
        XCTAssertEqual(contention.count, 2)
        XCTAssertTrue(contention.contains { $0.summary == "Active lock contention" && $0.evidence.contains("1 waiting on seat-cydeck.lock") })
        XCTAssertTrue(contention.contains { $0.summary == "Concurrent active leases" && $0.evidence.contains("2 leases (10 jobs) across cydeck, gesturehub") })
    }

    // MARK: - Low: Public `computeInsights` Honors Supplied `Ledger`

    func testPublicComputeInsightsHonorsSuppliedLedger() throws {
        let rootA = sandbox + "/rootA"
        let rootB = sandbox + "/rootB"
        try mkdir(rootA)
        try mkdir(rootB)

        let ledgerA = try ledger(root: rootA)
        var r = record(60, project: "OnlyInA", purpose: "dev")
        r.lockWaitMs = 40_000
        r.durationMs = 100
        r.exitCode = 0
        XCTAssertNotNil(ledgerA.recordRunStart(r))

        let configB = EyebuildConfig(environment: ["EYEBUILD_ROOT": rootB, "EYEBUILD_MIN_FREE_GB": "0"])
        let items = AgenticViews.computeInsights(
            config: configB,
            ledger: ledgerA,
            projectFilter: nil,
            days: 14,
            managedDirs: [],
            dirSizes: [:],
            now: now.timeIntervalSince1970
        )
        XCTAssertTrue(items.contains { $0.project == "OnlyInA" && $0.category == "lock_contention" })
    }

    // MARK: - Parity Against Installed `/Users/oozoofrog/.local/bin/eyebuild`

    func testParityAgainstInstalledEyebuild() throws {
        let eyebuildBin = "/Users/oozoofrog/.local/bin/eyebuild"
        try XCTSkipUnless(fm.isExecutableFile(atPath: eyebuildBin), "installed eyebuild not available")

        let l = try ledger()
        let baseNow = Date().timeIntervalSince1970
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
                envHash: "env1",
                poolsUsed: ["go"],
                slowSteps: [SlowStepRecord(name: "Link", durationMs: 90)]
            )
            r.label = "run-\(i)"
            let id = try XCTUnwrap(l.recordRunStart(r))
            let runLog = try managedLogPath(project: "Demo", purpose: "dev", runId: id)
            try write(String(repeating: "prefix\n", count: 500) + "alpha\nbeta\ngamma\n", runLog)
            l.updateRunLogPath(id: id, logPath: runLog)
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
                    logPath: runLog,
                    git: nil
                )
            }
        }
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
            let actual = try captureStdStreams {
                CommandRunner.run(arguments: args, environment: env, cwd: sandbox)
            }
            XCTAssertEqual(actual.exitCode, expected.exitCode, "exit code mismatch for \(args)")
            XCTAssertEqual(actual.stderr, expected.stderr, "stderr mismatch for \(args)")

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

    // MARK: - H3: High-Cardinality 10k vs 100k Peak Footprint Proof

    private func seedHighCardinalityLedger(root: String, rowCount: Int, baseNow: Double) throws {
        try mkdir(root)
        let dbPath = root + "/.state/eyebuild.sqlite"
        try createLegacyV1Database(at: dbPath, userVersion: 1)

        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &raw), SQLITE_OK)
        let db = try XCTUnwrap(raw)
        defer { sqlite3_close(db) }

        XCTAssertEqual(sqlite3_exec(db, "PRAGMA synchronous=OFF; BEGIN IMMEDIATE;", nil, nil, nil), SQLITE_OK)
        let sql = """
            INSERT INTO runs(
              kind, project, purpose, label, sig, argv_summary, cwd, agent, session, pid, pid_start,
              git_head, git_branch, git_dirty, warm, started_at, lock_wait_ms, duration_ms,
              exit_code, signal, warnings, errors, top_codes_json, fp_set, free_gb_before,
              free_gb_after, log_path, env_hash, pools_json, slow_steps_json
            ) VALUES(
              'swift', 'HighCard', 'dev', 'bench', ?, 'swift build', '/tmp', 'codex', NULL, 100, 100,
              'abc1234567', 'main', 0, ?, ?, ?, ?,
              ?, NULL, 1, ?, ?, ?, 100,
              100, NULL, 'env', '[]', ?
            );
            """
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        for i in 0..<rowCount {
            sqlite3_reset(stmt)
            // Every row gets a distinct step name AND a distinct warning code (except top recurring code).
            let sig = i < 10 ? "swift build" : "sig-\(i % 500)"
            let warm: Int32 = i.isMultiple(of: 3) ? 0 : 1
            let age: Double = i < 6 ? Double(i * 60) : Double((i % 10) * 86400 + (i % 3600))
            let startedAt = baseNow - age
            let lockWait = Int64(i % 2000)
            let duration: Int64 = age < 3 * 86400 ? 1500 : 800
            let isThrash = i < 4
            let exitCode: Int32 = isThrash ? 1 : 0
            let errors: Int32 = isThrash ? 1 : 0
            let codes = i < 5 ? #"[{"code":"W-TOP","count":1000}]"# : #"[{"code":"W-\#(i)","count":1}]"#
            let stepMs = i == 0 ? 999_999 : 10
            let steps = #"[{"durationMs":\#(stepMs),"name":"step-\#(i)"}]"#
            let fp: String? = isThrash ? "fp-thrash" : (i % 20 == 0 ? "fp-\(i)" : nil)

            sqlite3_bind_text(stmt, 1, sig, Int32(sig.utf8.count), transient)
            sqlite3_bind_int(stmt, 2, warm)
            sqlite3_bind_double(stmt, 3, startedAt)
            sqlite3_bind_int64(stmt, 4, lockWait)
            sqlite3_bind_int64(stmt, 5, duration)
            sqlite3_bind_int(stmt, 6, exitCode)
            sqlite3_bind_int(stmt, 7, errors)
            sqlite3_bind_text(stmt, 8, codes, Int32(codes.utf8.count), transient)
            if let fp {
                sqlite3_bind_text(stmt, 9, fp, Int32(fp.utf8.count), transient)
            } else {
                sqlite3_bind_null(stmt, 9)
            }
            sqlite3_bind_text(stmt, 10, steps, Int32(steps.utf8.count), transient)
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        }
        XCTAssertEqual(sqlite3_exec(db, "COMMIT; PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil), SQLITE_OK)
    }

    private func measureSubprocessPeakFootprint(xbbPath: String, root: String) throws -> (peakBytes: UInt64, items: [InsightItem]) {
        let env = ["EYEBUILD_ROOT": root, "PATH": "/usr/bin:/bin"]
        let res = try runExternal(
            "/usr/bin/time",
            args: ["-l", xbbPath, "host", "insights", "--all", "--days", "14", "--json"],
            env: env,
            cwd: sandbox
        )
        XCTAssertEqual(res.exitCode, 0, "stderr: \(res.stderr)")
        let items = try JSONDecoder().decode([InsightItem].self, from: Data(res.stdout.utf8))
        var peakBytes: UInt64?
        for line in res.stderr.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasSuffix("peak memory footprint"),
               let first = trimmed.split(separator: " ").first,
               let parsed = UInt64(first) {
                peakBytes = parsed
                break
            }
        }
        return (try XCTUnwrap(peakBytes, "Missing peak memory footprint in /usr/bin/time -l output: \(res.stderr)"), items)
    }

    func testHighCardinalityPeakFootprint10kVs100k() throws {
        let baseNow = Date().timeIntervalSince1970
        let root10k = sandbox + "/hc10k"
        let root100k = sandbox + "/hc100k"
        try seedHighCardinalityLedger(root: root10k, rowCount: 10_000, baseNow: baseNow)
        try seedHighCardinalityLedger(root: root100k, rowCount: 100_000, baseNow: baseNow)

        let productsDir = Bundle(for: InsightsTests.self).bundleURL.deletingLastPathComponent()
        let xbbPath = productsDir.appendingPathComponent("xbb").path

        if fm.isExecutableFile(atPath: xbbPath) {
            let m10k = try measureSubprocessPeakFootprint(xbbPath: xbbPath, root: root10k)
            let m100k = try measureSubprocessPeakFootprint(xbbPath: xbbPath, root: root100k)
            let deltaBytes = Int64(m100k.peakBytes) - Int64(m10k.peakBytes)
            let deltaMiB = Double(deltaBytes) / (1024.0 * 1024.0)
            print(String(
                format: "[XBBInsightsTests] high-card subprocess peak footprint: 10k=%llu bytes (%.2f MiB), 100k=%llu bytes (%.2f MiB), delta=%lld bytes (%.2f MiB), items100k=%d",
                m10k.peakBytes, Double(m10k.peakBytes) / (1024.0 * 1024.0),
                m100k.peakBytes, Double(m100k.peakBytes) / (1024.0 * 1024.0),
                deltaBytes, deltaMiB, m100k.items.count
            ))
            XCTAssertLessThan(deltaBytes, 16 * 1024 * 1024, "Expected < 16 MiB peak footprint delta (10k vs 100k), got \(deltaMiB) MiB")
            XCTAssertTrue(m100k.items.contains { $0.category == "thrash" })
            XCTAssertTrue(m100k.items.contains { $0.category == "warnings" && $0.evidence.contains("W-TOP=5000") })
            XCTAssertTrue(m100k.items.contains { $0.category == "slow_steps" && $0.evidence.contains("step-0=999999ms") })
        } else {
            let before = try lifetimeMaxFootprintBytes()
            let reader100k = try XCTUnwrap(InsightLedgerReader.open(path: root100k + "/.state/eyebuild.sqlite", debug: false))
            let items = AgenticViews.computeInsights(reader: reader100k, projectFilter: nil, days: 14, managedDirs: [], dirSizes: [:], now: baseNow)
            let after = try lifetimeMaxFootprintBytes()
            let deltaBytes = Int64(after) - Int64(before)
            let deltaMiB = Double(deltaBytes) / (1024.0 * 1024.0)
            print(String(
                format: "[XBBInsightsTests] high-card in-process peak footprint (xbb binary absent): before=%llu after=%llu delta=%lld bytes (%.2f MiB), items=%d",
                before, after, deltaBytes, deltaMiB, items.count
            ))
            XCTAssertLessThan(deltaBytes, 16 * 1024 * 1024)
            XCTAssertTrue(items.contains { $0.category == "warnings" && $0.evidence.contains("W-TOP=5000") })
            XCTAssertTrue(items.contains { $0.category == "slow_steps" && $0.evidence.contains("step-0=999999ms") })
        }
    }
}
