import XBBHost
import Foundation
import XCTest

final class ScaffoldTests: XCTestCase {
    private var tmpDir: URL!

    override func setUp() {
        super.setUp()
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("eyebuild-test-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tmpDir {
            try? FileManager.default.removeItem(at: tmpDir)
        }
        super.tearDown()
    }

    // MARK: - CLI Contract Tests

    func testCLIProjectOptionAnywhereBeforeSeparator() throws {
        let p1 = try CLI.parse(["-p", "MyApp", "swift", "unit", "--", "test", "-p", "child-val"])
        XCTAssertEqual(p1.projectOverride, "MyApp")
        XCTAssertEqual(p1.command, .swift(purpose: "unit", args: ["test", "-p", "child-val"]))

        let p2 = try CLI.parse(["swift", "unit", "--project", "Other", "--", "build"])
        XCTAssertEqual(p2.projectOverride, "Other")
        XCTAssertEqual(p2.command, .swift(purpose: "unit", args: ["build"]))

        let p3 = try CLI.parse(["-p", "First", "-p", "Second", "dir", "p"])
        XCTAssertEqual(p3.projectOverride, "Second")
        XCTAssertEqual(p3.command, .dir(purpose: "p"))
    }

    func testXcodeCheckNoCacheIsIndependentOfCommandPayload() throws {
        let normal = try CLI.parse(["xcode-check", "App.xcodeproj", "App", "--json"])
        let bypass = try CLI.parse(["xcode-check", "--no-cache", "App.xcodeproj", "--json", "App"])
        XCTAssertFalse(normal.noCache)
        XCTAssertTrue(bypass.noCache)
        XCTAssertEqual(bypass.command, normal.command)
        XCTAssertEqual(bypass.command, .xcodeCheck(container: "App.xcodeproj", scheme: "App", json: true))
        XCTAssertThrowsError(try CLI.parse(["xcode-check", "App.xcodeproj", "--no-cahce"]))
        XCTAssertFalse(try CLI.parse(["run", "p", "--", "tool", "--no-cache"]).noCache)
    }

    func testCLIUnknownCommandExits2() {
        XCTAssertThrowsError(try CLI.parse(["nonexistent"])) { err in
            guard let eb = err as? EyebuildError else { return XCTFail("unexpected \(err)") }
            XCTAssertEqual(eb.exitCode, 2)
        }
    }

    func testCLICleanRejectsMisspelledDryRunP06() {
        XCTAssertThrowsError(try CLI.parse(["clean", "--dryrun"])) { err in
            guard let eb = err as? EyebuildError else { return XCTFail("unexpected \(err)") }
            XCTAssertEqual(eb.exitCode, 1)
        }
        XCTAssertEqual(try CLI.parse(["clean", "--dry-run"]).command, .clean(dryRun: true, background: false))
    }

    func testCLIXcodebuildRejectsEmptyArgs() {
        XCTAssertThrowsError(try CLI.parse(["xcodebuild", "sim", "--"])) { err in
            guard let eb = err as? EyebuildError else { return XCTFail("unexpected \(err)") }
            XCTAssertEqual(eb.exitCode, 1)
        }
    }

    func testCLIAgenticCommandsParse() throws {
        XCTAssertEqual(try CLI.parse(["status", "--json"]).command, .status(json: true))
        XCTAssertEqual(try CLI.parse(["last", "--errors"]).command, .last(purpose: nil, mode: .errors, logLines: 80, json: false))
        XCTAssertEqual(try CLI.parse(["last", "sim", "--log", "40", "--json"]).command, .last(purpose: "sim", mode: .log, logLines: 40, json: true))
        XCTAssertEqual(try CLI.parse(["history", "--all", "-n", "10"]).command, .history(all: true, limit: 10, json: false))
        XCTAssertEqual(try CLI.parse(["insights", "--days", "7", "--json"]).command, .insights(all: false, days: 7, json: true))
        XCTAssertEqual(try CLI.parse(["doctor", "--fix", "--json"]).command, .doctor(fix: true, json: true))
    }

    // MARK: - Path Safety Contract Tests (P0.1 - P0.4)

    func testNameValidationRejectsTraversalAndSlashesP01P02() {
        XCTAssertNoThrow(try Paths.validateName("RunnersHeart"))
        XCTAssertNoThrow(try Paths.validateName("prop-red-ios_1.2"))
        for bad in ["", ".", "..", "../Other", "a/b", ".hidden", "-leading", "space name"] {
            XCTAssertThrowsError(try Paths.validateName(bad), "expected rejection for '\(bad)'")
        }
    }

    func testXcodeNamespaceReservedCaseInsensitivelyP04() {
        let cfg = EyebuildConfig(environment: ["EYEBUILD_ROOT": tmpDir.path])
        for variant in ["xcode", "Xcode", "XCODE"] {
            XCTAssertThrowsError(try Paths.ensurePurposeDirectory(config: cfg, projectOverride: "Demo", purpose: variant))
        }
    }

