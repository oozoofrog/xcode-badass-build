import Foundation
import XCTest

@testable import XBBGovernor

/// Pressure and time are synthetic. No case depends on the machine that runs the test.
final class GovernorTests: XCTestCase {
    private func critical() -> HostSnapshot {
        var host = idleHost()
        host.pressure = .critical
        return host
    }

    private func host(_ signals: StubSignals, _ events: ManualPressureEvents, _ lines: Lines) -> GovernorHost {
        GovernorHost(read: signals.snapshot, follow: events.subscribe, log: { lines.append($0) })
    }

    /// Runs the blocking call on its own thread. `done` is signalled when it returns.
    private func start(
        _ request: BudgetRequest, _ host: GovernorHost
    ) -> (result: Box<BudgetDecision?>, done: DispatchSemaphore) {
        let result = Box<BudgetDecision?>(nil)
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let decision = Governor.decide(request, host: host)
            result.update { $0 = decision }
            done.signal()
        }
        return (result, done)
    }

    func testCriticalPressureBlocksUntilAWarningEvent() throws {
        let signals = StubSignals(critical())
        let events = ManualPressureEvents()
        let lines = Lines()
        let request = BudgetRequest(environment: ["XBB_PRESSURE_WAIT_MAX": "120"])
        let began = Date()
        let (result, done) = start(request, host(signals, events, lines))

        // The line is written after the subscription and directly before the wait.
        XCTAssertTrue(lines.waitForLine())
        XCTAssertEqual(lines.all, ["memory pressure is critical; waiting up to 120 s before starting"])
        XCTAssertEqual(events.active, 1)

        // Events that are not relief are delivered without resuming the waiting thread.
        events.send(.memory(.critical))
        events.send(.thermal(.serious))
        events.send(.lowPower(true))
        XCTAssertEqual(done.wait(timeout: .now() + 0.5), .timedOut)
        XCTAssertNil(result.value)

        events.send(.memory(.warning))
        XCTAssertEqual(done.wait(timeout: .now() + 30), .success)
        let decision = try XCTUnwrap(result.value)

        // Reduced by the warning that ended the wait: 12 * 0.5.
        XCTAssertEqual(decision.budget, JobBudget(cap: 12, jobs: 6, inject: true))
        // One resume for four delivered events, and three host readings in total: two before
        // the wait and one after it. A polling wait would resume and read once per interval.
        XCTAssertEqual(decision.admission, AdmissionWait(relief: .warning, wakeups: 1, events: 4))
        XCTAssertEqual(signals.reads, 3)
        XCTAssertLessThan(Date().timeIntervalSince(began), 60)
        XCTAssertEqual(lines.all.count, 1)
        XCTAssertEqual(events.active, 0)
        XCTAssertEqual(events.subscriptions, 1)
    }

    func testCriticalPressureStartsAfterTheMaximumWait() throws {
        let signals = StubSignals(critical())
        let events = ManualPressureEvents()
        let lines = Lines()
        let began = Date()
        let decision = Governor.decide(
            BudgetRequest(environment: ["XBB_PRESSURE_WAIT_MAX": "0.4"]), host: host(signals, events, lines))
        let elapsed = Date().timeIntervalSince(began)

        // Still critical: 12 * 0.25. The build starts anyway.
        XCTAssertEqual(decision.budget, JobBudget(cap: 12, jobs: 3, inject: true))
        XCTAssertEqual(decision.admission, AdmissionWait(relief: nil, wakeups: 1, events: 0))
        XCTAssertEqual(decision.admission?.timedOut, true)
        XCTAssertEqual(signals.reads, 3)
        XCTAssertGreaterThanOrEqual(elapsed, 0.4)
        XCTAssertEqual(lines.all, ["memory pressure is critical; waiting up to 0.4 s before starting"])
        XCTAssertEqual(events.active, 0)
    }

    func testNormalEventAlsoEndsTheWait() throws {
        let events = ManualPressureEvents()
        let lines = Lines()
        let (result, done) = start(
            BudgetRequest(environment: ["XBB_PRESSURE_WAIT_MAX": "120"], otherLeaseJobs: [4]),
            host(StubSignals(critical()), events, lines))
        XCTAssertTrue(lines.waitForLine())
        events.send(.memory(.normal))
        XCTAssertEqual(done.wait(timeout: .now() + 30), .success)
        let decision = try XCTUnwrap(result.value)
        // The other lease still counts after the wait: 12 - 4.
        XCTAssertEqual(decision.budget, JobBudget(cap: 12, jobs: 8, inject: true))
        XCTAssertEqual(decision.admission, AdmissionWait(relief: .normal, wakeups: 1, events: 1))
    }

    func testNoWaitBelowCriticalPressure() {
        for level in [PressureLevel.normal, .warning] {
            var reading = idleHost()
            reading.pressure = level
            let signals = StubSignals(reading)
            let events = ManualPressureEvents()
            let lines = Lines()
            let decision = Governor.decide(BudgetRequest(environment: [:]), host: host(signals, events, lines))
            XCTAssertNil(decision.admission)
            XCTAssertEqual(decision.budget.jobs, level == .normal ? 12 : 6)
            XCTAssertEqual(signals.reads, 1)
            XCTAssertEqual(events.subscriptions, 0)
            XCTAssertEqual(lines.all, [])
        }
    }

    func testPressureThatEasesBeforeTheWaitIsNotWaitedFor() {
        var eased = idleHost()
        eased.pressure = .warning
        let signals = StubSignals(critical(), eased)
        let events = ManualPressureEvents()
        let lines = Lines()
        let decision = Governor.decide(BudgetRequest(environment: [:]), host: host(signals, events, lines))
        XCTAssertNil(decision.admission)
        XCTAssertEqual(decision.budget, JobBudget(cap: 12, jobs: 6, inject: true))
        XCTAssertEqual(signals.reads, 2)
        XCTAssertEqual(lines.all, [])
        XCTAssertEqual(events.active, 0)
    }

    func testGovernorOffAndZeroWaitNeverBlock() {
        for (environment, jobs, inject) in [
            (["XBB_GOVERNOR": "0"], 12, false), (["XBB_PRESSURE_WAIT_MAX": "0"], 3, true),
        ] {
            let signals = StubSignals(critical())
            let events = ManualPressureEvents()
            let lines = Lines()
            let decision = Governor.decide(BudgetRequest(environment: environment), host: host(signals, events, lines))
            XCTAssertNil(decision.admission)
            XCTAssertEqual(decision.budget, JobBudget(cap: 12, jobs: jobs, inject: inject))
            XCTAssertEqual(events.subscriptions, 0)
            XCTAssertEqual(lines.all, [])
        }
    }

    func testFrozenEntryPointMatchesTheInjectedOne() {
        let signals = StubSignals(critical())
        let events = ManualPressureEvents()
        let request = BudgetRequest(environment: ["XBB_PRESSURE_WAIT_MAX": "0.2"], otherLeaseJobs: [6])
        // min(12 - 6, memory) * 0.25 = 1.5.
        XCTAssertEqual(
            Governor.budget(request, host: host(signals, events, Lines())), JobBudget(cap: 12, jobs: 1, inject: true))
        // The S0 signature reads the real host. It must return a usable budget without a wait.
        let live = Governor.budget(BudgetRequest(environment: ["XBB_PRESSURE_WAIT_MAX": "0"]))
        XCTAssertGreaterThanOrEqual(live.jobs, 1)
        XCTAssertLessThanOrEqual(live.jobs, live.cap)
        XCTAssertEqual(live.inject, live.jobs < live.cap)
    }

    func testLiveGovernorRecomputesOnlyOnEvents() {
        let signals = StubSignals(idleHost())
        let events = ManualPressureEvents()
        let changes = Box<[JobBudget]>([])
        let governor = LiveGovernor(
            request: BudgetRequest(environment: [:]), host: host(signals, events, Lines())
        ) { budget in changes.update { $0.append(budget) } }
        XCTAssertEqual(governor.current, JobBudget(cap: 12, jobs: 12, inject: false))
        XCTAssertEqual(signals.reads, 1)

        events.send(.memory(.warning))
        XCTAssertEqual(governor.current, JobBudget(cap: 12, jobs: 6, inject: true))
        events.send(.memory(.warning))
        events.send(.memory(.critical))
        events.send(.memory(.normal))
        events.send(.thermal(.serious))
        events.send(.thermal(.nominal))
        events.send(.lowPower(true))
        // One reading per event, and one change per different budget.
        XCTAssertEqual(signals.reads, 8)
        XCTAssertEqual(changes.value.map(\.jobs), [6, 3, 12, 9, 12, 6])
        XCTAssertEqual(changes.value.map(\.inject), [true, true, false, true, false, true])

        governor.cancel()
        events.send(.memory(.critical))
        XCTAssertEqual(governor.current.jobs, 6)
        XCTAssertEqual(events.active, 0)
    }

    func testLiveGovernorNeverWaitsAndStaysOffWhenDisabled() {
        let events = ManualPressureEvents()
        let began = Date()
        let narrow = LiveGovernor(
            request: BudgetRequest(environment: [:]), host: host(StubSignals(critical()), events, Lines()))
        XCTAssertEqual(narrow.current, JobBudget(cap: 12, jobs: 3, inject: true))
        XCTAssertLessThan(Date().timeIntervalSince(began), 30)
        narrow.cancel()

        let off = LiveGovernor(
            request: BudgetRequest(environment: ["XBB_GOVERNOR": "0"]),
            host: host(StubSignals(critical()), events, Lines()))
        XCTAssertEqual(off.current, JobBudget(cap: 12, jobs: 12, inject: false))
        XCTAssertEqual(events.subscriptions, 1)
    }

    func testMonitorCountsOneWakeupPerWait() {
        let events = ManualPressureEvents()
        let monitor = PressureMonitor(follow: events.subscribe)
        XCTAssertEqual(monitor.waitForRelief(timeout: 0), AdmissionWait(relief: nil, wakeups: 0, events: 0))
        // Relief that arrives before the wait is kept, so the wait returns at once.
        events.send(.memory(.warning))
        events.send(.memory(.normal))
        let began = Date()
        XCTAssertEqual(monitor.waitForRelief(timeout: 120), AdmissionWait(relief: .warning, wakeups: 1, events: 2))
        XCTAssertLessThan(Date().timeIntervalSince(began), 60)
        monitor.cancel()
        XCTAssertEqual(events.active, 0)
    }

    func testSystemEventSourceSubscribesAndCancels() {
        // No event can be forced here. This only proves that the real sources start and stop cleanly.
        let subscription = PressureSubscription.system { _ in }
        subscription.cancel()
        subscription.cancel()
    }
}
