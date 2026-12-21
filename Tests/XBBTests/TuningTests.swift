import Foundation
import XCTest

@testable import XBB

final class TuningTests: XCTestCase {
    func testOriginalAndCopyMustBothMatchRecordedInputs() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Fixtures/WeatherDesk").standardizedFileURL
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try mkdir(dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        func graph(_ name: String) throws -> TuningGraph {
            let root = dir.appending(path: name)
            try FileManager.default.copyItem(at: fixture, to: root)
            let project = root.appending(path: "WeatherDesk.xcodeproj")
            return try TuningGraph(Options(["tune", "--project", project.path]), scratch: dir)
        }
        let original = try graph("original")
        let inputID = try original.inputDigest()
        let copy = try graph("copy")
        try original.validateCopy(copy, inputID: inputID)
        let originalFile = original.root.appending(path: "Resources/Forecast.txt")
        let copiedFile = copy.root.appending(path: "Resources/Forecast.txt")
        let initial = try Data(contentsOf: originalFile)
        for changed in [[originalFile], [copiedFile], [originalFile, copiedFile]] {
            for file in changed { try Data("changed".utf8).write(to: file) }
            XCTAssertThrowsError(try original.validateCopy(copy, inputID: inputID)) {
                XCTAssertEqual($0 as? TrialFailure, .changedInputs)
            }
            for file in changed { try initial.write(to: file) }
        }
    }

    private func evidence(rounds: Int = 3, clean: Double = 82, edit: Double = 90, badMarker: Bool = false) throws
        -> TuningReport
    {
        let key = String(repeating: "a", count: 64)
        var result = TuningReport(
            schema: 1, xbbID: key, inputID: key, signature: key, sdk: "macosx", sdkVersions: ["macosx": "27.3"],
            toolchain: "6.4.4", cores: 8, architecture: "arm64",
            targets: [
                TargetSummary(
                    id: 0, sdk: "macosx", kind: "app", dependencies: [], swiftFiles: 4, swiftBytes: 40, resources: 0)
            ],
            probeIndex: 0, rounds: rounds, candidates: [.baseline, .batch(2)])
        result.state = .finished
        for round in 0...rounds {
            for candidate in result.candidates {
                for step in TrialStep.allCases {
                    let base = candidate == .baseline
                    let time = round == 0 ? (base ? 1.0 : 2000.0) : (base ? 100 : (step == .clean ? clean : edit))
                    result.samples.append(
                        TrialSample(
                            round: round, schedule: candidate, step: step, wallMs: time,
                            tools: [ToolEvent(target: 0, tool: "swiftc", startMs: 0, elapsedMs: time, status: 0)],
                            compilation: [
                                CompileEvent(
                                    target: 0, mode: "incremental", batches: base ? nil : 2, reason: "source-edit",
                                    inputs: 4, rewrittenObjects: [0])
                            ],
                            markerPresent: step == .edit && !(badMarker && !base), failure: nil))
                }
            }
        }
        try result.evaluate()
        return result
    }

    func testOnlyPromotesImprovementInBothScenariosAndExcludesWarmup() throws {
        let report = try evidence()
        XCTAssertEqual(report.selected, .batch(2))
        XCTAssertEqual(report.results.last?.cleanMs, 82)
        XCTAssertEqual(report.results.last?.incrementalMs, 90)
        XCTAssertEqual(try evidence(rounds: 2).selected, .baseline)
        XCTAssertEqual(try evidence(clean: 101, edit: 50).selected, .baseline)
        XCTAssertEqual(try evidence(clean: 56, edit: 103).selected, .baseline)
        XCTAssertEqual(try evidence(clean: 99, edit: 98).selected, .baseline)
        XCTAssertEqual(try evidence(badMarker: true).selected, .baseline)
    }

