import XBBCacheKit
import XBBGovernor
import Darwin
import Foundation

public enum CommandRunner {
    public struct LockStatusJSON: Codable, Sendable, Equatable {
        public let state: String
        public let holder: LockOwnerInfo?
        public var sessions: [ManagedLease] = []
        public let processes: [ExternalBuildProcess]
        public let seats: [SeatStatusReport]

        public init(state: String, holder: LockOwnerInfo?, processes: [ExternalBuildProcess], seats: [SeatStatusReport] = []) {
            self.state = state
            self.holder = holder
            self.processes = processes
            self.seats = seats
        }
    }

    public static func run(
        arguments: [String],
        readOnly: Bool = false,
        executablePath: String = CommandLine.arguments.first ?? "eyebuild",
        environment: [String: String] = ProcessInfo.processInfo.environment,
        cwd: String = FileManager.default.currentDirectoryPath
    ) -> Int32 {
        let config = EyebuildConfig(environment: environment)
        do {
            let parsed = try CLI.parse(arguments)
            guard !readOnly || parsed.command.isHostReadOnly else {
                throw EyebuildError.usage("xbb host supports read-only commands only")
            }
            return try dispatch(parsed: parsed, config: config, executablePath: executablePath, environment: environment, cwd: cwd)
        } catch let err as EyebuildError {
            if case .unknownCommand = err {
                writeStderr(CLI.usageText() + "\n")
            } else {
                writeStderr(err.stderrLine + "\n")
            }
            return err.exitCode
        } catch {
            writeStderr("eyebuild: \(error.localizedDescription)\n")
            return 1
        }
    }

