import Darwin
@testable import XBBHost
import XBBCacheKit
import Foundation
import XCTest

// MARK: - Test support

/// Tiny thread-safe cell so closures that must be `Sendable` can report results.
private final class Box<Value>: @unchecked Sendable {
    private let mutex = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { mutex.lock(); defer { mutex.unlock() }; return stored }
        set { mutex.lock(); defer { mutex.unlock() }; stored = newValue }
    }
    func mutate(_ body: (inout Value) -> Void) {
        mutex.lock()
        defer { mutex.unlock() }
        body(&stored)
    }
}

/// Runs `work` on a background thread and gives up after `seconds` (a hung lock must fail, not hang the suite).
private func runWithTimeout<T: Sendable>(_ seconds: Double, _ work: @escaping @Sendable () -> T) -> T? {
    let semaphore = DispatchSemaphore(value: 0)
    let box = Box<T?>(nil)
    DispatchQueue.global().async {
        box.value = work()
        semaphore.signal()
    }
    return semaphore.wait(timeout: .now() + seconds) == .success ? box.value : nil
}

private func waitForFile(_ path: String, timeout: Double = 5) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if FileManager.default.fileExists(atPath: path) { return true }
        usleep(10_000)
    }
    return false
}

/// Temporarily points `fd` at a file (write: truncate/create, or read-only) while `body` runs.
@discardableResult
private func redirect<T>(_ fd: Int32, to path: String, readOnly: Bool = false, _ body: () throws -> T) rethrows -> T {
    let saved = dup(fd)
    let flags = readOnly ? O_RDONLY : (O_WRONLY | O_CREAT | O_TRUNC)
    let target = open(path, flags, 0o644)
    dup2(target, fd)
    close(target)
    defer {
        dup2(saved, fd)
        close(saved)
    }
    return try body()
}

private let basicPath = "/usr/bin:/bin:/usr/sbin:/sbin"

class RuntimeTestCase: XCTestCase {
    var tmp: String!

