import Darwin
import Foundation

extension Pipe {
    static func closeOnExec() throws -> Pipe {
        let pipe = Pipe()
        for fd in [pipe.fileHandleForReading.fileDescriptor, pipe.fileHandleForWriting.fileDescriptor] {
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        return pipe
    }
}

// MARK: - Result

public struct SupervisionResult: Sendable {
    /// Process exit status, or `128 + signal` when the child was killed by a signal.
    public let exitCode: Int32
    /// The signal that terminated the child, if any.
    public let terminatingSignal: Int32?
    public let durationMs: Int
    /// Empty unless output was captured.
    public let scanSummary: ScanSummary
    public let logPath: String?
    public var timerWakeups = 0

    public init(exitCode: Int32, terminatingSignal: Int32?, durationMs: Int, scanSummary: ScanSummary, logPath: String?) {
        self.exitCode = exitCode
        self.terminatingSignal = terminatingSignal
        self.durationMs = durationMs
        self.scanSummary = scanSummary
        self.logPath = logPath
    }
}

/// Block in kevent64 until a registered event arrives. No periodic timeout.
final class EventQueue {
    let fd: Int32
    private var previous: [(Int32, sigaction)] = []
    private(set) var forwarded: [Int32] = []

    init() throws {
        fd = kqueue()
        guard fd >= 0 else { throw EyebuildError.message("cannot open kqueue") }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    deinit {
        for (sig, var action) in previous { sigaction(sig, &action, nil) }
        close(fd)
    }

    func observeSignals(capture: Bool = false) throws {
        for sig in [SIGINT, SIGTERM, SIGHUP] + (capture ? [SIGPIPE] : []) {
            var current = sigaction()
            guard sigaction(sig, nil, &current) == 0 else { continue }
            if unsafeBitCast(current.__sigaction_u.__sa_handler, to: Int.self) == 1 { continue }
            if sig != SIGPIPE {
                try add(sig, EVFILT_SIGNAL)
                forwarded.append(sig)
            }
            var ignore = sigaction()
            ignore.__sigaction_u.__sa_handler = SIG_IGN
            sigemptyset(&ignore.sa_mask)
            guard sigaction(sig, &ignore, nil) == 0 else { throw EyebuildError.message("cannot watch signal \(sig)") }
            previous.append((sig, current))
        }
    }

    func add(_ id: Int32, _ filter: Int32, oneShot: Bool = false, notes: UInt32 = 0,
             ms: Int = 0, enabled: Bool = true) throws {
        var event = kevent64_s()
        event.ident = UInt64(id)
        event.filter = Int16(filter)
        event.flags = UInt16(EV_ADD) | UInt16(enabled ? EV_ENABLE : EV_DISABLE) | (oneShot ? UInt16(EV_ONESHOT) : 0)
        event.fflags = notes
        event.data = Int64(ms)
        while kevent64(fd, &event, 1, nil, 0, 0, nil) < 0 {
            if errno == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func next() throws -> kevent64_s {
        var event = kevent64_s()
        while true {
            let n = kevent64(fd, nil, 0, &event, 1, 0, nil)
            if n == 1 { return event }
            if n < 0 && errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }
}

private let supervisorRunLock = NSLock()

// MARK: - Supervisor

public enum Supervisor {

    /// Spawns and supervises one child process.
    ///
    /// - `captureOutput == false`: the child inherits stdin/stdout/stderr untouched (TTY, raw passthrough,
    ///   read-only queries). Nothing is scanned or logged.
    /// - `captureOutput == true`: stdout and stderr go through two separate pipes drained concurrently with
    ///   `kqueue(2)`. Bytes are relayed verbatim to our own stdout/stderr and also fed to the scanner and log.
    ///   stdin is never touched in either mode.
    ///
    /// Only one supervised run can be active per process; concurrent calls queue.
    public static func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String? = nil,
        captureOutput: Bool,
        logDirectory: String?,
        runId: Int64?
    ) throws -> SupervisionResult {
        supervisorRunLock.lock()
        defer { supervisorRunLock.unlock() }

        let startedAt = DispatchTime.now().uptimeNanoseconds
        func elapsedMs() -> Int { Int((DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000) }

        // Resolve like execvp would, but report failures with shell-conventional codes.
        let resolved: String
        switch resolveExecutable(executable, path: environment["PATH"]) {
        case .found(let path):
            resolved = path
        case .notFound:
            FileHandle.standardError.write(Data("eyebuild: command not found: \(executable)\n".utf8))
            return SupervisionResult(exitCode: 127, terminatingSignal: nil, durationMs: elapsedMs(), scanSummary: ScanSummary(), logPath: nil)
        case .notExecutable:
            FileHandle.standardError.write(Data("eyebuild: permission denied: \(executable)\n".utf8))
            return SupervisionResult(exitCode: 126, terminatingSignal: nil, durationMs: elapsedMs(), scanSummary: ScanSummary(), logPath: nil)
        }

        let events = try EventQueue()
        try events.observeSignals(capture: captureOutput)
        // Pipes (capture mode only). Both ends are CLOEXEC so only the dup2'd copies reach the child.
        var outPipe: (read: Int32, write: Int32)?
        var errPipe: (read: Int32, write: Int32)?
        if captureOutput {
            outPipe = try makePipe()
            do { errPipe = try makePipe() } catch {
                close(outPipe!.read); close(outPipe!.write)
                throw error
            }
        }
        var pid: pid_t = 0
        let spawnError = spawnChild(
            pid: &pid, path: resolved, executable: executable, arguments: arguments,
            environment: environment, workingDirectory: workingDirectory,
            forwarded: events.forwarded, stdoutWrite: outPipe?.write, stderrWrite: errPipe?.write
        )
        if let outPipe { close(outPipe.write) }
        if let errPipe { close(errPipe.write) }
        guard spawnError == 0 else {
            if let outPipe { close(outPipe.read) }
            if let errPipe { close(errPipe.read) }
            let message = String(cString: strerror(spawnError))
            FileHandle.standardError.write(Data("eyebuild: cannot run \(executable): \(message)\n".utf8))
            let code: Int32 = (spawnError == EACCES || spawnError == ENOEXEC) ? 126 : 127
            return SupervisionResult(exitCode: code, terminatingSignal: nil, durationMs: elapsedMs(), scanSummary: ScanSummary(), logPath: nil)
        }

        var streams: [Int32: Int32] = [:]
        if let outPipe { streams[outPipe.read] = STDOUT_FILENO }
        if let errPipe { streams[errPipe.read] = STDERR_FILENO }
        defer { for fd in streams.keys { close(fd) } }
        let scanner = captureOutput ? BuildLogScanner() : nil
        let log = captureOutput ? logDirectory.flatMap { RollingLogWriter(directory: $0, runId: runId) } : nil
        defer { log?.close() }
        var status: Int32?
        var timers = 0
        var buffer = [UInt8](repeating: 0, count: captureOutput ? 64 * 1024 : 0)

        // Backpressure on a nonblocking downstream fd must not bury EXIT or SIGNAL events.
        // Suspend both reads while the shared buffer still has unrelayed bytes.
        var pending: (source: Int32, count: Int, offset: Int)?
        func relay(source: Int32, count: Int, from offset: Int = 0) throws {
            guard let sink = streams[source] else { return }
            var cursor = offset
            while cursor < count {
                let written = buffer.withUnsafeBytes { write(sink, $0.baseAddress! + cursor, count - cursor) }
                if written > 0 { cursor += written; continue }
                if written < 0 && errno == EINTR { continue }
                if written < 0 && errno == EAGAIN {
                    if pending == nil {
                        for fd in streams.keys { try events.add(fd, EVFILT_READ, enabled: false) }
                    }
                    pending = (source, count, cursor)
                    try events.add(sink, EVFILT_WRITE, oneShot: true)
                    return
                }
                break
            }
            if count <= 0 || cursor < count {
                // Release the read end immediately on EPIPE so the producer receives SIGPIPE.
                close(source)
                streams.removeValue(forKey: source)
            }
            if pending != nil {
                pending = nil
                for fd in streams.keys { try events.add(fd, EVFILT_READ) }
            }
        }

        func armDrainTimer() throws {
            if status != nil && !streams.isEmpty {
                try events.add(1, EVFILT_TIMER, oneShot: true, ms: 100)
            }
        }

        func exited() throws {
            status = waitForExit(pid: pid)
            try armDrainTimer()
        }

        do {
            for fd in streams.keys { try events.add(fd, EVFILT_READ) }
            do { try events.add(pid, EVFILT_PROC, oneShot: true, notes: NOTE_EXIT) }
            catch let error as POSIXError where error.code == .ESRCH { try exited() }
            eventLoop: while status == nil || !streams.isEmpty {
                let event = try events.next()
                let id = Int32(event.ident)
                switch Int32(event.filter) {
                case EVFILT_SIGNAL:
                    if status == nil { kill(pid, id) }
                case EVFILT_PROC:
                    try exited()
                case EVFILT_TIMER:
                    timers += 1
                    break eventLoop
                case EVFILT_READ:
                    guard streams[id] != nil, pending == nil else { continue }
                    let count = buffer.withUnsafeMutableBytes { read(id, $0.baseAddress, $0.count) }
                    if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                    try relay(source: id, count: count)
                    if count > 0 {
                        // Capture once per read, even if the sink stalls and the drain timer expires.
                        buffer.withUnsafeBytes { raw in
                            let chunk = UnsafeRawBufferPointer(rebasing: raw[..<count])
                            scanner?.feed(chunk)
                            log?.write(chunk)
                        }
                        try armDrainTimer()
                    }
                case EVFILT_WRITE:
                    guard let chunk = pending else { continue }
                    try relay(source: chunk.source, count: chunk.count, from: chunk.offset)
                    if pending?.offset != chunk.offset { try armDrainTimer() }
                default: continue
                }
            }
        } catch {
            if status == nil { kill(pid, SIGKILL); _ = waitForExit(pid: pid) }
            throw error
        }
        var result = makeResult(status: status ?? waitForExit(pid: pid), durationMs: elapsedMs(),
                                scan: scanner?.finalize() ?? ScanSummary(), logPath: log?.path)
        result.timerWakeups = timers
        return result
    }

    // MARK: Resolution

    private enum Resolution {
        case found(String)
        case notFound
        case notExecutable
    }

    private static func resolveExecutable(_ executable: String, path: String?) -> Resolution {
        func classify(_ candidate: String) -> Resolution? {
            var st = stat()
            guard stat(candidate, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
            return access(candidate, X_OK) == 0 ? .found(candidate) : .notExecutable
        }
        if executable.contains("/") {
            return classify(executable) ?? .notFound
        }
        let searchPath = path ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        var denied = false
        for directory in searchPath.split(separator: ":", omittingEmptySubsequences: false) {
            let base = directory.isEmpty ? "." : String(directory)
            switch classify((base as NSString).appendingPathComponent(executable)) {
            case .found(let found): return .found(found)
            case .notExecutable: denied = true
            case .notFound, nil: continue
            }
        }
        return denied ? .notExecutable : .notFound
    }

    // MARK: Spawning

    private static func makePipe() throws -> (read: Int32, write: Int32) {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else {
            throw EyebuildError.message("cannot create pipe: \(String(cString: strerror(errno)))")
        }
        for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        return (fds[0], fds[1])
    }

    /// Returns 0 or the `posix_spawn` error number.
    private static func spawnChild(
        pid: inout pid_t,
        path: String,
        executable: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String?,
        forwarded: [Int32],
        stdoutWrite: Int32?,
        stderrWrite: Int32?
    ) -> Int32 {
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        var defaulted = sigset_t()
        sigemptyset(&defaulted)
        for sig in forwarded { sigaddset(&defaulted, sig) }
        sigaddset(&defaulted, SIGPIPE) // an ignored SIGPIPE would turn `| head` into write errors instead of a clean stop
        posix_spawnattr_setsigdefault(&attr, &defaulted)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attr, &mask)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        if let workingDirectory { posix_spawn_file_actions_addchdir_np(&actions, workingDirectory) }
        if let stdoutWrite { posix_spawn_file_actions_adddup2(&actions, stdoutWrite, STDOUT_FILENO) }
        if let stderrWrite { posix_spawn_file_actions_adddup2(&actions, stderrWrite, STDERR_FILENO) }

        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        return posix_spawn(&pid, path, &actions, &attr, argv, envp)
    }

    // MARK: Waiting

    /// Blocks until `pid` exits and returns its raw wait status.
    private static func waitForExit(pid: pid_t) -> Int32 {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            if errno == EINTR { continue }
            return 0
        }
        return status
    }

    private static func makeResult(status: Int32, durationMs: Int, scan: ScanSummary, logPath: String?) -> SupervisionResult {
        let low = status & 0x7f
        if low == 0 {
            return SupervisionResult(exitCode: (status >> 8) & 0xff, terminatingSignal: nil, durationMs: durationMs, scanSummary: scan, logPath: logPath)
        }
        return SupervisionResult(exitCode: 128 + low, terminatingSignal: low, durationMs: durationMs, scanSummary: scan, logPath: logPath)
    }
}
