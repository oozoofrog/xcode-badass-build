import Foundation
import XCTest

@testable import XBB

final class NativeResultTests: XCTestCase {
    func testToolFailuresOnlyIdentifyKnownCompilerAndScriptInvocations() {
        XCTAssertEqual(NativeResult.toolFailure("swiftc", arguments: [], script: false), .compiler)
        XCTAssertEqual(
            NativeResult.toolFailure("xcrun", arguments: ["--sdk", "macosx", "actool"], script: false), .compiler)
        XCTAssertEqual(
            NativeResult.toolFailure("xcrun", arguments: ["--sdk", "macosx", "--show-sdk-path"], script: false),
            .internalError)
        XCTAssertEqual(NativeResult.toolFailure("sh", arguments: [], script: true), .script)
        XCTAssertEqual(NativeResult(error: BuildError("unsupported is only text")), .internalError)
        XCTAssertEqual(NativeResult(error: ProjectError.unsupported("compiler")), .unsupported)
        XCTAssertEqual(NativeResult(error: ProjectError.target("missing")), .usage)
        XCTAssertEqual(NativeResult(error: ProjectError.invalid("bad project")), .project)
        XCTAssertEqual(NativeResult(error: BuildError("unsupported", result: .unsupported)), .unsupported)
        XCTAssertEqual(WorkspacePreflight.Status(BuildError("unsupported", result: .unsupported)), .unsupported)
        XCTAssertEqual(WorkspacePreflight.Status(BuildError("manifest", result: .project)), .invalid)
    }

    func testClassifiedPreflightReportsCauseOfBlockedRows() {
        func result(_ statuses: [WorkspacePreflight.Status]) -> NativeResult {
            let checks = statuses.enumerated().map { id, status in
                WorkspacePreflight.Check(
                    id: id, sdk: .macosx, status: status, stage: .product, scripts: 0,
                    name: nil, detail: "do not include this", blockedBy: nil)
            }
            return NativeResult(preflight: .init(format: .v1, checks: checks))
        }
        XCTAssertEqual(result([.planned, .planned]).code, 0)
        XCTAssertEqual(result([.blocked, .target]).code, 64)
        XCTAssertEqual(result([.invalid, .unsupported]).code, 65)
        XCTAssertEqual(result([.blocked, .unsupported]).code, 69)
        XCTAssertEqual(result([.error, .blocked]).code, 70)
        XCTAssertEqual(result([]).code, 70)
        XCTAssertFalse(result([.invalid]).line.contains("do not include"))
        XCTAssertEqual(
            NativeResult(
                preflight: .init(
                    format: .v1, checks: [],
                    setupFailure: .init(status: .configuration, origin: nil, detail: nil))), .usage)
    }

    func testConsentDoesNotHideOtherFailuresOrDependOnDiagnosticText() throws {
        func result(_ requests: [ProjectError.Request?]) throws -> NativeResult {
            let checks = requests.enumerated().map { index, request in
                WorkspacePreflight.Check(
                    id: index, sdk: .macosx, status: .unsupported, stage: .packages, scripts: 0,
                    name: nil, detail: "Incompatible SDK --evaluate-packages", blockedBy: nil, request: request)
            }
            let data = try JSONEncoder().encode(WorkspacePreflight(format: .v1, checks: checks))
            return try NativeResult(preflight: JSONDecoder().decode(WorkspacePreflight.self, from: data))
        }
        XCTAssertEqual(try result([.packageConsent, .packageConsent]), .packageConsent)
        XCTAssertEqual(try result([.packageConsent, nil]), .unsupported)
        XCTAssertEqual(try result([.packageConsent, .destination]), .destination)
        XCTAssertEqual(try result([.packageResolution, .packageResolution]), .packageResolution)
        XCTAssertEqual(try result([.packageResolution, .packageConsent]), .unsupported)
        XCTAssertEqual(try result([.packageResolution, nil]), .unsupported)
        XCTAssertEqual(try result([.packageResolution, .destination]), .destination)
        XCTAssertEqual(try result([nil]), .unsupported)
        XCTAssertTrue(NativeResult.packageConsent.line.hasSuffix("result=unsupported reason=package-consent"))
        XCTAssertTrue(NativeResult.destination.line.hasSuffix("result=failed reason=destination"))
    }

    func testConsentAndResolutionKeepLegacyOutputReadable() throws {
        let causes: [ProjectError.Request?] = [.packageResolution, .scriptConsent, .destination, .packageConsent, nil]
        let checks = causes.enumerated().map { index, cause in
            WorkspacePreflight.Check(
                id: index, sdk: .macosx, status: .unsupported, stage: .packages, scripts: 0,
                name: nil, detail: nil, blockedBy: nil, request: cause)
        }
        let plan = WorkspacePreflight(format: .v1, checks: checks)
        let legacy = try JSONEncoder().encode(plan.legacyOutput)
        let decoded = try JSONDecoder().decode(WorkspacePreflight.self, from: legacy)
        XCTAssertEqual(decoded.checks.map(\.request), [nil, nil, .destination, .packageConsent, nil])
        XCTAssertEqual(plan.checks.map(\.request), causes)
        let failure = WorkspacePreflight(
            format: .v1, checks: [],
            setupFailure: .init(status: .unsupported, origin: nil, detail: nil, request: .packageResolution))
        XCTAssertNil(failure.legacyOutput.setupFailure?.request)
        XCTAssertEqual(NativeResult(preflight: failure), .packageResolution)
        XCTAssertEqual(NativeResult(error: ProjectError.unsupported("Use --allow-scripts")), .unsupported)
        XCTAssertEqual(NativeResult(error: ProjectError.unsupported("Missing Package.resolved")), .unsupported)
        for result in [NativeResult.packageResolution, .scriptConsent] {
            XCTAssertEqual(result.code, 69)
            XCTAssertTrue(result.line.hasSuffix("result=unsupported reason=\(result.rawValue)"))
        }
    }
}
