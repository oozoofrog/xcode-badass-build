import Foundation
import XCTest

@testable import XBB

final class TuningTests: XCTestCase {
    @MainActor func testMissingExportExplainsHowToSelectTheTuningRun() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appending(path: "shared")
        let options = try Options([
            "export", "--project", root.appending(path: "App.xcodeproj").path, "--target", "App",
            "--state-dir", root.path, "--to", destination.path, "BUILD_FLAVOR=private-value",
        ])
        do {
            try await Tuner.run(options)
            XCTFail("Exported a missing report")
        } catch let error as BuildError {
            XCTAssertTrue(error.description.contains("SETTING=value"))
            XCTAssertFalse(error.description.contains("private-value"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        }
    }

    func testComparisonInputIncludesOverridesRegardlessOfArgumentOrder() throws {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Fixtures/WeatherDesk/WeatherDesk.xcodeproj").standardizedFileURL
        let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try mkdir(scratch)
        defer { try? FileManager.default.removeItem(at: scratch) }
        func identity(_ settings: [String]) throws -> String {
            let options = try Options(["tune", "--project", project.path] + settings)
            return try TuningGraph(options, scratch: scratch).inputDigest()
        }
        let flags = ["SWIFT_ACTIVE_COMPILATION_CONDITIONS=ONE", "BUILD_FLAVOR=ON"]
        let first = try identity(flags)
        XCTAssertEqual(first, try identity(flags.reversed()))
        XCTAssertNotEqual(first, try identity(["SWIFT_ACTIVE_COMPILATION_CONDITIONS=TWO", "BUILD_FLAVOR=ON"]))
        XCTAssertNotEqual(first, try identity([]))
        for directory in [project.deletingLastPathComponent(), scratch.appending(path: "Missing")] {
            XCTAssertNoThrow(
                try identity([
                    "SWIFT_INCLUDE_PATHS=" + directory.path, "LIBRARY_SEARCH_PATHS=" + directory.path,
                    "OTHER_LDFLAGS=-lSupport",
                ]))
        }
    }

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

    private func evidence(
        rounds: Int = 3, clean: Double = 82, edit: Double = 90, badMarker: Bool = false,
        drift: Double = 0, restore: Double? = nil, schema: Int = 1
    ) throws
        -> TuningReport
    {
        let key = String(repeating: "a", count: 64)
        var result = TuningReport(
            schema: schema, xbbID: key, inputID: key, signature: key, sdk: "macosx", sdkVersions: ["macosx": "27.3"],
            toolchain: "6.4.4", cores: 8, architecture: "arm64",
            targets: [
                TargetSummary(
                    id: 0, sdk: "macosx", kind: "app", dependencies: [], swiftFiles: 4, swiftBytes: 40, resources: 0)
            ],
            probeIndex: 0, probeTarget: schema == 1 ? nil : 0, rounds: rounds, candidates: [.baseline, .batch(2)])
        result.state = .finished
        for round in 0...rounds {
            for candidate in result.candidates {
                for step in TrialStep.allCases {
                    let base = candidate == .baseline
                    let incremental = step == .restore ? (restore ?? edit) : edit
                    let cost = base ? 100 : (step == .clean ? clean : incremental)
                    let time = round == 0 ? (base ? 1.0 : 2000.0) : cost + Double(round) * drift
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

    func testFastRestoreCannotHideSlowEditOrTheReverse() throws {
        for (edit, restore) in [(120.0, 70.0), (70.0, 120.0)] {
            for version in [1, 2, TuningReport.schemaVersion] {
                let report = try evidence(clean: 90, edit: edit, restore: restore, schema: version)
                let checked = try JSONDecoder().decode(
                    TuningReport.self, from: JSONEncoder().encode(report)
                ).checked()
                let result = try XCTUnwrap(checked.results.last)
                XCTAssertEqual(result.incrementalMs, 95)
                if version < 3 {
                    XCTAssertNil(result.editMs)
                    XCTAssertNil(result.restoreMs)
                    XCTAssertEqual(checked.selected, .batch(2))
                } else {
                    XCTAssertEqual(result.editMs, edit)
                    XCTAssertEqual(result.restoreMs, restore)
                    XCTAssertEqual(result.verdict, .regressed)
                    XCTAssertEqual(checked.selected, .baseline)
                    XCTAssertTrue(checked.summary.contains("edit median ms | restore median ms"))
                    var changed = checked
                    changed.results[1].editMs = 0
                    XCTAssertThrowsError(try changed.checked())
                }
            }
        }
        let good = try evidence(clean: 90, edit: 90, restore: 90, schema: TuningReport.schemaVersion)
        XCTAssertEqual(good.selected, .batch(2))
        XCTAssertTrue(try good.compare(to: good).contains("edit +0.00%  restore +0.00%"))
    }

    func testLoadCheckRecognizesIndependentBuildsAndIgnoresOwnDescendants() throws {
        let parents: [pid_t: pid_t] = [3: 1, 4: 3, 5: 4, 6: 1]
        XCTAssertEqual(BuildActivity.classify(owner: 3, parents: parents, builds: [3, 5]), .noMatch)
        XCTAssertEqual(BuildActivity.classify(owner: 3, parents: parents, builds: [5, 6]), .detected)
        XCTAssertEqual(BuildActivity.classify(owner: 3, parents: [:], builds: []), .unavailable)
        XCTAssertNotEqual(BuildActivity.sample(), .unavailable)
        let project = ["--project", "/tmp/Example.xcodeproj"]
        XCTAssertTrue(try Options(["tune", "--check-load"] + project).checkLoad)
        XCTAssertFalse(try Options(["tune"] + project).checkLoad)
        XCTAssertThrowsError(try Options(["build", "--check-load"] + project))
    }

    func testExcludeAnEntireRoundEvenIfOnlyOneCandidateOverlaps() throws {
        var report = try evidence(rounds: 4, drift: 1)
        let unchecked = report
        for i in report.samples.indices {
            let sample = report.samples[i]
            let busy =
                sample.round == 0 || (sample.round == 1 && sample.schedule == .batch(2) && sample.step == .restore)
            report.samples[i].activity = busy ? .detected : .noMatch
        }
        try report.evaluate()
        XCTAssertEqual(report.usableRounds, 3)
        XCTAssertEqual(report.selected, .batch(2))
        XCTAssertEqual(report.results.first?.cleanMs, 103)
        XCTAssertEqual(report.results.last?.incrementalMs, 93)
        XCTAssertTrue(try unchecked.compare(to: report).contains("unchecked → 3/4 kept"))
        XCTAssertTrue(try report.checked().review.contains("Excluded round 1 for all schedules"))
        XCTAssertFalse(report.review.contains("Excluded round 0"))
        let index = try XCTUnwrap(report.samples.firstIndex { $0.round == 2 })
        report.samples[index].activity = .unavailable
        XCTAssertThrowsError(try report.checked())
        try report.evaluate()
        XCTAssertEqual(report.usableRounds, 2)
        XCTAssertEqual(report.selected, .baseline)
        XCTAssertEqual(report.results.last?.verdict, .diagnostic)
        for i in report.samples.indices { report.samples[i].activity = .detected }
        try report.evaluate()
        XCTAssertEqual(report.usableRounds, 0)
        XCTAssertTrue(report.results.allSatisfy { $0.cleanMs == nil && $0.incrementalMs == nil })
        XCTAssertTrue(report.results.allSatisfy(\.verified))
        XCTAssertTrue(try report.checked().review.contains("no usable rounds"))
        report.samples[index].activity = nil
        XCTAssertThrowsError(try report.evaluate())
    }

    func testOfflineReviewDetectsMissingEvidenceAndCorruption() throws {
        var report = try evidence()
        report.samples[0].origin = XBBSource(rawValue: "Compiler:24")
        XCTAssertThrowsError(try report.checked())
        report.samples[0].origin = nil
        report.origin = XBBSource(rawValue: "Tuner:9")
        XCTAssertThrowsError(try report.checked())
        report.origin = nil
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
        raw["schema"] = 2  // Historical results include only the pooled incremental median.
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
