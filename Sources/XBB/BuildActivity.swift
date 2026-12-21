import Darwin
import Foundation

/// Optional, local sampling during tuning. Keep only the classification.
/// Process names, paths and identifiers never enter a report.
enum BuildActivity: String, Sendable, Codable {
    case noMatch, detected, unavailable

    static func start() -> Task<Self, Never> {
        let initial = sample()
        return Task.detached(priority: .utility) {
            var result = initial
            while result != .detected {
                try? await Task.sleep(for: .seconds(1))
                let current = sample()
                if current != .noMatch { result = current }
                if Task.isCancelled { break }
            }
            return result
        }
    }

    private static let tools: Set<String> = [
        "xbb", "xcodebuild", "swift-build", "swift-test", "swift-package", "bazel", "swiftc",
        "swift-frontend", "clang", "clang++",
    ]

    static func sample() -> Self {
        var query = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: getuid())]
        let count = UInt32(query.count)
        var size = 0
        guard sysctl(&query, count, nil, &size, nil, 0) == 0 else { return .unavailable }
        // Compilers can start between querying the size and reading the records.
        let stride = MemoryLayout<kinfo_proc>.stride
        var rows = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 64)
        size = rows.count * stride
        let status = rows.withUnsafeMutableBytes { sysctl(&query, count, $0.baseAddress, &size, nil, 0) }
        guard status == 0 else { return .unavailable }
        var parents = [pid_t: pid_t]()
        var builds = Set<pid_t>()
        for row in rows.prefix(size / stride) {
            let pid = row.kp_proc.p_pid
            parents[pid] = row.kp_eproc.e_ppid
            let name = withUnsafeBytes(of: row.kp_proc.p_comm) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            if tools.contains(name) { builds.insert(pid) }
        }
        return classify(owner: getpid(), parents: parents, builds: builds)
    }

    static func classify(owner: pid_t, parents: [pid_t: pid_t], builds: Set<pid_t>) -> Self {
        guard parents[owner] != nil else { return .unavailable }
        for pid in builds {
            var next = pid
            var seen = Set<pid_t>()
            while next != owner, let parent = parents[next], seen.insert(next).inserted {
                next = parent
            }
            if next != owner { return .detected }
        }
        return .noMatch
    }
}
