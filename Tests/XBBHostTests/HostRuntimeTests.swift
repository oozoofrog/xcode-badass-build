import Darwin
import Foundation
import SQLite3
import XCTest
@testable import XBBHost

final class HostRuntimeTests: RuntimeTestCase {
    private var installed: String {
        ProcessInfo.processInfo.environment["XBB_TEST_EYEBUILD"] ?? NSHomeDirectory() + "/.local/bin/eyebuild"
    }

    private func requireLegacyWriter() throws {
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: installed)
                && URL(fileURLWithPath: Paths.realpathOrStandardized(installed)).lastPathComponent != "xbb",
            "Set XBB_TEST_EYEBUILD to the original eyebuild executable")
    }
    private var xbb: String { Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("xbb").path }
    private var shim: String { path("eyebuild") }
    private var root: String { path("root") }
    private var config: EyebuildConfig { makeConfig() }

    override func setUp() {
        super.setUp()
        XCTAssertEqual(symlink(xbb, shim), 0)
        // Keep background cleaning out of output and timestamp comparisons.
        Ledger.openBestEffort(config: config)?.setMeta("last_clean_at", value: String(Date().timeIntervalSince1970))
    }

    private struct Child {
        let process: Process
        let out: String
        let err: String
        var stdout: Data { FileManager.default.contents(atPath: out) ?? Data() }
        var stderr: String { String(decoding: FileManager.default.contents(atPath: err) ?? Data(), as: UTF8.self) }
        func stop() {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }
        @discardableResult func finish(_ timeout: Double = 6) -> Int32 {
            let deadline = Date().addingTimeInterval(timeout)
            while process.isRunning && Date() < deadline { usleep(2_000) }
            if process.isRunning {
                XCTFail("timeout \(process.arguments ?? []) \(stderr)")
                stop()
            }
            process.waitUntilExit()
            return process.terminationStatus
        }
    }

    private func start(_ args: [String], tool: String? = nil, env: [String: String] = [:], cwd: String? = nil) throws -> Child {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool ?? shim)
        p.currentDirectoryURL = URL(fileURLWithPath: cwd ?? tmp)
        p.arguments = args
        p.environment = [
            "EYEBUILD_ROOT": root, "PATH": tmp + ":/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(),
            "XBB_GOVERNOR": "0", "XBB_CAS": "0", "EYEBUILD_DOCTOR_SKIP_LAUNCHCTL": "1"
        ].merging(env) { _, new in new }
        let base = path(UUID().uuidString)
        let child = Child(process: p, out: base + ".out", err: base + ".err")
        for file in [child.out, child.err] { FileManager.default.createFile(atPath: file, contents: nil) }
        p.standardOutput = try FileHandle(forWritingTo: URL(fileURLWithPath: child.out))
        p.standardError = try FileHandle(forWritingTo: URL(fileURLWithPath: child.err))
        try p.run()
        return child
    }

    private func script(_ name: String, _ body: String) throws {
        try ("#!/bin/sh\n" + body + "\n").write(toFile: path(name), atomically: true, encoding: .utf8)
        XCTAssertEqual(chmod(path(name), 0o755), 0)
    }

    private func waitUntil(_ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(3)
        while !condition() {
            if Date() > deadline { throw EyebuildError.message("condition timed out") }
            usleep(5_000)
        }
    }

    /// The old binary waits forever even for an unrelated device session. Represent builds
    /// already on this Mac as separately seated in this test root only, before starting fixtures.
    private func isolateExistingBuilds() throws -> () -> Void {
        var held: [(Int32, String)] = []
        try FileManager.default.createDirectory(atPath: config.locksDir, withIntermediateDirectories: true)
        for process in ProcessInspect.runningExternalBuildProcesses() {
            let path = config.seatLockPath(seat: "fixture-\(process.pid)")
            let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
            XCTAssertGreaterThanOrEqual(fd, 0)
            XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
            try Paths.atomicWrite("\(process.pid)\nunrelated\nfixture\n", to: path + ".owner")
            held.append((fd, path))
        }
        return {
            for (fd, path) in held {
                unlink(path + ".owner")
                close(fd)
                unlink(path)
            }
        }
    }

    private func parity(_ args: [String], code: Int32 = 0, env: [String: String] = [:], cwd: String? = nil) throws {
        guard FileManager.default.isExecutableFile(atPath: installed) else { throw XCTSkip("installed eyebuild required") }
        let release: () -> Void = args.prefix(2) == ["lock", "one"] ? try isolateExistingBuilds() : {}
        defer { release() }
        let old = try start(args, tool: installed, env: env, cwd: cwd)
        XCTAssertEqual(old.finish(), code, old.stderr)
        let new = try start(args, env: env, cwd: cwd)
        XCTAssertEqual(new.finish(), code, new.stderr)
        XCTAssertEqual(new.stderr, old.stderr, args.description)
        if args.contains("--json"), var json = try JSONSerialization.jsonObject(with: new.stdout) as? [String: Any] {
            json.removeValue(forKey: "sessions")
            for key in ["processes", "externalBuilds"] {
                if let processes = json[key] as? [[String: Any]] {
                    json[key] = processes.map { $0.filter { $0.key != "phase" } }
                }
            }
            XCTAssertEqual(json as NSDictionary, try JSONSerialization.jsonObject(with: old.stdout) as? NSDictionary, args.description)
        } else {
            XCTAssertEqual(new.stdout, old.stdout, args.description)
        }
    }

    func testHostHelpAliases() throws {
        for suffix in [[], ["help"], ["--help"], ["-h"]] {
            let child = try start(["host"] + suffix, tool: xbb)
            XCTAssertEqual(child.finish(), 0, child.stderr)
            XCTAssertEqual(child.stdout, Data((CLI.usageText() + "\n").utf8))
            XCTAssertTrue(child.stderr.isEmpty)
        }
    }

    func testExplicitLockPreservesJobsOverride() throws {
        let release = try isolateExistingBuilds()
        defer { release() }
        let child = try start(["lock", "jobs", "--", "/usr/bin/printenv", "XBB_JOBS"], env: ["XBB_JOBS": "37"])
        XCTAssertEqual(child.finish(), 0, child.stderr)
        XCTAssertEqual(child.stdout, Data("37\n".utf8))
    }

    func testNativeSupervisorLeavesLivePressureToTheChildButPreservesLeases() throws {
        func ceiling(_ limit: String? = nil) throws -> String {
            let file = path("native-limit")
            var env = [
                "EYEBUILD_ROOT": root, "HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin",
                "XBB_GOVERNOR": "1", "XBB_JOBS_MAX": "4",
            ]
            env["XBB_JOBS"] = limit
            let code = try CommandRunner.superviseNativeBuild(
                executable: "/bin/sh", arguments: ["-c", #"printf '%s' "$XBB_JOBS" > "$1""#, "probe", file],
                projectDirectory: tmp, environment: env, cwd: tmp)
            XCTAssertEqual(code, 0)
            return try String(contentsOfFile: file, encoding: .utf8)
        }
        XCTAssertEqual(try ceiling(), "")
        XCTAssertEqual(try ceiling("3"), "3")
        let parent = getppid()
        try XCTSkipIf(parent <= 1 || ProcessInfo.processInfo.activeProcessorCount < 2, "no competitor")
        let start = try XCTUnwrap(ProcessInspect.processStartTime(pid: parent))
        let ledger = try XCTUnwrap(Ledger.openBestEffort(config: config))
        ledger.register(.init(pid: parent, pidStart: start, seat: "other", kind: .session, jobs: 0, destination: nil))
        XCTAssertEqual(try ceiling(), "")
        XCTAssertEqual(try ceiling("3"), "3")
        ledger.unregister(pid: parent, start: start)
        ledger.register(.init(pid: parent, pidStart: start, seat: "other", kind: .swift, jobs: 4, destination: nil))
        defer { ledger.unregister(pid: parent, start: start) }
        XCTAssertEqual(try ceiling(), "2")
        XCTAssertEqual(try ceiling("1"), "1")
        XCTAssertEqual(try ceiling("4"), "2")
    }

    func testDirectNativeBuildWaitsAndNestedBuildReusesItsLock() throws {
        let release = try isolateExistingBuilds()
        defer { release() }
        let project = path("Sample.xcodeproj")
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        let data = #"{"configurations":["Debug"],"targets":[],"files":[]}"#
        try data.write(toFile: project + "/project.xcproj", atomically: true, encoding: .utf8)
        let args = ["build", "--project", project, "--target", "Unknown", "--diagnostics"]
        for seat in ["global", "sample"] {
            let env = ["EYEBUILD_SEAT": seat, "EYEBUILD_NO_GLOBAL_LOCK": "1"]
            let marker = path(UUID().uuidString)
            let holder = try start(
                [
                    "lock", "holder", "--", "/bin/sh", "-c",
                    "touch '\(marker)'; while [ ! -e '\(marker).go' ]; do sleep 0.02; done",
                ], tool: xbb, env: env)
            defer { holder.stop() }
            try waitUntil { access(marker, F_OK) == 0 }
            var stale = env
            stale["EYEBUILD_GLOBAL_LOCK_HELD"] = "1"
            stale["EYEBUILD_GLOBAL_LOCK_TOKEN"] = "obsolete"
            let contender = try start(args, tool: xbb, env: stale)
            defer { contender.stop() }
            try waitUntil { contender.stderr.contains("waiting for lock ") }
            XCTAssertTrue(contender.process.isRunning)
            try Data().write(to: URL(fileURLWithPath: marker + ".go"))
            XCTAssertEqual(holder.finish(), 0, holder.stderr)
            XCTAssertEqual(contender.finish(20), 64, contender.stderr)
            let nested = try start(["lock", "outer", "--", xbb] + args, tool: xbb, env: env)
            XCTAssertEqual(nested.finish(20), 64, nested.stderr)
            XCTAssertFalse(nested.stderr.contains("waiting for lock "))
            XCTAssertEqual(nested.stderr.components(separatedBy: "engine=xbb ").count, 2)
            XCTAssertTrue(nested.stderr.hasSuffix("result=failed reason=usage\n"))
        }
    }

    func testManagedAliasesAndVersion() throws {
        let version = try start(["--version"], tool: xbb)
        XCTAssertEqual(version.finish(), 0)
        XCTAssertTrue(String(decoding: version.stdout, as: UTF8.self).hasPrefix("xbb commit="))
        for name in ["swift", "xcodebuild"] {
            try script(name, #"printf '%s\n' "$@"; exit 23"#)
            let child = try start(
                ["--seat", "lane", "-p", "entry", name, "sample", "--", "build", "--help"], tool: xbb)
            XCTAssertEqual(child.finish(), 23, child.stderr)
            XCTAssertTrue(String(decoding: child.stdout, as: UTF8.self).contains("--help"))
        }
    }

    func testNativeSeatFollowsProjectAndReturnsSignalOnWait() throws {
        let folder = path("Project")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        XCTAssertEqual(try start(["seat", "add", "selected", "Project"]).finish(), 0)
        let args = ["build", "--project", folder + "/Sample.xcodeproj", "--diagnostics"]
        let lock = try LockManager.acquire(
            config: config, takeGlobal: true, seat: "selected", label: "held", purposeContext: nil)
        defer { lock.release() }
        let waiting = try start(args, tool: xbb)
        defer { waiting.stop() }
        try waitUntil { waiting.stderr.contains("waiting for lock " + self.config.seatLockPath(seat: "selected")) }
        waiting.process.terminate()
        XCTAssertEqual(waiting.finish(), 143, waiting.stderr)
        XCTAssertFalse(waiting.stderr.contains("reason=internal"))
        let env = [
            "EYEBUILD_GLOBAL_LOCK_HELD": "1", "EYEBUILD_LOCK_SEAT": "seat-selected.lock",
            "EYEBUILD_GLOBAL_LOCK_TOKEN": try XCTUnwrap(lock.globalToken), "EYEBUILD_SEAT": "other",
        ]
        let nested = try start(args, tool: xbb, env: env)
        XCTAssertEqual(nested.finish(), 64, nested.stderr)
        XCTAssertTrue(nested.stderr.contains("switch seats"))
        XCTAssertFalse(nested.stderr.contains("waiting for lock "))
    }

    func testSwiftAliasLaunchesTheBackgroundCleanerWithTheSameRoot() throws {
        let ledger = try XCTUnwrap(Ledger.openBestEffort(config: config))
        ledger.setMeta("last_clean_at", value: "0")
        try script("swift", "exit 0")
        let child = try start(["swift", "sample", "--", "build"], tool: xbb)
        XCTAssertEqual(child.finish(), 0, child.stderr)
        try waitUntil { (ledger.getMeta("last_clean_at").flatMap(Double.init) ?? 0) > 0 }
        XCTAssertFalse((try String(contentsOfFile: config.cleanLogPath, encoding: .utf8)).contains("xbb:"))
    }

    func testNestedLockPreservesJobFlagsAndCap() throws {
        let release = try isolateExistingBuilds()
        defer { release() }
        let env = ["XBB_GOVERNOR": "1", "XBB_JOBS_MAX": "1", "XBB_PRESSURE_WAIT_MAX": "0"]
        let prefix = ["lock", "outer", "--", shim, "lock", "inner", "--", shim]
        for (tool, flag) in [("swift", "--jobs"), ("xcodebuild", "-jobs")] {
            try script(tool, #"printf '%s\n' "$XBB_JOBS" "$@""#)
            let nested = try start(prefix + [tool, "build", "--", "build", flag, "7"], env: env)
            XCTAssertEqual(nested.finish(), 0, nested.stderr)
            let lines = String(decoding: nested.stdout, as: UTF8.self).split(separator: "\n")
            XCTAssertEqual(lines.first, "1")
            XCTAssertEqual(lines.filter { $0 == flag || $0 == "7" }, [Substring(flag), "7"])
        }
        let run = try start(prefix + ["run", "r", "--", "/usr/bin/printenv", "XBB_JOBS"], env: env)
        XCTAssertEqual(run.finish(), 0, run.stderr)
        XCTAssertEqual(run.stdout, Data("1\n".utf8))
    }

    func testOnlyReusedLockAncestorsAreExcludedFromBudget() throws {
        let parent = getppid()
        try XCTSkipIf(parent <= 1, "no parent process")
        let wrapper = try XCTUnwrap(ProcessInspect.parentPID(of: parent))
        try XCTSkipIf(wrapper <= 1, "no grandparent process")
        let release = try isolateExistingBuilds()
        defer { release() }
        let ledger = try XCTUnwrap(Ledger.openBestEffort(config: config))
        let owner = try LockManager.acquire(config: config, takeGlobal: true, label: "outer", purposeContext: nil)
        defer { owner.release() }
        let env = [
            "EYEBUILD_GLOBAL_LOCK_HELD": "1", "EYEBUILD_GLOBAL_LOCK_TOKEN": try XCTUnwrap(owner.globalToken),
            "EYEBUILD_RUN_ID": "invalid",
        ]
        let reused = try LockManager.acquire(
            config: config, takeGlobal: true, label: "inner", purposeContext: nil, env: env)
        defer { reused.release() }
        let peer = try start(
            ["lock", "peer", "--", "/bin/sh", "-c", "while [ ! -f done ]; do sleep 0.05; done"], env: env)
        defer {
            FileManager.default.createFile(atPath: path("done"), contents: nil)
            XCTAssertEqual(peer.finish(), 0, peer.stderr)
        }
        try waitUntil { !ledger.liveLeases().isEmpty }
        let jobs = try XCTUnwrap(ledger.liveLeases().first?.jobs)
        func register(_ pid: Int32, _ kind: RunKind, _ jobs: Int, seat: String = "global") throws {
            let start = try XCTUnwrap(ProcessInspect.processStartTime(pid: pid))
            ledger.register(.init(pid: pid, pidStart: start, seat: seat, kind: kind, jobs: jobs, destination: nil))
        }
        try register(wrapper, .lock, 8)
        try register(parent, .lock, 6)
        let all = [jobs, 6, 8].sorted()
        XCTAssertEqual(CommandRunner.otherLeaseJobs(ledger, held: owner, seat: nil).sorted(), all)
        XCTAssertEqual(CommandRunner.otherLeaseJobs(ledger, held: reused, seat: nil), [jobs])
        XCTAssertEqual(ledger.liveLeases().count, 3)

        try register(wrapper, .lock, 8, seat: "other")
        for kind in [RunKind.swift, .run, .xcodebuild] {
            try register(parent, kind, 6)
            XCTAssertEqual(CommandRunner.otherLeaseJobs(ledger, held: reused, seat: nil).sorted(), all)
        }
    }

    func testStatusTracksActiveSegmentWithoutRollover() throws {
        let held = try LockManager.acquire(config: config, takeGlobal: true, label: "active", purposeContext: nil)
        defer { held.release() }
        let ledger = try XCTUnwrap(Ledger.openBestEffort(config: config))
        let run = RunRecord(kind: .run, project: "p", purpose: "logs", signature: "test", argvSummary: "test",
                            cwd: tmp, pid: getpid(), pidStart: 0, startedAt: Date().timeIntervalSince1970)
        let id = try XCTUnwrap(ledger.recordRunStart(run))
        let log = try XCTUnwrap(RollingLogWriter(directory: path("logs"), runId: id))
        defer { log.close() }
        ledger.updateRunLogPath(id: id, logPath: log.path)
        func outputAge() throws -> Int {
            let child = try start(["status", "--json"])
            XCTAssertEqual(child.finish(), 0, child.stderr)
            let status = try JSONDecoder().decode(BuildStatusReport.self, from: child.stdout)
            return try XCTUnwrap(status.lastOutputAgeSeconds)
        }
        log.write(Data("first\n".utf8))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)],
                                              ofItemAtPath: log.path + ".0")
        XCTAssertGreaterThanOrEqual(try outputAge(), 59)
        log.write(Data("second\n".utf8))
        XCTAssertLessThan(try outputAge(), 5)
        XCTAssertEqual(readFile(log.path + ".0"), Data("first\nsecond\n".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path + ".1"))
    }

    func testInstalledParityAndReadOnlyPersonality() throws {
        try requireLegacyWriter()
        try script("xcodebuild", #"printf '%s\0' "$@""#)
        try parity(["swift", "p", "--", "--version"])
        try script("swift", #"printf '%s\0' "$@""#)
        for args in [
            ["help"], ["dir", "p"], ["xcodebuild", "p", "--", "-scheme", "Two Words", "build", "OBJROOT=custom"],
            ["swift", "p", "--", "--version"], ["run", "p", "--", "/bin/echo", "abc"],
            ["lock", "one", "--", "/usr/bin/true"], ["lock", "status"], ["lock", "status", "--json"],
            ["seat", "add", "lane", "project"], ["seat", "list"], ["seat", "list", "--json"],
            ["seat", "rm", "project"], ["status"], ["status", "--json"]
        ] { try parity(args) }
        try parity(["status", "--json"], env: ["EYEBUILD_DOCTOR_SKIP_LAUNCHCTL": "0"])
        try parity(["unknown"], code: 2)
    }

    func testReadOnlyHostPersonality() throws {
        for args in [["swift", "p", "--", "test"], ["xcodebuild", "p", "--", "build"],
                     ["run", "p", "--", "/usr/bin/true"], ["lock", "l", "--", "/usr/bin/true"],
                     ["doctor", "--fix"], ["seat", "add", "lane"], ["dir", "p"]] {
            let child = try start(["host", "--project", "p"] + args, tool: xbb)
            XCTAssertEqual(child.finish(), 1, args.description)
            XCTAssertTrue(child.stderr.contains("read-only"))
        }
        for args in [["status"], ["seat", "list"], ["lock", "status"]] {
            XCTAssertEqual(try start(["host"] + args, tool: xbb).finish(), 0)
        }
    }

    func testOldNewExclusionAndNestedReuseBothDirections() throws {
        guard FileManager.default.isExecutableFile(atPath: installed) else { throw XCTSkip("installed eyebuild required") }
        let release = try isolateExistingBuilds()
        defer { release() }
        for seat in ["global", "lane"] {
            let prefix = ["--seat", seat]
            for (parent, child) in [(installed, shim), (shim, installed)] {
                let marker = path(UUID().uuidString)
                let holder = try start(prefix + ["run", "holder", "--", "/bin/sh", "-c",
                    "touch '\(marker)'; while [ ! -e '\(marker).go' ]; do sleep 0.02; done"], tool: parent)
                defer { holder.stop() }
                try waitUntil { access(marker, F_OK) == 0 }
                let contender = try start(prefix + ["run", "other", "--", "/usr/bin/true"], tool: child)
                defer { contender.stop() }
                try waitUntil { contender.stderr.contains("waiting for lock " + self.config.seatLockPath(seat: seat)) }
                XCTAssertTrue(contender.process.isRunning)
                try Data().write(to: URL(fileURLWithPath: marker + ".go"))
                XCTAssertEqual(holder.finish(), 0)
                XCTAssertEqual(contender.finish(), 0)

                let nested = try start(prefix + ["lock", "outer", "--", child] + prefix +
                    ["run", "inner", "--", "/bin/sh", "-c", #"test "$EYEBUILD_GLOBAL_LOCK_HELD" = 1 && test -n "$EYEBUILD_GLOBAL_LOCK_TOKEN""#], tool: parent)
                XCTAssertEqual(nested.finish(), 0, nested.stderr)
                XCTAssertFalse(nested.stderr.contains("waiting for lock"))
            }
        }
    }

    /// A real Mach-O name is required for p_comm. A script appears as its interpreter.
    private func external(compile: Bool) throws -> Child {
        let source = path("fixture.c")
        try """
        #include <unistd.h>
        #include <string.h>
        #include <sys/wait.h>
        int main(int argc, char **argv) {
            if (argc > 1 && !strcmp(argv[1], "build")) {
                if (!fork()) { execl("./swift-frontend", "swift-frontend", NULL); _exit(1); }
                wait(NULL);
            } else sleep(15);
            return 0;
        }
        """.write(toFile: source, atomically: true, encoding: .utf8)
        let compiler = try start([source, "-o", path("xcodebuild")], tool: "/usr/bin/clang")
        XCTAssertEqual(compiler.finish(), 0, compiler.stderr)
        try FileManager.default.copyItem(atPath: path("xcodebuild"), toPath: path("swift-frontend"))
        let build = try start(compile ? ["build"] : ["test-without-building", "-xctestrun", "X", "-destination", "id=Y"],
                              tool: path("xcodebuild"))
        try waitUntil {
            ExternalBuilds.snapshot(root: -1).processes.contains {
                $0.pid == build.process.processIdentifier && $0.phase == (compile ? .compiling : .session)
            }
        }
        return build
    }

    private func stopExternal(_ build: Child) {
        let pid = build.process.processIdentifier
        for child in ProcessInspect.allPIDs() where ProcessInspect.parentPID(of: child) == pid {
            kill(child, SIGKILL)
        }
        if build.process.isRunning { build.stop() }
    }

    func testIdleAndCPUGrowthClassification() throws {
        let fixture = try external(compile: false)
        stopExternal(fixture)
        let idle = try start(["-scheme", "test-without-building", "test"], tool: path("xcodebuild"))
        defer { idle.stop() }
        let pid = idle.process.processIdentifier
        var previous = ExternalBuilds.snapshot(root: -1)
        XCTAssertEqual(previous.processes.first { $0.pid == pid }?.phase, .testing)
        // Simulate an earlier reading more than 0.5 CPU-s below the current one.
        previous.cpu[pid] = (previous.cpu[pid] ?? 0) - 0.6
        let next = ExternalBuilds.snapshot(root: -1, previous: previous)
        XCTAssertEqual(next.processes.first { $0.pid == pid }?.phase, .compiling)
        XCTAssertFalse(ExternalBuilds.snapshot(root: -1, excluding: [pid]).processes.contains { $0.pid == pid })
        XCTAssertEqual(LockManager.actions(in: ["-scheme", "build", "test-without-building", "archive"]),
                       ["test-without-building", "archive"])
    }

    func testResourceLockSymlinkIsRefused() throws {
        let target = path("target")
        try Data().write(to: URL(fileURLWithPath: target))
        XCTAssertEqual(symlink(target, path("link")), 0)
        XCTAssertThrowsError(try LockManager.acquire(config: config, takeGlobal: false, label: "test",
                                                     purposeContext: nil, extraLockPaths: [path("link")]))
    }

    func testStall1ExternalSessionDoesNotBlock() throws {
        let release = try isolateExistingBuilds()
        defer { release() }
        let build = try external(compile: false)
        defer { stopExternal(build) }
        let startTime = ContinuousClock.now
        let command = try start(["lock", "l", "--", "/usr/bin/true"])
        XCTAssertEqual(command.finish(), 0, command.stderr)
        XCTAssertLessThan(startTime.duration(to: .now), .seconds(1))
    }

    func testStall2CompileWaitEndsOnExit() throws {
        let release = try isolateExistingBuilds()
        defer { release() }
        let build = try external(compile: true)
        defer { stopExternal(build) }
        let command = try start(["lock", "l", "--", "/usr/bin/true"])
        try waitUntil { command.stderr.contains("waiting for a build") }
        XCTAssertTrue(command.process.isRunning)
        stopExternal(build)
        let exit = ContinuousClock.now
        XCTAssertEqual(command.finish(), 0, command.stderr)
        XCTAssertLessThan(exit.duration(to: .now), .milliseconds(200))
    }

    func testStall3CompilerTimeoutPreservesExit() throws {
        let release = try isolateExistingBuilds()
        defer { release() }
        let build = try external(compile: true)
        defer { stopExternal(build) }
        let startTime = ContinuousClock.now
        let command = try start(["lock", "l", "--", "/bin/sh", "-c", "exit 17"], env: ["XBB_EXTERNAL_WAIT_MAX": "2"])
        XCTAssertEqual(command.finish(), 17, command.stderr)
        XCTAssertTrue((Duration.seconds(2)...Duration.seconds(3)).contains(startTime.duration(to: .now)))
        XCTAssertTrue(command.stderr.contains("proceeding; external build \(build.process.processIdentifier) still compiling after 2s"))
        let ledger = try XCTUnwrap(Ledger.openBestEffort(config: config))
        XCTAssertTrue(ledger.recentRuns(project: nil, purpose: nil, limit: 1).first?.argvSummary.contains("external_wait_timeout") == true)
    }

    private func session(_ purpose: String, env: [String: String] = [:]) throws -> Child {
        try start(["--seat", "lane", "xcodebuild", purpose, "--", "-scheme", "build",
                   "test-without-building", "-destination", "platform=iOS,id=Y"], env: env)
    }

    func testStall4SessionAllowsSameSeatSwiftBuildAndReportsStatus() throws {
        // Keep the session alive until the assertions finish, even on a busy host.
        let hold = path("xcodebuild.hold")
        try script(
            "xcodebuild",
            """
            parent=$PPID
            : > "$0.hold" || exit 1
            echo ready
            while [ -f "$0.hold" ] && kill -0 "$parent" 2>/dev/null; do sleep 0.02; done
            """)
        try script("swift", "echo swift")
        let first = try session("p")
        defer { first.stop() }
        try waitUntil { !first.stdout.isEmpty }
        XCTAssertFalse(LockManager.isSeatLockHeld(config: config, seat: "lane").held)
        let status = try start(["status", "--json"])
        XCTAssertEqual(status.finish(), 0)
        let decoded = try JSONDecoder().decode(BuildStatusReport.self, from: status.stdout)
        XCTAssertEqual(decoded.sessions.count, 1)
        XCTAssertEqual(decoded.sessions.first?.destination, "Y")
        let swift = try start(["--seat", "lane", "swift", "s", "--", "build"])
        XCTAssertEqual(swift.finish(), 0, swift.stderr)
        XCTAssertEqual(swift.stdout, Data("swift\n".utf8))
        XCTAssertTrue(first.process.isRunning)
        try FileManager.default.removeItem(atPath: hold)
        XCTAssertEqual(first.finish(), 0)
        let optOut = try session("p", env: ["XBB_SESSION_LOCK": "seat"])
        defer { optOut.stop() }
        try waitUntil { !optOut.stdout.isEmpty }
        XCTAssertTrue(LockManager.isSeatLockHeld(config: config, seat: "lane").held)
        try FileManager.default.removeItem(atPath: hold)
        XCTAssertEqual(optOut.finish(), 0)
    }

    func testStall5SameDestinationSerializesAcrossPurposes() throws {
        try script("xcodebuild", "echo ready; exec sleep 0.5")
        let first = try session("first")
        defer { first.stop() }
        try waitUntil { !first.stdout.isEmpty }
        let second = try session("second")
        defer { second.stop() }
        try waitUntil { second.stderr.contains("device-\(Paths.sha256Hex("Y")).lock") }
        XCTAssertTrue(second.stdout.isEmpty)
        XCTAssertEqual(first.finish(), 0)
        XCTAssertEqual(second.finish(), 0)
        XCTAssertFalse(second.stdout.isEmpty)
    }

    func testInterruptedLockWaitRemovesLedgerEvent() throws {
        let held = try LockManager.acquire(config: config, takeGlobal: true, label: "holder", purposeContext: nil)
        defer { held.release() }
        let ledger = try XCTUnwrap(Ledger.openBestEffort(config: config))
        let waiter = try start(["run", "waiter", "--", "/usr/bin/true"])
        defer { waiter.stop() }
        func waiting() -> Bool {
            ledger.activeLockEvents(lockName: "global-build.lock") { _, _ in true }
                .contains { $0.pid == waiter.process.processIdentifier && $0.state == "waiting" }
        }
        try waitUntil { waiting() }
        waiter.process.terminate()
        XCTAssertEqual(waiter.finish(2), 143)
        XCTAssertFalse(waiting())
        XCTAssertTrue(LockManager.isGlobalLockHeld(config: config).held)
    }

    func testNoGlobalLeaseExcludesCompilerDescendantsAndPrunesStaleStarts() throws {
        let ledger = try XCTUnwrap(Ledger.openBestEffort(config: config))
        ledger.register(.init(pid: getpid(), pidStart: 1, seat: "global", kind: .session, jobs: 0, destination: "Y"))
        XCTAssertTrue(ledger.liveLeases().isEmpty)
        let release = try isolateExistingBuilds()
        defer { release() }
        let fixture = try external(compile: false)
        stopExternal(fixture)
        let build = try start(["run", "tool", "--", path("xcodebuild"), "build"], env: ["EYEBUILD_NO_GLOBAL_LOCK": "1"])
        defer { build.stop() }
        let parent = build.process.processIdentifier
        try waitUntil {
            ExternalBuilds.snapshot(root: -1).processes.contains {
                ProcessInspect.parentPID(of: $0.pid) == parent && $0.phase == .compiling
            }
        }
        let children = ProcessInspect.allPIDs().filter { ProcessInspect.isAncestor(pid: parent, of: $0) }
        defer {
            for pid in children where ProcessInspect.isAncestor(pid: parent, of: pid) { kill(pid, SIGKILL) }
        }
        XCTAssertTrue(ledger.liveLeases().contains { $0.pid == parent && $0.kind == .run })
        XCTAssertFalse(LockManager.isGlobalLockHeld(config: config).held)
        let command = try start(["lock", "l", "--", "/usr/bin/true"])
        XCTAssertEqual(command.finish(2), 0, command.stderr)
        XCTAssertFalse(command.stderr.contains("waiting"))
        for pid in children where ProcessInspect.processName(pid: pid) == "swift-frontend" { kill(pid, SIGTERM) }
        XCTAssertEqual(build.finish(2), 0)
        XCTAssertTrue(ledger.liveLeases().isEmpty)
    }

    func testV1SchemaAndLegacyWriterSurviveHostMigration() throws {
        try requireLegacyWriter()
        let oldRoot = path("v1")
        let env = ["EYEBUILD_ROOT": oldRoot]
        let cfg = EyebuildConfig(environment: env)
        func schema() throws -> [String: String] {
            var handle: OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(cfg.sqlitePath, &handle, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
            defer { sqlite3_close(handle) }
            var statement: OpaquePointer?
            let sql = "SELECT name,sql FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'"
            XCTAssertEqual(sqlite3_prepare_v2(handle, sql, -1, &statement, nil), SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            var tables: [String: String] = [:]
            while sqlite3_step(statement) == SQLITE_ROW {
                tables[String(cString: sqlite3_column_text(statement, 0))] = String(cString: sqlite3_column_text(statement, 1))
            }
            var version: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(handle, "PRAGMA user_version", -1, &version, nil), SQLITE_OK)
            defer { sqlite3_finalize(version) }
            XCTAssertEqual(sqlite3_step(version), SQLITE_ROW)
            XCTAssertEqual(sqlite3_column_int(version, 0), 1)
            return tables
        }
        let args = ["run", "old", "--", "/usr/bin/true"]
        XCTAssertEqual(try start(args, tool: installed, env: env).finish(), 0)
        let before = try schema()
        XCTAssertEqual(Set(before.keys), ["meta", "runs", "purposes", "failures", "lock_events"])
        XCTAssertEqual(try start(args, env: env).finish(), 0)
        let after = try schema()
        XCTAssertEqual(Set(after.keys).subtracting(before.keys), ["xbb_leases", "xbb_sessions"])
        for (name, ddl) in before { XCTAssertEqual(ddl, after[name]) }
        XCTAssertEqual(try start(args, tool: installed, env: env).finish(), 0)
        let ledger = try XCTUnwrap(Ledger.openBestEffort(config: cfg))
        XCTAssertEqual(ledger.recentRuns(project: nil, purpose: "old", limit: 10).count, 3)
    }

    func testQueriesAndSessionsSkipGovernorAdmission() throws {
        for tool in ["swift", "xcodebuild"] {
            try script(tool, #"echo "$XBB_JOBS""#)
        }
        let env = ["XBB_GOVERNOR": "1"]
        for args in [
            ["swift", "version", "--", "--version"],
            ["xcodebuild", "list", "--", "-list"],
            ["xcodebuild", "session", "--", "test-without-building", "-destination", "id=Y"],
        ] {
            let child = try start(args, env: env)
            XCTAssertEqual(child.finish(), 0, child.stderr)
            XCTAssertEqual(child.stdout, Data("0\n".utf8), args.description)
            XCTAssertFalse(child.stderr.contains("memory pressure is critical"))
        }
    }

    func testEnvironmentExportsAndQueryBypass() throws {
        try script("swift", #"printf '%s\n' "$@""#)
        let held = try LockManager.acquire(config: config, takeGlobal: true, label: "test", purposeContext: nil)
        let query = try start(["swift", "query", "--", "--version"])
        XCTAssertEqual(query.finish(2), 0)
        XCTAssertEqual(query.stdout, Data("--version\n".utf8))
        held.release()
        let child = try start(["run", "exports", "--", "/bin/sh", "-c",
                               #"echo "$SWIFTPM_SCRATCH_PATH $XBB_GOVERNOR $XBB_CAS $XBB_JOBS $CARGO_BUILD_JOBS""#],
                              env: ["CARGO_BUILD_JOBS": "3"])
        XCTAssertEqual(child.finish(), 0)
        let project = (tmp as NSString).lastPathComponent
        XCTAssertEqual(child.stdout, Data("\(config.rootPath)/\(project)/exports/swiftpm 0 0 \(ProcessInfo.processInfo.activeProcessorCount) 3\n".utf8))
    }

    func testOversizedPackedRefsFallBackAndOversizedStatusIsDiscarded() throws {
        let repo = path("packed")
        let git = repo + "/.git"
        try FileManager.default.createDirectory(atPath: git, withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: URL(fileURLWithPath: git + "/HEAD"))
        let refs = URL(fileURLWithPath: git + "/packed-refs")
        try Data((String(repeating: "a", count: 40) + " refs/heads/main\n").utf8).write(to: refs)
        let handle = try FileHandle(forWritingTo: refs)
        try handle.truncate(atOffset: 8 * 1024 * 1024 + 1)
        try handle.close()
        try script("git", """
        case "$3" in
          rev-parse) echo 1234567890 ;;
          symbolic-ref) echo main ;;
          status) echo "$$" > '\(path("probe.pid"))'; exec /usr/bin/yes ;;
          *) exit 1 ;;
        esac
        """)
        let child = try start(["run", "probe", "--", "/usr/bin/true"], cwd: repo)
        XCTAssertEqual(child.finish(), 0, child.stderr)
        let ledger = try XCTUnwrap(Ledger.openBestEffort(config: config))
        let record = try XCTUnwrap(ledger.recentRuns(project: "packed", purpose: "probe", limit: 1).first)
        XCTAssertEqual(record.gitHead, "1234567890")
        XCTAssertNil(record.gitDirty)
        let pid = try XCTUnwrap(Int32(String(decoding: readFile(path("probe.pid")), as: UTF8.self).trimmingCharacters(in: .newlines)))
        let result = kill(pid, 0)
        let error = errno
        XCTAssertEqual(result, -1)
        XCTAssertEqual(error, ESRCH)
    }

    func testPlainFolderSkipsGitButBareAndExplicitRepositoriesStillResolve() throws {
        let plain = path("Plain")
        let bare = path("Example/Bare")
        let calls = path("git.log")
        try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
        let setup = try start(["init", "--bare", bare], tool: "/usr/bin/git")
        XCTAssertEqual(setup.finish(), 0, setup.stderr)
        try script(
            "git",
            """
            echo "$@" >> '\(calls)'
            exec /usr/bin/git "$@"
            """)

        func check(_ cwd: String, project: String, env: [String: String] = [:]) throws {
            let child = try start(["dir", "probe"], env: env, cwd: cwd)
            XCTAssertEqual(child.finish(), 0, child.stderr)
            XCTAssertEqual(String(decoding: child.stdout, as: UTF8.self), "\(config.rootPath)/\(project)/probe\n")
        }

        try check(plain, project: "Plain")
        XCTAssertTrue(readFile(calls).isEmpty)
        try check(bare + "/objects", project: "Example")
        try check(plain, project: "Example", env: ["GIT_DIR": bare])
        let lookup = String(decoding: readFile(calls), as: UTF8.self)
        XCTAssertTrue(lookup.contains("-C \(bare)/objects rev-parse"))
        XCTAssertTrue(lookup.contains("-C \(plain) rev-parse"))
    }

    func testGitFastPathForNormalAndLinkedCheckouts() throws {
        let normal = path("project"), linked = path("linked")
        for args in [["init", "-b", "main", normal],
                     ["-C", normal, "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid", "commit", "--allow-empty", "-m", "init"],
                     ["-C", normal, "worktree", "add", "-b", "feature", linked]] {
            let git = try start(args, tool: "/usr/bin/git")
            XCTAssertEqual(git.finish(), 0, git.stderr)
        }
        try script("git", "echo \"$@\" >> '\(path("git.log"))'; exit 1")
        for (checkout, branch) in [(normal, "main"), (linked, "feature")] {
            try parity(["dir", "git"], cwd: checkout)
            XCTAssertTrue(readFile(path("git.log")).isEmpty)
            let run = try start(["run", "git", "--", "/usr/bin/true"], cwd: checkout)
            XCTAssertEqual(run.finish(), 0, run.stderr)
            let calls = String(decoding: readFile(path("git.log")), as: UTF8.self)
            XCTAssertEqual(calls, "-C \(checkout) status --porcelain --untracked-files=no\n")
            try FileManager.default.removeItem(atPath: path("git.log"))
            let ledger = try XCTUnwrap(Ledger.openBestEffort(config: config))
            let record = try XCTUnwrap(ledger.recentRuns(project: "project", purpose: "git", limit: 1).first)
            XCTAssertEqual(record.gitBranch, branch)
            XCTAssertEqual(record.gitHead?.count, 10)
        }
    }

    func testSilentChildHasNoTimerWakeupsAndGrandchildDrainIsBounded() throws {
        let silent = try Supervisor.run(executable: "/bin/sleep", arguments: ["2"], environment: [:],
                                        captureOutput: true, logDirectory: nil, runId: nil)
        XCTAssertEqual(silent.exitCode, 0)
        XCTAssertEqual(silent.timerWakeups, 0)
        XCTAssertGreaterThanOrEqual(silent.durationMs, 1900)
        let lingering = try Supervisor.run(executable: "/bin/sh", arguments: ["-c", "/bin/sleep 1 & exit 0"],
                                           environment: [:], captureOutput: true, logDirectory: nil, runId: nil)
        XCTAssertEqual(lingering.timerWakeups, 1)
        XCTAssertLessThan(lingering.durationMs, 900)
    }

    func test64MiBRingFootprintAndDiskBounds() throws {
        func peak() throws -> UInt64 {
            var usage = rusage_info_v4()
            let status = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
                }
            }
            XCTAssertEqual(status, 0)
            return usage.ri_lifetime_max_phys_footprint
        }
        let writer = try XCTUnwrap(RollingLogWriter(directory: path("logs"), runId: 1))
        let data = Data(repeating: 0x78, count: 65536)
        let before = try peak()
        for _ in 0..<1024 { writer.write(data) }
        writer.close()
        let after = try peak()
        XCTAssertGreaterThan(before, 0)
        XCTAssertLessThan(after - before, 2 * 1024 * 1024)
        var bytes = 0
        for suffix in [".0", ".1", ""] {
            var info = stat()
            XCTAssertEqual(lstat(writer.path + suffix, &info), 0)
            if suffix.isEmpty { XCTAssertEqual(info.st_mode & S_IFMT, S_IFLNK) }
            else { XCTAssertEqual(info.st_size, 2 * 1024 * 1024) }
            bytes += Int(info.st_size)
        }
        XCTAssertLessThanOrEqual(bytes, 4 * 1024 * 1024 + 200)
    }
}
