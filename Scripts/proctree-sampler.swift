// Standalone process-tree memory & CPU sampler for xbb/eyebuild host benchmarks.
// Compile with: swiftc -O Scripts/proctree-sampler.swift -o <out>/proctree-sampler
// Platform: macOS 14+, zero external dependencies, no `import Synchronization`.

import Darwin
import Foundation

// MARK: - Mach timebase conversion

struct TimebaseInfo: Codable {
    let numer: UInt32
    let denom: UInt32
    let nsPerTick: Double

    static func current() throws -> TimebaseInfo {
        var info = mach_timebase_info_data_t(numer: 0, denom: 0)
        let kr = mach_timebase_info(&info)
        guard kr == KERN_SUCCESS, info.numer > 0, info.denom > 0 else {
            throw NSError(domain: "proctree-sampler", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "mach_timebase_info failed (kr=\(kr), numer=\(info.numer), denom=\(info.denom))",
            ])
        }
        return TimebaseInfo(numer: info.numer, denom: info.denom, nsPerTick: Double(info.numer) / Double(info.denom))
    }

    func ticksToSeconds(_ ticks: UInt64) -> Double {
        (Double(ticks) * Double(numer) / Double(denom)) / 1_000_000_000.0
    }
}

// MARK: - Process tree inspection & rusage

struct ProcKey: Hashable {
    let pid: pid_t
    let startAbstime: UInt64
}

struct ProcEntry {
    let pid: pid_t
    let ppid: pid_t
    let startUs: Int64
    let comm: String
}

struct SeenProcess {
    let key: ProcKey
    var comm: String
    var userCpuSeconds: Double
    var systemCpuSeconds: Double
    var peakPhysFootprintBytes: UInt64
    var lifetimeMaxFootprintBytes: UInt64
}

struct LargestProcessReport: Codable {
    let pid: Int32
    let comm: String
    let peakFootprintBytes: UInt64
    let peakFootprintMB: Double
    let lifetimeMaxFootprintBytes: UInt64
    let lifetimeMaxFootprintMB: Double
}

struct SampleReport: Codable {
    let command: [String]
    let rootPid: Int32
    let exitCode: Int32
    let signal: Int32?
    let timedOut: Bool
    let interrupted: Bool
    let spawnStartMonotonicS: Double
    let exitObservedMonotonicS: Double
    let wrapperWallSeconds: Double
    let wallSeconds: Double
    let intervalMs: Int
    let sampleCount: Int
    let observedProcessCount: Int
    let missedReadCount: Int
    let machTimebase: TimebaseInfo
    let samplerUserCpuSeconds: Double
    let samplerSystemCpuSeconds: Double
    let samplerTotalCpuSeconds: Double
    let wrapperUserCpuSeconds: Double
    let wrapperSystemCpuSeconds: Double
    let wrapperTotalCpuSeconds: Double
    let wait4UserCpuSeconds: Double
    let wait4SystemCpuSeconds: Double
    let wait4TotalCpuSeconds: Double
    let cpuCrossCheckRelDiff: Double
    let cpuCrossCheckWithin10Pct: Bool
    let treePeakFootprintBytes: UInt64
    let treePeakFootprintMB: Double
    let largestProcess: LargestProcessReport?
    let wrapperPeakFootprintBytes: UInt64
    let wrapperPeakFootprintMB: Double
    let wrapperLifetimeMaxFootprintBytes: UInt64
    let wrapperLifetimeMaxFootprintMB: Double
    let wait4MaxRssBytes: UInt64
    let maxVmPressureLevel: Int32
}

private func saturatingAdd(_ a: UInt64, _ b: UInt64) -> UInt64 {
    let (sum, overflow) = a.addingReportingOverflow(b)
    return overflow ? UInt64.max : sum
}

