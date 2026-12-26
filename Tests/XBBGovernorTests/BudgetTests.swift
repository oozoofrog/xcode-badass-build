import XCTest

@testable import XBBGovernor

/// Every case injects its host reading. Nothing here reads the machine that runs the test.
final class BudgetTests: XCTestCase {
    private func budget(
        _ change: (inout HostSnapshot) -> Void = { _ in }, others: [Int] = [], environment: [String: String] = [:]
    ) -> JobBudget {
        var host = idleHost()
        change(&host)
        return Budget.compute(
            host: host, otherLeaseJobs: others, settings: GovernorSettings(environment: environment))
    }

    func testIdleHostReturnsTheCapAndInjectsNothing() {
        XCTAssertEqual(budget(), JobBudget(cap: 12, jobs: 12, inject: false))
        // Fair thermal state and swap at exactly the threshold do not reduce.
        XCTAssertEqual(
            budget {
                $0.thermal = .fair
                $0.swapUsedBytes = 6 * gibibyte
            }, JobBudget(cap: 12, jobs: 12, inject: false))
    }

    func testConcurrentLeasesShareTheCap() {
        // Two concurrent leases: this run and one other.
        XCTAssertEqual(budget(others: [6]), JobBudget(cap: 12, jobs: 6, inject: true))
        XCTAssertEqual(budget(others: [4]), JobBudget(cap: 12, jobs: 8, inject: true))
        // Three concurrent leases.
        XCTAssertEqual(budget(others: [6, 3]), JobBudget(cap: 12, jobs: 3, inject: true))
        // The shared floor of 2, including when the others already hold more than the cap.
        XCTAssertEqual(budget(others: [6, 5]), JobBudget(cap: 12, jobs: 2, inject: true))
        XCTAssertEqual(budget(others: [12, 12]), JobBudget(cap: 12, jobs: 2, inject: true))
        // Leases without jobs are not live work.
        XCTAssertEqual(budget(others: [0, -3]), JobBudget(cap: 12, jobs: 12, inject: false))
    }

    func testMemoryPressureScalesTheBudget() {
        XCTAssertEqual(budget { $0.pressure = .warning }, JobBudget(cap: 12, jobs: 6, inject: true))
        XCTAssertEqual(budget { $0.pressure = .critical }, JobBudget(cap: 12, jobs: 3, inject: true))
        XCTAssertEqual(budget({ $0.pressure = .warning }, others: [6]), JobBudget(cap: 12, jobs: 3, inject: true))
    }

    func testSwapAboveThreeQuartersHalvesTheBudgetOnlyUnderPressure() {
        // Normal pressure (level 1): 7 of 8 GiB of swap is dormant swap, not load. No reduction.
        XCTAssertEqual(budget { $0.swapUsedBytes = 7 * gibibyte }, JobBudget(cap: 12, jobs: 12, inject: false))
        // The reading of this Mac at normal pressure with 5.32 GiB reclaimable:
        // (5.32 GiB - 2 GiB reserve) / 1.2 GiB = 2 jobs, not halved to 1.
        XCTAssertEqual(
            budget {
                $0.swapUsedBytes = 7 * gibibyte
                $0.reclaimableBytes = 5_712_306_176
            }, JobBudget(cap: 12, jobs: 2, inject: true))
        // Warning (level 2): 12 * 0.5 * 0.5.
        XCTAssertEqual(
            budget {
                $0.swapUsedBytes = 7 * gibibyte
                $0.pressure = .warning
            }, JobBudget(cap: 12, jobs: 3, inject: true))
        // Critical (level 4): 12 * 0.25 * 0.5 = 1.5.
        XCTAssertEqual(
            budget {
                $0.swapUsedBytes = 7 * gibibyte
                $0.pressure = .critical
            }, JobBudget(cap: 12, jobs: 1, inject: true))
        // At exactly the threshold swap does not count, under pressure either.
        XCTAssertEqual(
            budget {
                $0.swapUsedBytes = 6 * gibibyte
                $0.pressure = .warning
            }, JobBudget(cap: 12, jobs: 6, inject: true))
        // No swap file: no ratio, no reduction.
        XCTAssertEqual(
            budget {
                $0.swapUsedBytes = 0
                $0.swapTotalBytes = 0
            }, JobBudget(cap: 12, jobs: 12, inject: false))
    }

    func testThermalStateAndLowPowerModeScaleTheBudget() {
        XCTAssertEqual(budget { $0.thermal = .serious }, JobBudget(cap: 12, jobs: 9, inject: true))
        XCTAssertEqual(budget { $0.thermal = .critical }, JobBudget(cap: 12, jobs: 6, inject: true))
        XCTAssertEqual(budget { $0.lowPowerMode = true }, JobBudget(cap: 12, jobs: 6, inject: true))
        // One thermal or power factor applies, not their product.
        XCTAssertEqual(
            budget {
                $0.thermal = .serious
                $0.lowPowerMode = true
            }, JobBudget(cap: 12, jobs: 6, inject: true))
        XCTAssertEqual(
            budget {
                $0.thermal = .critical
                $0.lowPowerMode = true
            }, JobBudget(cap: 12, jobs: 6, inject: true))
    }

    func testReclaimableMemoryLimitsTheBudget() {
        // (5 GiB - 2 GiB reserve) / 1.2 GiB = 2.5.
        XCTAssertEqual(budget { $0.reclaimableBytes = 5 * gibibyte }, JobBudget(cap: 12, jobs: 2, inject: true))
        // (9 GiB - 2 GiB) / 1.2 GiB = 5.8, halved by the warning.
        XCTAssertEqual(
            budget {
                $0.reclaimableBytes = 9 * gibibyte
                $0.pressure = .warning
            }, JobBudget(cap: 12, jobs: 2, inject: true))
    }

