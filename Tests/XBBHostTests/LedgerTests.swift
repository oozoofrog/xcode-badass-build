import Darwin
@testable import XBBHost
import Foundation
import SQLite3
import XCTest

final class LedgerTests: XCTestCase {
    private let fm = FileManager.default
    private var sandbox = ""
    private var config: EyebuildConfig!
    private let now = Date()

    override func setUpWithError() throws {
        let repo = FileManager.default.temporaryDirectory
        sandbox = repo.appendingPathComponent(".ledger-tests-" + UUID().uuidString).path
        config = EyebuildConfig(environment: ["EYEBUILD_ROOT": sandbox + "/root", "EYEBUILD_MIN_FREE_GB": "0"])
        try mkdir(config.rootPath)
    }

    override func tearDownWithError() throws {
        if !sandbox.isEmpty { try fm.removeItem(atPath: sandbox) }
    }

    private func mkdir(_ path: String) throws {
        try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    private func write(_ text: String, _ path: String) throws {
        try text.write(toFile: path, atomically: false, encoding: .utf8)
    }

    private func ledger() throws -> Ledger { try XCTUnwrap(Ledger.openBestEffort(config: config)) }

    private func record(_ age: Double = 0) -> RunRecord {
        RunRecord(kind: .swift, project: "Demo", purpose: "dev", signature: "build", argvSummary: "swift build",
                  cwd: sandbox, agent: "codex", pid: 42, pidStart: 123, startedAt: now.timeIntervalSince1970 - age,
                  envHash: "abc", poolsUsed: ["go"])
    }

    private func withSQLite(_ work: (OpaquePointer) throws -> Void) throws {
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(config.sqlitePath, &raw), SQLITE_OK)
        let db = try XCTUnwrap(raw)
        defer { sqlite3_close(db) }
        try work(db)
    }

    func testMigrationWALConcurrentReadersAndWriters() throws {
        try mkdir(config.stateDir)
        try withSQLite { db in XCTAssertEqual(sqlite3_exec(db, "PRAGMA user_version=0", nil, nil, nil), SQLITE_OK) }
        let a = try ledger(), b = try ledger()
        try withSQLite { db in
            for (sql, value) in [("PRAGMA user_version", "1"), ("PRAGMA journal_mode", "wal")] {
                var stmt: OpaquePointer?
                XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
                defer { sqlite3_finalize(stmt) }
                XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
                XCTAssertEqual(String(cString: sqlite3_column_text(stmt, 0)), value)
            }
        }
        let template = record()
        DispatchQueue.concurrentPerform(iterations: 80) { i in
            let writer = i.isMultiple(of: 2) ? a : b
            let reader = i.isMultiple(of: 2) ? b : a
            var run = template
            run.label = String(i)
            XCTAssertNotNil(writer.recordRunStart(run))
            XCTAssertFalse(reader.recentRuns(project: nil, purpose: nil, limit: 1).isEmpty)
        }
        let runs = b.recentRuns(project: "Demo", purpose: "dev", limit: 100)
        XCTAssertEqual(Set(runs.map(\.id)).count, 80)
        XCTAssertEqual(Set(runs.compactMap(\.label)).count, 80)
    }

    func testReadOnlyCorruptAndUnavailableLedger() throws {
        try mkdir(config.stateDir)
        try write("not a database", config.sqlitePath)
        XCTAssertNil(Ledger.openBestEffort(config: config))
        try fm.removeItem(atPath: config.sqlitePath)
        try withSQLite { _ in }
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: config.sqlitePath)
        XCTAssertNil(Ledger.openBestEffort(config: config))
        try fm.removeItem(atPath: config.stateDir)
        try write("blocking file", config.stateDir)
        XCTAssertNil(Ledger.openBestEffort(config: config))
    }

    func testBusyWriteRollsBackAndRecovers() throws {
        let l = try ledger()
        try withSQLite { db in
            XCTAssertEqual(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
            XCTAssertNil(l.recordRunStart(record()))
            XCTAssertEqual(sqlite3_exec(db, "ROLLBACK", nil, nil, nil), SQLITE_OK)
        }
        XCTAssertNotNil(l.recordRunStart(record()))
    }

    func testRoundTripThrashAndRetention() throws {
        let l = try ledger()
        let failure = FailureRecord(fingerprint: "fp", sample: "can't build", count: 2)
        let codes = [WarningCodeCount(code: "W1", count: 2)]
        let steps = [SlowStepRecord(name: "link", durationMs: 90)]
        let scan = ScanSummary(warnings: 2, errors: 4, topWarningCodes: codes, failures: [failure, failure],
                               fingerprintSet: "set", slowSteps: steps)
        var ids = [Int64]()
        for age in [31 * 86400, 2000, 120, 60, 0] {
            let id = try XCTUnwrap(l.recordRunStart(record(Double(age))))
            ids.append(id)
            l.recordRunFinish(id: id, durationMs: 200, exitCode: 1, signal: nil, summary: scan,
                              freeGBAfter: 12, logPath: "log", git: GitContext(head: "123", branch: "main", dirty: false))
        }
        var expected = record()
        expected.id = try XCTUnwrap(ids.last)
        expected.gitDirty = false
        expected.gitHead = "123"
        expected.gitBranch = "main"
        expected.durationMs = 200
        expected.exitCode = 1
        expected.warnings = 2
        expected.errors = 4
        expected.topWarningCodes = codes
        expected.slowSteps = steps
        expected.freeGBAfter = 12
        expected.logPath = "log"
        expected.fingerprintSet = "set"
        XCTAssertEqual(l.recentRuns(project: "Demo", purpose: "dev", limit: 1), [expected])
        XCTAssertEqual(l.failuresForRun(id: expected.id).first?.count, 4)
        let alert = try XCTUnwrap(l.detectThrash(project: "Demo", fingerprintSet: "set", now: now.timeIntervalSince1970))
        XCTAssertEqual(alert.occurrences, 3)
        XCTAssertEqual(alert.spanMinutes, 2)
        XCTAssertEqual(alert.sample, failure.sample)
        XCTAssertEqual(l.recentThrashAlerts(now: now.timeIntervalSince1970).first?.occurrences, 4)
        XCTAssertNil(l.detectThrash(project: "Demo", fingerprintSet: "set", windowSeconds: 100, now: now.timeIntervalSince1970))
        l.pruneOldRuns()
        XCTAssertTrue(l.failuresForRun(id: ids[0]).isEmpty)
        XCTAssertEqual(l.recentRuns(project: nil, purpose: nil, limit: 10).count, 4)
    }

    func testLockEventsPruneDeadPIDs() throws {
        let l = try ledger()
        for pid in [Int32(1), 2] {
            l.recordLockEvent(LockEventRecord(lockName: "global", pid: pid, pidStart: 10, state: "waiting", label: "a", since: 1))
        }
        XCTAssertEqual(l.activeLockEvents(lockName: "global") { $0 == 2 && $1 == 10 }.map(\.pid), [2])
        l.removeLockEvent(lockName: "global", pid: 2)
        XCTAssertTrue(l.activeLockEvents(lockName: "global") { _, _ in true }.isEmpty)
    }
}