    private static func dispatch(
        parsed: ParsedCLI,
        config: EyebuildConfig,
        executablePath: String,
        environment: [String: String],
        cwd: String
    ) throws -> Int32 {
        let context = HostContext(config: config, executablePath: executablePath, environment: environment, cwd: cwd)
        let projectOverride = parsed.projectOverride
        let seatOverride = parsed.seatOverride
        switch parsed.command {
        case .help:
            writeStdout(CLI.usageText() + "\n")
            return 0

        case .dir(let purpose):
            let created = try Paths.ensurePurposeDirectory(config: config, projectOverride: projectOverride, purpose: purpose, cwd: cwd)
            let ledger = Ledger.openBestEffort(config: config)
            let now = Date().timeIntervalSince1970
            ledger?.upsertPurpose(PurposeRecord(
                project: created.project,
                purpose: created.purpose,
                path: created.path,
                createdAt: now,
                lastUsed: now,
                source: cwd
            ))
            BackgroundClean.maybeTriggerBackgroundClean(config: config, executablePath: executablePath, ledger: ledger)
            writeStdout(created.path + "\n")
            return 0

        case .xcodebuild(let purpose, let args):
            return try runManagedBuild(
                mode: .xcodebuild,
                purpose: purpose,
                rawChildArgs: args,
                projectOverride: projectOverride,
                seatOverride: seatOverride,
                config: config,
                executablePath: executablePath,
                environment: environment,
                cwd: cwd
            )

        case .swift(let purpose, let args):
            return try runManagedBuild(
                mode: .swift,
                purpose: purpose,
                rawChildArgs: args,
                projectOverride: projectOverride,
                seatOverride: seatOverride,
                config: config,
                executablePath: executablePath,
                environment: environment,
                cwd: cwd
            )

        case .run(let purpose, let args):
            return try runManagedBuild(
                mode: .run,
                purpose: purpose,
                rawChildArgs: args,
                projectOverride: projectOverride,
                seatOverride: seatOverride,
                config: config,
                executablePath: executablePath,
                environment: environment,
                cwd: cwd
            )

        case .lockStatus(let json):
            _ = try Paths.requireRoot(config)
            let (held, owner) = LockManager.isGlobalLockHeld(config: config)
            let ledger = Ledger.openBestEffort(config: config)
            let seats = buildSeatReports(config: config, ledger: ledger, now: Date().timeIntervalSince1970)
            let leases = ledger?.liveLeases() ?? []
            let roots = LockManager.activeManagedSeatHolderPIDs(config: config) + leases.map(\.pid)
            let procs = ExternalBuilds.snapshot(excluding: roots).processes
            if json {
                var payload = LockStatusJSON(state: held ? "held" : "free", holder: owner, processes: procs, seats: seats)
                payload.sessions = leases.filter { $0.kind == .session }
                writeStdout(CompactJSON.encode(payload) + "\n")
                return 0
            }
            let stateText: String
            if held {
                if let owner {
                    stateText = "held by \(owner.legacySummary)"
                } else {
                    stateText = "held"
                }
            } else {
                stateText = "free"
            }
            writeStdout("build lock: \(stateText)\n")
            for seat in seats {
                let proj = seat.projects.isEmpty ? "unassigned" : seat.projects.joined(separator: ", ")
                let seatHolder = seat.lockHolder.map { " by \($0.legacySummary)" } ?? ""
                writeStdout("seat \(seat.name) (\(proj)): \(seat.lockState)\(seatHolder) waiters=\(seat.waiters.count)\n")
            }
            let procText = procs.isEmpty ? "none" : procs.map { "\($0.pid) \($0.name)" }.joined(separator: ", ")
            writeStdout("build processes: \(procText)\n")
            return 0

        case .lockRun(let label, let args):
            return try runExplicitLock(
                label: label,
                args: args,
                projectOverride: projectOverride,
                seatOverride: seatOverride,
                config: config,
                environment: environment,
                cwd: cwd
            )

        case .seatList(let json):
            _ = try Paths.requireRoot(config)
            let ledger = Ledger.openBestEffort(config: config)
            let seats = buildSeatReports(config: config, ledger: ledger, now: Date().timeIntervalSince1970)
            if json {
                writeStdout(CompactJSON.encode(seats) + "\n")
                return 0
            }
            if seats.isEmpty {
                writeStdout("no dedicated seats configured\n")
            } else {
                for seat in seats {
                    let proj = seat.projects.isEmpty ? "unassigned" : seat.projects.joined(separator: ", ")
                    let age = seat.lockAgeSeconds.map { " age=\($0)s" } ?? ""
                    let holder = seat.lockHolder.map { " pid=\($0.pid) \($0.label)\(age)" } ?? ""
                    writeStdout("seat \(seat.name) (\(proj)): \(seat.lockState)\(holder) waiters=\(seat.waiters.count)\n")
                }
            }
            return 0

        case .seatAdd(let seat, let projects):
            _ = try Paths.requireRoot(config)
            guard seat != "global" else {
                throw EyebuildError.usage("'global' is reserved for the shared default lock")
            }
            try Paths.validateName(seat)
            let targetProjects = projects.isEmpty
                ? [try Paths.resolveProjectName(override: projectOverride, cwd: cwd)]
                : projects
            for proj in targetProjects {
                try Paths.validateName(proj)
            }
            var seatConfig = LockManager.readSeatConfig(config: config)
            for proj in targetProjects {
                seatConfig.projects[proj] = seat
            }
            try LockManager.writeSeatConfig(seatConfig, config: config)
            let assigned = seatConfig.projects.filter { $0.value == seat }.map(\.key).sorted().joined(separator: ", ")
            writeStdout("seat \(seat): \(assigned)\n")
            return 0

        case .seatRemove(let projects, let seat):
            _ = try Paths.requireRoot(config)
            var seatConfig = LockManager.readSeatConfig(config: config)
            if let seat {
                let removed = seatConfig.projects.filter { $0.value == seat }.map(\.key).sorted()
                seatConfig.projects = seatConfig.projects.filter { $0.value != seat }
                try LockManager.writeSeatConfig(seatConfig, config: config)
                let detail = removed.isEmpty ? "no mappings" : removed.joined(separator: ", ")
                writeStdout("removed seat \(seat) (\(detail))\n")
            } else {
                for proj in projects {
                    seatConfig.projects.removeValue(forKey: proj)
                }
                try LockManager.writeSeatConfig(seatConfig, config: config)
                writeStdout("removed seat mapping for \(projects.joined(separator: ", "))\n")
            }
            return 0

        case .status(let json):
            let report = buildStatusReport(config: config)
            writeStdout(HostStatus.formatStatus(report, json: json) + "\n")
            return 0

        case .last, .history, .insights:
            return InsightCommands.run(parsed, context) ?? 64
        case .list, .usage, .rm, .prune, .clean, .xcodeCheck, .xcodePin, .doctor:
            return StorageCommands.run(parsed, context) ?? 64
        }
    }

    static func otherLeaseJobs(_ ledger: Ledger?, held: HeldLocks, seat: String?) -> [Int] {
        // liveLeases verifies PID and start time. Only skip wrappers on our own branch of the reused lock.
        ledger?.liveLeases().compactMap { lease in
            if held.globalReused, lease.kind == .lock, lease.seat == (seat ?? "global"),
                lease.pid > 1, ProcessInspect.isAncestor(pid: lease.pid)
            {
                return nil
            }
            return lease.jobs
        } ?? []
    }

