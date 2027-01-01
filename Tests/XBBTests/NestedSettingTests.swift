import Foundation
import XCTest

@testable import XBB

final class NestedSettingTests: XCTestCase {
    private func settings(at root: URL) -> BuildSettings {
        BuildSettings(
            root: root, file: root.appending(path: "Sample.xcodeproj"), target: PBXObject(id: "App", fields: [:]),
            configuration: "Debug", sdk: "iphonesimulator")
    }

    func testConditionalEntitlementsAreFingerprinted() throws {
        let parent = ProcessInfo.processInfo.environment["EYEBUILD_ROOT"] ?? FileManager.default.temporaryDirectory.path
        let root = URL(fileURLWithPath: parent).appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try mkdir(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appending(path: "Settings.xcconfig")
        try """
        MODE_ = OFF
        MODE = $(MODE_$(HOST:identifier):default=ON)
        FILE_OFF = Base.entitlements
        FILE_ON = Extended.entitlements
        """.write(to: config, atomically: true, encoding: .utf8)
        var resolver = settings(at: root)
        try resolver.apply(XCConfig.load(config), sdk: "iphonesimulator")
        resolver.assign(.scalar("$(FILE_$(MODE))"), to: "CODE_SIGN_ENTITLEMENTS")
        let runner = Runner(directory: root, verbose: false)
        for (host, file) in [
            (String?.none, "Base.entitlements"), ("", "Base.entitlements"), ("example.test", "Extended.entitlements"),
        ] {
            if let host { resolver.assign(.scalar(host), to: "HOST") }
            let url = root.appending(path: file)
            try Data("<plist version=\"1.0\"><dict/></plist>".utf8).write(to: url)
            var values = try resolver.resolve()
            XCTAssertEqual(values["CODE_SIGN_ENTITLEMENTS"], file)
            try prepareSimulatorSettings(&values, runner: runner, buildVersion: "1")
            XCTAssertEqual(values["XBB_ENTITLEMENTS_DIGEST"], try fingerprint([url]))
        }

        resolver.assign(.scalar("UNKNOWN"), to: "MODE")
        var unknown = try resolver.resolve()
        XCTAssertEqual(unknown["CODE_SIGN_ENTITLEMENTS"], "$(FILE_$(MODE))")
        XCTAssertThrowsError(try prepareSimulatorSettings(&unknown, runner: runner, buildVersion: "1"))
    }

    func testDefaultsOnlyEvaluateTheSelectedBranch() throws {
        var resolver = settings(at: FileManager.default.temporaryDirectory)
        resolver.assign(.scalar("Value"), to: "KEY")
        resolver.assign(.scalar("$(KEY:default=$(MISSING))"), to: "UNUSED")
        resolver.assign(.scalar("${KEY:default=${RESULT}}"), to: "RESULT")
        let values = try resolver.resolve()
        XCTAssertEqual(values["UNUSED"], "Value")
        XCTAssertEqual(values["RESULT"], "Value")
        resolver.assign(.scalar(""), to: "KEY")
        XCTAssertThrowsError(try resolver.resolve())
    }

    func testDefaultPathsPreserveColonsAndUnknownReferences() {
        let url = "https://example.test:8443/path"
        XCTAssertEqual(BuildSettings.substitute("$(UNSET:default=\(url))", values: [:]), url)
        XCTAssertEqual(BuildSettings.substitute("$(UNSET:default=$(URL))", values: ["URL": url]), url)
        XCTAssertEqual(BuildSettings.substitute("$(UNSET:default=\(url):upper)", values: [:]), url.uppercased())
        XCTAssertEqual(BuildSettings.substitute("$(UNSET:default=$(URL))", values: ["URL": "a:upper"]), "a:upper")
        XCTAssertEqual(BuildSettings.substitute("$(UNSET:default=${OTHER:default=Base})", values: [:]), "Base")
        XCTAssertEqual(BuildSettings.substitute("$(KEY:default=$(MISSING):upper)", values: ["KEY": "ok"]), "OK")
        for path in [
            "$(UNSET:default=$(MISSING)/file)", "$(UNSET:default=$MISSING/file)",
            "$(UNSET:default=${MISSING:identifier}.plist)", "$(UNSET:default=$(MISSING:unsupported))",
            "$(UNSET:default=Base:unsupported)",
        ] {
            XCTAssertEqual(BuildSettings.substitute(path, values: [:]), path)
        }
        let path = "$(UNSET:default=$(ALIAS:identifier).plist)"
        for alias in ["$(MISSING)", "$MISSING"] {
            XCTAssertEqual(BuildSettings.substitute(path, values: ["ALIAS": alias]), path)
        }
    }

    func testNestedDefaultsAndModifiers() {
        let values = ["KEY": "dev.host", "MODE_dev_host": "Debug", "FILE_DEBUG": "Debug.entitlements"]
        XCTAssertEqual(
            BuildSettings.substitute("${FILE_${MODE_$(KEY:identifier):default=Release:upper}}", values: values),
            "Debug.entitlements")
        XCTAssertEqual(BuildSettings.substitute("$(UNKNOWN:default=Debug:lower)", values: values), "debug")
        XCTAssertEqual(BuildSettings.substitute("$(EMPTY:default=Debug)", values: ["EMPTY": ""]), "Debug")
        for expression in [
            "$(UNKNOWN)", "${FILE_${KEY}}", "$(KEY:unsupported)", "$(KEY:default=Debug",
            "$(FILE_$(KEY:unsupported):default=Debug)", "$(UNKNOWN:default=$(MISSING))",
        ] {
            XCTAssertEqual(BuildSettings.substitute(expression, values: values), expression)
        }
    }

    func testExcessiveSubstitutionsRemainUnresolved() {
        let nested = String(repeating: "$(", count: 100) + "KEY" + String(repeating: ")", count: 100)
        XCTAssertEqual(BuildSettings.substitute(nested, values: ["KEY": "KEY"]), nested)
        let large = String(repeating: "x", count: 1 << 20)
        XCTAssertEqual(BuildSettings.substitute("$(A)$(A)", values: ["A": large]), "$(A)$(A)")
    }

    func testDefaultDoesNotHideACycleOrUnboundedChain() throws {
        var resolver = settings(at: FileManager.default.temporaryDirectory)
        resolver.assign(.scalar("ON"), to: "FLAG")
        resolver.assign(.scalar("$(FILE_$(FLAG):default=Base)"), to: "FILE_ON")
        XCTAssertThrowsError(try resolver.resolve()) { error in
            guard case ProjectError.invalid(let detail, _, _) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(detail.contains("cycle"))
        }
        resolver.assign(.scalar("Base"), to: "FILE_ON")
        for i in 0..<100 {
            resolver.assign(.scalar("$(STEP_\(i + 1))"), to: "STEP_\(i)")
        }
        XCTAssertThrowsError(try resolver.resolve())
    }
}
