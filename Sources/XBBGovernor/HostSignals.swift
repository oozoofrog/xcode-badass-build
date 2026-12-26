import Darwin
import Foundation

/// Values of `kern.memorystatus_vm_pressure_level`.
public enum PressureLevel: Int, Sendable, Equatable {
    case normal = 1
    case warning = 2
    case critical = 4
}

public enum ThermalLevel: Int, Sendable, Equatable {
    case nominal, fair, serious, critical

    public init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .nominal
        }
    }
}

/// One reading of every host input of the budget.
public struct HostSnapshot: Sendable, Equatable {
    public var performanceCores: Int
    public var efficiencyCores: Int
    public var memoryBytes: UInt64
    public var pressure: PressureLevel
    /// Free, inactive, purgeable and speculative pages, in bytes.
    public var reclaimableBytes: UInt64
    public var swapUsedBytes: UInt64
    public var swapTotalBytes: UInt64
    public var thermal: ThermalLevel
    public var lowPowerMode: Bool

    public init(
        performanceCores: Int, efficiencyCores: Int, memoryBytes: UInt64, pressure: PressureLevel = .normal,
        reclaimableBytes: UInt64, swapUsedBytes: UInt64 = 0, swapTotalBytes: UInt64 = 0,
        thermal: ThermalLevel = .nominal, lowPowerMode: Bool = false
    ) {
        self.performanceCores = performanceCores
        self.efficiencyCores = efficiencyCores
        self.memoryBytes = memoryBytes
        self.pressure = pressure
        self.reclaimableBytes = reclaimableBytes
        self.swapUsedBytes = swapUsedBytes
        self.swapTotalBytes = swapTotalBytes
        self.thermal = thermal
        self.lowPowerMode = lowPowerMode
    }
}

public protocol HostSignalSource: Sendable {
    func snapshot() -> HostSnapshot
}

/// Thermal state and low power mode, separated so a test can replace `ProcessInfo`.
public protocol PowerStateSource: Sendable {
    var thermal: ThermalLevel { get }
    var lowPowerMode: Bool { get }
}

public struct ProcessPowerState: PowerStateSource {
    public init() {}
    public var thermal: ThermalLevel { ThermalLevel(ProcessInfo.processInfo.thermalState) }
    public var lowPowerMode: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }
}

/// Reads the kernel directly. No subprocess, and one call per signal.
public struct LiveHostSignals: HostSignalSource {
    private let power: any PowerStateSource

    public init(power: any PowerStateSource = ProcessPowerState()) {
        self.power = power
    }

    public func snapshot() -> HostSnapshot {
        let cores = Self.coreCounts()
        let swap = Self.swapUsage()
        return HostSnapshot(
            performanceCores: cores.performance, efficiencyCores: cores.efficiency,
            memoryBytes: Self.sysctl("hw.memsize", UInt64.self) ?? ProcessInfo.processInfo.physicalMemory,
            pressure: Self.pressureLevel(), reclaimableBytes: Self.reclaimableBytes() ?? 0,
            swapUsedBytes: swap.used, swapTotalBytes: swap.total,
            thermal: power.thermal, lowPowerMode: power.lowPowerMode)
    }

    static func sysctl<T>(_ name: String, _ type: T.Type) -> T? {
        var size = MemoryLayout<T>.size
        let value = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { value.deallocate() }
        guard sysctlbyname(name, value, &size, nil, 0) == 0, size == MemoryLayout<T>.size else { return nil }
        return value.pointee
    }

    /// A Mac without performance levels reports every active core as a performance core.
    static func coreCounts() -> (performance: Int, efficiency: Int) {
        guard let performance = sysctl("hw.perflevel0.physicalcpu", Int32.self), performance > 0 else {
            return (ProcessInfo.processInfo.activeProcessorCount, 0)
        }
        let efficiency = sysctl("hw.perflevel1.physicalcpu", Int32.self) ?? 0
        return (Int(performance), Int(max(0, efficiency)))
    }

    /// An unreadable or unknown level is treated as normal, so a failed read never slows a build.
    static func pressureLevel() -> PressureLevel {
        sysctl("kern.memorystatus_vm_pressure_level", Int32.self).flatMap { PressureLevel(rawValue: Int($0)) }
            ?? .normal
    }

    static func swapUsage() -> (used: UInt64, total: UInt64) {
        guard let usage = sysctl("vm.swapusage", xsw_usage.self) else { return (0, 0) }
        return (usage.xsu_used, usage.xsu_total)
    }

    static func virtualMemory() -> (statistics: vm_statistics64, pageSize: UInt64)? {
        var statistics = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &statistics) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        var pageSize = vm_size_t(0)
        guard result == KERN_SUCCESS, host_page_size(host, &pageSize) == KERN_SUCCESS else { return nil }
        return (statistics, UInt64(pageSize))
    }

    /// `free_count` of `HOST_VM_INFO64` already contains the speculative pages
    /// (`vm_stat` prints `free_count - speculative_count` as "Pages free"). Count them once.
    static func reclaimableBytes() -> UInt64? {
        guard let (statistics, pageSize) = virtualMemory() else { return nil }
        let speculative = UInt64(statistics.speculative_count)
        let free = UInt64(statistics.free_count) - min(UInt64(statistics.free_count), speculative)
        let pages = free + UInt64(statistics.inactive_count) + UInt64(statistics.purgeable_count) + speculative
        return pages * pageSize
    }
}
