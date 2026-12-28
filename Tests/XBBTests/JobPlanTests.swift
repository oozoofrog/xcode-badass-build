import Foundation
import XBBGovernor
import XCTest

@testable import XBB

/// The live limit is pinned or injected in every case, so no result depends on the load of this Mac.
final class JobPlanTests: XCTestCase {
    private func budget(_ jobs: Int?) -> JobBudget {
        JobBudget(cap: 12, jobs: jobs ?? 12, inject: jobs != nil)
    }

    // MARK: - Limit

    func testLimitNarrowsWidthsAndNeverExceedsThePlan() {
        let limit = LiveJobLimit()
        XCTAssertEqual(limit.width(for: 8), 8)
        XCTAssertEqual(limit.width(for: 32), 32)
        limit.apply(budget(3))
        XCTAssertEqual(limit.width(for: 8), 3)
        XCTAssertEqual(limit.width(for: 2), 2)
        limit.apply(budget(0))
        XCTAssertEqual(limit.width(for: 8), 1)
        // The budget equals the core count: no limit, so `--jobs 32` stays 32 on an idle host.
        limit.apply(budget(nil))
        XCTAssertEqual(limit.width(for: 32), 32)
        limit.apply(budget(3))
        limit.pin(5)
        XCTAssertEqual(limit.width(for: 8), 5)
        limit.pin(nil)
        XCTAssertEqual(limit.width(for: 8), 8)
        limit.unpin()
        XCTAssertEqual(limit.width(for: 8), 3)
    }

    func testWrapperBudgetAndKillSwitch() {
        let inherited = LiveJobLimit(environment: ["XBB_JOBS": "5"])
        XCTAssertEqual(inherited.width(for: 8), 5)
        XCTAssertEqual(inherited.width(for: 4), 4)
        inherited.apply(budget(3))
        XCTAssertEqual(inherited.width(for: 8), 3)
        inherited.apply(budget(7))
        XCTAssertEqual(inherited.width(for: 8), 5)
        inherited.apply(budget(nil))
        XCTAssertEqual(inherited.width(for: 8), 5)
        for invalid in ["0", "-4", "all"] {
            XCTAssertEqual(LiveJobLimit(environment: ["XBB_JOBS": invalid]).width(for: 8), 8, invalid)
        }
        let events = Events()
        let off = LiveJobLimit(
            environment: ["XBB_GOVERNOR": "0", "XBB_JOBS": "5"],
            host: GovernorHost(signals: Signals(.critical), events: events))
        XCTAssertEqual(off.width(for: 8), 8)
        XCTAssertEqual(events.subscriptions, 0)
    }

    func testLimitFollowsGovernorEvents() {
        let events = Events()
        let signals = Signals(.critical)
        let began = Date()
        let limit = LiveJobLimit(environment: [:], host: GovernorHost(signals: signals, events: events))
        let workers = BuildWorkers(planJobs: 12, limit: limit)
        // The engine starts narrow under critical pressure. It does not wait for admission.
        XCTAssertLessThan(Date().timeIntervalSince(began), 30)
        XCTAssertEqual(limit.width(for: 12), 3)
        XCTAssertEqual(workers.width, 3)
        signals.set(.warning)
        events.send(.memory(.warning))
        XCTAssertEqual(limit.width(for: 12), 6)
        XCTAssertEqual(workers.width, 6)
        signals.set(.normal)
        events.send(.memory(.normal))
        XCTAssertEqual(limit.width(for: 12), 12)
        XCTAssertEqual(workers.width, 12)
        events.send(.thermal(.serious))
        XCTAssertEqual(workers.width, 9)
        XCTAssertEqual(limit.width(for: 4), 4)
    }