    private static func runManagedBuild(
        mode: RunKind,
        purpose: String,
        rawChildArgs: [String],
        projectOverride: String?,
        seatOverride: String?,
        config: EyebuildConfig,
        executablePath: String,
        environment: [String: String],
        cwd: String
    ) throws -> Int32 {
        let created = try Paths.ensurePurposeDirectory(config: config, projectOverride: projectOverride, purpose: purpose, cwd: cwd)
        let dir = created.path
        let seat = try LockManager.resolveSeat(config: config, cliSeatOverride: seatOverride, project: created.project)
        let seatLockName = config.seatLockName(seat: seat)
        let ledger = Ledger.openBestEffort(config: config)
        let now = Date().timeIntervalSince1970
        let isQuery = LockManager.isReadOnlyQuery(mode: mode, args: rawChildArgs)

        if !isQuery {
            BackgroundClean.maybeTriggerBackgroundClean(config: config, executablePath: executablePath, ledger: ledger)
        }

        let isSession = mode == .xcodebuild && !isQuery && environment["XBB_SESSION_LOCK"] != "seat"
            && LockManager.actions(in: rawChildArgs) == ["test-without-building"]
        let runKind: RunKind = isSession ? .session : isQuery ? .query : mode
        let destinations = isSession ? LockManager.destinations(in: rawChildArgs) : []
        let cacheMode: CacheRequest.Mode = mode == .swift ? .swift : mode == .run ? .run : .xcodebuild
        // Shared SPM paths participate in the sorted lock set, so compute the plan before acquisition.
        let poolInjection = isQuery ? CacheInjection() : CachePlan.prepare(CacheRequest(
            mode: cacheMode, rootPath: config.rootPath, project: created.project, cwd: cwd,
            callerArgs: rawChildArgs, environment: environment))

        var extraLockPaths = poolInjection.lockPaths + destinations.map {
            config.locksDir + "/device-\(Paths.sha256Hex($0)).lock"
        }
        if mode == .xcodebuild, !isQuery, let explicitLock = LockManager.userExplicitXcodeSharedLockPath(config: config, xcodebuildArgs: rawChildArgs) {
            extraLockPaths.append(explicitLock)
        }

        let selfPid = getpid()
        let selfStart = ProcessInspect.processStartTime(pid: selfPid) ?? 0
        let lockLabel = "eyebuild \(mode.rawValue) \(purpose)"

        // Acquire locks (read-only queries bypass the seat/global mutex!)
        defer { ledger?.removeLockEvents(pid: selfPid) }
        let held = try LockManager.acquire(
            config: config,
            takeGlobal: !isQuery && !isSession,
            seat: seat,
            label: lockLabel,
            purposeContext: (created.project, created.purpose, dir),
            extraLockPaths: extraLockPaths,
            waitForExternalBuilds: false,
            env: environment,
            ledger: ledger,
            interruptible: true,
            onWaitStart: { lockPath, _ in
                ledger?.recordLockEvent(LockEventRecord(
                    lockName: (lockPath as NSString).lastPathComponent,
                    pid: selfPid,
                    pidStart: selfStart,
                    state: "waiting",
                    runId: nil,
                    label: lockLabel,
                    since: Date().timeIntervalSince1970
                ))
            },
            onAcquired: { _ in
                if !isQuery && !isSession && !config.noGlobalLock {
                    ledger?.recordLockEvent(LockEventRecord(
                        lockName: seatLockName,
                        pid: selfPid,
                        pidStart: selfStart,
                        state: "holding",
                        runId: nil,
                        label: lockLabel,
                        since: Date().timeIntervalSince1970
                    ))
                }
            }
        )
        let budget: JobBudget
        if isQuery || isSession {
            budget = JobBudget(cap: max(1, ProcessInfo.processInfo.activeProcessorCount), jobs: 0, inject: false)
        } else {
            budget = Governor.budget(
                BudgetRequest(environment: environment, otherLeaseJobs: otherLeaseJobs(ledger, held: held, seat: seat)))
        }
        ledger?.register(ManagedLease(pid: selfPid, pidStart: selfStart, seat: seat ?? "global",
                                      kind: runKind, jobs: budget.jobs,
                                      destination: destinations.joined(separator: ",")))
        defer {
            ledger?.unregister(pid: selfPid, start: selfStart)
            held.release()
        }

        // Construct final executable + arguments AFTER lock acquisition (prevents Result-bundle same-second collisions!)
        let executable: String
        var finalArgs: [String]
        switch mode {
        case .swift:
            executable = "swift"
            let sub = rawChildArgs[0]
            let tail = Array(rawChildArgs.dropFirst())
            if sub == "--version" || sub == "-version" || tail.contains("--scratch-path") {
                finalArgs = rawChildArgs
            } else {
                finalArgs = [sub, "--scratch-path", (dir as NSString).appendingPathComponent("swiftpm")] + tail
            }

            if ["build", "test", "run"].contains(sub), !isQuery {
                var flags = poolInjection.swiftArguments
                if budget.inject && !rawChildArgs.contains(where: { $0.hasPrefix("-j") || $0 == "--jobs" || $0.hasPrefix("--jobs=") }) {
                    flags += ["--jobs", String(budget.jobs)]
                }
                finalArgs.insert(contentsOf: flags, at: 1)
            }
        case .xcodebuild:
            executable = "xcodebuild"
            finalArgs = buildXcodebuildArguments(
                dir: dir,
                rawArgs: rawChildArgs,
                poolInjection: poolInjection,
                isQuery: isQuery
            )

            if budget.inject && !isQuery && !isSession && !rawChildArgs.contains("-jobs") {
                finalArgs.insert(contentsOf: ["-jobs", String(budget.jobs)], at: 0)
            }
        case .run:
            executable = rawChildArgs[0]
            finalArgs = Array(rawChildArgs.dropFirst())

        default:
            throw EyebuildError.message("unsupported build mode")
        }

        // Emit legacy stderr banner (`eyebuild: <dir>`)
        writeStderr("eyebuild: \(dir)\n")

        let warm = detectWarm(mode: mode, purposeDir: dir)
        let agent = EnvironmentBuilder.detectAgentIdentity(from: environment)
        let parentRunId = environment["EYEBUILD_RUN_ID"].flatMap(Int64.init)
        let sig = BuildLogScanner.buildSignature(kind: runKind, args: rawChildArgs)
        let argvSummary = String(([executable] + finalArgs).joined(separator: " ").prefix(300))
        let freeBefore = Paths.freeGB(at: config.rootPath)

        // Probe git context quickly (only for actual builds, keep queries ultra-fast)
        let git: GitContext = isQuery ? GitContext() : Paths.gitContext(cwd: cwd)

        let child = EnvironmentBuilder.buildChildEnvironment(
            mode: mode,
            config: config,
            baseEnv: environment,
            purposeDir: dir,
            globalLockHeld: held.globalHeld,
            globalLockToken: held.globalToken,
            seatLockName: held.seatLockName,
            runId: nil,
            pooledGoCache: poolInjection.environment["GOCACHE"]
        )

        let runStartRecord = RunRecord(
            parentId: parentRunId,
            kind: runKind,
            project: created.project,
            purpose: created.purpose,
            label: lockLabel,
            signature: sig,
            argvSummary: argvSummary,
            cwd: cwd,
            agent: agent.agent,
            session: agent.session,
            pid: selfPid,
            pidStart: selfStart,
            gitHead: git.head,
            gitBranch: git.branch,
            gitDirty: git.dirty,
            warm: warm,
            startedAt: now,
            lockWaitMs: held.waitMs,
            freeGBBefore: freeBefore,
            envHash: child.envHash,
            poolsUsed: poolInjection.poolsUsed
        )
        let runId = ledger?.recordRunStart(runStartRecord)

        var childEnv = child.env
        if let runId { childEnv["EYEBUILD_RUN_ID"] = String(runId) }
        childEnv.merge(poolInjection.environment) { _, new in new }
        childEnv["XBB_JOBS"] = String(budget.jobs)
        if mode == .run {
            if let callerJobs = environment["XBB_JOBS"] { childEnv["XBB_JOBS"] = callerJobs }
            childEnv["CARGO_BUILD_JOBS"] = environment["CARGO_BUILD_JOBS"] ?? (budget.inject ? String(budget.jobs) : nil)
        }

        // Capture output only when piped (not TTY), not raw passthrough, and not a read-only query.
        let isTTY = (isatty(STDOUT_FILENO) == 1) || (isatty(STDERR_FILENO) == 1)
        let shouldCapture = !isTTY && !config.rawPassthrough && !isQuery
        let logDir = shouldCapture ? (dir as NSString).appendingPathComponent(".eyebuild-runs") : nil
        if let runId, let logDir {
            let expectedLog = (logDir as NSString).appendingPathComponent("\(runId).log")
            ledger?.updateRunLogPath(id: runId, logPath: expectedLog)
        }

        let dirty = git.head == nil || runId == nil
            ? nil : GitProbe(cwd: cwd, arguments: ["status", "--porcelain", "--untracked-files=no"])
        let result = try Supervisor.run(
            executable: executable,
            arguments: finalArgs,
            environment: childEnv,
            workingDirectory: nil,
            captureOutput: shouldCapture,
            logDirectory: logDir,
            runId: runId
        )

        Paths.touchMarker(in: dir)
        let finishedNow = Date().timeIntervalSince1970
        let freeAfter = isQuery ? freeBefore : Paths.freeGB(at: config.rootPath)

        if let runId {
            var summary = result.scanSummary
            if summary.fingerprintSet != nil || !summary.failures.isEmpty {
                // Ensure failures carry runId
                let boundFailures = summary.failures.map {
                    FailureRecord(runId: runId, fingerprint: $0.fingerprint, sample: $0.sample, count: $0.count)
                }
                summary = ScanSummary(
                    warnings: summary.warnings,
                    errors: summary.errors,
                    topWarningCodes: summary.topWarningCodes,
                    failures: boundFailures,
                    fingerprintSet: summary.fingerprintSet,
                    slowSteps: summary.slowSteps
                )
            }
            ledger?.recordRunFinish(
                id: runId,
                durationMs: result.durationMs,
                exitCode: result.exitCode,
                signal: result.terminatingSignal,
                summary: summary,
                freeGBAfter: freeAfter,
                logPath: result.logPath,
                git: GitContext(head: git.head, branch: git.branch, dirty: dirty?.finish().map { !$0.isEmpty })
            )
        }
        ledger?.upsertPurpose(PurposeRecord(
            project: created.project,
            purpose: created.purpose,
            path: dir,
            createdAt: now,
            lastUsed: finishedNow,
            source: cwd
        ))

        // Thrash hint (stderr only, non-zero exit only, opt-out via EYEBUILD_QUIET=1)
        if result.exitCode != 0, !config.quiet, let fpSet = result.scanSummary.fingerprintSet,
           let alert = ledger?.detectThrash(project: created.project, fingerprintSet: fpSet) {
            let shortSample = String(alert.sample.prefix(120))
            writeStderr("eyebuild: same failure \(alert.occurrences)x in \(alert.spanMinutes)m (fp \(fpSet.prefix(8))): \(shortSample) — inspect: eyebuild last \(purpose) --errors\n")
        }

        return result.exitCode
    }

