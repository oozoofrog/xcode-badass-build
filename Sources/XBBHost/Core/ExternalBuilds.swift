import Darwin
import Foundation

public enum ExternalPhase: String, Codable, Sendable {
    case session, compiling, testing, idle
}

enum ExternalBuilds {
    private static let compilers: Set<String> = [
        "swift-frontend", "swiftc", "swift-driver", "clang", "clang++", "ld", "libtool", "actool",
        "ibtool", "codesign", "appintentsmetadataprocessor",
    ]

    struct Snapshot {
        var processes: [ExternalBuildProcess] = []
        var cpu: [Int32: Double] = [:]
    }

    static func snapshot(root: Int32 = getpid(), excluding managed: [Int32] = [], previous: Snapshot? = nil) -> Snapshot {
        var parents: [Int32: Int32] = [:]
        var children: [Int32: [Int32]] = [:]
        var tools: [Int32: String] = [:]
        var compilerPIDs = Set<Int32>()
        for row in ProcessInspect.processTable() {
            let pid = row.kp_proc.p_pid
            guard pid > 0 else { continue }
            let parent = row.kp_eproc.e_ppid
            parents[pid] = parent
            children[parent, default: []].append(pid)
            var name = withUnsafeBytes(of: row.kp_proc.p_comm) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            if name.hasPrefix("appintentsmetada") { name = ProcessInspect.processName(pid: pid) ?? name }
            if compilers.contains(name) { compilerPIDs.insert(pid) }
            if ProcessInspect.externalBuildNames.contains(name) { tools[pid] = name }
        }
        func ancestors(_ pid: Int32) -> Set<Int32> {
            var result = Set<Int32>()
            var next = pid
            while next > 0 && result.insert(next).inserted { next = parents[next] ?? 0 }
            return result
        }
        let excluded = Set(managed + [root])
        let ownChain = ancestors(root)
        var sample = Snapshot()
        for pid in tools.keys.sorted() {
            guard let name = tools[pid], !ownChain.contains(pid), ancestors(pid).isDisjoint(with: excluded) else { continue }
            let argv = ProcessInspect.arguments(of: pid) ?? [name]
            let command = argv.joined(separator: " ")
            guard !command.contains("AgentDeviceRunner"), !command.contains("-showBuildSettings"),
                  !argv.contains("-list") else { continue }
            let args = Array(argv.dropFirst())
            if name == "xcodebuild" && LockManager.isReadOnlyQuery(mode: .xcodebuild, args: args) { continue }
            let actions = name == "xcodebuild" ? LockManager.actions(in: args) : []
            let start = ProcessInspect.processStartTime(pid: pid).map { Double($0) / 1e6 }
            var process = ExternalBuildProcess(pid: pid, name: name, commandLine: command, startedAt: start)
            if actions == ["test-without-building"] {
                process.phase = .session
            } else {
                var stack = [pid]
                var visited = Set<Int32>()
                var total = 0.0
                while let child = stack.popLast() {
                    guard visited.insert(child).inserted, !excluded.contains(child) else { continue }
                    total += ProcessInspect.cpuTime(child)
                    stack.append(contentsOf: children[child] ?? [])
                }
                sample.cpu[pid] = total
                let sameProcess = previous?.processes.contains { $0.pid == pid && $0.startedAt == start } == true
                let growth = sameProcess ? total - (previous?.cpu[pid] ?? total) : 0
                if !visited.isDisjoint(with: compilerPIDs) || growth > 0.5 {
                    process.phase = .compiling
                } else {
                    process.phase = name == "swift-test" || actions.contains("test") ? .testing : .idle
                }
            }
            sample.processes.append(process)
        }
        return sample
    }

    /// Membership only shrinks. Recheck process identity after every event to avoid PID reuse.
    static func wait(config: EyebuildConfig, ledger: Ledger?, environment: [String: String],
                     baseline: Snapshot?) throws -> Bool {
        let seconds = max(0, Int(environment["XBB_EXTERNAL_WAIT_MAX"] ?? "") ?? 120)
        let start = DispatchTime.now().uptimeNanoseconds
        let managed = LockManager.activeManagedSeatHolderPIDs(config: config) + (ledger?.liveLeases().map(\.pid) ?? [])
        var sample = snapshot(excluding: managed, previous: baseline)
        var blocking = sample.processes.filter { $0.phase == .compiling }
        guard !blocking.isEmpty else { return false }
        let events = try EventQueue()
        try events.observeSignals()
        FileHandle.standardError.write(Data("eyebuild: waiting for a build that started outside the lock\n".utf8))
        for process in blocking {
            // A process can disappear between sysctl and registration.
            do { try events.add(process.pid, EVFILT_PROC, oneShot: true, notes: NOTE_EXIT) }
            catch let error as POSIXError where error.code == .ESRCH {
                blocking.removeAll { $0.pid == process.pid }
            } catch { /* restricted process: the phase timer remains bounded */ }
        }
        while let first = blocking.first {
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            let remaining = Double(seconds) - elapsed
            guard remaining > 0 else {
                let line = "eyebuild: proceeding; external build \(first.pid) still compiling after \(seconds)s\n"
                FileHandle.standardError.write(Data(line.utf8))
                return true
            }
            try events.add(1, EVFILT_TIMER, oneShot: true, ms: max(1, Int(ceil(min(5, remaining) * 1000))))
            let event = try events.next()
            if event.filter == EVFILT_SIGNAL { throw EyebuildError.message("interrupted", exitCode: 128 + Int32(event.ident)) }
            if event.filter == EVFILT_PROC { blocking.removeAll { $0.pid == Int32(event.ident) } }
            if blocking.isEmpty { break }
            let currentRoots = managed + (ledger?.liveLeases().map(\.pid) ?? [])
            sample = snapshot(excluding: currentRoots, previous: sample)
            blocking.removeAll { old in
                !sample.processes.contains { $0.pid == old.pid && $0.startedAt == old.startedAt && $0.phase == .compiling }
            }
        }
        return false
    }
}
