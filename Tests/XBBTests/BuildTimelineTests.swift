import Foundation
import XCTest

@testable import XBB

final class BuildTimelineTests: XCTestCase {
    func testFailedReportsOnlyExposeWhereXBBRejectedAnInput() throws {
        let secret = "SomeApp/Sensitive.swift:85"
        let failure = BuildError(secret, file: "XBB/ScriptPhase.swift", line: 17)
        let report = BuildTrace([], reporting: true).report(jobs: 3, error: failure)
        let encoded = try JSONEncoder().encode(report)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains(secret))
        let restored = try JSONDecoder().decode(BuildReport.self, from: encoded)
        XCTAssertEqual(restored.xbbID, try executableID())
        XCTAssertFalse(restored.success)
        XCTAssertTrue(restored.review.contains("XBB ScriptPhase.swift:17"))
        XCTAssertNil(XBBSource(BuildError(secret, file: "Other/Private.swift", line: 3)))
        XCTAssertNil(XBBSource(CocoaError(.fileReadNoPermission)))
        for value in [secret, "Tools:-1", "Tools:0", "Unit:41\nunexpected"] {
            XCTAssertThrowsError(try JSONDecoder().decode(XBBSource.self, from: JSONEncoder().encode(value)))
        }
    }

    func testToolCoverageMergesNestedCallsAndSubtractsOtherCategories() throws {
        func call(_ name: String, _ start: Double, _ end: Double) -> ToolEvent {
            ToolEvent(target: nil, tool: name, startMs: start, elapsedMs: end - start, status: 0)
        }
        let calls = [
            call("swiftc", 5, 10), call("clang", 7, 13), call("swiftc", 1, 8),
            call("swiftc", 10, 11), call("clang", 8, 9), call("script", 9, 9), call("swiftc", 14, 15),
        ]
        let rows = ToolTime.measure(calls)
        XCTAssertEqual(rows.map(\.tool), ["swiftc", "clang", "script"])
        XCTAssertEqual(rows.map(\.calls), [4, 2, 1])
        XCTAssertEqual(rows.map(\.cumulative), [14, 7, 0])
        XCTAssertEqual(rows.map(\.active), [11, 6, 0])
        XCTAssertEqual(rows.map(\.alone), [7, 2, 0])
        XCTAssertTrue(ToolTime.measure([]).isEmpty)
        func build(_ events: [ToolEvent]) -> BuildReport {
            BuildReport(
                format: .v1, success: true, jobs: 2, parallelTargets: nil, wallMs: 15,
                targets: [], intervals: [], tools: events, compilation: [])
        }
        let diff = try build(calls).compare(to: build([call("swiftc", 0, 4), call("codesign", 4, 9)]))
        XCTAssertTrue(diff.contains("swiftc active ms  11 -> 4"))
        XCTAssertTrue(diff.contains("clang active ms  6 -> 0"))
        XCTAssertTrue(diff.contains("codesign active ms  0 -> 5"))
    }

    func testLastFinisherCanBeShorterAndReadyTimeIncludesTheQueue() throws {
        func target(_ id: Int, _ dependencies: [Int]) throws -> BuildReport.Target {
            let json = """
                {"id":\(id),"sdk":"iphonesimulator","kind":"app","dependencies":\(dependencies),
                "swiftFiles":1,"resources":0,"scripts":0}
                """
            return try JSONDecoder().decode(BuildReport.Target.self, from: Data(json.utf8))
        }
        let jobs: [BuildReport.Interval] = [
            .init(target: 3, startMs: 51, elapsedMs: 9),
            .init(target: 1, startMs: 21, elapsedMs: 10),
            .init(target: 0, startMs: 1, elapsedMs: 40),
            .init(target: 2, startMs: 37, elapsedMs: 8),
        ]
        func plan(_ intervals: [BuildReport.Interval], success: Bool = true) throws -> BuildReport {
            try BuildReport(
                format: .v1, success: success, jobs: 2, parallelTargets: 2, wallMs: 62,
                targets: [target(0, []), target(1, []), target(2, [1]), target(3, [0, 2])],
                intervals: intervals, tools: [], compilation: [])
        }
        let lines = try plan(jobs).dependencyTimeline
        XCTAssertEqual(lines.count, 5)
        XCTAssertEqual(lines[1], "  setup 1  running 27  ready gaps 32  finish 2")
        XCTAssertTrue(lines[2].contains("T1  app  10 running  20 after ready"))
        XCTAssertTrue(lines[3].contains("T2  app  8 running  6 after ready"))
        XCTAssertTrue(lines[4].contains("T3  app  9 running  6 after ready"))
        XCTAssertTrue(try plan(Array(jobs.dropLast())).dependencyTimeline.isEmpty)
        XCTAssertTrue(try plan(jobs, success: false).dependencyTimeline.isEmpty)
        var impossible = jobs
        impossible[0] = .init(target: 3, startMs: 40, elapsedMs: 9)
        XCTAssertTrue(try plan(impossible).dependencyTimeline.isEmpty)
    }
}
