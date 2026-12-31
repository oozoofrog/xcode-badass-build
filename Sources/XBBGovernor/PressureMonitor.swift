import Dispatch
import Foundation

public enum PressureEvent: Sendable, Equatable {
    case memory(PressureLevel)
    case thermal(ThermalLevel)
    case lowPower(Bool)
}

/// Delivers host changes to one handler until it is cancelled.
public final class PressureSubscription: @unchecked Sendable {
    private let lock = NSLock()
    private var stop: (@Sendable () -> Void)?

    public init(cancel: @escaping @Sendable () -> Void) { stop = cancel }

    deinit { cancel() }

    public func cancel() {
        lock.lock()
        let action = stop
        stop = nil
        lock.unlock()
        action?()
    }

    /// Follows the kernel memory-pressure source and the `ProcessInfo` notifications.
    public static func system(_ handler: @escaping @Sendable (PressureEvent) -> Void) -> PressureSubscription {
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
        nonisolated(unsafe) let observers = [
            center.addObserver(
                forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: delivery
            ) { _ in handler(.thermal(ThermalLevel(ProcessInfo.processInfo.thermalState))) },
            center.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: delivery) { _ in
                handler(.lowPower(ProcessInfo.processInfo.isLowPowerModeEnabled))
            },
        ]
        return PressureSubscription {
            memory.cancel()
            observers.forEach(NotificationCenter.default.removeObserver)
        }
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
    private var subscription: PressureSubscription?

    public init(
        follow: (@escaping @Sendable (PressureEvent) -> Void) -> PressureSubscription = PressureSubscription.system
    ) {
        subscription = follow { [weak self] event in self?.receive(event) }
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