private func snapshotUserProcesses() -> [pid_t: ProcEntry] {
    var query: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: getuid())]
    let count = UInt32(query.count)
    var size = 0
    guard sysctl(&query, count, nil, &size, nil, 0) == 0, size > 0 else { return [:] }
    let stride = MemoryLayout<kinfo_proc>.stride
    var rows = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 64)
    size = rows.count * stride
    let status = rows.withUnsafeMutableBytes { buf in
        sysctl(&query, count, buf.baseAddress, &size, nil, 0)
    }
    guard status == 0 else { return [:] }
    let actualCount = size / stride
    var result: [pid_t: ProcEntry] = [:]
    result.reserveCapacity(actualCount)
    for row in rows.prefix(actualCount) {
        let pid = row.kp_proc.p_pid
        let ppid = row.kp_eproc.e_ppid
        let startUs = Int64(row.kp_proc.p_starttime.tv_sec) * 1_000_000 + Int64(row.kp_proc.p_starttime.tv_usec)
        let comm = withUnsafeBytes(of: row.kp_proc.p_comm) { raw -> String in
            let prefix = raw.prefix { $0 != 0 }
            return String(decoding: prefix, as: UTF8.self)
        }
        result[pid] = ProcEntry(pid: pid, ppid: ppid, startUs: startUs, comm: comm)
    }
    return result
}

private func readBsdStartUs(_ pid: pid_t) -> (ppid: pid_t, startUs: Int64)? {
    var bsd = proc_bsdinfo()
    let expected = Int32(MemoryLayout<proc_bsdinfo>.size)
    let rc = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, expected)
    guard rc == expected else { return nil }
    let startUs = Int64(bsd.pbi_start_tvsec) * 1_000_000 + Int64(bsd.pbi_start_tvusec)
    return (pid_t(bsd.pbi_ppid), startUs)
}

private func readPidRusage(_ pid: pid_t) -> rusage_info_v4? {
    var info = rusage_info_v4()
    let rc: Int32 = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
            proc_pid_rusage(pid, RUSAGE_INFO_V4, rebound)
        }
    }
    return rc == 0 ? info : nil
}

private func readVmPressureLevel() -> Int32 {
    var level: Int32 = 0
    var size = MemoryLayout<Int32>.size
    if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 {
        return level
    }
    return 0
}

private func monotonicSeconds() -> Double {
    var ts = timespec()
    clock_gettime(CLOCK_MONOTONIC_RAW, &ts)
    return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000.0
}

private func toMB(_ bytes: UInt64) -> Double {
    Double(bytes) / (1024.0 * 1024.0)
}

private func timevalToSeconds(_ tv: timeval) -> Double {
    Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000.0
}

private func terminateProcessTree(rootPid: pid_t, sig: Int32) {
    let table = snapshotUserProcesses()
    var children: [pid_t: [pid_t]] = [:]
    for entry in table.values {
        children[entry.ppid, default: []].append(entry.pid)
    }
    var queue: [pid_t] = [rootPid]
    var visited: Set<pid_t> = [rootPid]
    var idx = 0
    while idx < queue.count {
        let cur = queue[idx]
        idx += 1
        if let kids = children[cur] {
            for kid in kids where visited.insert(kid).inserted {
                queue.append(kid)
            }
        }
    }
    for pid in queue.reversed() {
        _ = kill(pid, sig)
    }
}

// MARK: - Signal Cancellation State

private nonisolated(unsafe) var gReceivedSignal: sig_atomic_t = 0

private func signalHandler(_ sig: Int32) {
    gReceivedSignal = sig
}

// MARK: - Spawning & Sampling

struct RunOptions {
    var intervalMs: Int = 100
    var timeoutSeconds: Double? = nil
    var outputPath: String? = nil
    var stdoutPath: String? = nil
    var stderrPath: String? = nil
    var cwdPath: String? = nil
    var command: [String] = []
}

private func resolveExecutable(_ cmd: String) -> String? {
    if cmd.contains("/") {
        return access(cmd, X_OK) == 0 ? cmd : nil
    }
    let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
    for dir in pathEnv.split(separator: ":") {
        let candidate = (String(dir) as NSString).appendingPathComponent(cmd)
        if access(candidate, X_OK) == 0 {
            return candidate
        }
    }
    return nil
}

