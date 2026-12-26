import Foundation
import XCTest

@testable import XBBGovernor

/// HOST-DEPENDENT: these cases read the machine that runs them. Every other governor test injects its signals.
final class HostSignalsTests: XCTestCase {
    private struct FixedPower: PowerStateSource {
        let thermal: ThermalLevel
        let lowPowerMode: Bool
    }

    /// An independent reader: the `sysctl` command instead of `sysctlbyname`.
    private func sysctl(_ name: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/sysctl")
        process.arguments = ["-n", name]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testLiveReaderAgreesWithSysctlAndIsPlausible_hostDependent() throws {
        let host = LiveHostSignals().snapshot()
        XCTAssertEqual(String(host.memoryBytes), try sysctl("hw.memsize"))
        XCTAssertEqual(host.memoryBytes, ProcessInfo.processInfo.physicalMemory)
        if let performance = Int(try sysctl("hw.perflevel0.physicalcpu")) {
            XCTAssertEqual(host.performanceCores, performance)
            XCTAssertEqual(host.efficiencyCores, Int(try sysctl("hw.perflevel1.physicalcpu")) ?? 0)
            XCTAssertEqual(String(host.performanceCores + host.efficiencyCores), try sysctl("hw.physicalcpu"))
        } else {
            XCTAssertEqual(host.performanceCores, ProcessInfo.processInfo.activeProcessorCount)
            XCTAssertEqual(host.efficiencyCores, 0)
        }
        XCTAssertGreaterThan(host.reclaimableBytes, 0)
        XCTAssertLessThanOrEqual(host.reclaimableBytes, host.memoryBytes)
        XCTAssertLessThanOrEqual(host.swapUsedBytes, host.swapTotalBytes)
        XCTAssertEqual(host.thermal, ThermalLevel(ProcessInfo.processInfo.thermalState))
        XCTAssertEqual(host.lowPowerMode, ProcessInfo.processInfo.isLowPowerModeEnabled)
        // The level can change between two readings, so only its domain is checked against the kernel.
        XCTAssertTrue(["1", "2", "4"].contains(try sysctl("kern.memorystatus_vm_pressure_level")))
        XCTAssertTrue([PressureLevel.normal, .warning, .critical].contains(host.pressure))
    }

    func testReclaimableCountsSpeculativePagesOnce_hostDependent() throws {
        let (statistics, pageSize) = try XCTUnwrap(LiveHostSignals.virtualMemory())
        XCTAssertEqual(String(pageSize), try sysctl("hw.pagesize"))
        // The kernel reports speculative pages inside free_count.
        XCTAssertGreaterThanOrEqual(statistics.free_count, statistics.speculative_count)
        let reclaimable = try XCTUnwrap(LiveHostSignals.reclaimableBytes())
        XCTAssertEqual(reclaimable % pageSize, 0)
        XCTAssertLessThanOrEqual(reclaimable, ProcessInfo.processInfo.physicalMemory)
    }

    /// The Mac the roadmap was audited on. On another model this case is skipped, not failed.
    func testAuditedMacValues_hostDependent() throws {
        let model = try sysctl("hw.model")
        try XCTSkipUnless(model == "Mac16,11", "Reference values belong to Mac16,11, this is \(model)")
        try XCTSkipUnless(
            ProcessInfo.processInfo.physicalMemory == 25_769_803_776, "Reference values belong to the 24 GiB model")
        let host = LiveHostSignals().snapshot()
        XCTAssertEqual(host.performanceCores, 8)
        XCTAssertEqual(host.efficiencyCores, 4)
        XCTAssertEqual(host.memoryBytes, 25_769_803_776)
        XCTAssertEqual(
            Budget.compute(host: HostSnapshot(
                performanceCores: host.performanceCores, efficiencyCores: host.efficiencyCores,
                memoryBytes: host.memoryBytes, reclaimableBytes: host.memoryBytes)).cap, 12)
    }

    func testPowerStateIsInjectable() {
        let host = LiveHostSignals(power: FixedPower(thermal: .critical, lowPowerMode: true)).snapshot()
        XCTAssertEqual(host.thermal, .critical)
        XCTAssertTrue(host.lowPowerMode)
        XCTAssertEqual(ThermalLevel(.nominal), .nominal)
        XCTAssertEqual(ThermalLevel(.fair), .fair)
        XCTAssertEqual(ThermalLevel(.serious), .serious)
        XCTAssertEqual(ThermalLevel(.critical), .critical)
    }

    func testUnknownSysctlIsAbsent() {
        XCTAssertNil(LiveHostSignals.sysctl("xbb.no.such.name", Int32.self))
        // A size that does not match the kernel's value is rejected instead of being reinterpreted.
        XCTAssertNil(LiveHostSignals.sysctl("hw.memsize", Int32.self))
    }
}