    override func setUp() {
        super.setUp()
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("eyebuild-runtime-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        tmp = Paths.realpathOrStandardized(base)
    }

    override func tearDown() {
        if let tmp { try? FileManager.default.removeItem(atPath: tmp) }
        super.tearDown()
    }

    func makeConfig(_ extra: [String: String] = [:]) -> EyebuildConfig {
        var env = ["EYEBUILD_ROOT": (tmp as NSString).appendingPathComponent("root")]
        env.merge(extra) { _, new in new }
        return EyebuildConfig(environment: env)
    }

    func path(_ name: String) -> String { (tmp as NSString).appendingPathComponent(name) }

    func readFile(_ path: String) -> Data { FileManager.default.contents(atPath: path) ?? Data() }

    /// Starts a process that takes `flock(LOCK_EX)` on `lockPath`, optionally writes `owner` (with `PID`
    /// replaced by its own pid) to `<lockPath>.owner`, signals readiness via a file, and holds for `hold` seconds.
    func startPerlHolder(lockPath: String, owner: String?, hold: Double) throws -> (process: Process, ready: String) {
        try FileManager.default.createDirectory(atPath: (lockPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let ready = path("ready-\(UUID().uuidString.prefix(6))")
        let script = """
        use Fcntl qw(:flock);
        my ($path, $ready, $hold, $owner) = @ARGV;
        open(my $fh, '>>', $path) or die "open: $!";
        flock($fh, LOCK_EX) or die "flock: $!";
        if (length $owner) { $owner =~ s/PID/$$/g; open(my $o, '>', "$path.owner"); print $o $owner; close $o; }
        open(my $r, '>', $ready); print $r "ok"; close $r;
        select(undef, undef, undef, $hold);
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", script, lockPath, ready, String(hold), owner ?? ""]
        try process.run()
        guard waitForFile(ready) else {
            process.terminate()
            throw XCTSkip("perl holder did not start")
        }
        return (process, ready)
    }

    func spawnSleeper() -> pid_t {
        var pid: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup("sleep"), strdup("30"), nil]
        defer { argv.forEach { free($0) } }
        XCTAssertEqual(posix_spawn(&pid, "/bin/sleep", nil, nil, argv, [nil]), 0)
        return pid
    }

    func reap(_ pid: pid_t) {
        kill(pid, SIGKILL)
        var status: Int32 = 0
        waitpid(pid, &status, 0)
    }
}

// MARK: - ProcessInspect

final class ProcessInspectTests: RuntimeTestCase {
    func testStartTimeAndAliveness() throws {
        let me = getpid()
        let start = try XCTUnwrap(ProcessInspect.processStartTime(pid: me))
        XCTAssertGreaterThan(start, 1_600_000_000 * 1_000_000)
        XCTAssertTrue(ProcessInspect.isProcessAlive(pid: me))
        XCTAssertTrue(ProcessInspect.isProcessAlive(pid: me, expectedStartTime: start))
        XCTAssertFalse(ProcessInspect.isProcessAlive(pid: me, expectedStartTime: start + 1), "start time mismatch must defeat PID reuse")
        XCTAssertFalse(ProcessInspect.isProcessAlive(pid: 0))
        XCTAssertNil(ProcessInspect.processStartTime(pid: 999_999))
    }

    func testDeadProcessIsNotAlive() {
        let pid = spawnSleeper()
        XCTAssertTrue(ProcessInspect.isProcessAlive(pid: pid))
        let start = ProcessInspect.processStartTime(pid: pid)
        reap(pid)
        XCTAssertFalse(ProcessInspect.isProcessAlive(pid: pid))
        XCTAssertFalse(ProcessInspect.isProcessAlive(pid: pid, expectedStartTime: start))
    }

    func testParentAndAncestor() throws {
        XCTAssertEqual(ProcessInspect.parentPID(of: getpid()), getppid())
        XCTAssertTrue(ProcessInspect.isAncestor(pid: getppid()))
        XCTAssertFalse(ProcessInspect.isAncestor(pid: getpid()), "a process is not its own ancestor")
        XCTAssertFalse(ProcessInspect.isAncestor(pid: 0))
        let sleeper = spawnSleeper()
        defer { reap(sleeper) }
        XCTAssertTrue(ProcessInspect.isAncestor(pid: getpid(), of: sleeper))
        XCTAssertFalse(ProcessInspect.isAncestor(pid: sleeper, of: getpid()))
    }

    func testExternalBuildDetectionByExactNameAndLegacyFilters() throws {
        // The OS kills *copies* of system binaries and resolves symlinks to the real binary's name, so build
        // a tiny sleeper whose executable name is exactly the tool we want to imitate (p_comm = "xcodebuild").
        let source = path("sleeper.c")
        try "#include <unistd.h>\nint main(void) { sleep(20); return 0; }\n".write(toFile: source, atomically: true, encoding: .utf8)
        let fake = path("xcodebuild")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        compiler.arguments = ["-o", fake, source]
        compiler.standardError = FileHandle.nullDevice
        do { try compiler.run() } catch { throw XCTSkip("no C compiler available") }
        compiler.waitUntilExit()
        try XCTSkipIf(compiler.terminationStatus != 0, "could not compile helper")
        let marker = UUID().uuidString
        /// Starts the sleeper detached (reparented to launchd) so it is not a descendant of this process.
        func launchDetached(_ extra: [String]) {
            let script = "\"$0\" \"$@\" >/dev/null 2>&1 &"
            let launcher = Process()
            launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
            launcher.arguments = ["-c", script, fake] + extra + [marker]
            try? launcher.run()
            launcher.waitUntilExit()
        }
        func fakePIDs() -> [pid_t] {
            ProcessInspect.allPIDs().filter { pid in
                ProcessInspect.processName(pid: pid) == "xcodebuild" && (ProcessInspect.arguments(of: pid) ?? []).contains(marker)
            }
        }
        launchDetached(["plain-build"])
        launchDetached(["-showBuildSettings"])
        launchDetached(["-list"])
        launchDetached(["AgentDeviceRunner"])
        // Also one that IS our descendant: must be hidden from us.
        var childPid: pid_t = 0
        do {
            let argv: [UnsafeMutablePointer<CChar>?] = [strdup(fake), strdup("child-build"), strdup(marker), nil]
            defer { argv.forEach { free($0) } }
            XCTAssertEqual(posix_spawn(&childPid, fake, nil, nil, argv, [nil]), 0)
        }
        defer {
            reap(childPid)
            fakePIDs().forEach { reap($0) }
        }

        var all: [pid_t] = []
        let deadline = Date().addingTimeInterval(5)
        repeat {
            all = fakePIDs()
            if all.count >= 5 { break }
            usleep(50_000)
        } while Date() < deadline
        XCTAssertEqual(all.count, 5)

        func args(_ pid: pid_t) -> [String] { ProcessInspect.arguments(of: pid) ?? [] }
        let reported = ProcessInspect.runningExternalBuildProcesses()
        let reportedPIDs = Set(reported.map(\.pid))
        let plain = try XCTUnwrap(all.first { args($0).contains("plain-build") })
        XCTAssertTrue(reportedPIDs.contains(plain), "a plain external build is reported")
        for hidden in ["-showBuildSettings", "-list", "AgentDeviceRunner"] {
            let pid = try XCTUnwrap(all.first { args($0).contains(hidden) })
            XCTAssertFalse(reportedPIDs.contains(pid), "\(hidden) must be ignored like legacy busy()")
        }
        XCTAssertFalse(reportedPIDs.contains(childPid), "our own descendants are excluded")
        XCTAssertFalse(reportedPIDs.contains(getpid()))
        let entry = try XCTUnwrap(reported.first { $0.pid == plain })
        XCTAssertEqual(entry.name, "xcodebuild")
        XCTAssertTrue(entry.commandLine.contains("plain-build"))
        XCTAssertNotNil(entry.startedAt)

        // From the descendant's point of view (root = us is the default), nothing changes; with another root
        // the former descendant becomes visible.
        let asOutsider = ProcessInspect.runningExternalBuildProcesses(excludingSelfAndDescendantsOf: plain)
        XCTAssertTrue(asOutsider.map(\.pid).contains(childPid))
        XCTAssertFalse(asOutsider.map(\.pid).contains(plain), "the root itself is excluded")
    }
}

// MARK: - Locks

final class LockTests: RuntimeTestCase {
    private func acquire(
        _ config: EyebuildConfig,
        global: Bool = true,
        purpose: (project: String, purpose: String, path: String)? = nil,
        extra: [String] = [],
        env: [String: String] = [:],
        onWait: ((String, LockOwnerInfo?) -> Void)? = nil
    ) throws -> HeldLocks {
        try LockManager.acquire(
            config: config, takeGlobal: global, label: "eyebuild test", purposeContext: purpose,
            extraLockPaths: extra, env: env, onWaitStart: onWait
        )
    }

    func testInternalPipeEndsAreCloseOnExec() throws {
        let pipe = try Pipe.closeOnExec()
        for handle in [pipe.fileHandleForReading, pipe.fileHandleForWriting] {
            let flags = fcntl(handle.fileDescriptor, F_GETFD)
            XCTAssertGreaterThanOrEqual(flags, 0)
            XCTAssertNotEqual(flags & FD_CLOEXEC, 0)
        }
    }

    func testAllDescriptorsAreCloexecAndNeverReachChildren() throws {
        let config = makeConfig()
        let purposePath = path("root/proj/unit")
        try FileManager.default.createDirectory(atPath: purposePath, withIntermediateDirectories: true)
        let held = try acquire(config, purpose: ("proj", "unit", purposePath), extra: [path("root/.locks/extra.lock")])
        XCTAssertGreaterThanOrEqual(held.fileDescriptors.count, 4) // global + purpose + legacy + extra
        for fd in held.fileDescriptors {
            XCTAssertNotEqual(fcntl(fd, F_GETFD) & FD_CLOEXEC, 0, "fd \(fd) must be FD_CLOEXEC")
        }

        // Positive control: a descriptor WITHOUT CLOEXEC is visible in a child (proves the probe works).
        let controlPath = path("control.lock")
        let controlFD = open(controlPath, O_CREAT | O_RDWR, 0o644)
        defer { close(controlFD) }

        let child = spawnSleeper()
        defer { reap(child) }
        let lsof = Process()
        lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        lsof.arguments = ["-p", String(child), "-Fn"]
        let out = Pipe()
        lsof.standardOutput = out
        lsof.standardError = FileHandle.nullDevice
        do { try lsof.run() } catch { throw XCTSkip("lsof unavailable") }
        let listing = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        lsof.waitUntilExit()
        try XCTSkipIf(listing.isEmpty, "lsof produced no output")
        XCTAssertTrue(listing.contains("control.lock"), "control: inherited fd should be listed:\n\(listing)")
        XCTAssertFalse(listing.contains("global-build.lock"), "child leaked the global lock fd")
        XCTAssertFalse(listing.contains("purpose-"), "child leaked a purpose lock fd")
        XCTAssertFalse(listing.contains(".eyebuild.lock"), "child leaked the legacy lock fd")
        XCTAssertFalse(listing.contains("extra.lock"), "child leaked an extra lock fd")
        held.release()
    }

    func testGlobalLockWritesAtomicFourLineOwnerReadableByV1() throws {
        let config = makeConfig()
        let held = try acquire(config)
        XCTAssertTrue(held.globalAcquired)
        let token = try XCTUnwrap(held.globalToken)
        let raw = try String(contentsOfFile: config.globalOwnerPath, encoding: .utf8)
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(lines.count, 5) // 4 lines + trailing newline
        XCTAssertEqual(lines[0], String(getpid()))
        XCTAssertEqual(lines[1], "eyebuild test")
        XCTAssertNotNil(lines[2].range(of: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$"#, options: .regularExpression))
        XCTAssertEqual(lines[3], token)
        // What v1 prints: first three lines joined by " | " == legacySummary.
        let owner = try XCTUnwrap(LockManager.readGlobalOwner(config: config))
        XCTAssertEqual(owner.legacySummary, lines.prefix(3).joined(separator: " | "))
        XCTAssertEqual(owner.token, token)

        let probe = LockManager.isGlobalLockHeld(config: config)
        XCTAssertTrue(probe.held)
        XCTAssertEqual(probe.owner?.pid, getpid())

        held.release()
        XCTAssertFalse(LockManager.isGlobalLockHeld(config: config).held)
        XCTAssertNil(LockManager.readGlobalOwner(config: config), "release removes our own owner record")
    }

    func testReadsLegacyThreeLineOwnerWithoutToken() throws {
        let config = makeConfig()
        try FileManager.default.createDirectory(atPath: config.locksDir, withIntermediateDirectories: true)
        try "4242\neyebuild swift unit\n2026-05-01 10:00:00\n".write(toFile: config.globalOwnerPath, atomically: true, encoding: .utf8)
        let owner = try XCTUnwrap(LockManager.readGlobalOwner(config: config))
        XCTAssertEqual(owner, LockOwnerInfo(pid: 4242, label: "eyebuild swift unit", startedAtText: "2026-05-01 10:00:00", token: nil))
        try "garbage".write(toFile: config.globalOwnerPath, atomically: true, encoding: .utf8)
        XCTAssertNil(LockManager.readGlobalOwner(config: config))
    }

    func testGlobalLockIsMutuallyExclusiveAcrossConcurrentAcquirers() throws {
        let config = makeConfig()
        final class State: @unchecked Sendable {
            let mutex = NSLock()
            var inside = 0, maxInside = 0, completed = 0
        }
        let state = State()
        let finished = runWithTimeout(60) {
            DispatchQueue.concurrentPerform(iterations: 6) { _ in
                guard let held = try? LockManager.acquire(
                    config: config, takeGlobal: true, label: "worker", purposeContext: nil, env: [:]
                ) else { return }
                state.mutex.lock(); state.inside += 1; state.maxInside = max(state.maxInside, state.inside); state.mutex.unlock()
                usleep(30_000)
                state.mutex.lock(); state.inside -= 1; state.completed += 1; state.mutex.unlock()
                held.release()
            }
            return true
        }
        XCTAssertEqual(finished, true, "deadlock")
        XCTAssertEqual(state.maxInside, 1)
        XCTAssertEqual(state.completed, 6)
    }

    func testWaiterRetriesAfterLockInodeReplacement() throws {
        let config = makeConfig()
        let path = config.locksDir + "/resource.lock"
        let old = try acquire(config, global: false, extra: [path])
        defer { old.release() }
        let waiting = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let acquired = Box<HeldLocks?>(nil)
        DispatchQueue.global().async {
            defer { done.signal() }
            acquired.value = try? LockManager.acquire(
                config: config, takeGlobal: false, label: "waiter", purposeContext: nil, extraLockPaths: [path],
                onWaitStart: { _, _ in waiting.signal() })
        }
        XCTAssertEqual(waiting.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(unlink(path), 0)
        let replacement = try acquire(config, global: false, extra: [path])
        defer { replacement.release() }
        old.release()
        // The waiter must now contend on the replacement, never enter via the deleted inode.
        XCTAssertEqual(waiting.wait(timeout: .now() + 3), .success)
        XCTAssertNil(acquired.value)
        replacement.release()
        XCTAssertEqual(done.wait(timeout: .now() + 3), .success)
        let current = try XCTUnwrap(acquired.value)
        defer { current.release() }
        var opened = stat(), named = stat()
        XCTAssertEqual(fstat(try XCTUnwrap(current.fileDescriptors.first), &opened), 0)
        XCTAssertEqual(lstat(path, &named), 0)
        XCTAssertEqual(opened.st_dev, named.st_dev)
        XCTAssertEqual(opened.st_ino, named.st_ino)
    }

    func testBlocksOnForeignProcessAndReportsLegacyWaitMessage() throws {
        let config = makeConfig()
        let holder = try startPerlHolder(
            lockPath: config.globalLockPath, owner: "PID\nlegacy-label\n2026-01-02 03:04:05\n", hold: 1.2
        )
        defer { holder.process.terminate(); holder.process.waitUntilExit() }
        XCTAssertTrue(LockManager.isGlobalLockHeld(config: config).held)

        let waits = Box<[String]>([])
        let holders = Box<[LockOwnerInfo?]>([])
        let stderrFile = path("stderr.txt")
        let held = try redirect(STDERR_FILENO, to: stderrFile) {
            try acquire(config) { lock, owner in
                waits.mutate { $0.append(lock) }
                holders.mutate { $0.append(owner) }
            }
        }
        XCTAssertGreaterThanOrEqual(held.waitMs, 600)
        XCTAssertLessThan(held.waitMs, 10_000)
        XCTAssertEqual(waits.value, [config.globalLockPath])
        let pid = holder.process.processIdentifier
        XCTAssertEqual(holders.value.first??.pid, pid)
        XCTAssertEqual(holders.value.first??.label, "legacy-label")
        let message = String(decoding: readFile(stderrFile), as: UTF8.self)
        XCTAssertTrue(
            message.contains("eyebuild: waiting for lock \(config.globalLockPath) held by \(pid) | legacy-label | 2026-01-02 03:04:05"),
            "unexpected wait message: \(message)"
        )
        XCTAssertTrue(held.globalAcquired)
        XCTAssertEqual(LockManager.readGlobalOwner(config: config)?.pid, getpid())
        held.release()
    }

    func testIsGlobalLockHeldIgnoresStaleOwnerFile() throws {
        let config = makeConfig()
        try FileManager.default.createDirectory(atPath: config.locksDir, withIntermediateDirectories: true)
        try "99999\ncrashed build\n2020-01-01 00:00:00\ntoken\n".write(toFile: config.globalOwnerPath, atomically: true, encoding: .utf8)
        XCTAssertNotNil(LockManager.readGlobalOwner(config: config))
        XCTAssertFalse(LockManager.isGlobalLockHeld(config: config).held, "no lock file at all")
        FileManager.default.createFile(atPath: config.globalLockPath, contents: nil)
        let stale = LockManager.isGlobalLockHeld(config: config)
        XCTAssertFalse(stale.held, "kernel lock decides, not the owner file")
        XCTAssertNil(stale.owner)
    }

    func testStaleHeldEnvIsRejectedWhenLockIsFree() throws {
        let config = makeConfig()
        let held = try acquire(config, env: ["EYEBUILD_GLOBAL_LOCK_HELD": "1", "EYEBUILD_GLOBAL_LOCK_TOKEN": "stale-token"])
        XCTAssertTrue(held.globalAcquired, "HELD=1 with a free lock must not skip locking")
        XCTAssertFalse(held.globalReused)
        XCTAssertTrue(LockManager.isGlobalLockHeld(config: config).held)
        XCTAssertNotEqual(held.globalToken, "stale-token")
        held.release()
    }

    func testValidTokenReusesHeldGlobalLockWithoutBlocking() throws {
        let config = makeConfig()
        let parent = try acquire(config)
        let token = try XCTUnwrap(parent.globalToken)
        let nested = runWithTimeout(5) {
            try? LockManager.acquire(
                config: config, takeGlobal: true, label: "nested", purposeContext: nil,
                env: ["EYEBUILD_GLOBAL_LOCK_HELD": "1", "EYEBUILD_GLOBAL_LOCK_TOKEN": token]
            )
        }
        let child = try XCTUnwrap(try XCTUnwrap(nested, "nested acquire blocked: token reuse failed"))
        XCTAssertFalse(child.globalAcquired)
        XCTAssertTrue(child.globalReused)
        XCTAssertTrue(child.globalHeld)
        XCTAssertEqual(child.globalToken, token)
        child.release()
        XCTAssertTrue(LockManager.isGlobalLockHeld(config: config).held, "nested release must not free the parent's lock")
        parent.release()
    }

    func testWrongTokenFromUnrelatedProcessDoesNotReuse() throws {
        let config = makeConfig()
        // Owner pid 1 can never be a valid ancestor claim; token deliberately differs.
        let holder = try startPerlHolder(lockPath: config.globalLockPath, owner: "PID\nforeign\n2026-01-02 03:04:05\nREAL-TOKEN\n", hold: 1.0)
        defer { holder.process.terminate(); holder.process.waitUntilExit() }
        let stderrFile = path("stderr.txt")
        let held = try redirect(STDERR_FILENO, to: stderrFile) {
            try acquire(config, env: ["EYEBUILD_GLOBAL_LOCK_HELD": "1", "EYEBUILD_GLOBAL_LOCK_TOKEN": "WRONG-TOKEN"])
        }
        XCTAssertTrue(held.globalAcquired, "bogus token must wait for the real holder, then acquire")
        XCTAssertGreaterThanOrEqual(held.waitMs, 400)
        held.release()
    }

    func testAncestorOwnerReusesHeldLockWithoutToken() throws {
        let parentPid = getppid()
        try XCTSkipIf(parentPid <= 1, "no meaningful parent process")
        let config = makeConfig()
        // A v1-style owner (no token) whose pid is our ancestor, with the kernel lock genuinely held.
        let holder = try startPerlHolder(lockPath: config.globalLockPath, owner: nil, hold: 4.0)
        defer { holder.process.terminate(); holder.process.waitUntilExit() }
        try "\(parentPid)\nv1 ancestor\n2026-01-02 03:04:05\n".write(toFile: config.globalOwnerPath, atomically: true, encoding: .utf8)
        let nested = runWithTimeout(3) {
            try? LockManager.acquire(
                config: config, takeGlobal: true, label: "nested", purposeContext: nil,
                env: ["EYEBUILD_GLOBAL_LOCK_HELD": "1"]
            )
        }
        let child = try XCTUnwrap(try XCTUnwrap(nested, "ancestor reuse blocked"))
        XCTAssertTrue(child.globalReused)
        XCTAssertFalse(child.globalAcquired)
        XCTAssertLessThan(child.waitMs, 500)
    }

    func testNonAncestorOwnerWithoutTokenIsNotReused() throws {
        let config = makeConfig()
        let holder = try startPerlHolder(lockPath: config.globalLockPath, owner: "PID\nunrelated\n2026-01-02 03:04:05\n", hold: 1.0)
        defer { holder.process.terminate(); holder.process.waitUntilExit() }
        let held = try redirect(STDERR_FILENO, to: path("stderr.txt")) {
            try acquire(config, env: ["EYEBUILD_GLOBAL_LOCK_HELD": "1"])
        }
        XCTAssertTrue(held.globalAcquired)
        XCTAssertGreaterThanOrEqual(held.waitMs, 400)
        held.release()
    }

    func testNoGlobalLockConfigAndTakeGlobalFalseSkipGlobal() throws {
        let off = makeConfig(["EYEBUILD_NO_GLOBAL_LOCK": "1"])
        let a = try acquire(off)
        XCTAssertFalse(a.globalAcquired)
        XCTAssertFalse(LockManager.isGlobalLockHeld(config: off).held)
        a.release()
        let config = makeConfig()
        let b = try acquire(config, global: false, extra: [path("root/.locks/only.lock")])
        XCTAssertFalse(b.globalAcquired)
        XCTAssertEqual(b.lockPaths.count, 1)
        b.release()
    }

    func testPurposeLockLivesOutsidePurposeDirAndLegacyLockIsHonored() throws {
        let config = makeConfig()
        let purposePath = path("root/proj/unit")
        try FileManager.default.createDirectory(atPath: purposePath, withIntermediateDirectories: true)
        let lockPath = LockManager.purposeLockPath(config: config, project: "proj", purpose: "unit")
        XCTAssertTrue(lockPath.hasPrefix(config.locksDir + "/purpose-"))
        XCTAssertTrue(lockPath.hasSuffix(".lock"))
        XCTAssertFalse(lockPath.hasPrefix(purposePath))
        XCTAssertNotEqual(lockPath, LockManager.purposeLockPath(config: config, project: "proj", purpose: "other"))
        XCTAssertFalse(LockManager.isPurposeLockHeld(config: config, project: "proj", purpose: "unit", purposePath: purposePath))

        let held = try acquire(config, global: false, purpose: ("proj", "unit", purposePath))
        XCTAssertTrue(LockManager.isPurposeLockHeld(config: config, project: "proj", purpose: "unit", purposePath: purposePath))
        XCTAssertEqual(held.lockPaths.count, 2) // v2 lock + legacy lock (directory exists)
        held.release()
        XCTAssertFalse(LockManager.isPurposeLockHeld(config: config, project: "proj", purpose: "unit", purposePath: purposePath))

        // A v1 process holding only the in-directory lock is still detected.
        let holder = try startPerlHolder(lockPath: purposePath + "/.eyebuild.lock", owner: nil, hold: 1.5)
        defer { holder.process.terminate(); holder.process.waitUntilExit() }
        XCTAssertTrue(LockManager.isPurposeLockHeld(config: config, project: "proj", purpose: "unit", purposePath: purposePath))

        // Purpose dir deleted → no legacy lock is (re)created inside it.
        try FileManager.default.removeItem(atPath: purposePath)
        let again = try acquire(config, global: false, purpose: ("proj", "unit", purposePath))
        XCTAssertEqual(again.lockPaths.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: purposePath))
        again.release()
    }

    func testPurposeLockSerializesSamePurposeButNotOthers() throws {
        let config = makeConfig()
        let first = try acquire(config, global: false, purpose: ("proj", "a", path("root/proj/a")))
        let other = try acquire(config, global: false, purpose: ("proj", "b", path("root/proj/b")))
        other.release()
        let blocked = runWithTimeout(0.5) {
            try? LockManager.acquire(config: config, takeGlobal: false, label: "x", purposeContext: ("proj", "a", ""), env: [:])
        }
        XCTAssertTrue(blocked == nil, "same purpose must wait")
        first.release()
    }

    func testReadOnlyQueryWhitelist() {
        let isRO = LockManager.isReadOnlyQuery
        // swift
        XCTAssertTrue(isRO(.swift, ["build", "--show-bin-path"]))
        XCTAssertTrue(isRO(.swift, ["build", "-c", "release", "--show-bin-path"]))
        XCTAssertTrue(isRO(.swift, ["test", "--show-bin-path"]))
        XCTAssertTrue(isRO(.swift, ["package", "describe"]))
        XCTAssertTrue(isRO(.swift, ["package", "--package-path", "/x", "dump-package"]))
        XCTAssertTrue(isRO(.swift, ["package", "show-dependencies"]))
        XCTAssertTrue(isRO(.swift, ["package", "show-executables"]))
        XCTAssertTrue(isRO(.swift, ["--version"]))
        XCTAssertTrue(isRO(.swift, ["-version"]))
        XCTAssertFalse(isRO(.swift, ["build"]))
        XCTAssertFalse(isRO(.swift, ["test"]))
        XCTAssertFalse(isRO(.swift, ["run", "tool", "--version"]), "--version belongs to the program being run")
        XCTAssertFalse(isRO(.swift, ["package", "resolve"]))
        XCTAssertFalse(isRO(.swift, ["package", "update"]))
        XCTAssertFalse(isRO(.swift, ["package", "plugin", "describe"]))
        XCTAssertFalse(isRO(.swift, ["run", "--show-bin-path"]))
        XCTAssertFalse(isRO(.swift, []))
        // xcodebuild
        for flag in ["-list", "-showBuildSettings", "-showsdks", "-showdestinations", "-showTestPlans", "-version"] {
            XCTAssertTrue(isRO(.xcodebuild, [flag]), flag)
        }
        XCTAssertTrue(isRO(.xcodebuild, ["-project", "App.xcodeproj", "-scheme", "App", "-showBuildSettings", "-json"]))
        XCTAssertTrue(isRO(.xcodebuild, ["-scheme", "test", "-showdestinations"]), "a scheme named 'test' is not an action")
        XCTAssertFalse(isRO(.xcodebuild, ["-showBuildSettings", "build"]))
        XCTAssertFalse(isRO(.xcodebuild, ["-list", "test"]))
        XCTAssertFalse(isRO(.xcodebuild, ["-showBuildSettings", "archive"]))
        XCTAssertFalse(isRO(.xcodebuild, ["-scheme", "App", "build"]))
        XCTAssertFalse(isRO(.xcodebuild, []))
        // other modes are never read-only
        XCTAssertFalse(isRO(.run, ["--version"]))
        XCTAssertFalse(isRO(.lock, ["-list"]))
        XCTAssertFalse(isRO(.query, ["-version"]))
    }

    func testExplicitXcodeSharedLockOnlyForSymrootOrBuildDir() throws {
        let config = makeConfig()
        XCTAssertNil(LockManager.userExplicitXcodeSharedLockPath(config: config, xcodebuildArgs: ["-scheme", "App", "build"]))
        XCTAssertNil(LockManager.userExplicitXcodeSharedLockPath(config: config, xcodebuildArgs: ["-derivedDataPath", "/tmp/dd", "OBJROOT=/tmp/o"]))
        let symroot = path("products")
        let viaSymroot = try XCTUnwrap(LockManager.userExplicitXcodeSharedLockPath(config: config, xcodebuildArgs: ["SYMROOT=\(symroot)"]))
        let viaBuildDir = try XCTUnwrap(LockManager.userExplicitXcodeSharedLockPath(config: config, xcodebuildArgs: ["BUILD_DIR=\(symroot)"]))
        XCTAssertEqual(viaSymroot, viaBuildDir)
        XCTAssertTrue(viaSymroot.hasPrefix(config.locksDir + "/xcodebuild-"))
        XCTAssertTrue(viaSymroot.hasSuffix(".lock"))
        // v1-compatible digest: sha256(realpath(dir))[:16]
        XCTAssertEqual(viaSymroot, config.locksDir + "/xcodebuild-" + Paths.sha256Hex(symroot) + ".lock")
        let other = LockManager.userExplicitXcodeSharedLockPath(config: config, xcodebuildArgs: ["SYMROOT=\(path("other"))"])
        XCTAssertNotEqual(viaSymroot, other)
    }

    func testAcquireOrderIsDeterministicAndOnAcquiredFires() throws {
        let config = makeConfig()
        let tokens = Box<[String?]>([])
        let held = try LockManager.acquire(
            config: config, takeGlobal: true, label: "order", purposeContext: ("p", "u", path("none")),
            extraLockPaths: [path("root/.locks/zzz.lock"), path("root/.locks/aaa.lock"), path("root/.locks/aaa.lock")],
            env: [:], onAcquired: { token in tokens.mutate { $0.append(token) } }
        )
        XCTAssertEqual(held.lockPaths.first, config.globalLockPath, "global lock comes first")
        let rest = Array(held.lockPaths.dropFirst())
        XCTAssertEqual(rest, rest.sorted(), "resource locks are sorted")
        XCTAssertEqual(Set(rest).count, rest.count, "duplicates collapse")
        XCTAssertEqual(tokens.value.count, 1)
        XCTAssertEqual(tokens.value.first ?? nil, held.globalToken)
        held.release()
        held.release() // idempotent
    }

    func testDedicatedSeatRunsConcurrentlyWithGlobalAndSerializesWithinSeat() throws {
        let config = makeConfig()
        let globalHeld = try LockManager.acquire(config: config, takeGlobal: true, seat: nil, label: "global-job", purposeContext: nil, env: [:])
        defer { globalHeld.release() }

        // Dedicated seat acquires immediately even while global-build.lock is held.
        let cydeckFirst = try LockManager.acquire(config: config, takeGlobal: true, seat: "cydeck", label: "cydeck-1", purposeContext: nil, env: [:])
        XCTAssertTrue(cydeckFirst.globalAcquired)
        XCTAssertEqual(cydeckFirst.seatLockName, "seat-cydeck.lock")
        XCTAssertLessThan(cydeckFirst.waitMs, 200)

        // Second waiter on the same seat serializes behind cydeckFirst.
        let waited = Box<Int>(-1)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            if let second = try? LockManager.acquire(config: config, takeGlobal: true, seat: "cydeck", label: "cydeck-2", purposeContext: nil, env: [:]) {
                waited.mutate { $0 = second.waitMs }
                second.release()
            }
            done.signal()
        }
        usleep(350_000)
        cydeckFirst.release()
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        XCTAssertGreaterThanOrEqual(waited.value, 250)
    }

    func testNestedSeatLockReusesSameSeatOnly() throws {
        let config = makeConfig()
        let seatHeld = try LockManager.acquire(config: config, takeGlobal: true, seat: "cydeck", label: "outer", purposeContext: nil, env: [:])
        defer { seatHeld.release() }
        let token = try XCTUnwrap(seatHeld.globalToken)

        let childEnv = [
            "EYEBUILD_GLOBAL_LOCK_HELD": "1",
            "EYEBUILD_GLOBAL_LOCK_TOKEN": token,
            "EYEBUILD_LOCK_SEAT": "seat-cydeck.lock",
        ]
        // Same seat reuses without blocking.
        let reused = try LockManager.acquire(config: config, takeGlobal: true, seat: "cydeck", label: "inner", purposeContext: nil, env: childEnv)
        XCTAssertTrue(reused.globalReused)
        XCTAssertFalse(reused.globalAcquired)
        XCTAssertEqual(reused.seatLockName, "seat-cydeck.lock")
        reused.release()

        // Different seat (global) does NOT reuse seat-cydeck.lock.
        let separateGlobal = try LockManager.acquire(config: config, takeGlobal: true, seat: nil, label: "global", purposeContext: nil, env: childEnv)
        XCTAssertTrue(separateGlobal.globalAcquired)
        XCTAssertFalse(separateGlobal.globalReused)
        XCTAssertEqual(separateGlobal.seatLockName, "global-build.lock")
        separateGlobal.release()
    }

    func testSeatConfigPersistenceAndResolutionPrecedence() throws {
        let baseConfig = makeConfig()
        try FileManager.default.createDirectory(atPath: baseConfig.stateDir, withIntermediateDirectories: true)
        try LockManager.writeSeatConfig(SeatConfig(projects: ["aistats": "cydeck", "other": "ios"]), config: baseConfig)

        XCTAssertEqual(try LockManager.resolveSeat(config: baseConfig, cliSeatOverride: nil, project: "aistats"), "cydeck")
        XCTAssertNil(try LockManager.resolveSeat(config: baseConfig, cliSeatOverride: nil, project: "unmapped"))

        let envSeatConfig = makeConfig(["EYEBUILD_SEAT": "override"])
        XCTAssertEqual(try LockManager.resolveSeat(config: envSeatConfig, cliSeatOverride: nil, project: "aistats"), "override")
        XCTAssertEqual(try LockManager.resolveSeat(config: envSeatConfig, cliSeatOverride: "cli", project: "aistats"), "cli")
        XCTAssertNil(try LockManager.resolveSeat(config: envSeatConfig, cliSeatOverride: "global", project: "aistats"))
    }
}

// MARK: - Supervisor helpers (free functions so they can run on background threads)

private func superviseRun(
    _ executable: String, _ arguments: [String], capture: Bool, env: [String: String]? = nil,
    cwd: String? = nil, logDirectory: String? = nil, runId: Int64? = nil
) throws -> SupervisionResult {
    try Supervisor.run(
        executable: executable, arguments: arguments, environment: env ?? ["PATH": basicPath],
        workingDirectory: cwd, captureOutput: capture, logDirectory: logDirectory, runId: runId
    )
}

/// Runs with fd 0 from `stdin` (if given) and fds 1/2 captured to files under `tmp`.
private func superviseCapturing(
    tmp: String, _ executable: String, _ arguments: [String], capture: Bool, stdin: Data? = nil,
    logDirectory: String? = nil, runId: Int64? = nil
) throws -> (SupervisionResult, Data, Data) {
    let inFile = tmp + "/stdin.bin", outFile = tmp + "/stdout.bin", errFile = tmp + "/stderr.bin"
    FileManager.default.createFile(atPath: inFile, contents: stdin ?? Data())
    let result = try redirect(STDIN_FILENO, to: inFile, readOnly: true) {
        try redirect(STDOUT_FILENO, to: outFile) {
            try redirect(STDERR_FILENO, to: errFile) {
                try superviseRun(executable, arguments, capture: capture, logDirectory: logDirectory, runId: runId)
            }
        }
    }
    let read = { (p: String) in FileManager.default.contents(atPath: p) ?? Data() }
    return (result, read(outFile), read(errFile))
}

// MARK: - Supervisor

final class SupervisorTests: RuntimeTestCase {
    private func run(
        _ executable: String, _ arguments: [String], capture: Bool, env: [String: String]? = nil,
        cwd: String? = nil, logDirectory: String? = nil, runId: Int64? = nil
    ) throws -> SupervisionResult {
        try superviseRun(executable, arguments, capture: capture, env: env, cwd: cwd, logDirectory: logDirectory, runId: runId)
    }

    private func runCapturing(
        _ executable: String, _ arguments: [String], capture: Bool, stdin: Data? = nil,
        logDirectory: String? = nil, runId: Int64? = nil
    ) throws -> (SupervisionResult, Data, Data) {
        try superviseCapturing(
            tmp: tmp, executable, arguments, capture: capture, stdin: stdin, logDirectory: logDirectory, runId: runId
        )
    }

    func testPostExitBurstResetsSilenceTimer() throws {
        let script = """
        exit 0 if fork;
        $| = 1;
        for (1..10) { select(undef, undef, undef, 0.03); print "part $_\\n"; }
        """
        let (result, out, _) = try runCapturing("/usr/bin/perl", ["-e", script], capture: true,
                                               logDirectory: path("logs"), runId: 1)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertGreaterThan(result.durationMs, 100)
        XCTAssertEqual(out, Data((1...10).map { "part \($0)\n" }.joined().utf8))
        XCTAssertEqual(readFile(try XCTUnwrap(result.logPath)), out)
    }

    func testPostExitTimeoutCapturesPendingChunkOnce() throws {
        let sink = try Pipe.closeOnExec()
        let fd = sink.fileHandleForWriting.fileDescriptor
        XCTAssertEqual(fcntl(fd, F_SETFL, O_NONBLOCK), 0)
        let block = [UInt8](repeating: 0, count: 4096)
        while write(fd, block, block.count) > 0 {}
        XCTAssertEqual(errno, EAGAIN)
        let saved = dup(STDOUT_FILENO)
        defer { dup2(saved, STDOUT_FILENO); close(saved) }
        guard dup2(fd, STDOUT_FILENO) == STDOUT_FILENO else { return XCTFail("redirect failed") }
        let result = try run("/bin/echo", ["warning: pending"], capture: true, logDirectory: path("logs"), runId: 1)
        XCTAssertEqual(result.timerWakeups, 1)
        XCTAssertEqual(result.scanSummary.warnings, 1)
        XCTAssertEqual(readFile(try XCTUnwrap(result.logPath)), Data("warning: pending\n".utf8))
    }

    func testPruneUsesSegmentTimeAndToleratesStaleLinkName() throws {
        let dir = path("logs")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        XCTAssertEqual(symlink("stale", dir + "/1.log.link-\(getpid())"), 0)
        let first = try XCTUnwrap(RollingLogWriter(directory: dir, runId: 1))
        first.write(Data("first".utf8))
        first.close()
        let second = try XCTUnwrap(RollingLogWriter(directory: dir, runId: 2))
        second.close()
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)],
                                              ofItemAtPath: second.path + ".0")
        let third = try XCTUnwrap(RollingLogWriter(directory: dir, runId: 3, keepCount: 2))
        third.close()
        XCTAssertEqual(readFile(first.path), Data("first".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
    }

    func testExactExitCodesInBothModes() throws {
        for capture in [true, false] {
            for code in [0, 1, 2, 3, 42, 126, 127, 130, 255] {
                let (result, _, _) = try runCapturing("/bin/sh", ["-c", "exit \(code)"], capture: capture)
                XCTAssertEqual(result.exitCode, Int32(code), "capture=\(capture) code=\(code)")
                XCTAssertNil(result.terminatingSignal)
            }
        }
    }

    func testCommandNotFoundAndNotExecutable() throws {
        let (missing, _, err) = try runCapturing("definitely-not-a-command-xyz", [], capture: true)
        XCTAssertEqual(missing.exitCode, 127)
        XCTAssertTrue(String(decoding: err, as: UTF8.self).contains("command not found"))
        let (missingPath, _, _) = try runCapturing("/nonexistent/dir/tool", [], capture: false)
        XCTAssertEqual(missingPath.exitCode, 127)
        let plain = path("plain.sh")
        try "#!/bin/sh\nexit 0\n".write(toFile: plain, atomically: true, encoding: .utf8)
        let (denied, _, _) = try runCapturing(plain, [], capture: true)
        XCTAssertEqual(denied.exitCode, 126)
    }

    func testSignalTerminationReportsSignalAndShellConvention() throws {
        for capture in [true, false] {
            let (result, _, _) = try runCapturing("/bin/sh", ["-c", "kill -KILL $$"], capture: capture)
            XCTAssertEqual(result.terminatingSignal, SIGKILL)
            XCTAssertEqual(result.exitCode, 128 + SIGKILL)
        }
    }

    func testStdinPassesThroughByteForByte() throws {
        var generator = SystemRandomNumberGenerator()
        var payload = Data((0..<200_000).map { _ in UInt8.random(in: 0...255, using: &generator) })
        payload.append(contentsOf: [0x00, 0x0D, 0x0A, 0xFF, 0xFE]) // NUL, CRLF, invalid UTF-8
        for capture in [true, false] {
            let (result, out, err) = try runCapturing("/bin/cat", [], capture: capture, stdin: payload)
            XCTAssertEqual(result.exitCode, 0)
            XCTAssertEqual(out, payload, "capture=\(capture): stdout must equal stdin exactly")
            XCTAssertTrue(err.isEmpty)
        }
    }

    func testStdinIsNeverConsumedByTheSupervisor() throws {
        // The child reads only 5 bytes; the rest must still be there for whoever owns the descriptor next.
        let inFile = path("stdin.bin")
        FileManager.default.createFile(atPath: inFile, contents: Data("abcdefghij".utf8))
        let outFile = path("out.txt")
        let remaining = try redirect(STDIN_FILENO, to: inFile, readOnly: true) {
            try redirect(STDOUT_FILENO, to: outFile) {
                _ = try run("/bin/sh", ["-c", "dd bs=1 count=5 2>/dev/null"], capture: true)
            }
            var buffer = [UInt8](repeating: 0, count: 64)
            let n = read(STDIN_FILENO, &buffer, buffer.count)
            return Array(buffer.prefix(max(0, n)))
        }
        XCTAssertEqual(String(decoding: readFile(outFile), as: UTF8.self), "abcde")
        XCTAssertEqual(String(decoding: remaining, as: UTF8.self), "fghij")
    }

    func testLargeBinaryOutputOnBothStreamsDrainsConcurrentlyWithoutDeadlock() throws {
        let script = """
        binmode(STDOUT); binmode(STDERR);
        my $o = join('', map { chr($_ % 256) } 0..1023);
        my $e = join('', map { chr(255 - ($_ % 256)) } 0..1023);
        for (1..600) { print STDOUT $o; print STDERR $e; }
        """
        var expectedOut = Data(), expectedErr = Data()
        let blockOut = Data((0..<1024).map { UInt8($0 % 256) })
        let blockErr = Data((0..<1024).map { UInt8(255 - ($0 % 256)) })
        for _ in 0..<600 { expectedOut.append(blockOut); expectedErr.append(blockErr) }

        let logs = path("logs")
        let dir = tmp!
        let outcome = runWithTimeout(60) {
            try? superviseCapturing(tmp: dir, "/usr/bin/perl", ["-e", script], capture: true, logDirectory: logs, runId: 7)
        }
        let (result, out, err) = try XCTUnwrap(try XCTUnwrap(outcome, "deadlock draining stdout+stderr"))
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(out.count, 614_400)
        XCTAssertEqual(err.count, 614_400)
        XCTAssertEqual(out, expectedOut, "stdout bytes must be untouched")
        XCTAssertEqual(err, expectedErr, "stderr bytes must be untouched")
        let logPath = try XCTUnwrap(result.logPath)
        XCTAssertEqual(logPath, logs + "/7.log")
        XCTAssertEqual(readFile(logPath).count, 614_400 * 2, "log keeps everything below the 4 MB cap")
    }

    func testOutputIsScannedWhileBeingRelayedVerbatim() throws {
        let text = "/src/Foo.swift:3:4: error: boom\r\n/src/Foo.swift:9:1: warning: meh [-Wunused-variable]\nplain\n"
        let (result, out, err) = try runCapturing("/bin/sh", ["-c", "printf '%s' \"$0\" >&2; printf 'x\\377\\000y'", text], capture: true)
        XCTAssertEqual(String(decoding: err, as: UTF8.self), text)
        XCTAssertEqual(out, Data([0x78, 0xFF, 0x00, 0x79]))
        XCTAssertEqual(result.scanSummary.errors, 1)
        XCTAssertEqual(result.scanSummary.warnings, 1)
        XCTAssertNil(result.logPath, "no log directory requested")
        let (passthrough, _, _) = try runCapturing("/bin/sh", ["-c", "echo '/a.swift:1:1: error: x' >&2"], capture: false)
        XCTAssertEqual(passthrough.scanSummary, ScanSummary(), "passthrough never scans")
    }

    func testDownstreamClosedStdoutDeliversSIGPIPEToChildWithoutHanging() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        close(fds[0]) // nobody will ever read: every write to fd 1 now fails with EPIPE
        let saved = dup(STDOUT_FILENO)
        dup2(fds[1], STDOUT_FILENO)
        close(fds[1])
        let outcome = runWithTimeout(30) {
            try? superviseRun("/usr/bin/yes", [], capture: true)
        }
        dup2(saved, STDOUT_FILENO)
        close(saved)
        let result = try XCTUnwrap(try XCTUnwrap(outcome, "supervisor hung on EPIPE"))
        XCTAssertEqual(result.terminatingSignal, SIGPIPE, "child must get a real SIGPIPE (default disposition restored)")
        XCTAssertEqual(result.exitCode, 128 + SIGPIPE)
        XCTAssertLessThan(result.durationMs, 20_000)
        // We must still be able to take a write error ourselves later: SIGPIPE disposition was restored.
        var current = sigaction()
        sigaction(SIGPIPE, nil, &current)
        XCTAssertNotEqual(unsafeBitCast(current.__sigaction_u.__sa_handler, to: Int.self), 1, "SIGPIPE must not stay ignored")
    }

    func testStderrOnlyClosedSinkAlsoStopsChild() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        close(fds[0])
        let saved = dup(STDERR_FILENO)
        dup2(fds[1], STDERR_FILENO)
        close(fds[1])
        let outcome = runWithTimeout(30) {
            try? superviseRun("/bin/sh", ["-c", "yes >&2"], capture: true)
        }
        dup2(saved, STDERR_FILENO)
        close(saved)
        let result = try XCTUnwrap(try XCTUnwrap(outcome, "supervisor hung on stderr EPIPE"))
        XCTAssertNotEqual(result.exitCode, 0)
    }

    func testSIGTERMIsForwardedToChild() throws {
        let ready = path("ready")
        DispatchQueue.global().async {
            if waitForFile(ready, timeout: 10) { kill(getpid(), SIGTERM) }
        }
        let script = "echo up > '\(ready)'; exec sleep 30"
        let (result, _, _) = try runCapturing("/bin/sh", ["-c", script], capture: true)
        XCTAssertEqual(result.terminatingSignal, SIGTERM)
        XCTAssertEqual(result.exitCode, 143)
        XCTAssertLessThan(result.durationMs, 20_000, "child must not be left running to completion")
    }

    func testForwardedSignalLetsChildCleanUpAndChooseItsOwnExitCode() throws {
        for (signalNumber, mode) in [(SIGINT, false), (SIGHUP, true)] {
            let ready = path("ready-\(signalNumber)")
            DispatchQueue.global().async {
                if waitForFile(ready, timeout: 10) { kill(getpid(), signalNumber) }
            }
            let name = signalNumber == SIGINT ? "INT" : "HUP"
            let script = "trap 'echo cleaned >&2; exit 42' \(name); echo up > '\(ready)'; while :; do sleep 0.05; done"
            let (result, _, err) = try runCapturing("/bin/sh", ["-c", script], capture: mode)
            XCTAssertEqual(result.exitCode, 42, "signal \(name)")
            XCTAssertNil(result.terminatingSignal)
            if mode { XCTAssertTrue(String(decoding: err, as: UTF8.self).contains("cleaned")) }
        }
    }

    func testEnvironmentIsExactAndWorkingDirectoryAndPathLookupWork() throws {
        let outFile = path("env.txt")
        let result = try redirect(STDOUT_FILENO, to: outFile) {
            try run("env", [], capture: true, env: ["PATH": "/usr/bin:/bin", "ONLY_THIS": "1"])
        }
        XCTAssertEqual(result.exitCode, 0)
        let lines = Set(String(decoding: readFile(outFile), as: UTF8.self).split(separator: "\n").map(String.init))
        XCTAssertTrue(lines.contains("ONLY_THIS=1"))
        XCTAssertFalse(lines.contains { $0.hasPrefix("HOME=") }, "environment must not be inherited implicitly")

        let work = path("work")
        try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
        let cwdFile = path("cwd.txt")
        try redirect(STDOUT_FILENO, to: cwdFile) {
            _ = try run("/bin/pwd", ["-P"], capture: true, cwd: work)
        }
        XCTAssertEqual(String(decoding: readFile(cwdFile), as: UTF8.self).trimmingCharacters(in: .newlines), work)
    }

    func testArgvZeroIsExecutableAsTyped() throws {
        let outFile = path("argv0.txt")
        try redirect(STDOUT_FILENO, to: outFile) {
            _ = try run("sh", ["-c", "echo $0 a b", "zero"], capture: true)
        }
        XCTAssertEqual(String(decoding: readFile(outFile), as: UTF8.self), "zero a b\n")
    }

    func testRollingLogCapsAtTailAndKeepsThreeNewest() throws {
        let dir = path("runs")
        // Ten full segments leave the last two on disk and the active one linked.
        let writer = try XCTUnwrap(RollingLogWriter(directory: dir, runId: 1, maxBytes: 2048, keepCount: 3))
        for index in 0..<10 { writer.write(Data(repeating: UInt8(ascii: "a") + UInt8(index), count: 1024)) }
        writer.close()
        let content = readFile(writer.path + ".0") + readFile(writer.path + ".1")
        XCTAssertEqual(readFile(writer.path), readFile(writer.path + ".1"))
        XCTAssertEqual(content, Data(repeating: UInt8(ascii: "i"), count: 1024)
            + Data(repeating: UInt8(ascii: "j"), count: 1024))
        XCTAssertEqual(content.last, UInt8(ascii: "a") + 9, "tail is kept")

        for id in 2...6 {
            usleep(30_000)
            let next = try XCTUnwrap(RollingLogWriter(directory: dir, runId: Int64(id)))
            next.write(Data("run \(id)\n".utf8))
            next.close()
        }
        let remaining = Set(try FileManager.default.contentsOfDirectory(atPath: dir))
        XCTAssertEqual(remaining, ["4.log", "5.log", "6.log", "4.log.0", "5.log.0", "6.log.0"])
    }

    func testRollingLogIsNonFatalWhenDirectoryIsUnusable() throws {
        let target = path("real")
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        let link = path("link")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        XCTAssertNil(RollingLogWriter(directory: link, runId: 1), "symlinked log directory is refused")
        let blocker = path("blocker")
        FileManager.default.createFile(atPath: blocker, contents: Data())
        XCTAssertNil(RollingLogWriter(directory: blocker + "/sub", runId: 1))
        // …and the build still runs.
        let (result, out, _) = try runCapturing("/bin/echo", ["hi"], capture: true, logDirectory: blocker + "/sub", runId: 1)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertNil(result.logPath)
        XCTAssertEqual(String(decoding: out, as: UTF8.self), "hi\n")
    }
}

// MARK: - Scanner

final class ScannerTests: RuntimeTestCase {
    private func scan(_ text: String, chunk: Int? = nil) -> ScanSummary {
        let scanner = BuildLogScanner()
        let data = Data(text.utf8)
        if let chunk {
            var offset = 0
            while offset < data.count {
                scanner.feed(data.subdata(in: offset..<min(offset + chunk, data.count)))
                offset += chunk
            }
        } else {
            scanner.feed(data)
        }
        return scanner.finalize()
    }

    func testSaturatedScannerOverwritesHomeSlotAndDeduplicatesReplacement() {
        let scanner = BuildLogScanner()
        let capacity = BuildLogScanner.maxSeenLines
        XCTAssertEqual(capacity, 16_384)
        func feed(_ n: Int) { scanner.feed(Data("warning: probe \(n)\n".utf8)) }
        for n in 0..<capacity { feed(n) }
        // The low 14 FNV-1a bits of probe 23854 and probe 0 both equal 10881.
        feed(23854)
        feed(23854)
        feed(0)
        feed(0)
        XCTAssertEqual(scanner.finalize().warnings, capacity + 2)
    }

    func testSwiftAndClangDiagnostics() {
        let log = """
        /Users/a/proj/Sources/Foo.swift:12:5: error: cannot find 'x' in scope
        /Users/a/proj/Sources/Foo.swift:20:9: warning: variable 'y' was never used [-Wunused-variable]
        /Users/a/proj/Sources/Foo.swift:21:9: warning: variable 'z' was never used [-Wunused-variable]
        /Users/a/proj/Sources/Bar.swift:3:1: warning: 'old()' is deprecated [#DeprecatedDeclaration]
        /Users/a/proj/c/main.c:8:3: warning: implicit conversion loses precision [-Wconversion]
        /Users/a/proj/c/main.c:9:3: fatal error: 'missing.h' file not found
        /Users/a/proj/Sources/Foo.swift:12:5: note: did you mean 'xs'?
        Compiling Foo.swift
        """
        let summary = scan(log)
        XCTAssertEqual(summary.errors, 2)
        XCTAssertEqual(summary.warnings, 4)
        XCTAssertEqual(summary.topWarningCodes.first, WarningCodeCount(code: "-Wunused-variable", count: 2))
        XCTAssertEqual(Set(summary.topWarningCodes.map(\.code)), ["-Wunused-variable", "#DeprecatedDeclaration", "-Wconversion"])
        XCTAssertEqual(summary.failures.count, 2)
        XCTAssertNotNil(summary.fingerprintSet)
        XCTAssertEqual(summary.fingerprintSet?.count, 12)
    }

    func testBareErrorsLinkerAndBuildMarkers() {
        let summary = scan("""
        error: emit-module command failed with exit code 1 (use -v to see invocation)
        ld: symbol(s) not found for architecture arm64
        clang: error: linker command failed with exit code 1 (use -v to see invocation)
        ld: warning: directory not found for option '-L/nope'
        ** BUILD FAILED **
        """)
        XCTAssertEqual(summary.errors, 3)
        XCTAssertEqual(summary.warnings, 1)
        XCTAssertEqual(summary.failures.count, 3, "the BUILD FAILED marker adds nothing when real errors exist")
    }

    func testBuildFailedMarkerAloneStillYieldsAFailure() {
        let summary = scan("** TEST FAILED **\n")
        XCTAssertEqual(summary.errors, 1)
        XCTAssertEqual(summary.failures.map(\.sample), ["** TEST FAILED **"])
        XCTAssertNotNil(summary.fingerprintSet)
        let ok = scan("** BUILD SUCCEEDED **\nTest Case '-[A b]' passed (0.1 seconds).\n")
        XCTAssertEqual(ok.errors, 0)
        XCTAssertNil(ok.fingerprintSet, "no failures → no fingerprint set")
        XCTAssertTrue(ok.failures.isEmpty)
    }

    func testXCTestFailureIsCountedOnceEvenWithAssertionLine() {
        let summary = scan("""
        Test Case '-[AppTests.FooTests testBar]' started.
        /p/FooTests.swift:10: error: -[AppTests.FooTests testBar] : XCTAssertEqual failed: ("1") is not equal to ("2")
        Test Case '-[AppTests.FooTests testBar]' failed (0.002 seconds).
        Test Case '-[AppTests.FooTests testBaz]' started.
        Test Case '-[AppTests.FooTests testBaz]' failed (0.001 seconds).
        Test Case '-[AppTests.FooTests testOk]' passed (0.001 seconds).
        """)
        XCTAssertEqual(summary.errors, 2, "testBar counted once, testBaz (no assertion line) once")
        XCTAssertEqual(summary.failures.count, 3)
        XCTAssertTrue(summary.failures.contains { $0.sample.hasPrefix("Test Case '-[AppTests.FooTests testBaz]' failed") })
    }

    func testSwiftTestingIssues() {
        let summary = scan("""
        ◇ Test addition() started.
        ✘ Test addition() recorded an issue at MathTests.swift:12:5: Expectation failed: (1 + 1 → 2) == 3
        ✘ Test addition() failed after 0.001 seconds with 1 issue.
        ◇ Issue recorded: custom failure
        ✔ Test subtraction() passed after 0.001 seconds.
        """)
        XCTAssertEqual(summary.errors, 2)
        XCTAssertEqual(summary.failures.count, 2)
    }

    func testIdenticalDiagnosticPrintedTwiceCountsOnce() {
        let line = "/p/A.swift:1:1: warning: dup [-Wdup]\n"
        XCTAssertEqual(scan(line + line + line).warnings, 1)
        let err = "/p/A.swift:1:1: error: dup\n"
        XCTAssertEqual(scan(err + err).errors, 1)
    }

    func testTimingSummariesPopulateTopFiveSlowSteps() {
        let summary = scan("""
        Build Timing Summary

        CompileSwiftSources (12 tasks) | 4.213 seconds
        SwiftEmitModule (1 task) | 0.500 seconds
        CompileC (30 tasks) | 12.500 seconds
        Ld (2 tasks) | 1.250 seconds
        CopySwiftLibs (3 tasks) | 0.750 seconds
        ProcessInfoPlistFile (4 tasks) | 0.100 seconds
        Planning (1 task) | 0.020 seconds
        Build complete! (8.77s)
        """)
        XCTAssertEqual(summary.slowSteps.count, 5)
        XCTAssertEqual(summary.slowSteps.first, SlowStepRecord(name: "CompileC", durationMs: 12_500))
        XCTAssertEqual(summary.slowSteps[1], SlowStepRecord(name: "swift build", durationMs: 8_770))
        XCTAssertEqual(summary.slowSteps[2], SlowStepRecord(name: "CompileSwiftSources", durationMs: 4_213))
        XCTAssertFalse(summary.slowSteps.contains { $0.name == "Planning" })
        XCTAssertEqual(scan("Build complete! (8.77초)\n").slowSteps, [SlowStepRecord(name: "swift build", durationMs: 8_770)])
        XCTAssertEqual(scan("Build complete! (0.12s)\n").slowSteps.first?.durationMs, 120)
    }

    func testTopWarningCodesAreCappedAtFiveAndOrderedByCount() {
        var log = ""
        for (index, count) in [7, 6, 5, 4, 3, 2, 1].enumerated() {
            for n in 0..<count { log += "/p/F\(index)_\(n).swift:1:1: warning: w [-Wcode\(index)]\n" }
        }
        let summary = scan(log)
        XCTAssertEqual(summary.warnings, 28)
        XCTAssertEqual(summary.topWarningCodes.map(\.code), ["-Wcode0", "-Wcode1", "-Wcode2", "-Wcode3", "-Wcode4"])
        XCTAssertEqual(summary.topWarningCodes.map(\.count), [7, 6, 5, 4, 3])
    }

    func testFailuresAreDeduplicatedByFingerprintAndCappedAt50() {
        var log = ""
        for line in 1...30 { log += "/Users/a/p/Same.swift:\(line):2: error: cannot find 'x' in scope\n" }
        let one = scan(log)
        XCTAssertEqual(one.errors, 30)
        XCTAssertEqual(one.failures.count, 1)
        XCTAssertEqual(one.failures[0].count, 30)
        XCTAssertTrue(one.failures[0].sample.contains(":1:2:"), "first sample is preserved")

        var many = ""
        for index in 0..<80 { many += "/p/F.swift:1:1: error: unique problem \(index)x\n" }
        let capped = scan(many)
        XCTAssertEqual(capped.errors, 80)
        XCTAssertEqual(capped.failures.count, 50)
        XCTAssertEqual(capped.failures.map(\.fingerprint).count, Set(capped.failures.map(\.fingerprint)).count)
    }

    func testFingerprintSetIsOrderIndependent() {
        let a = scan("/p/A.swift:1:1: error: alpha\n/p/B.swift:1:1: error: beta\n")
        let b = scan("/q/B.swift:9:9: error: beta\n/q/A.swift:7:7: error: alpha\n")
        XCTAssertEqual(a.fingerprintSet, b.fingerprintSet)
        let c = scan("/p/A.swift:1:1: error: alpha\n")
        XCTAssertNotEqual(a.fingerprintSet, c.fingerprintSet)
    }

    func testChunkBoundariesCRLFAndMultibyteSplitsDoNotChangeTheResult() {
        let log = "/p/A.swift:1:1: error: first\r\n✘ Test t() recorded an issue at A.swift:2:3: bad\r\n/p/B.swift:5:5: warning: w [-Wx]\r\nBuild complete! (8.77초)"
        let whole = scan(log)
        XCTAssertEqual(whole.errors, 2)
        XCTAssertEqual(whole.warnings, 1)
        XCTAssertEqual(whole.slowSteps.count, 1, "an unterminated final line is flushed by finalize()")
        for size in [1, 2, 3, 5, 7, 64] {
            XCTAssertEqual(scan(log, chunk: size), whole, "chunk size \(size)")
        }
    }

    func testBinaryGarbageNeverCrashesAndNeverHidesRealDiagnostics() {
        var generator = SystemRandomNumberGenerator()
        let scanner = BuildLogScanner()
        for _ in 0..<50 {
            scanner.feed(Data((0..<4096).map { _ in UInt8.random(in: 0...255, using: &generator) }))
        }
        scanner.feed(Data([0xFF, 0xFE, 0x0A]))
        scanner.feed(Data("/p/A.swift:1:1: error: real one\n".utf8))
        scanner.feed(Data([0xC3, 0x28, 0xE2, 0x82, 0x0A]))
        let summary = scanner.finalize()
        XCTAssertGreaterThanOrEqual(summary.errors, 1)
        XCTAssertTrue(summary.failures.contains { $0.sample.contains("real one") })
    }

    func testMemoryStaysBoundedForEndlessLinesWithoutNewline() {
        let scanner = BuildLogScanner()
        let block = Data(repeating: UInt8(ascii: "x"), count: 1 << 20)
        for _ in 0..<20 { scanner.feed(block) }
        XCTAssertLessThanOrEqual(scanner.pendingByteCount, BuildLogScanner.maxLineBytes)
        scanner.feed(Data("\n/p/A.swift:1:1: error: after the long line\n".utf8))
        XCTAssertEqual(scanner.finalize().errors, 1, "scanning resumes after the oversized line ends")
    }

    func testFingerprintNormalization() {
        let a = BuildLogScanner.normalizeFingerprint(sample: "/Users/a/proj/Sources/Foo.swift:12:5: error: cannot find 'x' in scope")
        let b = BuildLogScanner.normalizeFingerprint(sample: "/tmp/elsewhere/deep/Sources/Foo.swift:99:1: error: cannot find 'x' in scope")
        XCTAssertEqual(a, b, "path, line and column are not part of the identity")
        XCTAssertEqual(a.count, 12)
        XCTAssertNotNil(a.range(of: "^[0-9a-f]{12}$", options: .regularExpression))
        XCTAssertNotEqual(a, BuildLogScanner.normalizeFingerprint(sample: "/x/Foo.swift:1:1: error: cannot find 'y' in scope"))
        XCTAssertNotEqual(a, BuildLogScanner.normalizeFingerprint(sample: "/x/Bar.swift:1:1: error: cannot find 'x' in scope"), "basename is kept")

        XCTAssertEqual(
            BuildLogScanner.normalizeFingerprint(sample: "crash at 0x1234abcd id 3F2504E0-4F89-11D3-9A0C-0305E82C3301"),
            BuildLogScanner.normalizeFingerprint(sample: "crash at 0xdeadbeef id 11111111-2222-3333-4444-555555555555")
        )
        XCTAssertEqual(
            BuildLogScanner.normalizeFingerprint(sample: "Test Case '-[A b]' failed (0.002 seconds)."),
            BuildLogScanner.normalizeFingerprint(sample: "Test Case '-[A b]' failed (13.9 seconds).")
        )
        XCTAssertEqual(
            BuildLogScanner.normalizeFingerprint(sample: "error: cannot open /var/folders/zz/T/tmp12345678/out.o"),
            BuildLogScanner.normalizeFingerprint(sample: "error: cannot open /var/folders/zz/T/tmp98765432/out.o")
        )
        XCTAssertNotEqual(
            BuildLogScanner.normalizeFingerprint(sample: "Test Case '-[A b]' failed"),
            BuildLogScanner.normalizeFingerprint(sample: "Test Case '-[A c]' failed")
        )
    }

    func testBuildSignatureIgnoresEphemeralPathsAndTracksIdentity() {
        let base = ["-project", "/work/a/App.xcodeproj", "-scheme", "App", "-configuration", "Debug",
                    "-destination", "platform=iOS Simulator,name=iPhone 16", "test"]
        let sig = BuildLogScanner.buildSignature(kind: .xcodebuild, args: base)
        XCTAssertEqual(sig.count, 12)
        XCTAssertEqual(sig, BuildLogScanner.buildSignature(kind: .xcodebuild, args: base), "stable")
        let moved = ["-project", "/other/checkout/App.xcodeproj", "-derivedDataPath", "/tmp/dd1", "-resultBundlePath", "/tmp/r1.xcresult",
                     "-scheme", "App", "-configuration", "Debug", "-destination", "platform=iOS Simulator,name=iPhone 16",
                     "-clonedSourcePackagesDirPath", "/tmp/spm", "SYMROOT=/tmp/s", "test"]
        XCTAssertEqual(sig, BuildLogScanner.buildSignature(kind: .xcodebuild, args: moved))
        XCTAssertNotEqual(sig, BuildLogScanner.buildSignature(kind: .xcodebuild, args: base.map { $0 == "App" ? "Other" : $0 }))
        XCTAssertNotEqual(sig, BuildLogScanner.buildSignature(kind: .xcodebuild, args: base.map { $0 == "test" ? "build" : $0 }))
        XCTAssertNotEqual(sig, BuildLogScanner.buildSignature(kind: .xcodebuild, args: base.map { $0 == "Debug" ? "Release" : $0 }))
        XCTAssertNotEqual(sig, BuildLogScanner.buildSignature(kind: .swift, args: base))

        let swiftA = BuildLogScanner.buildSignature(kind: .swift, args: ["build", "-c", "release", "--scratch-path", "/x/y", "--product", "tool"])
        let swiftB = BuildLogScanner.buildSignature(kind: .swift, args: ["--scratch-path", "/other", "build", "--configuration", "release", "--product", "tool"])
        XCTAssertEqual(swiftA, swiftB)
        XCTAssertNotEqual(swiftA, BuildLogScanner.buildSignature(kind: .swift, args: ["build", "-c", "debug", "--product", "tool"]))
        XCTAssertNotEqual(swiftA, BuildLogScanner.buildSignature(kind: .swift, args: ["test", "-c", "release", "--product", "tool"]))
        XCTAssertNotEqual(swiftA, BuildLogScanner.buildSignature(kind: .swift, args: ["build", "-c", "release", "--product", "other"]))

        XCTAssertEqual(
            BuildLogScanner.buildSignature(kind: .run, args: ["/usr/local/bin/cargo", "build", "--release"]),
            BuildLogScanner.buildSignature(kind: .run, args: ["cargo", "build"])
        )
        XCTAssertNotEqual(
            BuildLogScanner.buildSignature(kind: .run, args: ["cargo", "build"]),
            BuildLogScanner.buildSignature(kind: .run, args: ["cargo", "test"])
        )
    }
}

// MARK: - Pools

final class PoolsTests: RuntimeTestCase {
    private func goPlan(config: EyebuildConfig, callerEnv: [String: String]) -> CacheInjection {
        var env = callerEnv
        if !config.poolsEnabled { env["EYEBUILD_POOLS"] = "0" }
        return CachePlan.prepare(.init(mode: .run, rootPath: config.rootPath, project: "p",
                                       cwd: tmp, callerArgs: [], environment: env))
    }

    private func xcodePlan(config: EyebuildConfig, project: String, cwd: String, callerArgs: [String]) -> CacheInjection {
        let env = ["EYEBUILD_POOLS": config.poolsEnabled ? "1" : "0",
                   "EYEBUILD_INDEX": config.indexStoreEnabled ? "1" : "0",
                   "EYEBUILD_SHARED_SPM": config.sharedSPMEnabled ? "1" : "0"]
        return CachePlan.prepare(.init(mode: .xcodebuild, rootPath: config.rootPath, project: project,
                                       cwd: cwd, callerArgs: callerArgs, environment: env))
    }

    func testGoCachePoolAndCallerOverride() throws {
        let config = makeConfig()
        let injected = goPlan(config: config, callerEnv: [:])
        XCTAssertEqual(injected.environment["GOCACHE"], config.poolsDir + "/go-build")
        XCTAssertEqual(injected.poolsUsed, ["go-build"])
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: config.poolsDir + "/go-build", isDirectory: &isDir) && isDir.boolValue)

        let overridden = goPlan(config: config, callerEnv: ["GOCACHE": "/my/cache"])
        XCTAssertNil(overridden.environment["GOCACHE"])
        XCTAssertTrue(overridden.poolsUsed.isEmpty)
        let off = goPlan(config: makeConfig(["EYEBUILD_POOLS": "0"]), callerEnv: [:])
        XCTAssertEqual(off, CacheInjection())
    }

    func testXcodeModuleCacheAndIndexStoreDefaults() throws {
        let config = makeConfig()
        let injected = xcodePlan(config: config, project: "proj", cwd: tmp, callerArgs: ["-scheme", "App", "build"])
        XCTAssertTrue(injected.xcodeSettings.contains("COMPILER_INDEX_STORE_ENABLE=NO"))
        XCTAssertTrue(injected.xcodeFlags.isEmpty, "shared SPM is opt-in")
        XCTAssertTrue(injected.lockPaths.isEmpty)
        let moduleCache = injected.xcodeSettings.first { $0.hasPrefix("MODULE_CACHE_DIR=") }
        if let build = CachePlan.xcodeBuildVersion() {
            let expected = "\(config.poolsDir)/xcode/\(build)/ModuleCache.noindex"
            XCTAssertEqual(moduleCache, "MODULE_CACHE_DIR=\(expected)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: expected))
            XCTAssertTrue(injected.poolsUsed.contains("xcode-modulecache"))
            XCTAssertNotNil(build.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression))
        } else {
            XCTAssertNil(moduleCache, "no Xcode → no pool, but never an error")
        }
    }

    func testCallerOverridesAlwaysWin() {
        let config = makeConfig()
        let injected = xcodePlan(
            config: config, project: "proj", cwd: tmp,
            callerArgs: ["MODULE_CACHE_DIR=/mine", "COMPILER_INDEX_STORE_ENABLE=YES", "build"]
        )
        XCTAssertFalse(injected.xcodeSettings.contains { $0.hasPrefix("MODULE_CACHE_DIR=") })
        XCTAssertFalse(injected.xcodeSettings.contains { $0.hasPrefix("COMPILER_INDEX_STORE_ENABLE=") })
        XCTAssertFalse(injected.poolsUsed.contains("xcode-modulecache"))

        let indexOn = xcodePlan(config: makeConfig(["EYEBUILD_INDEX": "1"]), project: "proj", cwd: tmp, callerArgs: [])
        XCTAssertFalse(indexOn.xcodeSettings.contains("COMPILER_INDEX_STORE_ENABLE=NO"), "EYEBUILD_INDEX=1 keeps the index store")

        let off = xcodePlan(config: makeConfig(["EYEBUILD_POOLS": "0"]), project: "proj", cwd: tmp, callerArgs: [])
        XCTAssertEqual(off, CacheInjection())
    }

    func testSharedSPMPoolKeyedByPackageResolvedHash() throws {
        let config = makeConfig(["EYEBUILD_SHARED_SPM": "1"])
        let cwd = path("checkout")
        try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
        let resolved = "{ \"pins\": [], \"version\": 3 }\n"
        try resolved.write(toFile: cwd + "/Package.resolved", atomically: true, encoding: .utf8)

        let first = xcodePlan(config: config, project: "proj", cwd: cwd, callerArgs: ["build"])
        let flagIndex = try XCTUnwrap(first.xcodeFlags.firstIndex(of: "-clonedSourcePackagesDirPath"))
        let dir = first.xcodeFlags[flagIndex + 1]
        let digest = (dir as NSString).lastPathComponent
        XCTAssertEqual(digest.count, 8)
        XCTAssertEqual(dir, "\(config.poolsDir)/spm/proj/\(digest)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir))
        XCTAssertEqual(first.lockPaths, ["\(config.locksDir)/pool-spm-proj-\(digest).lock"])
        XCTAssertTrue(first.poolsUsed.contains("spm"))

        let again = xcodePlan(config: config, project: "proj", cwd: cwd, callerArgs: ["build"])
        XCTAssertEqual(again.xcodeFlags, first.xcodeFlags, "same content → same pool")

        try "{ \"pins\": [1], \"version\": 3 }\n".write(toFile: cwd + "/Package.resolved", atomically: true, encoding: .utf8)
        let changed = xcodePlan(config: config, project: "proj", cwd: cwd, callerArgs: ["build"])
        XCTAssertNotEqual(changed.xcodeFlags, first.xcodeFlags, "different resolution → different pool")

        let overridden = xcodePlan(
            config: config, project: "proj", cwd: cwd, callerArgs: ["-clonedSourcePackagesDirPath", "/mine", "build"]
        )
        XCTAssertTrue(overridden.xcodeFlags.isEmpty)
        XCTAssertTrue(overridden.lockPaths.isEmpty)

        let empty = path("empty")
        try FileManager.default.createDirectory(atPath: empty, withIntermediateDirectories: true)
        let none = xcodePlan(config: config, project: "proj", cwd: empty, callerArgs: ["build"])
        XCTAssertTrue(none.xcodeFlags.isEmpty, "no Package.resolved → no SPM pool")
    }

    func testSharedSPMFindsPackageResolvedInsideWorkspaceAndProject() throws {
        let config = makeConfig(["EYEBUILD_SHARED_SPM": "1"])
        let cwd = path("ws")
        let wsResolved = cwd + "/App.xcworkspace/xcshareddata/swiftpm"
        try FileManager.default.createDirectory(atPath: wsResolved, withIntermediateDirectories: true)
        try "ws".write(toFile: wsResolved + "/Package.resolved", atomically: true, encoding: .utf8)
        let viaScan = xcodePlan(config: config, project: "proj", cwd: cwd, callerArgs: [])
        XCTAssertEqual(viaScan.xcodeFlags.count, 2)
        let viaFlag = xcodePlan(config: config, project: "proj", cwd: tmp, callerArgs: ["-workspace", cwd + "/App.xcworkspace"])
        XCTAssertEqual(viaFlag.xcodeFlags, viaScan.xcodeFlags)

        let projDir = path("pj")
        let projResolved = projDir + "/App.xcodeproj/project.xcworkspace/xcshareddata/swiftpm"
        try FileManager.default.createDirectory(atPath: projResolved, withIntermediateDirectories: true)
        try "pj".write(toFile: projResolved + "/Package.resolved", atomically: true, encoding: .utf8)
        let viaProject = xcodePlan(config: config, project: "proj", cwd: projDir, callerArgs: ["-project", "App.xcodeproj"])
        XCTAssertEqual(viaProject.xcodeFlags.count, 2)
        XCTAssertNotEqual(viaProject.xcodeFlags, viaScan.xcodeFlags)
    }

    func testDetectWarm() throws {
        let dir = path("purpose")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for mode in [RunKind.swift, .xcodebuild, .run, .lock, .query] {
            XCTAssertFalse(detectWarm(mode: mode, purposeDir: dir), "cold \(mode)")
        }
        try FileManager.default.createDirectory(atPath: dir + "/swiftpm/arm64-apple-macosx", withIntermediateDirectories: true)
        XCTAssertFalse(detectWarm(mode: .swift, purposeDir: dir), "empty product directory is still cold")
        FileManager.default.createFile(atPath: dir + "/swiftpm/arm64-apple-macosx/x.o", contents: Data("x".utf8))
        XCTAssertTrue(detectWarm(mode: .swift, purposeDir: dir))
        XCTAssertFalse(detectWarm(mode: .xcodebuild, purposeDir: dir))

        try FileManager.default.createDirectory(atPath: dir + "/DerivedData/Build", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/DerivedData/Build/x", contents: Data("x".utf8))
        XCTAssertTrue(detectWarm(mode: .xcodebuild, purposeDir: dir))

        try FileManager.default.createDirectory(atPath: dir + "/cargo-target", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/cargo-target/x", contents: Data("x".utf8))
        XCTAssertTrue(detectWarm(mode: .run, purposeDir: dir))
        XCTAssertFalse(detectWarm(mode: .lock, purposeDir: dir))
    }
}