private func runAndSample(_ opts: RunOptions) throws -> SampleReport {
    guard opts.intervalMs >= 1 && opts.intervalMs <= 60_000 else {
        throw NSError(domain: "proctree-sampler", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "interval-ms must be in 1...60000 (got \(opts.intervalMs))",
        ])
    }
    guard let first = opts.command.first, let execPath = resolveExecutable(first) else {
        throw NSError(domain: "proctree-sampler", code: 127, userInfo: [
            NSLocalizedDescriptionKey: "Executable not found: \(opts.command.first ?? "")",
        ])
    }

    let timebase = try TimebaseInfo.current()
    gReceivedSignal = 0
    signal(SIGINT, signalHandler)
    signal(SIGTERM, signalHandler)

    var fileActions: posix_spawn_file_actions_t? = nil
    posix_spawn_file_actions_init(&fileActions)
    defer { posix_spawn_file_actions_destroy(&fileActions) }

    if let outPath = opts.stdoutPath {
        posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, outPath, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    }
    if let errPath = opts.stderrPath {
        if let outPath = opts.stdoutPath, errPath == outPath {
            posix_spawn_file_actions_adddup2(&fileActions, STDOUT_FILENO, STDERR_FILENO)
        } else {
            posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, errPath, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        }
    }

    let originalCwd = FileManager.default.currentDirectoryPath
    if let cwd = opts.cwdPath {
        guard FileManager.default.changeCurrentDirectoryPath(cwd) else {
            throw NSError(domain: "proctree-sampler", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to chdir to \(cwd)",
            ])
        }
    }

    let cArgs = opts.command.map { strdup($0) } + [nil]
    defer { for p in cArgs where p != nil { free(p) } }

    var childPid: pid_t = 0
    let spawnStartMonotonic = monotonicSeconds()
    let spawnRc = posix_spawn(&childPid, execPath, &fileActions, nil, cArgs, environ)

    if opts.cwdPath != nil {
        _ = FileManager.default.changeCurrentDirectoryPath(originalCwd)
    }

    guard spawnRc == 0 else {
        throw NSError(domain: "proctree-sampler", code: Int(spawnRc), userInfo: [
            NSLocalizedDescriptionKey: "posix_spawn failed for \(execPath): \(String(cString: strerror(spawnRc)))",
        ])
    }

    // Background thread waits via waitid(WEXITED | WNOWAIT) so the exited wrapper
    // remains a waitable zombie for one final proc_pid_rusage capture before wait4 reaps it.
    let exitedSem = DispatchSemaphore(value: 0)
    let waitStateLock = NSLock()
    var waitidErrno: Int32 = 0
    var waitidObservedAt: Double = 0
    var waitidDone = false

    let waitQueue = DispatchQueue(label: "proctree-sampler.wait")
    waitQueue.async {
        var sigInfo = siginfo_t()
        var recordedErr: Int32 = 0
        while true {
            errno = 0
            let rc = waitid(P_PID, id_t(childPid), &sigInfo, WEXITED | WNOWAIT)
            if rc == 0 {
                break
            }
            if errno == EINTR {
                continue
            }
            recordedErr = errno
            break
        }
        let observed = monotonicSeconds()
        waitStateLock.lock()
        waitidErrno = recordedErr
        waitidObservedAt = observed
        waitidDone = true
        waitStateLock.unlock()
        exitedSem.signal()
    }

    var seen: [ProcKey: SeenProcess] = [:]
    var rootKey: ProcKey? = nil
    var treePeakBytes: UInt64 = 0
    var wrapperPeakBytes: UInt64 = 0
    var wrapperLifetimeMaxBytes: UInt64 = 0
    var wrapperUserCpu = 0.0
    var wrapperSystemCpu = 0.0
    var maxPressure = readVmPressureLevel()
    var sampleCount = 0
    var missedReadCount = 0

    func updateRootMetrics(info: rusage_info_v4, comm: String) {
        let userSec = timebase.ticksToSeconds(info.ri_user_time)
        let sysSec = timebase.ticksToSeconds(info.ri_system_time)
        let phys = info.ri_phys_footprint
        let lmax = info.ri_lifetime_max_phys_footprint
        let key = ProcKey(pid: childPid, startAbstime: info.ri_proc_start_abstime)
        rootKey = key
        wrapperPeakBytes = max(wrapperPeakBytes, phys)
        wrapperLifetimeMaxBytes = max(wrapperLifetimeMaxBytes, lmax)
        wrapperUserCpu = max(wrapperUserCpu, userSec)
        wrapperSystemCpu = max(wrapperSystemCpu, sysSec)
        if var existing = seen[key] {
            existing.comm = comm
            existing.userCpuSeconds = max(existing.userCpuSeconds, userSec)
            existing.systemCpuSeconds = max(existing.systemCpuSeconds, sysSec)
            existing.peakPhysFootprintBytes = max(existing.peakPhysFootprintBytes, phys)
            existing.lifetimeMaxFootprintBytes = max(existing.lifetimeMaxFootprintBytes, lmax)
            seen[key] = existing
        } else {
            seen[key] = SeenProcess(
                key: key,
                comm: comm,
                userCpuSeconds: userSec,
                systemCpuSeconds: sysSec,
                peakPhysFootprintBytes: phys,
                lifetimeMaxFootprintBytes: lmax
            )
        }
    }

    func takeSample() {
        let table = snapshotUserProcesses()
        guard let rootEntry = table[childPid] else {
            // Root transitioning or already zombie; capture root directly including CPU & pressure.
            if let info = readPidRusage(childPid) {
                sampleCount += 1
                updateRootMetrics(info: info, comm: seen[rootKey ?? ProcKey(pid: childPid, startAbstime: info.ri_proc_start_abstime)]?.comm ?? "wrapper")
                treePeakBytes = max(treePeakBytes, info.ri_phys_footprint)
                let p = readVmPressureLevel()
                if p > maxPressure { maxPressure = p }
            } else {
                missedReadCount += 1
            }
            return
        }

        var children: [pid_t: [pid_t]] = [:]
        for entry in table.values {
            children[entry.ppid, default: []].append(entry.pid)
        }

        var queue: [pid_t] = [childPid]
        var visited: Set<pid_t> = [childPid]
        var idx = 0
        while idx < queue.count {
            let cur = queue[idx]
            idx += 1
            if let kids = children[cur] {
                for kid in kids where visited.insert(kid).inserted {
                    queue.append(kid)
                }
            }
        }

        var tickFootprint: UInt64 = 0
        for pid in queue {
            guard let entry = table[pid], let info = readPidRusage(pid) else {
                missedReadCount += 1
                continue
            }
            // Verify PID identity after rusage read to avoid attributing a recycled PID.
            if pid != childPid {
                if let post = readBsdStartUs(pid) {
                    if post.startUs != entry.startUs || post.ppid != entry.ppid {
                        missedReadCount += 1
                        continue
                    }
                }
            }
            // Use ri_proc_start_abstime from the same atomic kernel rusage record.
            let key = ProcKey(pid: entry.pid, startAbstime: info.ri_proc_start_abstime)
            let userSec = timebase.ticksToSeconds(info.ri_user_time)
            let sysSec = timebase.ticksToSeconds(info.ri_system_time)
            let phys = info.ri_phys_footprint
            let lmax = info.ri_lifetime_max_phys_footprint

            if var existing = seen[key] {
                existing.comm = entry.comm
                existing.userCpuSeconds = max(existing.userCpuSeconds, userSec)
                existing.systemCpuSeconds = max(existing.systemCpuSeconds, sysSec)
                existing.peakPhysFootprintBytes = max(existing.peakPhysFootprintBytes, phys)
                existing.lifetimeMaxFootprintBytes = max(existing.lifetimeMaxFootprintBytes, lmax)
                seen[key] = existing
            } else {
                seen[key] = SeenProcess(
                    key: key,
                    comm: entry.comm,
                    userCpuSeconds: userSec,
                    systemCpuSeconds: sysSec,
                    peakPhysFootprintBytes: phys,
                    lifetimeMaxFootprintBytes: lmax
                )
            }

            tickFootprint = saturatingAdd(tickFootprint, phys)
            if pid == childPid {
                rootKey = key
                wrapperPeakBytes = max(wrapperPeakBytes, phys)
                wrapperLifetimeMaxBytes = max(wrapperLifetimeMaxBytes, lmax)
                wrapperUserCpu = max(wrapperUserCpu, userSec)
                wrapperSystemCpu = max(wrapperSystemCpu, sysSec)
            }
        }

        if tickFootprint > treePeakBytes {
            treePeakBytes = tickFootprint
        }
        let pressure = readVmPressureLevel()
        if pressure > maxPressure {
            maxPressure = pressure
        }
        sampleCount += 1
        _ = rootEntry
    }

    let intervalNs = opts.intervalMs * 1_000_000
    var timedOut = false
    var interrupted = false
    var sentTermAt: Double? = nil
    var sentKill = false

    while true {
        takeSample()
        let waited = exitedSem.wait(timeout: .now() + .nanoseconds(intervalNs))
        if waited == .success {
            takeSample()
            break
        }
        let now = monotonicSeconds()
        if gReceivedSignal != 0 && !interrupted {
            interrupted = true
            terminateProcessTree(rootPid: childPid, sig: SIGTERM)
            sentTermAt = now
        } else if let limit = opts.timeoutSeconds, (now - spawnStartMonotonic) >= limit, !timedOut {
            timedOut = true
            terminateProcessTree(rootPid: childPid, sig: SIGTERM)
            sentTermAt = now
        }
        if let termAt = sentTermAt, !sentKill, (now - termAt) >= 3.0 {
            sentKill = true
            terminateProcessTree(rootPid: childPid, sig: SIGKILL)
        }
    }

    waitStateLock.lock()
    let recordedWaitidErr = waitidErrno
    let observedExitMonotonic = waitidDone ? waitidObservedAt : monotonicSeconds()
    waitStateLock.unlock()

    var status: Int32 = 0
    var ru = rusage()
    var wpid: pid_t = -1
    var wait4Err: Int32 = 0
    while true {
        errno = 0
        wpid = wait4(childPid, &status, 0, &ru)
        if wpid == childPid {
            break
        }
        if wpid < 0 && errno == EINTR {
            continue
        }
        wait4Err = errno
        break
    }
    let wallSeconds = monotonicSeconds() - spawnStartMonotonic

    guard recordedWaitidErr == 0 else {
        throw NSError(domain: "proctree-sampler", code: Int(recordedWaitidErr), userInfo: [
            NSLocalizedDescriptionKey: "waitid failed for pid \(childPid): \(String(cString: strerror(recordedWaitidErr)))",
        ])
    }
    guard wpid == childPid else {
        throw NSError(domain: "proctree-sampler", code: Int(wait4Err == 0 ? ECHILD : wait4Err), userInfo: [
            NSLocalizedDescriptionKey: "wait4 failed for pid \(childPid) (got \(wpid), errno=\(wait4Err): \(String(cString: strerror(wait4Err))))",
        ])
    }

    let exitCode: Int32
    let termSignal: Int32?
    let low7 = status & 0x7f
    if low7 == 0 {
        exitCode = (status >> 8) & 0xff
        termSignal = nil
    } else if low7 != 0x7f {
        termSignal = low7
        exitCode = 128 + low7
    } else {
        throw NSError(domain: "proctree-sampler", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Unexpected stopped wait status \(status) for pid \(childPid)",
        ])
    }

    let wrapperWallSeconds = max(0.0, observedExitMonotonic - spawnStartMonotonic)
    let samplerUser = seen.values.reduce(0.0) { $0 + $1.userCpuSeconds }
    let samplerSys = seen.values.reduce(0.0) { $0 + $1.systemCpuSeconds }
    let samplerTotal = samplerUser + samplerSys
    let wrapperTotalCpu = wrapperUserCpu + wrapperSystemCpu

    let wait4User = timevalToSeconds(ru.ru_utime)
    let wait4Sys = timevalToSeconds(ru.ru_stime)
    let wait4Total = wait4User + wait4Sys

    let denom = max(samplerTotal, wait4Total)
    let relDiff = denom > 1e-9 ? abs(samplerTotal - wait4Total) / denom : 0.0
    let within10 = (samplerTotal < 0.05 && wait4Total < 0.05) || relDiff <= 0.10

    var largest: LargestProcessReport? = nil
    for proc in seen.values {
        let best = max(proc.peakPhysFootprintBytes, proc.lifetimeMaxFootprintBytes)
        if largest == nil || best > max(largest!.peakFootprintBytes, largest!.lifetimeMaxFootprintBytes) {
            largest = LargestProcessReport(
                pid: proc.key.pid,
                comm: proc.comm,
                peakFootprintBytes: proc.peakPhysFootprintBytes,
                peakFootprintMB: toMB(proc.peakPhysFootprintBytes),
                lifetimeMaxFootprintBytes: proc.lifetimeMaxFootprintBytes,
                lifetimeMaxFootprintMB: toMB(proc.lifetimeMaxFootprintBytes)
            )
        }
    }

    return SampleReport(
        command: opts.command,
        rootPid: childPid,
        exitCode: exitCode,
        signal: termSignal,
        timedOut: timedOut,
        interrupted: interrupted,
        spawnStartMonotonicS: spawnStartMonotonic,
        exitObservedMonotonicS: observedExitMonotonic,
        wrapperWallSeconds: wrapperWallSeconds,
        wallSeconds: wallSeconds,
        intervalMs: opts.intervalMs,
        sampleCount: sampleCount,
        observedProcessCount: seen.count,
        missedReadCount: missedReadCount,
        machTimebase: timebase,
        samplerUserCpuSeconds: samplerUser,
        samplerSystemCpuSeconds: samplerSys,
        samplerTotalCpuSeconds: samplerTotal,
        wrapperUserCpuSeconds: wrapperUserCpu,
        wrapperSystemCpuSeconds: wrapperSystemCpu,
        wrapperTotalCpuSeconds: wrapperTotalCpu,
        wait4UserCpuSeconds: wait4User,
        wait4SystemCpuSeconds: wait4Sys,
        wait4TotalCpuSeconds: wait4Total,
        cpuCrossCheckRelDiff: relDiff,
        cpuCrossCheckWithin10Pct: within10,
        treePeakFootprintBytes: treePeakBytes,
        treePeakFootprintMB: toMB(treePeakBytes),
        largestProcess: largest,
        wrapperPeakFootprintBytes: wrapperPeakBytes,
        wrapperPeakFootprintMB: toMB(wrapperPeakBytes),
        wrapperLifetimeMaxFootprintBytes: wrapperLifetimeMaxBytes,
        wrapperLifetimeMaxFootprintMB: toMB(wrapperLifetimeMaxBytes),
        wait4MaxRssBytes: UInt64(max(0, ru.ru_maxrss)),
        maxVmPressureLevel: maxPressure
    )
}

