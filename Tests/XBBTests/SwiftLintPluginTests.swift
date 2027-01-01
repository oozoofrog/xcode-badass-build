import Foundation
import XCTest

@testable import XBB

final class SwiftLintPluginTests: XCTestCase {
    private let fm = FileManager.default

    private func fixture() throws -> URL {
        let temp =
            ProcessInfo.processInfo.environment["EYEBUILD_ROOT"].map { URL(filePath: $0) }
            ?? fm.temporaryDirectory
        let root = temp.appending(path: "Lint support \(UUID())").resolvingSymlinksInPath()
        try mkdir(root.appending(path: "Sources/Library/Sub"))
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    func testRunsOnlyWithConsentAndPropagatesFailuresOnWarmBuilds() throws {
        let root = try fixture()
        let folder = root.appending(path: "Sources")
        let library = folder.appending(path: "Library")
        let swift = library.appending(path: "Sub/Two Words.swift")
        let tool = root.appending(path: "tool")
        let work = root.appending(path: "Work")
        let output = folder.appending(path: "arguments")
        let runner = Runner(directory: root, verbose: false)
        for file in [folder.appending(path: ".swiftlint.yml"), library.appending(path: ".swiftlint.yml"), swift] {
            try Data().write(to: file)
        }
        let body = #"""
            #!/bin/sh
            set -eu
            printf '%s\n' "$BUILD_WORKSPACE_DIRECTORY" "$@" > arguments
            if test -f reject; then exit 8; fi
            """#
        try Data(body.utf8).write(to: tool)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let app = try SwiftLintPlugin(executable: tool, root: root, sources: [swift, root.appending(path: "A.m")])
        let package = try SwiftLintPlugin(executable: tool, root: root, targetDirectory: library, sources: [swift])
        XCTAssertEqual(app.workspace.path, folder.path)
        XCTAssertEqual(package.workspace.path, folder.path)
        XCTAssertThrowsError(try app.run(in: work, runner: runner, consent: .denied)) {
            XCTAssertEqual(NativeResult(error: $0), .scriptConsent)
        }
        XCTAssertFalse(fm.fileExists(atPath: output.path))
        try app.run(in: work, runner: runner, consent: .allowed)
        let actual = try String(contentsOf: output, encoding: .utf8).split(separator: "\n").map(String.init)
        let cache =
            ProcessInfo.processInfo.environment["CI_XCODE_CLOUD"] == "TRUE"
            ? ["--no-cache"] : ["--cache-path", work.appending(path: "SwiftLint/Cache").path]
        XCTAssertEqual(actual, [folder.path, "lint", "--quiet", "--force-exclude"] + cache + [swift.path])
        try Data().write(to: folder.appending(path: "reject"))
        XCTAssertThrowsError(try package.run(in: work, runner: runner, consent: .allowed)) {
            XCTAssertEqual(($0 as? BuildError)?.result, .script)
        }
        let escape = root.deletingLastPathComponent().appending(path: "Other.swift")
        XCTAssertThrowsError(try SwiftLintPlugin(executable: tool, root: root, sources: [escape]))
    }

    func testRejectsImpostorsChangedRevisionsAndUnverifiedArtifacts() throws {
        let root = try fixture()
        let url = "https://github.com/SimplyDanny/SwiftLintPlugins.git"
        try SwiftLintPlugin.validate(location: url, revision: SwiftLintPlugin.revision)
        XCTAssertThrowsError(try SwiftLintPlugin.validate(location: url, revision: "other"))
        XCTAssertThrowsError(
            try SwiftLintPlugin.validate(
                location: "https://example.invalid/SwiftLintPlugins", revision: SwiftLintPlugin.revision))
        let runner = Runner(directory: root, verbose: false)
        let work = root.appending(path: "scratch")
        try Data("unknown".utf8).write(to: root.appending(path: SwiftLintPlugin.archiveName))
        for planning in [true, false] {
            XCTAssertThrowsError(
                try SwiftLintPlugin.tool(in: work, runner: runner, planning: planning, artifacts: root))
            XCTAssertFalse(fm.fileExists(atPath: work.path))
        }
        let folder = work.appending(path: "swiftlint-" + SwiftLintPlugin.revision)
        try mkdir(folder)
        let file = folder.appending(path: "swiftlint")
        try Data("modified".utf8).write(to: file)
        XCTAssertThrowsError(try SwiftLintPlugin.tool(in: work, runner: runner, planning: false, artifacts: root))
        XCTAssertEqual(try Data(contentsOf: file), Data("modified".utf8))
    }

    func testPBXPluginIsUnsupportedBeforePackageResolution() throws {
        let root = try fixture()
        let project = root.appending(path: "Client.xcodeproj")
        try mkdir(project)
        try Data("print(1)".utf8).write(to: root.appending(path: "main.swift"))
        let contents = """
            { rootObject = p; objects = {
                p = { isa = PBXProject; mainGroup = g; targets = (app); buildConfigurationList = list; };
                g = { isa = PBXGroup; };
                list = { isa = XCConfigurationList; buildConfigurations = (debug); };
                debug = { isa = XCBuildConfiguration; name = Debug; buildSettings = {
                    SDKROOT = macosx; PRODUCT_BUNDLE_IDENTIFIER = org.example.Client; }; };
                app = { isa = PBXNativeTarget; name = Client; productType = "com.apple.product-type.application";
                    buildConfigurationList = list; buildPhases = (src); dependencies = (dependency); };
                dependency = { isa = PBXTargetDependency; productRef = plugin; };
                plugin = { isa = XCSwiftPackageProductDependency; productName = "plugin:SwiftLintBuildToolPlugin"; };
                src = { isa = PBXSourcesBuildPhase; files = (input); };
                input = { isa = PBXBuildFile; fileRef = main; };
                main = { isa = PBXFileReference; path = main.swift; sourceTree = SOURCE_ROOT; };
            }; }
            """
        try Data(contents.utf8).write(to: project.appending(path: "project.pbxproj"))
        let args = ["inspect", "--project", project.path, "--target", "Client", "--sdk", "macosx", "--preflight"]
        let plan = try WorkspacePreflight.inspect(Options(args + ["--evaluate-packages"]))
        XCTAssertEqual(NativeResult(preflight: plan).code, 69, plan.review)
        XCTAssertTrue(plan.checks.first?.detail?.contains("plugin:SwiftLintBuildToolPlugin") == true, plan.review)
    }

    func testUnknownPluginAndUnapprovedPluginCannotReachBuild() throws {
        let root = try fixture()
        let project = root.appending(path: "Client.xcodeproj")
        try mkdir(project)
        let file = project.appending(path: "project.xcproj")
        for plugin in ["OtherPlugin", SwiftLintPlugin.product] {
            let contents = """
                {"configurations":["Debug"],"build-settings":{"SDKROOT":"macosx"},
                 "files":[{"path":"<PRODUCTS>/Client.app"}],
                 "packages":[{"kind":"remote","repository":"https://github.com/SimplyDanny/SwiftLintPlugins",
                              "version":{"version":"0.65.1"}}],
                 "targets":[{"name":"Client","product-type":"application","product":"Products/Client.app",
                             "build-phases":["compile-sources","frameworks"],
                             "dependencies":[{"kind":"package","package":"SwiftLintPlugins",
                             "product-name":"\(plugin)","product-type":"build-tool-plugin"}]}]}
                """
            try Data(contents.utf8).write(to: file)
            let args = ["--project", project.path, "--target", "Client", "--sdk", "macosx"]
            let inventory = try Project.inventory(project, target: "Client")
            XCTAssertEqual(inventory.first?.packageProducts, [plugin])
            let plan = try WorkspacePreflight.inspect(Options(["inspect", "--preflight"] + args))
            XCTAssertFalse(plan.ready)
            XCTAssertEqual(plan.checks.first?.status, .unsupported, plan.review)
            XCTAssertThrowsError(try TuningGraph(Options(["build"] + args), scratch: root)) {
                XCTAssertTrue(String(describing: $0).contains(plugin), "\($0)")
            }
        }
    }
}
