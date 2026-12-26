import Dispatch
import Foundation

public enum PressureEvent: Sendable, Equatable {
    case memory(PressureLevel)
    case thermal(ThermalLevel)
    case lowPower(Bool)
}

public protocol PressureSubscription: Sendable {
    func cancel()
}

/// Delivers host changes as they happen. A test replaces this with a manual source.
public protocol PressureEventSource: Sendable {
    func subscribe(_ handler: @escaping @Sendable (PressureEvent) -> Void) -> any PressureSubscription
}

/// The kernel memory-pressure source and the `ProcessInfo` notifications.
public struct SystemPressureEvents: PressureEventSource {
    public init() {}

    public func subscribe(_ handler: @escaping @Sendable (PressureEvent) -> Void) -> any PressureSubscription {
        let queue = DispatchQueue(label: "xbb.governor.pressure")
        let memory = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: queue)
        memory.setEventHandler { [weak memory] in
            guard let memory else { return }
            let event = memory.data
            let level: PressureLevel =
                event.contains(.critical) ? .critical : (event.contains(.warning) ? .warning : .normal)
            handler(.memory(level))
        }
        memory.resume()
        // Foundation posts thermal and power changes only after the state has been read once.
        _ = ProcessInfo.processInfo.thermalState
        _ = ProcessInfo.processInfo.isLowPowerModeEnabled
        let center = NotificationCenter.default
        let delivery = OperationQueue()
        delivery.underlyingQueue = queue
        let observers = [
            center.addObserver(
                forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: delivery
            ) { _ in handler(.thermal(ThermalLevel(ProcessInfo.processInfo.thermalState))) },
            center.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: delivery) { _ in
                handler(.lowPower(ProcessInfo.processInfo.isLowPowerModeEnabled))
            },
        ]
        return Subscription(memory: memory, observers: observers)
    }

    private final class Subscription: PressureSubscription, @unchecked Sendable {
        private let lock = NSLock()
        private var memory: (any DispatchSourceMemoryPressure)?
        private var observers: [any NSObjectProtocol]

        init(memory: any DispatchSourceMemoryPressure, observers: [any NSObjectProtocol]) {
            self.memory = memory
            self.observers = observers
        }

        func cancel() {
            lock.lock()
            let source = memory
            let tokens = observers
            memory = nil
            observers = []
            lock.unlock()
            source?.cancel()
            tokens.forEach(NotificationCenter.default.removeObserver)
        }

        deinit { cancel() }
    }
}

/// The result of one admission wait.
public struct AdmissionWait: Sendable, Equatable {
    /// The memory-pressure level that ended the wait. `nil` after the maximum wait.
    public let relief: PressureLevel?
    /// How often the waiting thread resumed. An event-driven wait resumes at most once.
    public let wakeups: Int
    /// Every event delivered during the wait, including the ones that did not end it.
    public let events: Int

    public var timedOut: Bool { relief == nil }
}

/// Follows pressure events. It blocks in the kernel and never samples on a timer.
public final class PressureMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private let relieved = DispatchSemaphore(value: 0)
    private var relief: PressureLevel?
    private var events = 0
    private var subscription: (any PressureSubscription)?

    public init(events source: any PressureEventSource = SystemPressureEvents()) {
        subscription = source.subscribe { [weak self] event in self?.receive(event) }
    }

    deinit { subscription?.cancel() }

    public func cancel() {
        lock.lock()
        let active = subscription
        subscription = nil
        lock.unlock()
        active?.cancel()
    }

    private func receive(_ event: PressureEvent) {
        lock.lock()
        events += 1
        var first = false
        // Only memory pressure below critical ends an admission wait.
        if case .memory(let level) = event, level != .critical, relief == nil {
            relief = level
            first = true
        }
        lock.unlock()
        if first { relieved.signal() }
    }

    /// Blocks until memory pressure falls below critical or `timeout` seconds pass.
    /// One kernel wait: no loop and no timer tick. Call it once per monitor.
    public func waitForRelief(timeout: TimeInterval) -> AdmissionWait {
        var wakeups = 0
        if timeout > 0 {
            _ = relieved.wait(timeout: .now() + timeout)
            wakeups += 1
        }
        lock.lock()
        defer { lock.unlock() }
        return AdmissionWait(relief: relief, wakeups: wakeups, events: events)
    }
}
