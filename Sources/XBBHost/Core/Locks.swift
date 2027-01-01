import Darwin
import Foundation

// MARK: - HeldLocks

/// Owns a set of advisory `flock(2)` locks.
///
/// Every descriptor is opened with `O_CLOEXEC` (and re-checked with `FD_CLOEXEC`), so a spawned build
/// tool, or a daemon that outlives it, can never inherit a lock and keep it held after eyebuild exits.
/// The locks live exactly as long as this object (or until `release()`).
public final class HeldLocks: @unchecked Sendable {
    /// True when this instance took `global-build.lock` itself.
    public let globalAcquired: Bool
    /// True when a validated parent (`EYEBUILD_GLOBAL_LOCK_HELD=1`) already holds the global lock for us.
    public let globalReused: Bool
    /// Token of the held global or seat lock (ours, or the validated parent's). Nil when no seat/global lock is involved.
    public let globalToken: String?
    /// Lock filename held for the seat/global mutex (e.g. `global-build.lock` or `seat-cydeck.lock`).
    public let seatLockName: String?
    /// Total time spent blocked on locks and on external builds, in milliseconds.
    public let waitMs: Int
    public let externalTimeout: Bool
    /// Paths of the lock files held by this instance, in acquisition order.
    public let lockPaths: [String]

    /// Whether children should be told `EYEBUILD_GLOBAL_LOCK_HELD=1` (we or an ancestor hold it).
    public var globalHeld: Bool { globalAcquired || globalReused }

    private let mutex = NSLock()
    private var descriptors: [Int32]
    private let ownerPath: String?

    init(
        descriptors: [Int32],
        lockPaths: [String],
        globalAcquired: Bool,
        globalReused: Bool,
        globalToken: String?,
        seatLockName: String? = nil,
        waitMs: Int,
        externalTimeout: Bool,
        ownerPath: String?
    ) {
        self.descriptors = descriptors
        self.lockPaths = lockPaths
        self.globalAcquired = globalAcquired
        self.globalReused = globalReused
        self.globalToken = globalToken
        self.seatLockName = seatLockName
        self.waitMs = waitMs
        self.externalTimeout = externalTimeout
        self.ownerPath = ownerPath
    }

    /// File descriptors currently held (for tests / diagnostics).
    var fileDescriptors: [Int32] {
        mutex.lock()
        defer { mutex.unlock() }
        return descriptors
    }

    /// Unlocks and closes everything. Idempotent.
    public func release() {
        mutex.lock()
        let toClose = descriptors
        descriptors = []
        mutex.unlock()
        guard !toClose.isEmpty else { return }

        // Drop our `.owner` record while we still hold the lock, so we can never delete a successor's.
        if globalAcquired, let ownerPath, let token = globalToken,
           let text = try? String(contentsOfFile: ownerPath, encoding: .utf8),
           text.split(separator: "\n", omittingEmptySubsequences: false).dropFirst(3).first.map(String.init) == token {
            unlink(ownerPath)
        }
        for fd in toClose.reversed() {
            _ = flock(fd, LOCK_UN)
            _ = close(fd)
        }
    }

    deinit { release() }
}

// MARK: - LockManager

public enum LockManager {

    // MARK: Paths

    /// `$ROOT/.locks/purpose-<sha256(project/purpose)>.lock`. It lives outside the (deletable) purpose
    /// directory so a concurrent `clean` can never swap the inode out from under a waiter.
    public static func purposeLockPath(config: EyebuildConfig, project: String, purpose: String) -> String {
        let digest = Paths.sha256Hex("\(project)/\(purpose)")
        return (config.locksDir as NSString).appendingPathComponent("purpose-\(digest).lock")
    }

    /// Lock file used by eyebuild v1 inside the purpose directory. Kept for interoperability.
    static func legacyPurposeLockPath(purposePath: String) -> String {
        (purposePath as NSString).appendingPathComponent(".eyebuild.lock")
    }