    func testRefusesToAdoptNonEmptyUnmarkedDirectoryP03() throws {
        let cfg = EyebuildConfig(environment: ["EYEBUILD_ROOT": tmpDir.path])
        let existing = tmpDir.appendingPathComponent("Demo/foreign", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        try "precious".write(to: existing.appendingPathComponent("data.txt"), atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try Paths.ensurePurposeDirectory(config: cfg, projectOverride: "Demo", purpose: "foreign"))
        // Marker must NOT have been written
        XCTAssertFalse(FileManager.default.fileExists(atPath: existing.appendingPathComponent(".eyebuild").path))
    }

    func testRefusesSymlinkedProjectOrPurposeP03() throws {
        let cfg = EyebuildConfig(environment: ["EYEBUILD_ROOT": tmpDir.path])
        let outside = tmpDir.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let link = tmpDir.appendingPathComponent("SymProj")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        XCTAssertThrowsError(try Paths.ensurePurposeDirectory(config: cfg, projectOverride: "SymProj", purpose: "unit"))
    }

    func testEnsurePurposeDirectoryCreatesMarkerAndFormatsSize() throws {
        let cfg = EyebuildConfig(environment: ["EYEBUILD_ROOT": tmpDir.path])
        let res = try Paths.ensurePurposeDirectory(config: cfg, projectOverride: "Demo", purpose: "unit", cwd: "/tmp")
        XCTAssertEqual(res.project, "Demo")
        XCTAssertEqual(res.purpose, "unit")
        XCTAssertFalse(res.existed)
        let marker = Paths.readMarker(at: (res.path as NSString).appendingPathComponent(".eyebuild"))
        XCTAssertNotNil(marker)
        XCTAssertEqual(marker?.source, "/tmp")

        XCTAssertEqual(Paths.formatHumanSize(4096), "4.0K")
        XCTAssertEqual(Paths.formatHumanSize(1024 * 1024), "1.0M")
        XCTAssertEqual(Paths.formatHumanSize(23 * 1024 * 1024), "23M")
        XCTAssertEqual(Paths.formatHumanSize(Int64(2.1 * 1024 * 1024 * 1024)), "2.1G")
    }

    func testEnvironmentPreservesSafeEssentialsAndIsolatesRest() {
        let cfg = EyebuildConfig(environment: [
            "EYEBUILD_ROOT": tmpDir.path,
            "EYEBUILD_PASS_ENV": "CUSTOM_TOKEN",
        ])
        let base = [
            "HOME": "/Users/test",
            "PATH": "/usr/bin:/bin",
            "DEVELOPER_DIR": "/Applications/Xcode.app/Contents/Developer",
            "SSH_AUTH_SOCK": "/tmp/ssh.sock",
            "CUSTOM_TOKEN": "abc",
            "UNRELATED_SECRET": "should-not-leak",
        ]
        let (env, _) = EnvironmentBuilder.buildChildEnvironment(
            mode: .swift,
            config: cfg,
            baseEnv: base,
            purposeDir: tmpDir.path + "/Demo/unit",
            globalLockHeld: true,
            globalLockToken: "tok123",
            runId: 42,
            pooledGoCache: nil
        )
        XCTAssertEqual(env["DEVELOPER_DIR"], "/Applications/Xcode.app/Contents/Developer")
        XCTAssertEqual(env["SSH_AUTH_SOCK"], "/tmp/ssh.sock")
        XCTAssertEqual(env["CUSTOM_TOKEN"], "abc")
        XCTAssertNil(env["UNRELATED_SECRET"])
        XCTAssertEqual(env["EYEBUILD_GLOBAL_LOCK_HELD"], "1")
        XCTAssertEqual(env["EYEBUILD_GLOBAL_LOCK_TOKEN"], "tok123")
        XCTAssertEqual(env["EYEBUILD_RUN_ID"], "42")
    }

    func testCLISeatOptionsAndSubcommandsParse() throws {
        let p1 = try CLI.parse(["--seat", "cydeck", "-p", "aistats", "swift", "unit", "--", "test", "--seat", "ignored"])
        XCTAssertEqual(p1.seatOverride, "cydeck")
        XCTAssertEqual(p1.projectOverride, "aistats")
        XCTAssertEqual(p1.command, .swift(purpose: "unit", args: ["test", "--seat", "ignored"]))

        XCTAssertEqual(try CLI.parse(["seat"]).command, .seatList(json: false))
        XCTAssertEqual(try CLI.parse(["seat", "list", "--json"]).command, .seatList(json: true))
        XCTAssertEqual(try CLI.parse(["seat", "add", "cydeck", "aistats", "cydeck"]).command, .seatAdd(seat: "cydeck", projects: ["aistats", "cydeck"]))
        XCTAssertEqual(try CLI.parse(["seat", "rm", "aistats"]).command, .seatRemove(projects: ["aistats"], seat: nil))
        XCTAssertEqual(try CLI.parse(["seat", "rm", "--seat", "cydeck"]).command, .seatRemove(projects: [], seat: "cydeck"))
    }
}
