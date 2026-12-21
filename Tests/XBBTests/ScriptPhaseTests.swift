import Foundation
import XCTest

@testable import XBB

final class ScriptPhaseTests: XCTestCase {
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
        do {
            _ = try await build(Options(args))
            XCTFail("Expected explicit opt-in")
        } catch { XCTAssertTrue(String(describing: error).contains("--allow-scripts")) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: runs.path))
        let trusted = try Options(args + ["--allow-scripts"])
        let runner = Runner(directory: root, verbose: false)
        for (text, count) in [("first", 1), ("first", 1), ("second", 2), ("second", 3)] {
            try Data("print(\"\(text)\")\n".utf8).write(to: root.appending(path: "Text"))
            let app = try await build(trusted)
            XCTAssertEqual(
                try runner.execute(app.appending(path: "Contents/MacOS/Example").path, [], capture: true), text)
            XCTAssertEqual(try String(contentsOf: runs, encoding: .utf8), String(repeating: "run\n", count: count))
            if count == 2 {
                let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
                let generated = try XCTUnwrap(
                    (files?.allObjects as? [URL])?.first { $0.lastPathComponent == "main.swift" })
                try Data("#error(\"stale\")".utf8).write(to: generated)
            }
        }
    }
}
