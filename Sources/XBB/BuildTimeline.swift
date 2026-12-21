import Foundation

/// Tool calls overlap both inside and across targets. Count each span at
/// most once per tool category. Time alone is still not time saved by removing
/// that tool, because the report does not observe CPU use or all file work.
struct ToolTime {
    let tool: String
    var calls = 0
    var cumulative = 0.0
    var active = 0.0
    var alone = 0.0

    static func coverage(_ calls: [ToolEvent]) -> [String: Double] {
        Dictionary(uniqueKeysWithValues: measure(calls).map { ($0.tool, $0.active) })
    }

    static func measure(_ events: [ToolEvent]) -> [ToolTime] {
        var times = [String: ToolTime]()
        var changes = [(ms: Double, tool: String, delta: Int)]()
        for event in events {
            let name = event.tool
            times[name, default: ToolTime(tool: name)].calls += 1
            times[name]?.cumulative += event.elapsedMs
            if event.elapsedMs > 0 {
                changes.append((event.startMs, name, 1))
                changes.append((event.startMs + event.elapsedMs, name, -1))
            }
        }
        var running = [String: Int]()
        var prior = 0.0
        for (ms, name, delta) in changes.sorted(by: { $0.ms < $1.ms }) {
            if ms > prior {
                for tool in running.keys { times[tool]?.active += ms - prior }
                if running.count == 1, let tool = running.keys.first { times[tool]?.alone += ms - prior }
                prior = ms
            }
            running[name, default: 0] += delta
            if running[name] == 0 { running.removeValue(forKey: name) }
        }
        return times.values.sorted { $0.active == $1.active ? $0.tool < $1.tool : $0.active > $1.active }
    }
}

extension BuildReport.Interval {
    var endMs: Double { startMs + elapsedMs }
}

extension BuildReport {
    /// Trace the observed last-finishing dependency backwards from the root.
    /// A ready target can still wait for an available slot. Keep these gaps
    /// separate from its execution and from setup before the first job.
    var dependencyTimeline: [String] {
        guard success, parallelTargets != nil, intervals.count == targets.count,
            let first = intervals.map(\.startMs).min(), let root = targets.last
        else { return [] }
        let jobs = intervals.sorted { $0.target < $1.target }
        guard jobs.enumerated().allSatisfy({ $0.offset == $0.element.target }) else { return [] }
        var chain = [(job: Interval, gap: Double)]()
        var next: Interval? = jobs[root.id]
        while let job = next {
            next = targets[job.target].dependencies.map { jobs[$0] }.max { a, b in
                a.endMs == b.endMs ? a.target > b.target : a.endMs < b.endMs
            }
            let wait = job.startMs - (next?.endMs ?? first)
            guard wait >= -0.001 else { return [] }
            chain.append((job, max(0, wait)))
        }
        let run = chain.reduce(0.0) { $0 + $1.job.elapsedMs }
        let wait = chain.reduce(0.0) { $0 + $1.gap }
        let tail = max(0, wallMs - jobs[root.id].endMs)
        let heading = "Last-finishing dependency chain in ms (\(chain.count) targets)"
        let totals = "  setup \(Int(first))  running \(Int(run))  ready gaps \(Int(wait))  finish \(Int(tail))"
        return [heading, totals]
            + chain.prefix(8).reversed().map { job, gap in
                "  T\(job.target)  \(targets[job.target].kind)  \(Int(job.elapsedMs)) running  \(Int(gap)) after ready"
            }
    }
}