    // MARK: - Explicit Lock Run

    /// A native CLI launched directly uses the same seat, lease, signal
    /// handling and log as an explicit lock. A validated child proceeds
    /// in place. Never trust a marker or an environment flag alone.
    public static func superviseNativeBuild(
        executable: String, arguments: [String], projectDirectory: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        cwd: String = FileManager.default.currentDirectoryPath
    ) throws -> Int32? {
        let config = EyebuildConfig(environment: environment)
        // A standalone checkout without a configured build root uses the
        // native output-directory locks and its local .xbb directory.
        guard config.explicitRoot || Paths.isVolumeMounted() else { return nil }
        let project = (try? Paths.resolveProjectName(override: nil, cwd: projectDirectory)) ?? "global"
        let seat = try LockManager.resolveSeat(config: config, cliSeatOverride: nil, project: project)
        if try LockManager.inheritsSeat(config: config, seat: seat, env: environment) { return nil }
        // If the owner vanished or the mapping changed, fail closed rather
        // than re-entering the supervisor while the parent is waiting for us.
        guard environment["XBB_NATIVE_SUPERVISOR"] != String(getppid()) else {
            throw EyebuildError.message("cannot validate inherited native build lock")
        }
        var env = environment
        env["XBB_NATIVE_SUPERVISOR"] = String(getpid())
        return try runExplicitLock(
            label: "xbb build \(project)", args: [executable] + arguments, projectOverride: project,
            seatOverride: seat ?? "global", config: config, environment: env, cwd: cwd, native: true)
    }