    /// Only an explicit `SYMROOT=` / `BUILD_DIR=` from the caller earns a shared per-product-directory lock.
    /// The digest matches v1 (`sha256(realpath(dir))[:16]`) so v1 and v2 serialize against each other.
    public static func userExplicitXcodeSharedLockPath(config: EyebuildConfig, xcodebuildArgs: [String]) -> String? {
        var explicit: String?
        for arg in xcodebuildArgs {
            if arg.hasPrefix("SYMROOT=") {
                explicit = String(arg.dropFirst("SYMROOT=".count))
            } else if arg.hasPrefix("BUILD_DIR=") {
                explicit = String(arg.dropFirst("BUILD_DIR=".count))
            }
        }
        guard let explicit, !explicit.isEmpty else { return nil }
        let absolute = explicit.hasPrefix("/")
            ? explicit
            : (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(explicit)
        let digest = Paths.sha256Hex(canonicalPath(absolute))
        return (config.locksDir as NSString).appendingPathComponent("xcodebuild-\(digest).lock")
    }

    /// `realpath` that also works for paths that do not exist yet (resolves the longest existing prefix).
    static func canonicalPath(_ path: String) -> String {
        var existing = (path as NSString).standardizingPath
        var tail: [String] = []
        let fm = FileManager.default
        while existing != "/" && !existing.isEmpty && !fm.fileExists(atPath: existing) {
            tail.insert((existing as NSString).lastPathComponent, at: 0)
            existing = (existing as NSString).deletingLastPathComponent
        }
        if existing.isEmpty { existing = "/" }
        var resolved = Paths.realpathOrStandardized(existing)
        for component in tail {
            resolved = (resolved as NSString).appendingPathComponent(component)
        }
        return resolved
    }

    // MARK: Seats & Owner file

    public static func readSeatConfig(config: EyebuildConfig) -> SeatConfig {
        guard let data = FileManager.default.contents(atPath: config.seatsPath),
              let decoded = try? JSONDecoder().decode(SeatConfig.self, from: data) else {
            return SeatConfig()
        }
        return decoded
    }

    public static func writeSeatConfig(_ seatConfig: SeatConfig, config: EyebuildConfig) throws {
        do {
            try FileManager.default.createDirectory(atPath: config.stateDir, withIntermediateDirectories: true)
            try Paths.atomicWrite(CompactJSON.encode(seatConfig) + "\n", to: config.seatsPath)
        } catch {
            throw EyebuildError.message("cannot write seat config \(config.seatsPath): \(error.localizedDescription)")
        }
    }

    /// Resolves effective build seat: CLI `--seat` > `EYEBUILD_SEAT` > `seats.json` project mapping > global (`nil`).
    public static func resolveSeat(config: EyebuildConfig, cliSeatOverride: String?, project: String?) throws -> String? {
        let mapped = project.flatMap { readSeatConfig(config: config).projects[$0] }
        let raw = cliSeatOverride ?? config.seatOverride ?? mapped
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed != "global" else {
            return nil
        }
        try Paths.validateName(trimmed)
        return trimmed
    }

    /// Parses `<lock>.owner`: `pid\nlabel\ndate[\ntoken]`. v1 files have only the first three lines.
    public static func readOwner(at ownerPath: String) -> LockOwnerInfo? {
        guard let data = FileManager.default.contents(atPath: ownerPath) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 3,
              let pid = Int32(lines[0].trimmingCharacters(in: .whitespaces)), pid > 0 else { return nil }
        var token: String?
        if lines.count >= 4 {
            let candidate = lines[3].trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty { token = candidate }
        }
        return LockOwnerInfo(pid: pid, label: lines[1], startedAtText: lines[2], token: token)
    }

    public static func readGlobalOwner(config: EyebuildConfig) -> LockOwnerInfo? {
        readOwner(at: config.globalOwnerPath)
    }

    // MARK: Probes

    /// Non-blocking `flock` probe. Returns true if somebody else holds the lock. Never creates the file.
    static func probeHeld(path: String) -> Bool {
        let fd = open(path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }

    /// Authoritative: the kernel lock decides, never the `.owner` file (which may be stale after a crash).
    public static func isSeatLockHeld(config: EyebuildConfig, seat: String?) -> (held: Bool, owner: LockOwnerInfo?) {
        let path = config.seatLockPath(seat: seat)
        guard probeHeld(path: path) else { return (false, nil) }
        return (true, readOwner(at: config.seatOwnerPath(seat: seat)))
    }

    public static func isGlobalLockHeld(config: EyebuildConfig) -> (held: Bool, owner: LockOwnerInfo?) {
        isSeatLockHeld(config: config, seat: nil)
    }

    /// Collects all distinct non-global seat names from `seats.json` and existing `seat-*.lock` files.
    public static func knownSeatNames(config: EyebuildConfig) -> [String] {
        var names = Set(readSeatConfig(config: config).projects.values.filter { !$0.isEmpty && $0 != "global" })
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: config.locksDir) {
            for entry in entries where entry.hasPrefix("seat-") && entry.hasSuffix(".lock") {
                let raw = String(entry.dropFirst("seat-".count).dropLast(".lock".count))
                if !raw.isEmpty { names.insert(raw) }
            }
        }
        return names.sorted()
    }

    /// PIDs currently holding `global-build.lock` or any `seat-*.lock`.
    public static func activeManagedSeatHolderPIDs(config: EyebuildConfig) -> [Int32] {
        var pids: [Int32] = []
        let global = isGlobalLockHeld(config: config)
        if global.held, let pid = global.owner?.pid { pids.append(pid) }
        for seat in knownSeatNames(config: config) {
            let state = isSeatLockHeld(config: config, seat: seat)
            if state.held, let pid = state.owner?.pid { pids.append(pid) }
        }
        return pids
    }

    /// Checks both the v2 purpose lock and the v1 `<purpose>/.eyebuild.lock`.
    public static func isPurposeLockHeld(config: EyebuildConfig, project: String, purpose: String, purposePath: String) -> Bool {
        probeHeld(path: purposeLockPath(config: config, project: project, purpose: purpose))
            || probeHeld(path: legacyPurposeLockPath(purposePath: purposePath))
    }

    // MARK: Read-only queries

    private static let swiftValueOptions: Set<String> = [
        "--package-path", "--scratch-path", "--build-path", "--cache-path", "--config-path",
        "--security-path", "--multiroot-data-file", "-c", "--configuration", "--sdk", "--toolchain",
        "--triple", "--arch", "--jobs", "-j", "-Xswiftc", "-Xcc", "-Xlinker", "-Xcxx", "--product", "--target",
    ]
    private static let swiftReadOnlyPackageCommands: Set<String> = [
        "describe", "dump-package", "show-dependencies", "show-executables",
    ]
    private static let xcodebuildInfoFlags: Set<String> = [
        "-list", "-showBuildSettings", "-showsdks", "-showdestinations", "-showTestPlans", "-version",
    ]
    private static let xcodebuildValueFlags: Set<String> = [
        "-project", "-workspace", "-scheme", "-target", "-configuration", "-sdk", "-destination",
        "-destination-timeout", "-derivedDataPath", "-resultBundlePath", "-resultStreamPath", "-archivePath",
        "-exportPath", "-exportOptionsPlist", "-xcconfig", "-testPlan", "-arch", "-toolchain",
        "-clonedSourcePackagesDirPath", "-jobs", "-only-testing", "-skip-testing", "-testProductsPath",
        "-xctestrun", "-packagePath",
    ]
    private static let xcodebuildActions: Set<String> = [
        "build", "build-for-testing", "analyze", "archive", "test", "test-without-building",
        "install", "installsrc", "installhdrs", "installapi", "docbuild", "clean", "exportArchive",
        "exportLocalizations", "importLocalizations",
    ]

    /// True for invocations that only print information and therefore need no lock, no pools, and no
    /// output capture. Anything uncertain is `false` (the safe default: take the lock).
    public static func isReadOnlyQuery(mode: RunKind, args: [String]) -> Bool {
        switch mode {
        case .swift: return isReadOnlySwift(args)
        case .xcodebuild: return isReadOnlyXcodebuild(args)
        case .run, .lock, .query, .session: return false
        }
    }

    private static func isReadOnlySwift(_ args: [String]) -> Bool {
        guard let first = args.first else { return false }
        if first == "--version" || first == "-version" { return true }
        switch first {
        case "build", "test":
            return args.dropFirst().contains("--show-bin-path")
        case "package":
            var index = 1
            while index < args.count {
                let arg = args[index]
                if arg == "--" { return false }
                if arg.hasPrefix("-") {
                    index += swiftValueOptions.contains(arg) ? 2 : 1
                    continue
                }
                return swiftReadOnlyPackageCommands.contains(arg)
            }
            return false
        default:
            return false
        }
    }

    private static func isReadOnlyXcodebuild(_ args: [String]) -> Bool {
        var sawInfoFlag = false
        var index = 0
        while index < args.count {
            let arg = args[index]
            if xcodebuildInfoFlags.contains(arg) {
                sawInfoFlag = true
            } else if xcodebuildValueFlags.contains(arg) {
                index += 1
            } else if !arg.hasPrefix("-"), !arg.contains("="), xcodebuildActions.contains(arg) {
                return false
            }
            index += 1
        }
        return sawInfoFlag
    }

    static func actions(in args: [String]) -> Set<String> {
        var found = Set<String>()
        var i = 0
        while i < args.count {
            let arg = args[i]
            if xcodebuildActions.contains(arg) { found.insert(arg) }
            i += xcodebuildValueFlags.contains(arg) ? 2 : 1
        }
        return found
    }

    static func destinations(in args: [String]) -> [String] {
        var ids = Set<String>()
        var i = 0
        while i < args.count {
            if args[i] == "-destination", i + 1 < args.count {
                for part in args[i + 1].split(separator: ",") {
                    let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    if pair.count == 2, pair[0] == "id", !pair[1].isEmpty { ids.insert(pair[1]) }
                }
            }
            i += xcodebuildValueFlags.contains(args[i]) ? 2 : 1
        }
        return ids.sorted()
    }

    // MARK: Acquire

    /// Takes the build locks in one deterministic order (global first, then resource locks sorted by
    /// path) so concurrent callers can never deadlock against each other.
    ///
    /// - Parameters:
    ///   - takeGlobal: whether this run wants `global-build.lock` (ignored when `EYEBUILD_NO_GLOBAL_LOCK=1`).
    ///   - waitForExternalBuilds: after locking, keep waiting while a build that started outside eyebuild
    ///     is running (used by `eyebuild lock`).
    ///   - env: used to validate nested reuse via `EYEBUILD_GLOBAL_LOCK_HELD` / `EYEBUILD_GLOBAL_LOCK_TOKEN`.
    ///   - onWaitStart: called once per lock that is busy, before blocking.
    ///   - onAcquired: called once everything is held, with the global token (if any).
    public static func acquire(
        config: EyebuildConfig,
        takeGlobal: Bool,
        seat: String? = nil,
        label: String,
        purposeContext: (project: String, purpose: String, path: String)?,
        extraLockPaths: [String] = [],
        waitForExternalBuilds: Bool = false,
        env: [String: String] = ProcessInfo.processInfo.environment,
        ledger: Ledger? = nil,
        interruptible: Bool = false,
        onWaitStart: ((_ lockPath: String, _ holder: LockOwnerInfo?) -> Void)? = nil,
        onAcquired: ((_ token: String?) -> Void)? = nil
    ) throws -> HeldLocks {
        do {
            try FileManager.default.createDirectory(atPath: config.locksDir, withIntermediateDirectories: true)
        } catch {
            throw EyebuildError.message("cannot create lock directory \(config.locksDir): \(error.localizedDescription)")
        }

        let seatLockPath = config.seatLockPath(seat: seat)
        let seatOwnerPath = config.seatOwnerPath(seat: seat)
        let seatLockName = config.seatLockName(seat: seat)
        var wantsGlobal = takeGlobal && !config.noGlobalLock
        var reusedToken: String?
        var reused = false
        if wantsGlobal, env["EYEBUILD_GLOBAL_LOCK_HELD"] == "1" {
            if let nested = validatedNestedSeatLock(config: config, seat: seat, env: env) {
                reused = true
                reusedToken = nested.token
                wantsGlobal = false
            }
            // Otherwise `HELD=1` is stale, bogus, or for a different seat: take our seat lock normally.
        }

        // Resolve the parent only. Resolving the final component would defeat O_NOFOLLOW.
        func lockPath(_ raw: String) -> String {
            let parent = canonicalPath((raw as NSString).deletingLastPathComponent)
            return (parent as NSString).appendingPathComponent((raw as NSString).lastPathComponent)
        }
        var resourcePaths = Set(extraLockPaths.map(lockPath))
        if let ctx = purposeContext {
            resourcePaths.insert(lockPath(purposeLockPath(config: config, project: ctx.project, purpose: ctx.purpose)))
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: ctx.path, isDirectory: &isDir), isDir.boolValue,
               !Paths.isSymlink(ctx.path) {
                resourcePaths.insert(lockPath(legacyPurposeLockPath(purposePath: ctx.path)))
            }
        }
        var ordered: [(path: String, ownerPath: String?, isSeat: Bool)] = []
        if wantsGlobal { ordered.append((seatLockPath, seatOwnerPath, true)) }
        ordered.append(contentsOf: resourcePaths.sorted().map { ($0, nil, false) })

        var descriptors: [Int32] = []
        var waitedNs: UInt64 = 0
        var baseline: ExternalBuilds.Snapshot?
        func abort() { for fd in descriptors.reversed() { _ = flock(fd, LOCK_UN); _ = close(fd) } }

        for entry in ordered {
            do {
                try FileManager.default.createDirectory(
                    atPath: (entry.path as NSString).deletingLastPathComponent, withIntermediateDirectories: true
                )
                while true {
                    let fd = try openLockFile(entry.path)
                    descriptors.append(fd)
                    waitedNs += try lockExclusive(
                        fd: fd, path: entry.path, ownerPath: entry.ownerPath, isSeat: entry.isSeat,
                        interruptible: interruptible
                    ) { path, holder in
                        onWaitStart?(path, holder)
                        // A contended seat provides a CPU baseline without delaying idle acquisitions.
                        if waitForExternalBuilds && baseline == nil { baseline = ExternalBuilds.snapshot() }
                    }
                    // A cleaner may have unlinked the inode while we slept in flock.
                    var opened = stat(), current = stat()
                    guard fstat(fd, &opened) == 0 else {
                        throw EyebuildError.message("cannot inspect locked descriptor for \(entry.path)")
                    }
                    if lstat(entry.path, &current) == 0 {
                        if opened.st_dev == current.st_dev && opened.st_ino == current.st_ino { break }
                    } else if errno != ENOENT {
                        throw EyebuildError.message("cannot inspect lock path \(entry.path)")
                    }
                    _ = flock(fd, LOCK_UN)
                    close(descriptors.removeLast())
                }
            } catch {
                abort()
                throw error
            }
        }

        var token = reusedToken
        var ownerPath: String?
        if wantsGlobal {
            let fresh = UUID().uuidString
            let cleanLabel = label.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
            let content = "\(getpid())\n\(cleanLabel)\n\(timestampNow())\n\(fresh)\n"
            do {
                // Atomic: readers (and v1, which reads the first three lines) never see a half-written record.
                try Paths.atomicWrite(content, to: seatOwnerPath)
            } catch {
                abort()
                throw EyebuildError.message("cannot write lock owner \(seatOwnerPath): \(error.localizedDescription)")
            }
            token = fresh
            ownerPath = seatOwnerPath
        }

        var externalTimeout = false
        if waitForExternalBuilds {
            let started = DispatchTime.now().uptimeNanoseconds
            do {
                externalTimeout = try ExternalBuilds.wait(config: config, ledger: ledger, environment: env, baseline: baseline)
            } catch {
                if let ownerPath, let token, readOwner(at: ownerPath)?.token == token { unlink(ownerPath) }
                abort()
                throw error
            }
            waitedNs += DispatchTime.now().uptimeNanoseconds - started
        }

        let held = HeldLocks(
            descriptors: descriptors,
            lockPaths: ordered.map(\.path),
            globalAcquired: wantsGlobal,
            globalReused: reused,
            globalToken: token,
            seatLockName: (wantsGlobal || reused) ? seatLockName : nil,
            waitMs: Int(waitedNs / 1_000_000),
            externalTimeout: externalTimeout,
            ownerPath: ownerPath
        )
        onAcquired?(token)
        return held
    }

