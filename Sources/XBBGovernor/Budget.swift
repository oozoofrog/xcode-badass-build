import Foundation

/// Tunable limits and scaling factors for the job budget.
public struct BudgetConstants: Sendable, Equatable {
    /// `cpuBudget` never drops below this while other leases are alive.
    public var sharedCPUFloor = 2
    /// `perJob`: assumed memory of one compile job.
    public var perJobBytes: UInt64 = 1_288_490_189  // 1.2 GiB
    /// Memory kept out of `memBudget`.
    public var reserveBytes: UInt64 = 2 << 30
    /// `k` at warning and critical memory pressure. Normal pressure is 1.
    public var warningFactor = 0.5
    public var criticalFactor = 0.25
    /// Under warning or critical memory pressure, `k` is multiplied by `swapFactor` when used
    /// swap exceeds this share of total swap. At normal pressure swap use does not count:
    /// macOS keeps dormant swap files nearly full on a healthy host.
    public var swapThreshold = 0.75
    public var swapFactor = 0.5
    public var thermalSeriousFactor = 0.75
    public var thermalCriticalFactor = 0.5
    public var lowPowerFactor = 0.5
    /// A budget never goes below this.
    public var minimumJobs = 1

    public init() {}
    public static let `default` = BudgetConstants()
}

/// The `XBB_*` knobs of the governor.
public struct GovernorSettings: Sendable, Equatable {
    /// `XBB_GOVERNOR=0` turns every reduction, injection and admission wait off.
    public var enabled = true
    /// `XBB_JOBS_MAX`: an upper bound on `cap`.
    public var jobsMax: Int?
    /// `XBB_PRESSURE_WAIT_MAX` in seconds.
    public var pressureWaitMax: TimeInterval = GovernorSettings.defaultPressureWaitMax

    public static let defaultPressureWaitMax: TimeInterval = 60

    public init() {}

    /// A malformed value is ignored. It never fails a build.
    public init(environment: [String: String]) {
        enabled = environment["XBB_GOVERNOR"] != "0"
        jobsMax = environment["XBB_JOBS_MAX"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
        if let text = environment["XBB_PRESSURE_WAIT_MAX"], let seconds = TimeInterval(text), seconds >= 0,
            seconds.isFinite
        {
            pressureWaitMax = seconds
        }
    }
}

public enum Budget {
    /// The budget of one run. A pure function: every host value comes from `host`.
    ///
    ///     cap       = min(P + E, XBB_JOBS_MAX)
    ///     cpuBudget = remaining capacity with a half-cap floor for two builds and a shared floor for more
    ///     memBudget = cap at normal pressure, otherwise max(1, floor((reclaimable - reserve) / perJob))
    ///     k         = pressure factor * swap factor (only under pressure) * thermal or low power factor
    ///     jobs      = clamp(floor(min(cpuBudget, memBudget) * k), 1, cap)
    ///
    /// `inject` is false when `jobs` equals the core count, which is what the tools choose on their own.
    public static func compute(
        host: HostSnapshot, otherLeaseJobs: [Int] = [], settings: GovernorSettings = GovernorSettings(),
        constants: BudgetConstants = .default
    ) -> JobBudget {
        let cores = max(1, host.performanceCores + host.efficiencyCores)
        guard settings.enabled else { return JobBudget(cap: cores, jobs: cores, inject: false) }
        let cap = max(1, min(cores, settings.jobsMax ?? cores))
        let cpuBudget = availableJobs(cap: cap, otherLeaseJobs: otherLeaseJobs, constants: constants)

        // Free + inactive + purgeable omits clean file cache that macOS can reclaim.
        var memBudget = cap
        if host.pressure != .normal {
            let available = host.reclaimableBytes - min(host.reclaimableBytes, constants.reserveBytes)
            memBudget = max(1, Int(clamping: available / max(1, constants.perJobBytes)))
        }
        let scaled = (Double(min(cpuBudget, memBudget)) * factor(host: host, constants: constants)).rounded(.down)
        let jobs = min(cap, max(constants.minimumJobs, Int(scaled)))
        return JobBudget(cap: cap, jobs: jobs, inject: jobs < cores)
    }

    /// A supervised native build tracks memory and thermal changes itself.
    /// Only the competing leases need to constrain it for the whole run.
    package static func availableJobs(
        cap: Int, otherLeaseJobs: [Int], constants: BudgetConstants = .default
    ) -> Int {
        let others = otherLeaseJobs.filter { $0 > 0 }
        // The first of two builds may have reserved the whole machine just before the second starts.
        let floor = others.count == 1 ? max(constants.sharedCPUFloor, cap / 2) : constants.sharedCPUFloor
        let remaining = others.reduce(cap) { max(0, $0 - $1) }
        return max(min(cap, floor), remaining)
    }

    /// `k` of the formula.
    public static func factor(host: HostSnapshot, constants: BudgetConstants = .default) -> Double {
        var k =
            switch host.pressure {
            case .normal: 1.0
            case .warning: constants.warningFactor
            case .critical: constants.criticalFactor
            }
        if host.pressure != .normal, host.swapTotalBytes > 0,
            Double(host.swapUsedBytes) / Double(host.swapTotalBytes) > constants.swapThreshold
        {
            k *= constants.swapFactor
        }
        // One thermal or power factor applies: the strongest reduction.
        var reductions = [Double]()
        if host.thermal == .serious { reductions.append(constants.thermalSeriousFactor) }
        if host.thermal == .critical { reductions.append(constants.thermalCriticalFactor) }
        if host.lowPowerMode { reductions.append(constants.lowPowerFactor) }
        return k * (reductions.min() ?? 1)
    }
}