    private static func runExplicitLock(
        label: String,
        args: [String],
        projectOverride: String?,
        seatOverride: String?,
        config: EyebuildConfig,
        environment: [String: String],
        cwd: String,
        native: Bool = false
    ) throws -> Int32 {
        _ = try Paths.requireRoot(config)
        let project = (try? Paths.resolveProjectName(override: projectOverride, cwd: cwd)) ?? "global"
        let seat = try LockManager.resolveSeat(config: config, cliSeatOverride: seatOverride, project: project)
        let seatLockName = config.seatLockName(seat: seat)
        let ledger = Ledger.openBestEffort(config: config)
        let selfPid = getpid()
        let selfStart = ProcessInspect.processStartTime(pid: selfPid) ?? 0
        let now = Date().timeIntervalSince1970

        // Explicit `eyebuild lock` always takes its seat/global lock (ignoring EYEBUILD_NO_GLOBAL_LOCK, matching legacy contract)
        var lockConfigEnv = environment
        lockConfigEnv["EYEBUILD_NO_GLOBAL_LOCK"] = "0"
        let lockConfig = EyebuildConfig(environment: lockConfigEnv)

        defer { ledger?.removeLockEvents(pid: selfPid) }
        let held = try LockManager.acquire(
            config: lockConfig,
            takeGlobal: true,
            seat: seat,
            label: label,
            purposeContext: nil,
            extraLockPaths: [],
            // Match managed Swift and Xcode runs. An explicit lock still
            // waits for builds started outside the managed seats.
            waitForExternalBuilds: !native,
            env: environment,
            ledger: ledger,
            interruptible: true,
            onWaitStart: { lockPath, _ in
                ledger?.recordLockEvent(LockEventRecord(
                    lockName: (lockPath as NSString).lastPathComponent,
                    pid: selfPid,
                    pidStart: selfStart,
                    state: "waiting",
                    runId: nil,
                    label: label,
                    since: Date().timeIntervalSince1970
                ))
            },
            onAcquired: { _ in
                ledger?.recordLockEvent(LockEventRecord(
                    lockName: seatLockName,
                    pid: selfPid,
                    pidStart: selfStart,
                    state: "holding",
                    runId: nil,
                    label: label,
                    since: Date().timeIntervalSince1970
                ))
            }
        )
        let others = otherLeaseJobs(ledger, held: held, seat: seat)
        let request = BudgetRequest(environment: environment, otherLeaseJobs: others)
        let budget = Governor.decide(request, host: .live, admit: !native).budget
        ledger?.register(ManagedLease(pid: selfPid, pidStart: selfStart, seat: seat ?? "global",
                                      kind: .lock, jobs: budget.jobs,
                                      destination: nil))
        defer {
            ledger?.unregister(pid: selfPid, start: selfStart)
            held.release()
        }

        let agent = EnvironmentBuilder.detectAgentIdentity(from: environment)
        let parentRunId = environment["EYEBUILD_RUN_ID"].flatMap(Int64.init)
        let sig = BuildLogScanner.buildSignature(kind: .lock, args: args)
        let runId = ledger?.recordRunStart(RunRecord(
            parentId: parentRunId,
            kind: .lock,
            project: project,
            purpose: nil,
            label: label,
            signature: sig,
            argvSummary: String(args.joined(separator: " ").prefix(300)) + (held.externalTimeout ? " [external_wait_timeout]" : ""),
            cwd: cwd,
            agent: agent.agent,
            session: agent.session,
            pid: selfPid,
            pidStart: selfStart,
            warm: false,
            startedAt: now,
            lockWaitMs: held.waitMs,
            freeGBBefore: Paths.freeGB(at: config.rootPath)
        ))

        var (childEnv, _) = EnvironmentBuilder.buildChildEnvironment(
            mode: .lock,
            config: config,
            baseEnv: environment,
            purposeDir: nil,
            globalLockHeld: held.globalHeld,
            globalLockToken: held.globalToken,
            seatLockName: held.seatLockName,
            runId: runId,
            pooledGoCache: nil
        )
        if native {
            // LiveGovernor reads pressure and power events throughout this
            // build. Do not freeze transient throttling at admission.
            childEnv["XBB_JOBS"] = environment["XBB_JOBS"]
            if others.contains(where: { $0 > 0 }), GovernorSettings(environment: environment).enabled {
                let share = Budget.availableJobs(cap: budget.cap, otherLeaseJobs: others)
                let limit = environment["XBB_JOBS"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
                childEnv["XBB_JOBS"] = String(min(limit ?? share, share))
            }
        } else {
            childEnv["XBB_JOBS"] = environment["XBB_JOBS"] ?? String(budget.jobs)
        }

        let isTTY = (isatty(STDOUT_FILENO) == 1) || (isatty(STDERR_FILENO) == 1)
        let shouldCapture = !isTTY && !config.rawPassthrough
        let logDir = shouldCapture ? (config.stateDir as NSString).appendingPathComponent("logs") : nil
        if let runId, let logDir {
            let expectedLog = (logDir as NSString).appendingPathComponent("\(runId).log")
            ledger?.updateRunLogPath(id: runId, logPath: expectedLog)
        }

        let result = try Supervisor.run(
            executable: args[0],
            arguments: Array(args.dropFirst()),
            environment: childEnv,
            workingDirectory: nil,
            captureOutput: shouldCapture,
            logDirectory: logDir,
            runId: runId
        )

        if let runId {
            ledger?.recordRunFinish(
                id: runId,
                durationMs: result.durationMs,
                exitCode: result.exitCode,
                signal: result.terminatingSignal,
                summary: result.scanSummary,
                freeGBAfter: Paths.freeGB(at: config.rootPath),
                logPath: result.logPath,
                git: nil
            )
        }
        return result.exitCode
    }

    // MARK: - Xcodebuild Arg Injection

    public static func buildXcodebuildArguments(
        dir: String,
        rawArgs: [String],
        poolInjection: CacheInjection,
        isQuery: Bool
    ) -> [String] {
        var extraFlags: [String] = []
        if !rawArgs.contains("-derivedDataPath") {
            extraFlags += ["-derivedDataPath", (dir as NSString).appendingPathComponent("DerivedData")]
        }
        extraFlags += poolInjection.xcodeFlags

        if !isQuery && !rawArgs.contains("-resultBundlePath") {
            let isTest = rawArgs.contains("test") || rawArgs.contains("test-without-building")
            if isTest {
                let df = DateFormatter()
                df.locale = Locale(identifier: "en_US_POSIX")
                df.dateFormat = "yyyyMMdd-HHmmss"
                var bundle = (dir as NSString).appendingPathComponent("Results-\(df.string(from: Date())).xcresult")
                if FileManager.default.fileExists(atPath: bundle) {
                    bundle = (dir as NSString).appendingPathComponent("Results-\(df.string(from: Date()))-\(getpid()).xcresult")
                }
                extraFlags += ["-resultBundlePath", bundle]
            }
        }

        var settings: [String] = []
        func hasSetting(_ key: String) -> Bool {
            rawArgs.contains { $0.hasPrefix("\(key)=") }
        }
        if !hasSetting("SYMROOT") {
            settings.append("SYMROOT=\(dir)/DerivedData/Build/Products")
        }
        if !hasSetting("OBJROOT") {
            settings.append("OBJROOT=\(dir)/DerivedData/Build/Intermediates.noindex")
        }
        if !hasSetting("DSTROOT") {
            settings.append("DSTROOT=\(dir)/dst")
        }
        if !hasSetting("SHARED_PRECOMPS_DIR") {
            settings.append("SHARED_PRECOMPS_DIR=\(dir)/DerivedData/Build/Intermediates.noindex/PrecompiledHeaders")
        }
        settings += poolInjection.xcodeSettings

        return extraFlags + rawArgs + settings
    }

    // MARK: - Status Report

    private static func buildStatusReport(config: EyebuildConfig) -> BuildStatusReport {
        let mounted = config.explicitRoot || Paths.isVolumeMounted()
        let free = mounted ? Paths.freeGB(at: config.rootPath) : nil
        let (held, owner) = mounted ? LockManager.isGlobalLockHeld(config: config) : (false, nil)
        let ledger = mounted ? Ledger.openBestEffort(config: config) : nil
        let now = Date().timeIntervalSince1970

        var lockAge: Int?
        var lastOutputAge: Int?
        if held, let owner {
            if let startUs = ProcessInspect.processStartTime(pid: owner.pid) {
                let startSec = Double(startUs) / 1_000_000.0
                lockAge = max(0, Int(now - startSec))
            }
            // The .log link stays in place between rotations. Follow it to the active segment.
            var st = stat()
            if let activeRun = ledger?.recentRuns(project: nil, purpose: nil, limit: 5).first(where: { $0.pid == owner.pid }),
               let logPath = activeRun.logPath,
               stat(logPath, &st) == 0 {
                let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
                lastOutputAge = max(0, Int(now - mtime))
            }
        }

        let events = ledger?.activeLockEvents(lockName: "global-build.lock") { pid, start in
            ProcessInspect.isProcessAlive(pid: pid, expectedStartTime: start > 0 ? start : nil)
        } ?? []
        let waiters = events.filter { $0.state == "waiting" }
        let seats = mounted ? buildSeatReports(config: config, ledger: ledger, now: now) : []
        var managedRoots = mounted ? LockManager.activeManagedSeatHolderPIDs(config: config) : []
        for ev in events where ev.state == "holding" { managedRoots.append(ev.pid) }
        let leases = ledger?.liveLeases() ?? []
        managedRoots += leases.map(\.pid)
        let externals = ExternalBuilds.snapshot(excluding: managedRoots).processes
        let lastClean = ledger?.getMeta("last_clean_at").flatMap(Double.init)
        let loaded = HostStatus.isLaunchAgentLoaded()
        let thrash = ledger?.recentThrashAlerts() ?? []

        var report = BuildStatusReport(
            root: config.rootPath,
            volumeMounted: mounted,
            freeGB: free,
            lockState: held ? "held" : "free",
            lockHolder: owner,
            lockAgeSeconds: lockAge,
            lastOutputAgeSeconds: lastOutputAge,
            waiters: waiters,
            externalBuilds: externals,
            lastCleanAt: lastClean,
            launchAgentLoaded: loaded,
            thrashAlerts: thrash,
            seats: seats
        )
        report.sessions = leases.filter { $0.kind == .session }
        return report
    }

    private static func buildSeatReports(config: EyebuildConfig, ledger: Ledger?, now: Double) -> [SeatStatusReport] {
        let seatConfig = LockManager.readSeatConfig(config: config)
        var projectsBySeat: [String: [String]] = [:]
        for (proj, seat) in seatConfig.projects {
            projectsBySeat[seat, default: []].append(proj)
        }
        return LockManager.knownSeatNames(config: config).map { seat in
            let (held, owner) = LockManager.isSeatLockHeld(config: config, seat: seat)
            var age: Int?
            if held, let owner, let startUs = ProcessInspect.processStartTime(pid: owner.pid) {
                age = max(0, Int(now - Double(startUs) / 1_000_000.0))
            }
            let lockName = config.seatLockName(seat: seat)
            let seatEvents = ledger?.activeLockEvents(lockName: lockName) { pid, start in
                ProcessInspect.isProcessAlive(pid: pid, expectedStartTime: start > 0 ? start : nil)
            } ?? []
            return SeatStatusReport(
                name: seat,
                projects: (projectsBySeat[seat] ?? []).sorted(),
                lockState: held ? "held" : "free",
                lockHolder: owner,
                lockAgeSeconds: age,
                waiters: seatEvents.filter { $0.state == "waiting" }
            )
        }
    }
    private static func writeStdout(_ s: String) {
        if let data = s.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
        }
    }