    func testOptionsSplitPlanJobsFromLiveJobs() throws {
        let limit = LiveJobLimit.shared
        defer { limit.unpin() }
        limit.pin(2)
        let options = try Options(["build", "--project", "/tmp/App.xcodeproj", "--jobs", "6"])
        XCTAssertEqual(options.jobs, 6)
        XCTAssertEqual(options.planJobs, 6)
        XCTAssertEqual(options.liveJobs, 2)
        XCTAssertEqual(options.driverJobs(activeSwiftTargets: 1), 2)
        XCTAssertEqual(options.workers.width, 2)
        // The pool was created narrow, and still widens to the plan value.
        limit.pin(nil)
        XCTAssertEqual(options.planJobs, 6)
        XCTAssertEqual(options.liveJobs, 6)
        XCTAssertEqual(options.driverJobs(activeSwiftTargets: 1), 6)
        XCTAssertEqual(options.driverJobs(activeSwiftTargets: 4), 1)
        XCTAssertEqual(options.workers.width, 6)
        limit.pin(9)
        XCTAssertEqual(options.liveJobs, 6)
        XCTAssertEqual(options.workers.width, 6)
        limit.pin(4)
        XCTAssertEqual(options.liveJobs, 4)
        XCTAssertEqual(options.workers.width, 4)
        // `Options.liveJobs(for:)` announces its plan value to the next pool of this thread, once.
        XCTAssertEqual(Options.liveJobs(for: 9), 4)
        let claimed = BuildWorkers(4)
        let unclaimed = BuildWorkers(4)
        XCTAssertEqual(BuildWorkers(7).width, 4)
        limit.pin(nil)
        XCTAssertEqual(claimed.width, 9)
        XCTAssertEqual(unclaimed.width, 4)
        XCTAssertEqual(try Options(["build", "--project", "/tmp/App.xcodeproj"]).planJobs, Options.defaultJobs)
    }

    // MARK: - Driver jobs

    func testOverlappingSwiftDriversRespectOutstandingJobs() async throws {
        LiveJobLimit.shared.pin(6)
        defer { LiveJobLimit.shared.unpin() }
        let options = try Options(["build", "--project", "/tmp/App.xcodeproj", "--jobs", "8"])
        let active = ActiveSwiftCompilations()
        let first = await active.begin(options: options, maxJobs: 2)
        let second = await active.begin(options: options, maxJobs: 8)
        let third = await active.begin(options: options, maxJobs: 8)
        XCTAssertEqual([first, second, third], [2, 3, 1])
        XCTAssertEqual(first + second + third, options.liveJobs)
        async let next = active.begin(options: options, maxJobs: 8)
        active.finish(jobs: first)
        let fourth = await next
        XCTAssertEqual(second + third + fourth, options.liveJobs)
        active.finish(jobs: second)
        active.finish(jobs: third)
        active.finish(jobs: fourth)
        let solo = await active.begin(options: options, maxJobs: 8)
        XCTAssertEqual(solo, options.liveJobs)
        active.finish(jobs: solo)
    }

    func testEmbedBatchWidthTracksLiveLimitAndStaysPositive() throws {
        let options = try Options(["build", "--project", "/tmp/App.xcodeproj", "--jobs", "8"])
        defer { LiveJobLimit.shared.unpin() }
        LiveJobLimit.shared.pin(1)
        XCTAssertEqual(Compiler.embedBatchWidth(itemCount: 100, options: options), 32)
        LiveJobLimit.shared.pin(8)
        XCTAssertEqual(Compiler.embedBatchWidth(itemCount: 1, options: options), 1)
        XCTAssertEqual(Compiler.embedBatchWidth(itemCount: 9, options: options), 2)
    }

    func testDriverJobSharesNeverExceedLiveJobs() {
        for liveJobs in 1...64 {
            for targets in 1...liveJobs {
                let share = DriverJobs.share(liveJobs: liveJobs, activeSwiftTargets: targets)
                XCTAssertGreaterThanOrEqual(share, 1)
                XCTAssertLessThanOrEqual(share * targets, liveJobs, "\(liveJobs) jobs, \(targets) targets")
                // Nothing larger fits: one more job per target would exceed the limit.
                XCTAssertGreaterThan((share + 1) * targets, liveJobs, "\(liveJobs) jobs, \(targets) targets")
            }
            // More targets than jobs: a driver cannot run with no job, so each still gets one.
            XCTAssertEqual(DriverJobs.share(liveJobs: liveJobs, activeSwiftTargets: liveJobs + 5), 1)
            XCTAssertEqual(DriverJobs.share(liveJobs: liveJobs, activeSwiftTargets: 0), liveJobs)
        }
        XCTAssertEqual(DriverJobs.share(liveJobs: 12, activeSwiftTargets: 1), 12)
        XCTAssertEqual(DriverJobs.share(liveJobs: 12, activeSwiftTargets: 5), 2)
        XCTAssertEqual(DriverJobs.share(liveJobs: 0, activeSwiftTargets: 3), 1)
    }