// MARK: - Synthetic Self-Test Helpers

private func burnCpuSeconds(_ targetSeconds: Double) -> Double {
    func selfCpu() -> Double {
        var r = rusage()
        getrusage(RUSAGE_SELF, &r)
        return timevalToSeconds(r.ru_utime) + timevalToSeconds(r.ru_stime)
    }
    let start = selfCpu()
    var acc: UInt64 = 0x9e3779b97f4a7c15
    while (selfCpu() - start) < targetSeconds {
        for _ in 0..<200_000 {
            acc = acc &* 6364136223846793005 &+ 1442695040888963407
            acc ^= acc >> 33
        }
    }
    if acc == 0xdeadbeefcafebabe {
        fputs("", stderr)
    }
    return selfCpu() - start
}

private func allocateAndHoldUncompressible(megabytes: Int, holdMs: Int) {
    let byteCount = megabytes * 1024 * 1024
    guard byteCount > 0 else { return }
    let ptr = mmap(nil, byteCount, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
    guard ptr != MAP_FAILED, let base = ptr else {
        fputs("self-test worker: mmap failed\n", stderr)
        exit(2)
    }
    let wordCount = byteCount / MemoryLayout<UInt64>.stride
    let words = base.bindMemory(to: UInt64.self, capacity: wordCount)
    var state: UInt64 = UInt64(getpid()) ^ 0xa0761d6478bd642f
    let wordsPerPage = 4096 / MemoryLayout<UInt64>.stride
    var page = 0
    while page * wordsPerPage < wordCount {
        let baseIdx = page * wordsPerPage
        var i = 0
        while i < wordsPerPage {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            words[baseIdx + i] = state
            i += 1
        }
        page += 1
    }
    usleep(useconds_t(holdMs * 1000))
    munmap(base, byteCount)
}

private func runSelfTestWorker(args: [String]) -> Int32 {
    guard args.count == 4,
          let delayMs = Int(args[0]),
          let allocMB = Int(args[1]),
          let holdMs = Int(args[2]),
          let burnMs = Int(args[3]) else {
        return 2
    }
    if delayMs > 0 {
        usleep(useconds_t(delayMs * 1000))
    }
    allocateAndHoldUncompressible(megabytes: allocMB, holdMs: holdMs)
    _ = burnCpuSeconds(Double(burnMs) / 1000.0)
    // Allow one final 100 ms sampling tick to observe the post-burn rusage before exit.
    usleep(150_000)
    return 0
}

private func runSelfTestParent(executablePath: String) -> Int32 {
    let workerSpecs: [[String]] = [
        [executablePath, "--_self-test-worker", "0", "128", "700", "750"],
        [executablePath, "--_self-test-worker", "150", "128", "700", "750"],
    ]
    var pids: [pid_t] = []
    for spec in workerSpecs {
        let cArgs = spec.map { strdup($0) } + [nil]
        defer { for p in cArgs where p != nil { free(p) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executablePath, nil, nil, cArgs, environ)
        guard rc == 0 else {
            fputs("self-test parent: posix_spawn failed: \(rc)\n", stderr)
            return 2
        }
        pids.append(pid)
    }

    _ = burnCpuSeconds(0.30)

    for pid in pids {
        var st: Int32 = 0
        while waitpid(pid, &st, 0) < 0 && errno == EINTR {}
        if st != 0 {
            return 3
        }
    }
    return 0
}

private func runSelfTest(executablePath: String) -> Int32 {
    let expectedAllocMB = 256.0
    let opts = RunOptions(
        intervalMs: 100,
        timeoutSeconds: 60.0,
        outputPath: nil,
        stdoutPath: nil,
        stderrPath: nil,
        cwdPath: nil,
        command: [executablePath, "--_self-test-parent"]
    )
    do {
        let report = try runAndSample(opts)
        guard report.exitCode == 0 else {
            fputs("FAIL: self-test parent exited \(report.exitCode)\n", stderr)
            return 1
        }
        let memErr = abs(report.treePeakFootprintMB - expectedAllocMB) / expectedAllocMB
        let cpuErrVsWait4 = abs(report.samplerTotalCpuSeconds - report.wait4TotalCpuSeconds) / max(report.wait4TotalCpuSeconds, 1e-9)
        let tb = report.machTimebase
        print("proctree-sampler --self-test")
        print(String(format: "  mach_timebase_info: numer=%u denom=%u (%.6f ns/tick)", tb.numer, tb.denom, tb.nsPerTick))
        print(String(format: "  samples=%d  observed_processes=%d  missed_reads=%d  wrapper_wall=%.3fs",
                     report.sampleCount, report.observedProcessCount, report.missedReadCount, report.wrapperWallSeconds))
        print(String(format: "  tree_peak_footprint: observed=%.2f MiB  expected_alloc=%.2f MiB  rel_err=%.2f%% (limit <= 5.00%%)",
                     report.treePeakFootprintMB, expectedAllocMB, memErr * 100.0))
        if let largest = report.largestProcess {
            print(String(format: "  largest_process: pid=%d comm=%@ peak=%.2f MiB lifetime_max=%.2f MiB",
                         largest.pid, largest.comm, largest.peakFootprintMB, largest.lifetimeMaxFootprintMB))
        }
        print(String(format: "  wrapper_only: lifetime_max=%.2f MiB (< 32 MiB)  cpu=%.4fs (< tree %.4fs)",
                     report.wrapperLifetimeMaxFootprintMB, report.wrapperTotalCpuSeconds, report.samplerTotalCpuSeconds))
        print(String(format: "  cpu_sampler_total: %.4fs (user=%.4fs sys=%.4fs)",
                     report.samplerTotalCpuSeconds, report.samplerUserCpuSeconds, report.samplerSystemCpuSeconds))
        print(String(format: "  cpu_wait4_total:   %.4fs (user=%.4fs sys=%.4fs)",
                     report.wait4TotalCpuSeconds, report.wait4UserCpuSeconds, report.wait4SystemCpuSeconds))
        print(String(format: "  cpu_rel_err_vs_wait4: %.2f%% (limit <= 5.00%%)", cpuErrVsWait4 * 100.0))

        var failed = false
        if report.observedProcessCount < 3 {
            fputs("FAIL: expected >= 3 observed processes (parent + 2 workers), got \(report.observedProcessCount)\n", stderr)
            failed = true
        }
        if memErr > 0.05 {
            fputs(String(format: "FAIL: peak memory error %.2f%% exceeds 5%%\n", memErr * 100.0), stderr)
            failed = true
        }
        if cpuErrVsWait4 > 0.05 {
            fputs(String(format: "FAIL: CPU time error %.2f%% exceeds 5%% (mach timebase mismatch?)\n", cpuErrVsWait4 * 100.0), stderr)
            failed = true
        }
        if report.wait4TotalCpuSeconds < 1.5 {
            fputs(String(format: "FAIL: expected >= 1.5s CPU burn, observed %.4fs\n", report.wait4TotalCpuSeconds), stderr)
            failed = true
        }
        if report.wrapperLifetimeMaxFootprintMB >= 32.0 {
            fputs(String(format: "FAIL: wrapper-only footprint %.2f MiB unexpectedly high\n", report.wrapperLifetimeMaxFootprintMB), stderr)
            failed = true
        }
        if report.wrapperTotalCpuSeconds >= report.samplerTotalCpuSeconds * 0.6 {
            fputs(String(format: "FAIL: wrapper-only CPU %.4fs should be strictly isolated from worker tree CPU %.4fs\n",
                         report.wrapperTotalCpuSeconds, report.samplerTotalCpuSeconds), stderr)
            failed = true
        }
        if report.wrapperWallSeconds <= 0.0 || report.wrapperWallSeconds > report.wallSeconds + 0.01 {
            fputs("FAIL: invalid wrapperWallSeconds=\(report.wrapperWallSeconds) vs wallSeconds=\(report.wallSeconds)\n", stderr)
            failed = true
        }
        if failed {
            return 1
        }
        print("PASS: proctree-sampler self-test verified memory (<=5%), Mach timebase CPU (<=5%), and root-only metrics")
        return 0
    } catch {
        fputs("FAIL: \(error.localizedDescription)\n", stderr)
        return 1
    }
}

// MARK: - CLI Entrypoint

private func usage() -> String {
    """
    Usage:
      proctree-sampler --self-test
      proctree-sampler [--interval-ms N] [--timeout-s N] [--output PATH] [--stdout PATH] [--stderr PATH] [--cwd DIR] -- <cmd> [args...]
    """
}

private func main() -> Int32 {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let rawSelfPath = CommandLine.arguments.first else { return 2 }
    let selfPath = URL(fileURLWithPath: rawSelfPath).standardizedFileURL.path

    if args.isEmpty || args[0] == "-h" || args[0] == "--help" {
        print(usage())
        return args.isEmpty ? 2 : 0
    }
    if args[0] == "--_self-test-worker" {
        return runSelfTestWorker(args: Array(args.dropFirst()))
    }
    if args[0] == "--_self-test-parent" {
        return runSelfTestParent(executablePath: selfPath)
    }
    if args[0] == "--self-test" {
        return runSelfTest(executablePath: selfPath)
    }

    var opts = RunOptions()
    var i = 0
    while i < args.count {
        let arg = args[i]
        if arg == "--" {
            opts.command = Array(args[(i + 1)...])
            break
        } else if arg == "--interval-ms", i + 1 < args.count, let v = Int(args[i + 1]), v >= 1, v <= 60_000 {
            opts.intervalMs = v
            i += 2
        } else if arg == "--timeout-s", i + 1 < args.count, let v = Double(args[i + 1]), v.isFinite, v > 0 {
            opts.timeoutSeconds = v
            i += 2
        } else if arg == "--output", i + 1 < args.count {
            opts.outputPath = URL(fileURLWithPath: args[i + 1]).standardizedFileURL.path
            i += 2
        } else if arg == "--stdout", i + 1 < args.count {
            opts.stdoutPath = URL(fileURLWithPath: args[i + 1]).standardizedFileURL.path
            i += 2
        } else if arg == "--stderr", i + 1 < args.count {
            opts.stderrPath = URL(fileURLWithPath: args[i + 1]).standardizedFileURL.path
            i += 2
        } else if arg == "--cwd", i + 1 < args.count {
            opts.cwdPath = URL(fileURLWithPath: args[i + 1]).standardizedFileURL.path
            i += 2
        } else {
            fputs("Unknown or malformed option: \(arg)\n\(usage())\n", stderr)
            return 2
        }
    }

    guard !opts.command.isEmpty else {
        fputs("Missing command after --\n\(usage())\n", stderr)
        return 2
    }

    do {
        let report = try runAndSample(opts)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(report)
        if let outPath = opts.outputPath {
            let outURL = URL(fileURLWithPath: outPath)
            try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: outURL, options: .atomic)
        } else {
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
        }
        return report.exitCode
    } catch {
        fputs("proctree-sampler error: \(error.localizedDescription)\n", stderr)
        return 1
    }
}

exit(main())