    private static func writeStderr(_ s: String) {
        if let data = s.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}

private enum HostStatus {
    private static var domain: String { "gui/\(getuid())" }

    private static func launchctl(_ args: [String]) -> Bool {
        guard ProcessInfo.processInfo.environment["EYEBUILD_DOCTOR_SKIP_LAUNCHCTL"] != "1" else { return false }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return false }
        proc.waitUntilExit()
        return proc.terminationStatus == 0
    }

    public static func isLaunchAgentLoaded(label: String = "com.oozoofrog.eyebuild.clean") -> Bool {
        launchctl(["print", domain + "/" + label])
    }
    public static func formatStatus(_ r: BuildStatusReport, json: Bool) -> String {
        if json { return CompactJSON.encode(r) }
        func age(_ seconds: Int?) -> String { seconds.map { "\($0)s" } ?? "?" }
        let holder = r.lockHolder.map { " pid=\($0.pid) \($0.label)" } ?? ""
        let clean = r.lastCleanAt.map { Paths.formatListDate(Date(timeIntervalSince1970: $0)) } ?? "unknown"
        let waits = r.waiters.prefix(3).map { "\($0.pid) \($0.label)" }.joined(separator: ", ")
        let external = r.externalBuilds.prefix(3).map { "\($0.pid) \($0.name)" }.joined(separator: ", ")
        var lines = [
            "build lock: \(r.lockState)\(holder) age=\(age(r.lockAgeSeconds)) last-output=\(age(r.lastOutputAgeSeconds))",
            "waiters (\(r.waiters.count)): \(waits)",
            "external builds (\(r.externalBuilds.count)): \(external)",
            "volume: \(r.root) \(r.volumeMounted ? "mounted" : "unmounted") \(r.freeGB.map(String.init) ?? "?")GB free",
            "last clean: \(clean)  LaunchAgent: \(r.launchAgentLoaded ? "loaded" : "unloaded")",
            "thrash alerts: \(r.thrashAlerts.count)"
        ]
        lines += r.seats.map { seat in
            let proj = seat.projects.isEmpty ? "unassigned" : seat.projects.joined(separator: ", ")
            let seatHolder = seat.lockHolder.map { " pid=\($0.pid) \($0.label) age=\(age(seat.lockAgeSeconds))" } ?? ""
            return "seat \(seat.name) (\(proj)): \(seat.lockState)\(seatHolder) waiters=\(seat.waiters.count)"
        }
        lines += r.thrashAlerts.prefix(6).map {
            "\($0.project) \($0.occurrences)× in \($0.spanMinutes)m fp=\($0.fingerprintSet) \($0.sample.prefix(120))"
        }
        return lines.map { $0.split(whereSeparator: \.isNewline).joined(separator: " ") }.joined(separator: "\n")
    }
}