    /// Done 5 at the driver: the same request with only `-j` changed must skip every input.
    /// An object or `.swiftdeps` timestamp alone is a weak signal, because a frontend that
    /// produces the same output leaves the file in place. The driver's remarks are the strong one.
    func testChangingOnlyDriverJobsKeepsTheIncrementalRecord() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "Driver jobs \(UUID())")
        defer { try? files.removeItem(at: root) }
        try mkdir(root)
        let runner = Runner(directory: root, verbose: false)
        let swiftc = try runner.execute("/usr/bin/xcrun", ["--find", "swiftc"], capture: true)
        let sdk = try runner.execute("/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-path"], capture: true)
        let sources = (0..<8).map { root.appending(path: "File\($0).swift") }
        var outputs = ["": ["swift-dependencies": root.appending(path: "master.swiftdeps").path]]
        for (index, file) in sources.enumerated() {
            try Data("func value\(index)() -> Int { \(index) }\n".utf8).write(to: file)
            let base = root.appending(path: "swift-\(index)").path
            outputs[file.path] = ["object": base + ".o", "swift-dependencies": base + ".swiftdeps"]
        }
        try Data("@main struct Main { static func main() { print(value3()) } }\n".utf8).write(to: sources[0])
        let map = root.appending(path: "outputs.json")
        try JSONEncoder().encode(outputs).write(to: map)
        let binary = root.appending(path: "Probe")

        struct Run {
            let skipped: Int
            let disabled: Bool
            let rewritten: [Int]
            let output: String
        }
        func stamps() -> [Date?] {
            sources.indices.map {
                let object = root.appending(path: "swift-\($0).o")
                return try? object.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }
        }
        // The engine's flags at Sources/XBB/Compiler.swift:473, plus the driver's own explanation.
        func drive(jobs: Int, _ extra: [String] = []) throws -> Run {
            let before = stamps()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: swiftc)
            process.arguments =
                [
                    "-sdk", sdk, "-target", SDK.macosx.triple("14.0"), "-module-name", "Probe", "-Onone",
                    "-parse-as-library", "-emit-module", "-emit-module-path",
                    root.appending(path: "Probe.swiftmodule").path,
                    "-emit-executable", "-incremental", "-enable-batch-mode", "-enable-incremental-file-hashing",
                    "-j\(jobs)", "-driver-show-incremental", "-output-file-map", map.path, "-o", binary.path,
                ] + extra + sources.map(\.path)
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let log = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, log)
            let after = stamps()
            return Run(
                skipped: log.components(separatedBy: "Skipping input:").count - 1,
                disabled: log.contains("Incremental compilation has been disabled"),
                rewritten: sources.indices.filter { before[$0] != after[$0] },
                output: try runner.execute(binary.path, [], capture: true))
        }

        let fresh = try drive(jobs: 4)
        XCTAssertEqual(fresh.rewritten, Array(sources.indices))
        XCTAssertEqual(fresh.output, "3")
        // 4 is the control: the same request again.
        for jobs in [4, 2, 8, 1] {
            let run = try drive(jobs: jobs)
            XCTAssertEqual(run.skipped, sources.count, "-j\(jobs)")
            XCTAssertFalse(run.disabled, "-j\(jobs)")
            XCTAssertEqual(run.rewritten, [], "-j\(jobs)")
        }
        try Data("func value3() -> Int { 333 }\n".utf8).write(to: sources[3])
        let edited = try drive(jobs: 6)
        XCTAssertEqual(edited.skipped, sources.count - 1)
        XCTAssertFalse(edited.disabled)
        XCTAssertEqual(edited.rewritten, [3])
        XCTAssertEqual(edited.output, "333")
        // Sensitivity: an argument that does affect compilation must be reported as such,
        // or the checks above would pass for any driver.
        let flagged = try drive(jobs: 6, ["-DPROBE"])
        XCTAssertTrue(flagged.disabled)
        XCTAssertEqual(flagged.skipped, 0)
        let settled = try drive(jobs: 3, ["-DPROBE"])
        XCTAssertEqual(settled.skipped, sources.count)
        XCTAssertFalse(settled.disabled)
    }

    // MARK: - Engine

    /// Collects stdout and stderr of this process and its children while `body` runs.
    @MainActor private func captured<T: Sendable>(_ body: @MainActor () async throws -> T) async throws -> (T, String) {
        let file = FileManager.default.temporaryDirectory.appending(path: "xbb-capture-\(UUID()).log")
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: nil))
        defer { try? FileManager.default.removeItem(at: file) }
        fflush(nil)
        let saved = (dup(STDOUT_FILENO), dup(STDERR_FILENO))
        let log = open(file.path, O_WRONLY | O_APPEND)
        dup2(log, STDOUT_FILENO)
        dup2(log, STDERR_FILENO)
        close(log)
        func restore() {
            fflush(nil)
            dup2(saved.0, STDOUT_FILENO)
            dup2(saved.1, STDERR_FILENO)
            close(saved.0)
            close(saved.1)
        }
        do {
            let value = try await body()
            restore()
            return (value, String(decoding: try Data(contentsOf: file), as: UTF8.self))
        } catch {
            restore()
            throw error
        }
    }

    /// Done 4 and Done 5 in the engine: `liveJobs` changes the driver's `-j` and nothing in the plan.
    @MainActor func testPlanDigestAndBatchCountIgnoreLiveJobs() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "Job plan \(UUID())")
        defer { try? files.removeItem(at: root) }
        let work = root.appending(path: "work")
        try mkdir(root.appending(path: "Sources"))
        let limit = LiveJobLimit.shared
        defer { limit.unpin() }

        let setup = Runner(directory: root, verbose: false)
        let swift = try setup.execute("/usr/bin/xcrun", ["--find", "swiftc"], capture: true)
        let tools = try Toolchain(.macosx, bin: URL(fileURLWithPath: swift).deletingLastPathComponent(), runner: setup)
        let sources = (0..<12).map { root.appending(path: "Sources/File\($0).swift") }
        for (index, file) in sources.enumerated() {
            let padding = String(repeating: " ", count: index < 4 ? 1000 : 0)
            try Data("func value\(index)() -> Int { \(index) }\(padding)\n".utf8).write(to: file)
        }
        try Data("@main struct Main { static func main() { print(value5()) } }".utf8).write(to: sources[11])
        let target = BuildTarget(
            name: "Example", settings: ["SWIFT_COMPILATION_MODE": "singlefile"], sources: sources,
            resources: [], frameworks: [], dependencies: [], packages: [], isApp: true)
        let options = try Options([
            "build", "--project", root.appending(path: "App.xcodeproj").path,
            "--mode", "balanced", "--jobs", "4", "--verbose",
        ])
        XCTAssertEqual(options.planJobs, 4)

        struct Outcome {
            let event: CompileEvent
            let record: String
            let plan: String
            let output: String
            let log: String
            var driver: String? {
                log.split(separator: "\n").first { $0.contains("/swiftc ") && $0.contains(" -incremental ") }
                    .map(String.init)
            }
            var skipped: Int { log.components(separatedBy: "Skipping input:").count - 1 }
        }
        func compile(live: Int?) async throws -> Outcome {
            limit.pin(live)
            XCTAssertEqual(options.liveJobs, live ?? 4)
            try mkdir(work)
            let trace = BuildTrace(["Example"])
            let runner = Runner(directory: root, verbose: true, trace: trace, owner: "Example")
            let compiler = Compiler(
                target: target, settings: target.settings, options: options, tools: tools, runner: runner,
                work: work, triple: SDK.macosx.triple("14.0"), libraries: [])
            let (binary, log) = try await captured { try await compiler.compile(generated: []).binary }
            let events = trace.snapshot().1
            XCTAssertEqual(events.count, 1)
            return Outcome(
                event: try XCTUnwrap(events.first),
                record: try XCTUnwrap(Record.read(work.appending(path: "compile.json"))).input,
                plan: try String(contentsOf: work.appending(path: "plan"), encoding: .utf8),
                output: try setup.execute(binary.path, [], capture: true), log: log)
        }

        // liveJobs 3 of planJobs 4.
        let fresh = try await compile(live: 3)
        XCTAssertEqual(fresh.event.reason, "fresh")
        XCTAssertEqual(fresh.event.batches, 4)
        XCTAssertEqual(fresh.output, "5")
        XCTAssertEqual(fresh.driver?.contains(" -j3 "), true, fresh.driver ?? fresh.log)
        XCTAssertEqual(fresh.driver?.contains(" -driver-batch-count 4 "), true, fresh.driver ?? fresh.log)

        // The same inputs at another live width are the same compilation: nothing runs.
        let unchanged = try await compile(live: 1)
        XCTAssertEqual(unchanged.event.reason, "unchanged")
        XCTAssertNil(unchanged.driver)
        XCTAssertEqual(unchanged.record, fresh.record)
        XCTAssertEqual(unchanged.plan, fresh.plan)

        // A body edit compiled with another `-j`: the driver keeps its graph and compiles one file.
        try Data("func value5() -> Int { 555 }\n".utf8).write(to: sources[5])
        let edited = try await compile(live: 2)
        XCTAssertEqual(edited.event.reason, "source-edit")
        XCTAssertEqual(edited.event.rewrittenObjects, [5])
        XCTAssertEqual(edited.event.batches, 4)
        XCTAssertEqual(edited.event.batchSeed, fresh.event.batchSeed)
        XCTAssertEqual(edited.output, "555")
        XCTAssertEqual(edited.driver?.contains(" -j2 "), true, edited.driver ?? edited.log)
        XCTAssertEqual(edited.skipped, sources.count - 1, edited.log)
        XCTAssertFalse(edited.log.contains("Incremental compilation has been disabled"), edited.log)
        XCTAssertEqual(edited.plan, fresh.plan)
        XCTAssertNotEqual(edited.record, fresh.record)

        // Fresh builds of the same sources at the plan width and at one job write the same
        // record input, plan digest and batch count as the build at two jobs.
        for live in [nil, 1] {
            try resetDirectory(work)
            let rebuilt = try await compile(live: live)
            XCTAssertEqual(rebuilt.event.reason, "fresh")
            XCTAssertEqual(rebuilt.driver?.contains(" -j\(live ?? 4) "), true, rebuilt.driver ?? rebuilt.log)
            XCTAssertEqual(rebuilt.event.batches, 4)
            XCTAssertEqual(rebuilt.record, edited.record)
            XCTAssertEqual(rebuilt.plan, fresh.plan)
            XCTAssertEqual(rebuilt.output, "555")
        }
    }

    // MARK: - Workers

    /// Counts running operations and lets a test hold them at known points.
    private final class Probe: @unchecked Sendable {
        private let condition = NSCondition()
        private var active = 0
        private var started = 0
        private var released = false
        private var narrowed = false
        private var peak = 0
        private var peakWhileNarrow = 0
        private var gathering = 0
        private var gathered = false

        /// Returns after `count` operations have begun.
        func waitForStarts(_ count: Int, timeout: TimeInterval = 60) -> Bool {
            condition.withLock {
                let deadline = Date().addingTimeInterval(timeout)
                while started < count { if !condition.wait(until: deadline) { return false } }
                return true
            }
        }

        func begin() {
            condition.withLock {
                active += 1
                started += 1
                peak = max(peak, active)
                if narrowed { peakWhileNarrow = max(peakWhileNarrow, active) }
                condition.broadcast()
            }
        }

        func end() { condition.withLock { active -= 1 } }

        /// Blocks an operation until `release`.
        func hold() { condition.withLock { while !released { condition.wait() } } }

        func release() {
            condition.withLock {
                released = true
                condition.broadcast()
            }
        }

        func reset() { condition.withLock { (started, released, narrowed) = (0, false, false) } }
        func markNarrow() { condition.withLock { narrowed = true } }

        /// Blocks until `count` operations are inside at once. False when they never were.
        func gather(_ count: Int, timeout: TimeInterval = 60) -> Bool {
            condition.withLock {
                gathering += 1
                if gathering >= count {
                    gathered = true
                    condition.broadcast()
                }
                let deadline = Date().addingTimeInterval(timeout)
                while !gathered { if !condition.wait(until: deadline) { break } }
                gathering -= gathered ? 0 : 1
                return gathered
            }
        }

        var peaks: (all: Int, narrow: Int) { condition.withLock { (peak, peakWhileNarrow) } }
    }

    @MainActor func testWorkersFollowARuntimeWidthChange() async throws {
        let limit = LiveJobLimit()
        let workers = BuildWorkers(planJobs: 4, limit: limit)
        let probe = Probe()
        XCTAssertEqual(workers.width, 4)

        // Narrow while a full window of four is running.
        async let narrowed = workers.map(Array(0..<12)) { index -> Int in
            probe.begin()
            if index < 4 { probe.hold() }
            probe.end()
            return index * 2
        }
        XCTAssertTrue(probe.waitForStarts(4))
        limit.apply(budget(2))
        XCTAssertEqual(workers.width, 2)
        probe.markNarrow()
        probe.release()
        // Every input completes once and in order: the running operations were not interrupted.
        let first = try await narrowed
        XCTAssertEqual(first, (0..<12).map { $0 * 2 })
        XCTAssertEqual(probe.peaks.all, 4)
        // An operation that began after the change never ran beside more than one other.
        XCTAssertLessThanOrEqual(probe.peaks.narrow, 2)
        XCTAssertGreaterThanOrEqual(probe.peaks.narrow, 1)

        // Widen while a window of two is running: the next inputs use all four workers.
        probe.reset()
        async let widened = workers.map(Array(0..<10)) { index -> String in
            probe.begin()
            defer { probe.end() }
            if index < 2 {
                probe.hold()
                return "held \(index)"
            }
            return probe.gather(4) ? "wide \(index)" : "narrow \(index)"
        }
        XCTAssertTrue(probe.waitForStarts(2))
        limit.apply(budget(nil))
        XCTAssertEqual(workers.width, 4)
        probe.release()
        let second = try await widened
        XCTAssertEqual(second, ["held 0", "held 1"] + (2..<10).map { "wide \($0)" })

        // One job is the floor, and an empty input list needs no worker.
        limit.apply(budget(0))
        XCTAssertEqual(workers.width, 1)
        let single = try await workers.map(Array(0..<5)) { $0 + 1 }
        XCTAssertEqual(single, [1, 2, 3, 4, 5])
        let empty = try await workers.map([Int]()) { $0 }
        XCTAssertEqual(empty, [])
    }

    func testWorkerFailureCancelsTheRestAndKeepsTheQueueUsable() async throws {
        let workers = BuildWorkers(planJobs: 2, limit: LiveJobLimit())
        do {
            _ = try await workers.map(Array(0..<6)) { index -> Int in
                if index == 1 { throw BuildError("stop") }
                return index
            }
            XCTFail("Expected a failure")
        } catch let error as BuildError {
            XCTAssertEqual(error.description, "stop")
        }
        let after = try await workers.map(Array(0..<3)) { $0 }
        XCTAssertEqual(after, [0, 1, 2])
    }
}

private final class Signals: HostSignalSource, @unchecked Sendable {
    private let lock = NSLock()
    private var pressure: PressureLevel

    init(_ pressure: PressureLevel) { self.pressure = pressure }

    func set(_ level: PressureLevel) { lock.withLock { pressure = level } }

    func snapshot() -> HostSnapshot {
        HostSnapshot(
            performanceCores: 8, efficiencyCores: 4, memoryBytes: 24 << 30, pressure: lock.withLock { pressure },
            reclaimableBytes: 20 << 30)
    }
}

private final class Events: PressureEventSource, @unchecked Sendable {
    private let lock = NSLock()
    private var handlers = [@Sendable (PressureEvent) -> Void]()

    var subscriptions: Int { lock.withLock { handlers.count } }

    func subscribe(_ handler: @escaping @Sendable (PressureEvent) -> Void) -> any PressureSubscription {
        lock.withLock { handlers.append(handler) }
        return Token()
    }

    func send(_ event: PressureEvent) {
        for handler in lock.withLock({ handlers }) { handler(event) }
    }

    private struct Token: PressureSubscription {
        func cancel() {}
    }
}