    // MARK: Internals

    private struct NestedGlobalLock { let token: String? }

    /// A nested build may reuse a live, authenticated owner, but must never
    /// wait on a second seat while its caller is holding the first.
    static func inheritsSeat(config: EyebuildConfig, seat: String?, env: [String: String]) throws -> Bool {
        guard env["EYEBUILD_GLOBAL_LOCK_HELD"] == "1" else { return false }
        let name = env["EYEBUILD_LOCK_SEAT"] ?? "global-build.lock"
        let inherited: String?
        if name == "global-build.lock" {
            inherited = nil
        } else {
            guard name.hasPrefix("seat-"), name.hasSuffix(".lock") else { return false }
            let value = String(name.dropFirst(5).dropLast(5))
            guard (try? Paths.validateName(value)) != nil else { return false }
            inherited = value
        }
        guard validatedNestedSeatLock(config: config, seat: inherited, env: env) != nil else { return false }
        guard inherited == seat else {
            throw EyebuildError.usage("nested xbb build would switch seats. Run xbb build directly from the project")
        }
        return true
    }

    /// Returns the token to propagate when `EYEBUILD_GLOBAL_LOCK_HELD=1` is genuine for this exact seat.
    private static func validatedNestedSeatLock(config: EyebuildConfig, seat: String?, env: [String: String]) -> NestedGlobalLock? {
        let expectedLockName = config.seatLockName(seat: seat)
        let heldLockName = env["EYEBUILD_LOCK_SEAT"] ?? "global-build.lock"
        guard heldLockName == expectedLockName else { return nil }
        let state = isSeatLockHeld(config: config, seat: seat)
        guard state.held, let owner = state.owner else { return nil }
        if let envToken = env["EYEBUILD_GLOBAL_LOCK_TOKEN"], !envToken.isEmpty,
           let ownerToken = owner.token, envToken == ownerToken {
            return NestedGlobalLock(token: ownerToken)
        }
        if owner.pid > 1, owner.pid == getpid() || ProcessInspect.isAncestor(pid: owner.pid) {
            return NestedGlobalLock(token: owner.token ?? env["EYEBUILD_GLOBAL_LOCK_TOKEN"])
        }
        return nil
    }