private enum BackgroundClean {
    private static var fm: FileManager { .default }
    private static func checkVolume(_ config: EyebuildConfig) throws {
        if !config.explicitRoot && !Paths.isVolumeMounted() {
            throw EyebuildError.volumeNotMounted(EyebuildConfig.defaultVolume)
        }
    }
    public static func maybeTriggerBackgroundClean(config: EyebuildConfig, executablePath: String,
                                                   ledger: Ledger?, now: Date = Date()) {
        if let last = ledger?.getMeta("last_clean_at").flatMap(Double.init),
           now.timeIntervalSince1970 - last < 21600,
           let free = Paths.freeGB(at: config.rootPath), free >= config.minFreeGB / 4 { return }
        guard (try? checkVolume(config)) != nil, !Paths.isSymlink(config.locksDir), !Paths.isSymlink(config.stateDir),
              (try? fm.createDirectory(atPath: config.locksDir, withIntermediateDirectories: true)) != nil,
              (try? fm.createDirectory(atPath: config.stateDir, withIntermediateDirectories: true)) != nil else { return }
        let fd = open(config.cleanLockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
        // Ensure source fd != 3 so posix_spawn_file_actions_adddup2(src, 3) always clears FD_CLOEXEC.
        var spawnSourceFd = fd
        var dupedFd: Int32 = -1
        if fd == 3 {
            dupedFd = fcntl(fd, F_DUPFD_CLOEXEC, 4)
            guard dupedFd >= 0 else { return }
            spawnSourceFd = dupedFd
        }
        defer { if dupedFd >= 0 { close(dupedFd) } }
        // Inherit the locked descriptor for the child's entire lifetime, even
        // when the foreground CLI exits immediately after spawning it.
        var actions: posix_spawn_file_actions_t?
        var attr: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attr) == 0 else { return }
        defer { posix_spawnattr_destroy(&attr) }
        guard posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawn_file_actions_adddup2(&actions, spawnSourceFd, 3) == 0,
              posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, 1, config.cleanLogPath, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0o600) == 0,
              posix_spawn_file_actions_adddup2(&actions, 1, 2) == 0 else { return }
        var env = ProcessInfo.processInfo.environment
        env["EYEBUILD_ROOT"] = config.explicitRoot ? config.rootPath : nil
        var argv = [executablePath, "clean", "--background"].map { strdup($0) } + [nil]
        var envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        if posix_spawn(&pid, executablePath, &actions, &attr, &argv, &envp) == 0 {
            let child = pid
            DispatchQueue.global(qos: .utility).async {
                while waitpid(child, nil, 0) == -1 && errno == EINTR {}
            }
        }
    }
}

/// Whether build products from an earlier run already exist, i.e. this run is incremental.
func detectWarm(mode: RunKind, purposeDir: String) -> Bool {
    func nonEmptyDirectory(_ relative: String) -> Bool {
        let path = (purposeDir as NSString).appendingPathComponent(relative)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return false }
        return !((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).isEmpty
    }
    switch mode {
    case .swift:
        return nonEmptyDirectory("swiftpm/arm64-apple-macosx") || nonEmptyDirectory("swiftpm/x86_64-apple-macosx")
    case .xcodebuild:
        return nonEmptyDirectory("DerivedData/Build")
    case .run:
        return nonEmptyDirectory("cargo-target")
    case .lock, .query, .session:
        return false
    }
}
