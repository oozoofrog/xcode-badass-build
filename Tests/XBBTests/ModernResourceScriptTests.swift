import Foundation
import XCTest

@testable import XBB

final class ModernResourceScriptTests: XCTestCase {
    private let phase: [String: Any] = [
        "kind": "script", "name": "Generate app data", "shell": "/bin/sh",
        "input-paths": ["$(SRCROOT)/Version File"],
        "output-paths": [
            "$(DERIVED_FILE_DIR)/staged.txt",
            "$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)/Version.txt",
        ],
        "script": [
            "set -eu",
            #"echo ran >> "$SRCROOT/invocations""#,
            #"cp "$SCRIPT_INPUT_FILE_0" "$SCRIPT_OUTPUT_FILE_0""#,
            #"cp "$SCRIPT_OUTPUT_FILE_0" "$SCRIPT_OUTPUT_FILE_1""#,
        ],
    ]

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "App resources \(UUID())")
        let project = root.appending(path: "Example.xcodeproj")
        try mkdir(project)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        try Data("print(1)".utf8).write(to: root.appending(path: "main.swift"))
        try Data("0001".utf8).write(to: root.appending(path: "Version File"))
        try write(phase, to: project)
        return project
    }

    private func write(_ phase: [String: Any], to project: URL, first: Bool = true, sandbox: String = "NO") throws {
        var phases: [Any] = ["compile-sources", "resources", "frameworks"]
        phases.insert(phase, at: first ? 0 : 1)
        let model: [String: Any] = [
            "configurations": ["Debug", "Release"],
            "files": [["path": "main.swift", "target-membership": ["Example/compile-sources"]]],
            "targets": [
                [
                    "name": "Example", "product": "Products/Example.app", "product-type": "application",
                    "build-phases": phases,
                ] as [String: Any]
            ],
            "build-settings": [
                "PRODUCT_BUNDLE_IDENTIFIER": "org.example.Example", "SDKROOT": "macosx",
                "MACOSX_DEPLOYMENT_TARGET": "14.0", "SWIFT_VERSION": "6",
                "ENABLE_USER_SCRIPT_SANDBOXING": sandbox,
            ],
        ]
        try JSONSerialization.data(withJSONObject: model).write(to: project.appending(path: "project.xcproj"))
    }

    private func options(_ project: URL, _ action: String, _ flags: String...) throws -> Options {
        let root = project.deletingLastPathComponent()
        return try Options(
            [
                action, "--project", project.path, "--target", "Example", "--sdk", "macosx",
                "--state-dir", root.appending(path: "state").path, "--build-dir", root.appending(path: "out").path,
            ] + flags)
    }

    func testPreflightRefusesUnsupportedPhasesWithoutExecuting() throws {
        let project = try fixture()
        let preflight = try options(project, "inspect", "--preflight")
        let report = try WorkspacePreflight.inspect(preflight)
        XCTAssertTrue(report.ready, report.review)
        XCTAssertEqual(report.checks.first?.scriptNames, ["Generate app data"])
        for (key, value) in [
            ("output-paths", ["$(SRCROOT)/Version.txt"]),
            ("output-paths", ["$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)/../Version.txt"]),
            ("output-paths", ["$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)/Info.plist"]),
            ("output-paths", ["$(DERIVED_FILE_DIR)/NoResource.txt"]),
            ("input-paths", ["$(SRCROOT)/Missing"]),
            ("input-paths", ["$(SRCROOT)/../Version File"]),
            ("input-paths", []),
            ("input-file-list-paths", ["$(SRCROOT)/Inputs"]),
        ] {
            var invalid = phase
            invalid[key] = value
            try write(invalid, to: project)
            XCTAssertFalse(try WorkspacePreflight.inspect(preflight).ready, "\(key) \(value)")
        }
        try write(phase, to: project, first: false)
        XCTAssertFalse(try WorkspacePreflight.inspect(preflight).ready)
        try write(phase, to: project, sandbox: "YES")
        XCTAssertFalse(try WorkspacePreflight.inspect(preflight).ready)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: project.deletingLastPathComponent().appending(path: "invocations").path))
    }

    func testGeneratedInputsKeepTheProjectRootSpellingForTuning() throws {
        let root = try fixture().deletingLastPathComponent()
        let alias = root.deletingLastPathComponent().appending(path: "Link-\(UUID())")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        defer { try? FileManager.default.removeItem(at: alias) }
        let generator = try ScriptPhase(resourceGenerator: phase, name: "Generate app data")
        XCTAssertEqual(try generator.validateResourceInputs(root: alias).map(\.path), [alias.path + "/Version File"])
    }

    @MainActor func testScriptRequiresConsentAndRefreshesOnlyDeclaredResources() async throws {
        let project = try fixture()
        let root = project.deletingLastPathComponent()
        let invocations = root.appending(path: "invocations")
        do {
            _ = try await build(options(project, "build"))
            XCTFail("unapproved script ran")
        } catch {
            XCTAssertTrue(String(describing: error).contains("--allow-scripts"), "\(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: invocations.path))
        let request = try options(project, "build", "--allow-scripts")
        let graph = try TuningGraph(request, scratch: root.appending(path: "planning"))
        _ = try graph.inputDigest()
        XCTAssertFalse(FileManager.default.fileExists(atPath: invocations.path))
        let app = try await build(request)
        let version = app.appending(path: "Contents/Resources/Version.txt")
        XCTAssertEqual(try String(contentsOf: version, encoding: .utf8), "0001")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: app.appending(path: "Contents/Resources/staged.txt").path))
        _ = try await build(request)
        XCTAssertEqual(try String(contentsOf: invocations, encoding: .utf8), "ran\n")
        try Data("0002".utf8).write(to: root.appending(path: "Version File"))
        _ = try await build(request)
        XCTAssertEqual(try String(contentsOf: version, encoding: .utf8), "0002")
        XCTAssertEqual(try String(contentsOf: invocations, encoding: .utf8), "ran\nran\n")
        var broken = phase
        broken["script"] =
            (phase["script"] as! [String]) + [
                #"/bin/sh "$SRCROOT/generate.sh""#
            ]
        let helper = root.appending(path: "generate.sh")
        try Data(#"echo extra > "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Notice.txt""#.utf8)
            .write(to: helper)
        try write(broken, to: project)
        do {
            _ = try await build(request)
            XCTFail("accepted an undeclared app resource")
        } catch let error as BuildError {
            XCTAssertEqual(error.result, .script)
            XCTAssertTrue(error.description.contains("Notice.txt"))
        }
        // The phase and its declared inputs did not change. A rejected run must still be retried.
        try Data("exit 0".utf8).write(to: helper)
        _ = try await build(request)
        XCTAssertEqual(try String(contentsOf: invocations, encoding: .utf8), "ran\nran\nran\nran\n")
        broken["script"] = "exit 0"
        try write(broken, to: project)
        do {
            _ = try await build(request)
            XCTFail("accepted a missing output from an earlier build")
        } catch let error as BuildError {
            XCTAssertEqual(error.result, .script)
        }
        XCTAssertEqual(try String(contentsOf: version, encoding: .utf8), "0002")
        try Runner(directory: root, verbose: false).run(
            "/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
    }
}
