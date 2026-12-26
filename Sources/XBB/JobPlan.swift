import Foundation
import XBBGovernor

/// `planJobs` shapes the compile plan and its digest and never follows the host.
/// `liveJobs` only schedules: it is `planJobs` on an idle host and less under pressure.
extension Options {
    static var defaultJobs: Int { ProcessInfo.processInfo.activeProcessorCount }

    /// The width for a worker pool that is created now. `BuildWorkers.init(_:)` on the same
    /// thread claims `jobs`, so the pool can widen again up to the plan value.
    static func liveJobs(for jobs: Int) -> Int { LiveJobLimit.shared.width(for: jobs, announce: true) }

    var planJobs: Int { jobs }
    var liveJobs: Int { LiveJobLimit.shared.width(for: jobs) }

    /// The `-j` of one Swift driver. A changed `-j` keeps the driver's incremental record
    /// (`JobPlanTests.testChangingOnlyDriverJobsKeepsTheIncrementalRecord`), so this follows `liveJobs`.
    func driverJobs(activeSwiftTargets: Int) -> Int {
        DriverJobs.share(liveJobs: liveJobs, activeSwiftTargets: activeSwiftTargets)
    }
}

enum DriverJobs {
    /// One driver's share when `activeSwiftTargets` Swift targets compile at once. The shares
    /// of up to `liveJobs` targets add up to at most `liveJobs`. More targets than jobs
    /// still get one job each, because a driver cannot run with none.
    static func share(liveJobs: Int, activeSwiftTargets: Int) -> Int {
        max(1, liveJobs / max(1, activeSwiftTargets))
    }
}

/// The process-wide scheduling limit. It changes only when the governor reports a new budget.
final class LiveJobLimit: @unchecked Sendable {
    /// Follows the real host. `XBB_GOVERNOR=0` leaves every width at its plan value.
    static let shared = LiveJobLimit(environment: ProcessInfo.processInfo.environment, host: .live)

    private static let planKey = "xbb.liveJobs.plan"
    private let lock = NSLock()
    /// The budget of a parent wrapper (`XBB_JOBS`), which already accounts for other leases.
    private let inherited: Int?
    private var governed: Int?
    private var pinned: Int??
    /// The limit in effect: `pinned`, or the lower of `governed` and `inherited`. `nil` is no limit.
    private var limit: Int?
    private var pools = [WeakPool]()
    private var governor: LiveGovernor?

    private struct WeakPool {
        weak var pool: BuildWorkers.Pool?
    }

    /// Without `host` the limit changes only through `apply` and `pin`.
    init(environment: [String: String] = [:], host: GovernorHost? = nil) {
        let enabled = GovernorSettings(environment: environment).enabled
        inherited = enabled ? environment["XBB_JOBS"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil } : nil
        limit = inherited
        guard let host, enabled else { return }
        // The engine does not wait for admission: it starts narrow and widens on the next event.
        let governor = LiveGovernor(request: BudgetRequest(environment: environment), host: host) { [weak self] in
            self?.apply($0)
        }
        self.governor = governor
        apply(governor.current)
    }

    /// No limit while the budget equals the core count, so an idle host keeps `--jobs` as given.
    func apply(_ budget: JobBudget) {
        update { governed = budget.inject ? budget.jobs : nil }
    }

    /// Fixes the limit and ignores the host until `unpin`. `nil` means no limit.
    func pin(_ limit: Int?) {
        update { pinned = .some(limit) }
    }

    func unpin() {
        update { pinned = nil }
    }

    func width(for planJobs: Int, announce: Bool = false) -> Int {
        if announce { Thread.current.threadDictionary[Self.planKey] = planJobs }
        lock.lock()
        defer { lock.unlock() }
        return width(planJobs)
    }

    /// The plan value announced by `Options.liveJobs(for:)` on this thread, if it yields `width`.
    func claimPlan(for width: Int) -> Int? {
        let announced = Thread.current.threadDictionary[Self.planKey] as? Int
        Thread.current.threadDictionary.removeObject(forKey: Self.planKey)
        guard let announced, self.width(for: announced) == width else { return nil }
        return announced
    }

    func attach(_ pool: BuildWorkers.Pool) {
        update {
            pools.removeAll { $0.pool == nil }
            pools.append(WeakPool(pool: pool))
        }
    }

    private func width(_ planJobs: Int) -> Int {
        limit.map { max(1, min(planJobs, $0)) } ?? planJobs
    }

    /// Running operations keep running. A narrower queue only stops starting new ones.
    private func update(_ change: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        change()
        limit = if let pinned { pinned } else { [governed, inherited].compactMap { $0 }.min() }
        for case let pool? in pools.map(\.pool) {
            pool.queue.maxConcurrentOperationCount = width(pool.planJobs)
        }
    }
}