    func testOfflineReviewDetectsMissingEvidenceAndCorruption() throws {
        var report = try evidence()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try mkdir(dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("report.json")
        try report.save(url)
        let imported = try TuningReport.read(url)
        XCTAssertEqual(imported.review, report.review)
        XCTAssertTrue(imported.review.contains("batch-2 restore median 90 ms"))
        XCTAssertTrue(imported.review.contains("Target counts per build by reason were source-edit 1."))
        XCTAssertTrue(imported.review.contains("code or link work included T0."))
        XCTAssertTrue(try report.compare(to: imported).contains("+0.00%"))
        let json = try String(contentsOf: url, encoding: .utf8)
        for (key, value) in [
            ("swiftFiles\" : 4", "swiftFiles\" : -4"), ("swiftc", "untrusted /private/path"),
            ("elapsedMs\" : 1,", "elapsedMs\" : 1e99,"), ("source-edit", "relink"), ("source-edit", "unchanged"),
        ] {
            let invalid = json.replacingOccurrences(of: key, with: value)
            XCTAssertNotEqual(invalid, json)
            try Data(invalid.utf8).write(to: url)
            XCTAssertThrowsError(try TuningReport.read(url))
        }
        report.samples.removeLast()
        XCTAssertThrowsError(try report.checked())
        try report.evaluate()
        XCTAssertEqual(report.selected, .baseline)
    }

    func testTargetBatchDoesNotChangeSiblingPolicy() throws {
        let schedule = try Schedule.parse("T0:batch-6")
        XCTAssertEqual(schedule.label, "T0:batch-6")
        XCTAssertEqual(schedule.forTarget("Watch", selected: "Phone"), .baseline)
        XCTAssertEqual(schedule.forTarget("Phone", selected: "Phone"), .targetBatch(target: 0, count: 6))
        let graph = try evidence().targets
        XCTAssertTrue(schedule.supports(graph))
        XCTAssertFalse(try Schedule.parse("T1:batch-6").supports(graph))
        XCTAssertThrowsError(try Schedule.parse("T-1:batch-1"))
        XCTAssertThrowsError(try Schedule.parse("T0:batch-500"))
    }

    func testRejectsOutOfRangeAndMisidentifiedProbeTargets() throws {
        let valid = try evidence()
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(valid)) as? [String: Any])
        func read() throws -> TuningReport {
            try JSONDecoder().decode(TuningReport.self, from: JSONSerialization.data(withJSONObject: raw)).checked()
        }
        raw["probeTarget"] = 0
        XCTAssertThrowsError(try read(), "Version 1 reports have an implicit root probe")
        raw["schema"] = TuningReport.schemaVersion
        raw["probeKind"] = "body"
        let body = try read()
        XCTAssertThrowsError(try valid.compare(to: body))
        XCTAssertTrue(body.review.contains("T0 S0 body"))
        raw["probeTarget"] = -1
        XCTAssertThrowsError(try read())
        raw["probeTarget"] = 1
        XCTAssertThrowsError(try read())
        raw["probeTarget"] = 0
        raw["probeIndex"] = 3
        XCTAssertThrowsError(try read(), "The claimed edit must appear in the recorded compilation")
    }

    func testManualFlagsDisableProfileAndUntrustedSchedulesAreRejected() throws {
        XCTAssertEqual(try Schedule.parse("targets-8"), .parallelTargets(8))
        XCTAssertEqual(try Schedule.parse("balanced-5"), .balanced(5))
        XCTAssertEqual(Schedule.balanced(8).label, "balanced-8")
        XCTAssertEqual(Schedule.parallelTargets(12).label, "targets-12")
        let flags = ["build", "--project", "X.xcodeproj"]
        XCTAssertTrue(try Options(flags).useProfile)
        for override in [["--no-profile"], ["--mode", "auto"], ["--mode", "balanced"], ["--jobs", "4"]] {
            XCTAssertFalse(try Options(flags + override).useProfile)
        }
        for candidate in [
            "baseline", "whole,whole", "batch-0", "incremental,", "batch-129", "-O", "targets-0", "targets-129",
            "balanced-0", "balanced-1", "balanced-129",
        ] {
            XCTAssertThrowsError(try Options(["tune", "--project", "X.xcodeproj", "--candidates", candidate]))
        }
    }
}
