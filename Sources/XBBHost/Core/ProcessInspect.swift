import Darwin
import Foundation

/// Fork-free process introspection built on `libproc` and `sysctl`.
public enum ProcessInspect {
    /// Exact process names (`p_comm`) of build tools that may run outside of eyebuild's lock.
    static let externalBuildNames: Set<String> = ["xcodebuild", "swift-build", "swift-test"]

    private static let maxAncestorHops = 64

    // MARK: - Single process

    private static func bsdInfo(of pid: Int32) -> proc_bsdinfo? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let written = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        return written == size ? info : nil
    }

    /// Process start time in microseconds since the epoch. Together with a PID this identifies a
    /// process uniquely, which defeats PID reuse.
    public static func processStartTime(pid: Int32) -> Int64? {
        guard let info = bsdInfo(of: pid) else { return nil }
        return Int64(info.pbi_start_tvsec) * 1_000_000 + Int64(info.pbi_start_tvusec)
    }

    /// True when `pid` exists (even if owned by another user) and, when `expectedStartTime` is given,
    /// is still the very same process incarnation.
    public static func isProcessAlive(pid: Int32, expectedStartTime: Int64? = nil) -> Bool {
        guard pid > 0 else { return false }
        guard kill(pid, 0) == 0 || errno == EPERM else { return false }
        if let expectedStartTime {
            return processStartTime(pid: pid) == expectedStartTime
        }
        return true
    }

    public static func parentPID(of pid: Int32) -> Int32? {
        guard let info = bsdInfo(of: pid) else { return nil }
        return Int32(bitPattern: info.pbi_ppid)
    }

    /// True when `ancestor` is a strict ancestor of `descendant` (walks at most 64 hops).
    public static func isAncestor(pid ancestor: Int32, of descendant: Int32 = getpid()) -> Bool {
        guard ancestor > 0 else { return false }
        var current = descendant
        for _ in 0..<maxAncestorHops {
            guard let parent = parentPID(of: current), parent > 0 else { return false }
            if parent == ancestor { return true }
            if parent == 1 { return false }
            current = parent
        }
        return false
    }

    // MARK: - Enumeration

    static func allPIDs() -> [Int32] {
        let estimate = Int(proc_listallpids(nil, 0))
        guard estimate > 0 else { return [] }
        // Processes can appear between the two calls; leave headroom.
        var pids = [Int32](repeating: 0, count: estimate + 64)
        let byteCount = Int32(pids.count * MemoryLayout<Int32>.stride)
        let count = Int(pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, byteCount) })
        guard count > 0 else { return [] }
        return pids.prefix(min(count, pids.count)).filter { $0 > 0 }
    }

    static func processName(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 64)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return string(fromCChars: buffer)
    }

    /// Decodes a NUL-terminated `CChar` buffer.
    static func string(fromCChars buffer: [CChar]) -> String {
        String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Returns the argv of `pid` via `KERN_PROCARGS2`, or nil when the kernel refuses (other user, exited).
    static func arguments(of pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        let argc = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var index = MemoryLayout<Int32>.size
        // Skip the saved exec path, then the NUL padding that follows it.
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var result: [String] = []
        while index < size, result.count < argc {
            var end = index
            while end < size, buffer[end] != 0 { end += 1 }
            result.append(String(decoding: buffer[index..<end], as: UTF8.self))
            index = end + 1
        }
        return result
    }

    public static func runningExternalBuildProcesses(
        excludingSelfAndDescendantsOf rootPid: Int32 = getpid()
    ) -> [ExternalBuildProcess] {
        ExternalBuilds.snapshot(root: rootPid).processes
    }

    static func cpuTime(_ pid: Int32) -> Double {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0 else { return 0 }
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return Double(info.ri_user_time + info.ri_system_time) * Double(base.numer) / Double(base.denom) / 1e9
    }

    static func processTable() -> [kinfo_proc] {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        let stride = MemoryLayout<kinfo_proc>.stride
        for _ in 0..<3 {
            var size = 0
            guard sysctl(&mib, 4, nil, &size, nil, 0) == 0 else { break }
            var rows = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 64)
            size = rows.count * stride
            if rows.withUnsafeMutableBytes({ sysctl(&mib, 4, $0.baseAddress, &size, nil, 0) }) == 0 {
                rows.removeLast(rows.count - size / stride)
                return rows
            }
            if errno != ENOMEM { break }
        }
        return []
    }
}
