import Foundation

public struct BudgetRequest: Sendable {
    public let environment: [String: String]
    public let otherLeaseJobs: [Int]

    public init(environment: [String: String] = ProcessInfo.processInfo.environment, otherLeaseJobs: [Int] = []) {
        self.environment = environment
        self.otherLeaseJobs = otherLeaseJobs
    }
}

public struct JobBudget: Sendable, Equatable {
    public let cap: Int
    public let jobs: Int
    public let inject: Bool

    public init(cap: Int, jobs: Int, inject: Bool) {
        self.cap = cap
        self.jobs = jobs
        self.inject = inject
    }
}

/// Where the governor reads the host. The live value reads the kernel; a test gives its own readings and events.
public struct GovernorHost: Sendable {
    public var read: @Sendable () -> HostSnapshot
    public var follow: @Sendable (@escaping @Sendable (PressureEvent) -> Void) -> PressureSubscription
    public var constants: BudgetConstants
    /// Receives the one line that announces an admission wait.
    public var log: @Sendable (String) -> Void

    public init(
        read: @escaping @Sendable () -> HostSnapshot = HostSnapshot.current,
        follow: @escaping @Sendable (@escaping @Sendable (PressureEvent) -> Void) -> PressureSubscription =
            PressureSubscription.system,
        constants: BudgetConstants = .default, log: @escaping @Sendable (String) -> Void = GovernorHost.standardError
    ) {
        self.read = read
        self.follow = follow
        self.constants = constants
        self.log = log
    }

    public static var live: GovernorHost { GovernorHost() }

    public static let standardError: @Sendable (String) -> Void = { line in
        FileHandle.standardError.write(Data("\(ProcessInfo.processInfo.processName): \(line)\n".utf8))
    }
}

public struct BudgetDecision: Sendable, Equatable {
    public let budget: JobBudget
    /// `nil` when the run was admitted without waiting.
    public let admission: AdmissionWait?
}

public enum Governor {
    /// The job budget of a run that is about to start. While memory pressure is critical this
    /// blocks until the pressure eases or `XBB_PRESSURE_WAIT_MAX` seconds pass. It never fails.
    public static func budget(_ request: BudgetRequest) -> JobBudget {
        decide(request, host: .live).budget
    }

    public static func budget(_ request: BudgetRequest, host: GovernorHost) -> JobBudget {
        decide(request, host: host).budget
    }

    /// `admit: false` returns the budget of the current reading without waiting, for a
    /// caller that follows later changes itself (`LiveGovernor`).
    public static func decide(_ request: BudgetRequest, host: GovernorHost, admit: Bool = true) -> BudgetDecision {
        let settings = GovernorSettings(environment: request.environment)
        func budget(_ snapshot: HostSnapshot) -> JobBudget {
            Budget.compute(
                host: snapshot, otherLeaseJobs: request.otherLeaseJobs, settings: settings, constants: host.constants)
        }
        var snapshot = host.read()
        guard admit, settings.enabled, snapshot.pressure == .critical, settings.pressureWaitMax > 0 else {
            return BudgetDecision(budget: budget(snapshot), admission: nil)
        }
        // Subscribe before the second reading, so relief between the two is not missed.
        let monitor = PressureMonitor(follow: host.follow)
        defer { monitor.cancel() }
        snapshot = host.read()
        guard snapshot.pressure == .critical else { return BudgetDecision(budget: budget(snapshot), admission: nil) }
        host.log(
            "memory pressure is critical; waiting up to \(Self.seconds(settings.pressureWaitMax)) s before starting")
        let wait = monitor.waitForRelief(timeout: settings.pressureWaitMax)
        snapshot = host.read()
        // The event that ended the wait is newer than a reading taken while it was delivered.
        if let relief = wait.relief { snapshot.pressure = relief }
        return BudgetDecision(budget: budget(snapshot), admission: wait)
    }

    private static func seconds(_ value: TimeInterval) -> String {
        value == value.rounded() ? String(Int(value)) : String(value)
    }
}

/// Keeps a budget current for a process that can change its width while it runs.
/// It recomputes only when the host delivers a pressure, thermal or power event.
public final class LiveGovernor: @unchecked Sendable {
    private let lock = NSLock()
    private let request: BudgetRequest
    private let host: GovernorHost
    private let onChange: @Sendable (JobBudget) -> Void
    private var budget: JobBudget
    private var subscription: PressureSubscription?

    public init(
        request: BudgetRequest = BudgetRequest(), host: GovernorHost = .live,
        onChange: @escaping @Sendable (JobBudget) -> Void = { _ in }
    ) {
        self.request = request
        self.host = host
        self.onChange = onChange
        budget = Governor.decide(request, host: host, admit: false).budget
        guard GovernorSettings(environment: request.environment).enabled else { return }
        subscription = host.follow { [weak self] event in self?.receive(event) }
    }

    deinit { subscription?.cancel() }

    public var current: JobBudget {
        lock.lock()
        defer { lock.unlock() }
        return budget
    }

    public func cancel() {
        lock.lock()
        let active = subscription
        subscription = nil
        lock.unlock()
        active?.cancel()
    }

    private func receive(_ event: PressureEvent) {
        var snapshot = host.read()
        switch event {
        case .memory(let level): snapshot.pressure = level
        case .thermal(let level): snapshot.thermal = level
        case .lowPower(let enabled): snapshot.lowPowerMode = enabled
        }
        let next = Budget.compute(
            host: snapshot, otherLeaseJobs: request.otherLeaseJobs,
            settings: GovernorSettings(environment: request.environment), constants: host.constants)
        lock.lock()
        let changed = next != budget
        budget = next
        lock.unlock()
        if changed { onChange(next) }
    }
}