    private static func openLockFile(_ path: String) throws -> Int32 {
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o644)
        guard fd >= 0 else {
            throw EyebuildError.message("cannot open lock file \(path): \(String(cString: strerror(errno)))")
        }
        // Belt and braces: the whole point is that no child ever inherits this descriptor.
        let flags = fcntl(fd, F_GETFD)
        if flags < 0 || fcntl(fd, F_SETFD, flags | FD_CLOEXEC) < 0 {
            let err = errno
            close(fd)
            throw EyebuildError.message("cannot set FD_CLOEXEC on lock file \(path): \(String(cString: strerror(err)))")
        }
        return fd
    }

    /// Returns nanoseconds spent blocked.
    private static func lockExclusive(
        fd: Int32,
        path: String,
        ownerPath: String?,
        isSeat: Bool,
        interruptible: Bool,
        onWaitStart: ((String, LockOwnerInfo?) -> Void)?
    ) throws -> UInt64 {
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return 0 }
        guard errno == EWOULDBLOCK else {
            throw EyebuildError.message("cannot lock \(path): \(String(cString: strerror(errno)))")
        }
        let queue = interruptible ? try EventQueue() : nil
        try queue?.observeSignals()
        let holder = isSeat ? ownerPath.flatMap { readOwner(at: $0) } : nil
        var message = "eyebuild: waiting for lock \(path)"
        if let holder { message += " held by \(holder.legacySummary)" }
        FileHandle.standardError.write(Data((message + "\n").utf8))
        onWaitStart?(path, holder)

        let started = DispatchTime.now().uptimeNanoseconds
        if let queue {
            try waitForLock(fd, queue: queue)
            return DispatchTime.now().uptimeNanoseconds - started
        }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw EyebuildError.message("cannot lock \(path): \(String(cString: strerror(errno)))")
        }
        return DispatchTime.now().uptimeNanoseconds - started
    }

    /// Only the CLI owns signal handling. A duplicate protects the blocking call from fd reuse
    /// if a signal unwinds the main thread; closing the final duplicate releases the flock.
    private static func waitForLock(_ fd: Int32, queue: EventQueue) throws {
        let completion = try Pipe.closeOnExec()
        let reader = completion.fileHandleForReading
        let writer = completion.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        try queue.add(reader.fileDescriptor, EVFILT_READ)
        let duplicate = fcntl(fd, F_DUPFD_CLOEXEC, 3)
        guard duplicate >= 0 else { throw EyebuildError.message("cannot duplicate lock descriptor") }
        DispatchQueue.global().async {
            defer { try? writer.close() }
            var result: Int32
            repeat { result = flock(duplicate, LOCK_EX) } while result != 0 && errno == EINTR
            close(duplicate)
            try? writer.write(contentsOf: Data([result == 0 ? 1 : 0]))
        }
        let event = try queue.next()
        if event.filter == EVFILT_SIGNAL {
            throw EyebuildError.message("interrupted", exitCode: 128 + Int32(event.ident))
        }
        guard try reader.read(upToCount: 1)?.first == 1 else { throw EyebuildError.message("cannot acquire lock") }
    }

    private static func timestampNow() -> String {
        var now = time(nil)
        var parts = tm()
        localtime_r(&now, &parts)
        var buffer = [CChar](repeating: 0, count: 32)
        strftime(&buffer, buffer.count, "%Y-%m-%d %H:%M:%S", &parts)
        return ProcessInspect.string(fromCChars: buffer)
    }
}
