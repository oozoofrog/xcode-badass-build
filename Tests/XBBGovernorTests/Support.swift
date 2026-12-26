import Foundation
import XCTest

@testable import XBBGovernor

let gibibyte: UInt64 = 1 << 30

/// The audited Mac: 8 performance and 4 efficiency cores, 24 GiB, idle, with ample free memory.
func idleHost() -> HostSnapshot {
    HostSnapshot(
        performanceCores: 8, efficiencyCores: 4, memoryBytes: 24 * gibibyte, reclaimableBytes: 20 * gibibyte,
        swapUsedBytes: 1 * gibibyte, swapTotalBytes: 8 * gibibyte)
}

final class StubSignals: HostSignalSource, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [HostSnapshot]
    private var count = 0

    /// Returns the readings in order and repeats the last one.
    init(_ readings: HostSnapshot...) {
        queue = readings
    }

    var reads: Int { lock.withLock { count } }

    func snapshot() -> HostSnapshot {
        lock.withLock {
            count += 1
            return queue.count > 1 ? queue.removeFirst() : queue[0]
        }
    }
}

/// Delivers only the events a test sends.
final class ManualPressureEvents: PressureEventSource, @unchecked Sendable {
    private let lock = NSLock()
    private var handlers = [Int: @Sendable (PressureEvent) -> Void]()
    private var total = 0

    var subscriptions: Int { lock.withLock { total } }
    var active: Int { lock.withLock { handlers.count } }

    func subscribe(_ handler: @escaping @Sendable (PressureEvent) -> Void) -> any PressureSubscription {
        let id = lock.withLock {
            total += 1
            handlers[total] = handler
            return total
        }
        return Token { [weak self] in self?.remove(id) }
    }

    func send(_ event: PressureEvent) {
        for handler in lock.withLock({ Array(handlers.values) }) { handler(event) }
    }

    private func remove(_ id: Int) {
        lock.withLock { _ = handlers.removeValue(forKey: id) }
    }

    private struct Token: PressureSubscription {
        let action: @Sendable () -> Void
        func cancel() { action() }
    }
}

final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines = [String]()
    private let arrived = DispatchSemaphore(value: 0)

    var all: [String] { lock.withLock { lines } }

    func append(_ line: String) {
        lock.withLock { lines.append(line) }
        arrived.signal()
    }

    func waitForLine(timeout: TimeInterval = 30) -> Bool {
        arrived.wait(timeout: .now() + timeout) == .success
    }
}

final class Box<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value { lock.withLock { stored } }

    func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}
