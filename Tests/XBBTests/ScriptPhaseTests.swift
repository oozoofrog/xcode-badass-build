import Foundation
import XCTest

@testable import XBB

final class ScriptPhaseTests: XCTestCase {
    func testUnprovidedSwiftInterfaceHeaderIsDiagnosedBeforeReadingLists() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let phase = try ScriptPhase(
            PBXObject(
                id: "copy",
                fields: [
                    "name": "Copy interface", "inputFileListPaths": ["missing.xcfilelist"],
                    "inputPaths": ["$(DERIVED_SOURCES_DIR)/$(SWIFT_OBJC_INTERFACE_HEADER_NAME)"],
                ]), post: true)
        var env = ["PRODUCT_MODULE_NAME": "Support"]
        ScriptPhase.configure(&env, root: root)
        XCTAssertThrowsError(try phase.paths(environment: &env, directory: root, expandLists: false)) {
            XCTAssertTrue(String(describing: $0).contains("SWIFT_OBJC_INTERFACE_HEADER_NAME"), "\($0)")
            XCTAssertTrue(String(describing: $0).contains("DERIVED_SOURCES_DIR"), "\($0)")
        }
        env["SWIFT_OBJC_INTERFACE_HEADER_NAME"] = "Support-Swift.h"
        let inputs = try phase.paths(environment: &env, directory: root, expandLists: false).inputs
        XCTAssertTrue(inputs.contains(root.appending(path: "DerivedSources/Support-Swift.h")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testPathsPreserveListEntriesAndScriptVariables() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "script test \(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try mkdir(root)
        let list = root.appending(path: "Inputs.xcfilelist")
        try Data("# Comment\n\n$(SRCROOT)/Spaced File.txt\nRelative.txt\n".utf8).write(to: list)
        let phase = try ScriptPhase(
            PBXObject(
                id: "script",
                fields: [
                    "inputFileListPaths": ["$(SRCROOT)/Inputs.xcfilelist"],
                    "outputPaths": ["$(DERIVED_FILE_DIR)/Foo.swift"],
                ]), post: false)
        var env = ["SRCROOT": root.path]
        ScriptPhase.configure(&env, root: root)
        let paths = try phase.paths(environment: &env, directory: root)
        XCTAssertEqual(env["SCRIPT_INPUT_FILE_LIST_0"], list.path)
        XCTAssertEqual(env["SCRIPT_INPUT_FILE_COUNT"], "0")
        XCTAssertEqual(env["SCRIPT_INPUT_FILE_LIST_COUNT"], "1")
        XCTAssertEqual(env["SCRIPT_OUTPUT_FILE_0"], root.appending(path: "DerivedSources/Foo.swift").path)
        XCTAssertEqual(paths.inputs.map(\.lastPathComponent), ["Inputs.xcfilelist", "Spaced File.txt", "Relative.txt"])
        XCTAssertEqual(paths.outputs.map(\.lastPathComponent), ["Foo.swift"])
    }

    @MainActor func testGeneratedSourcesRequireTrustAndRebuildOnInputOrOutputEdits() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "generator test \(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = ProcessInfo.processInfo.environment["EYEBUILD_ROOT"]
        let builds = root.deletingLastPathComponent().appending(path: "generator-builds-\(UUID())")
        setenv("EYEBUILD_ROOT", builds.path, 1)
        defer {
            if let original { setenv("EYEBUILD_ROOT", original, 1) } else { unsetenv("EYEBUILD_ROOT") }
            try? FileManager.default.removeItem(at: builds)
        }
        let project = root.appending(path: "Generator.xcodeproj")
        try mkdir(project)
        let pbx = """
            { rootObject = p; objects = {
                p = { isa = PBXProject; mainGroup = g; targets = (app); buildConfigurationList = configs; };
                g = { isa = PBXGroup; };
                configs = { isa = XCConfigurationList; buildConfigurations = (conf); };
                conf = { isa = XCBuildConfiguration; name = Debug; buildSettings = {
                    PRODUCT_BUNDLE_IDENTIFIER = org.example.Generated; MACOSX_DEPLOYMENT_TARGET = 14.0;
                }; };
                app = { isa = PBXNativeTarget; name = Example; productType = "com.apple.product-type.application";
                    buildConfigurationList = configs; buildPhases = (generate, sources); };
                generate = { isa = PBXShellScriptBuildPhase; name = Generate;
                    inputPaths = ("$(SRCROOT)/Text"); outputPaths = ("$(DERIVED_FILE_DIR)/main.swift");
                    shellScript = "echo run >> Runs; cp \\"$SCRIPT_INPUT_FILE_0\\" \\"$SCRIPT_OUTPUT_FILE_0\\""; };
                sources = { isa = PBXSourcesBuildPhase; files = (src); };
                src = { isa = PBXBuildFile; fileRef = ref; };
                ref = { isa = PBXFileReference; path = main.swift; sourceTree = DERIVED_FILE_DIR; };
            }; }
            """
        try Data(pbx.utf8).write(to: project.appending(path: "project.pbxproj"))
        let args = ["build", "--project", project.path, "--no-profile"]
        let runs = root.appending(path: "Runs")
        XCTAssertThrowsError(try Options(["inspect", "--project", project.path, "--allow-scripts"]))
        _ = try Project.inventory(project, target: nil)
        let refused = root.appending(path: "refused.json")
        do {
            _ = try await build(Options(args + ["--report", refused.path]))
            XCTFail("Expected explicit opt-in")
        } catch { XCTAssertTrue(String(describing: error).contains("--allow-scripts")) }
        XCTAssertEqual(try BuildReport.readIfPresent(refused)?.success, false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: runs.path))
        let runner = Runner(directory: root, verbose: false)
        let cases = [("first", 1), ("first", 1), ("second", 2), ("second", 3)]
        var reports: [BuildReport] = []
        for (index, item) in cases.enumerated() {
            let (text, count) = item
            let file = root.appending(path: "\(index).json")
            let trusted = try Options(args + ["--allow-scripts", "--report", file.path])
            try Data("print(\"\(text)\")\n".utf8).write(to: root.appending(path: "Text"))
            let app = try await build(trusted)
            let report = try XCTUnwrap(BuildReport.readIfPresent(file))
            XCTAssertTrue(report.success)
            XCTAssertEqual(report.targets.map(\.scripts), [1])
            XCTAssertEqual(report.tools.filter { $0.tool == "script" }.map(\.target), index == 1 ? [] : [0])
            let json = try String(contentsOf: file, encoding: .utf8)
            for value in ["Example", "Generated", "main.swift", "echo", "Runs", root.path] {
                XCTAssertFalse(json.contains(value))
            }
            reports.append(report)
            XCTAssertEqual(
                try runner.execute(app.appending(path: "Contents/MacOS/Example").path, [], capture: true), text)
            XCTAssertEqual(try String(contentsOf: runs, encoding: .utf8), String(repeating: "run\n", count: count))
            if count == 2 {
                let files = FileManager.default.enumerator(at: trusted.output, includingPropertiesForKeys: nil)
                let generated = try XCTUnwrap(
                    (files?.allObjects as? [URL])?.first { $0.lastPathComponent == "main.swift" })
                try Data("#error(\"stale\")".utf8).write(to: generated)
            }
        }
        XCTAssertTrue(try reports[0].compare(to: reports[1]).contains("Code reuse  0 -> 1"))
        do {
            _ = try await build(Options(args + ["--allow-scripts", "--report", refused.path]))
            XCTFail("Must not overwrite a previous report")
        } catch { XCTAssertEqual(try BuildReport.readIfPresent(refused)?.success, false) }
        let forged = root.appending(path: "forged.json")
        let content = try String(contentsOf: root.appending(path: "0.json"), encoding: .utf8)
        try Data(content.replacingOccurrences(of: "\"script\"", with: "\"private tool path\"").utf8).write(to: forged)
        XCTAssertThrowsError(try BuildReport.readIfPresent(forged))
    }
}