    func testJobsMaxLowersTheCap() {
        // Below the core count the cap itself is a reduction, so it is injected on an idle host too.
        XCTAssertEqual(budget(environment: ["XBB_JOBS_MAX": "4"]), JobBudget(cap: 4, jobs: 4, inject: true))
        XCTAssertEqual(
            budget({ $0.pressure = .warning }, environment: ["XBB_JOBS_MAX": "4"]),
            JobBudget(cap: 4, jobs: 2, inject: true))
        XCTAssertEqual(
            budget(others: [3], environment: ["XBB_JOBS_MAX": "4"]), JobBudget(cap: 4, jobs: 2, inject: true))
        // At or above the core count it changes nothing.
        XCTAssertEqual(budget(environment: ["XBB_JOBS_MAX": "12"]), JobBudget(cap: 12, jobs: 12, inject: false))
        XCTAssertEqual(budget(environment: ["XBB_JOBS_MAX": "64"]), JobBudget(cap: 12, jobs: 12, inject: false))
        for invalid in ["0", "-2", "many", ""] {
            XCTAssertEqual(
                budget(environment: ["XBB_JOBS_MAX": invalid]), JobBudget(cap: 12, jobs: 12, inject: false), invalid)
        }
    }

    func testGovernorOffReturnsTheCoreCountUnderAnyLoad() {
        let off = ["XBB_GOVERNOR": "0", "XBB_JOBS_MAX": "4"]
        let loaded = budget(
            {
                $0.pressure = .critical
                $0.swapUsedBytes = 8 * gibibyte
                $0.thermal = .critical
                $0.lowPowerMode = true
                $0.reclaimableBytes = 0
            }, others: [12, 12], environment: off)
        XCTAssertEqual(loaded, JobBudget(cap: 12, jobs: 12, inject: false))
        // Only the exact value 0 turns it off.
        XCTAssertEqual(
            budget({ $0.pressure = .warning }, environment: ["XBB_GOVERNOR": "1"]),
            JobBudget(cap: 12, jobs: 6, inject: true))
    }

    func testBudgetNeverGoesBelowOne() {
        // 12 * 0.25 * 0.5 * 0.5 = 0.75.
        XCTAssertEqual(
            budget {
                $0.pressure = .critical
                $0.swapUsedBytes = 7 * gibibyte
                $0.thermal = .critical
            }, JobBudget(cap: 12, jobs: 1, inject: true))
        // Reclaimable memory below the reserve.
        XCTAssertEqual(budget { $0.reclaimableBytes = 1 * gibibyte }, JobBudget(cap: 12, jobs: 1, inject: true))
        XCTAssertEqual(budget { $0.reclaimableBytes = 0 }, JobBudget(cap: 12, jobs: 1, inject: true))
        // A cap of one holds against the shared floor of two.
        XCTAssertEqual(
            budget(others: [8], environment: ["XBB_JOBS_MAX": "1"]), JobBudget(cap: 1, jobs: 1, inject: true))
        // A host that reports no cores still gets one job.
        XCTAssertEqual(
            budget {
                $0.performanceCores = 0
                $0.efficiencyCores = 0
            }, JobBudget(cap: 1, jobs: 1, inject: false))
    }

    func testFactorIsTheProductOfTheNamedConstants() {
        var host = idleHost()
        XCTAssertEqual(Budget.factor(host: host), 1)
        host.pressure = .critical
        host.swapUsedBytes = 7 * gibibyte
        host.thermal = .serious
        XCTAssertEqual(Budget.factor(host: host), 0.25 * 0.5 * 0.75)
        var constants = BudgetConstants()
        constants.criticalFactor = 0.5
        constants.swapThreshold = 0.9
        constants.thermalSeriousFactor = 1
        XCTAssertEqual(Budget.factor(host: host, constants: constants), 0.5)
        constants.perJobBytes = 4 * gibibyte
        constants.reserveBytes = 4 * gibibyte
        constants.sharedCPUFloor = 3
        // (20 GiB - 4 GiB) / 4 GiB = 4 jobs of memory, halved by critical pressure.
        XCTAssertEqual(Budget.compute(host: host, constants: constants), JobBudget(cap: 12, jobs: 2, inject: true))
        host.pressure = .normal
        XCTAssertEqual(
            Budget.compute(host: host, otherLeaseJobs: [11], constants: constants),
            JobBudget(cap: 12, jobs: 3, inject: true))
    }

    func testSettingsReadTheEnvironment() {
        XCTAssertEqual(GovernorSettings(environment: [:]), GovernorSettings())
        XCTAssertEqual(GovernorSettings().pressureWaitMax, 60)
        let settings = GovernorSettings(environment: [
            "XBB_GOVERNOR": "0", "XBB_JOBS_MAX": "6", "XBB_PRESSURE_WAIT_MAX": "2.5",
        ])
        XCTAssertFalse(settings.enabled)
        XCTAssertEqual(settings.jobsMax, 6)
        XCTAssertEqual(settings.pressureWaitMax, 2.5)
        for invalid in ["-1", "soon", "nan", "inf"] {
            XCTAssertEqual(
                GovernorSettings(environment: ["XBB_PRESSURE_WAIT_MAX": invalid]).pressureWaitMax, 60, invalid)
        }
    }
}
