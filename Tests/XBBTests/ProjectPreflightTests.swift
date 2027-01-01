import Foundation
import XCTest

@testable import XBB

final class ProjectPreflightTests: XCTestCase {
    private func fixture() throws -> (root: URL, project: URL, workspace: URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let project = root.appending(path: "App.xcodeproj")
        let workspace = root.appending(path: "Example.xcworkspace")
        try mkdir(project)
        try mkdir(workspace)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let xml = #"<Workspace><FileRef location="group:App.xcodeproj"/></Workspace>"#
        try Data(xml.utf8).write(to: workspace.appending(path: "contents.xcworkspacedata"))
        return (root, project, workspace)
    }

    private func write(
        _ project: URL, _ target: [String: Any], settings: [String: Any] = [:],
        other: [[String: Any]] = []
    ) throws {
        var app: [String: Any] = ["name": "App", "product-type": "application", "build-phases": ["compile-sources"]]
        app.merge(target) { _, new in new }
        let document: [String: Any] = [
            "configurations": ["Debug", "Release"], "build-settings": settings,
            "targets": [app] + other, "files": [],
        ]
        try JSONSerialization.data(withJSONObject: document).write(to: project.appending(path: "project.xcproj"))
    }

    private func arguments(_ url: URL) -> [String] {
        [
            url.pathExtension == "xcworkspace" ? "--workspace" : "--project", url.path,
            "--sdk", "iphonesimulator", "--target", "App",
        ]
    }

    @MainActor func testModernScriptConsentPrecedesMissingInputsAndBuildTasks() async throws {
        let (root, project, workspace) = try fixture()
        let clips = [
            "kind": "script", "name": "Pack Mate Clips", "shell": "/bin/sh",
            "script": #""${PROJECT_DIR}/Scripts/pack_mate_clips.sh""#,
        ]
        let provenance = [
            "kind": "script", "name": "Embed Internal Build Provenance", "shell": "/bin/sh",
            "script": #""${PROJECT_DIR}/Scripts/embed_internal_build_provenance.sh""#,
        ]
        let lint = [
            "kind": "script", "name": "SwiftLint", "shell": "/bin/sh",
            "script": #""$SRCROOT/Scripts/run_swiftlint.sh" --reporter xcode"#,
        ]
        try write(
            project, ["build-phases": [clips, provenance], "dependencies": ["Lint"]],
            other: [["name": "Lint", "kind": "aggregate", "build-phases": [lint]]])
        let names = ["Pack Mate Clips", "Embed Internal Build Provenance", "SwiftLint"]
        let rows = try Project.inventory(project, target: "App")
        XCTAssertEqual(rows.map(\.productType), ["application", "aggregate"])
        XCTAssertEqual(rows.flatMap(\.scriptNames), names)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(rows), as: UTF8.self).contains("PROJECT_DIR"))
        let graph = try TuningGraph(Options(["inspect"] + arguments(project)), scratch: root)
        XCTAssertEqual(graph.targets.last?.scriptNames, names)
        XCTAssertThrowsError(try graph.inputDigest()) {
            XCTAssertTrue(String(describing: $0).contains("--allow-scripts"))
        }
        let summary = try WorkspaceGraph(workspace).report(
            target: "App", configuration: "Debug",
            sdk: "iphonesimulator", summaryOnly: true)
        XCTAssertEqual(summary.summary.features["script"]?.occurrences, 3)
        XCTAssertNil(summary.targets)
        for url in [project, workspace] {
            let args = arguments(url)
            let plan = try WorkspacePreflight.inspect(Options(["inspect", "--preflight"] + args))
            XCTAssertTrue(plan.ready, plan.review)
            XCTAssertEqual(plan.checks.last?.scriptNames, names)
            let shared = try WorkspacePreflight.inspect(Options(["inspect", "--preflight", "--summary-only"] + args))
            XCTAssertEqual(shared.checks.last?.scripts, 3)
            XCTAssertNil(shared.checks.last?.scriptNames)
            let options = try Options(["build", "--build-dir", root.appending(path: "out").path] + args)
            XCTAssertFalse(options.allowScripts)
            do {
                _ = try await build(options)
                XCTFail("Untrusted build succeeded")
            } catch {
                XCTAssertTrue(String(describing: error).contains("Pack Mate Clips"), "\(error)")
                XCTAssertEqual(NativeResult(error: error), .scriptConsent)
                XCTAssertTrue(String(describing: error).contains("--allow-scripts"))
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "Scripts").path))
        let trusted = try ModernProject.load(
            project, target: nil, configuration: "Debug", sdk: "iphonesimulator", consent: .allowed)
        XCTAssertEqual(trusted.last?.scriptNames, names)
        try write(
            project, ["dependencies": ["Lint"]], other: [["name": "Lint", "kind": "aggregate", "build-phases": [lint]]])
        XCTAssertThrowsError(
            try ModernProject.load(project, target: nil, configuration: "Debug", sdk: "iphonesimulator")
        ) {
            XCTAssertTrue(String(describing: $0).contains("SwiftLint"))
        }
    }

    func testSettingsCannotEnableScriptsAndConsentDoesNotAuthorizeUnknownCommands() throws {
        let (_, project, _) = try fixture()
        try write(
            project, ["build-settings": ["XBB_MATE_CLIPS": "YES", "XBB_PROVENANCE": "YES", "XBB_SWIFTLINT": "YES"]])
        let graph = try ModernProject.load(project, target: nil, configuration: "Debug", sdk: "macosx")
        XCTAssertEqual(graph.last?.scriptNames, [])
        try write(
            project,
            [
                "build-phases": [
                    ["kind": "script", "name": "Pack Mate Clips", "shell": "/bin/sh", "script": "echo changed"]
                ]
            ])
        for consent in [ScriptConsent.planning, .allowed] {
            XCTAssertThrowsError(
                try ModernProject.load(project, target: nil, configuration: "Debug", sdk: "macosx", consent: consent)
            ) {
                XCTAssertTrue(String(describing: $0).contains("Script phase Pack Mate Clips"))
            }
        }
    }

    func testModernPackageMembersAndPluginAreInventoriedButNeverPlanned() throws {
        let (root, project, workspace) = try fixture()
        for dependency in [
            ["package-product-members": [["product-name": "PapersGuide"], ["product-name": "FoldCompiler"]]],
            ["dependencies": [["kind": "package", "product-name": "SwiftLintBuildToolPlugin"]]],
        ] {
            try write(project, dependency, other: [["name": "Unrelated", "product-type": "application"]])
            let rows = try Project.inventory(project, target: "App")
            let expected = dependency.values.flatMap { $0 }.compactMap { $0["product-name"] }.sorted()
            XCTAssertEqual(rows.first?.packageProducts, expected)
            XCTAssertNoThrow(
                try ModernProject.load(project, target: "Unrelated", configuration: "Debug", sdk: "macosx"))
            for command in ["inspect", "build"] {
                let options = try Options([command] + arguments(project))
                XCTAssertThrowsError(try TuningGraph(options, scratch: root)) { error in
                    XCTAssertTrue(String(describing: error).contains("Unexpanded SwiftPM"))
                    for name in expected { XCTAssertTrue(String(describing: error).contains(name)) }
                }
            }
            for url in [workspace, project] {
                let result = try WorkspacePreflight.inspect(Options(["inspect", "--preflight"] + arguments(url)))
                XCTAssertNil(result.setupFailure)
                XCTAssertEqual(result.checks.first?.stage, .packages)
                XCTAssertEqual(result.checks.first?.status, .unsupported)
                for name in expected { XCTAssertTrue(result.checks.first?.detail?.contains(name) == true) }
            }
        }
    }

    @MainActor func testPBXProjectRetriesCopyGraphAndReportsScriptsWithoutReadingLists() async throws {
        let (root, project, workspace) = try fixture()
        let pbx = """
            { rootObject = project; objects = {
                project = { isa = PBXProject; mainGroup = group; targets = (app, ext); buildConfigurationList = list; };
                group = { isa = PBXGroup; };
                list = { isa = XCConfigurationList; buildConfigurations = (debug); };
                debug = { isa = XCBuildConfiguration; name = Debug; buildSettings = { SDKROOT = iphoneos; }; };
                app = { isa = PBXNativeTarget; name = App; productType = "com.apple.product-type.application";
                    buildConfigurationList = list; buildPhases = (src, copy, script); };
                ext = { isa = PBXNativeTarget; name = Widget; productType = "com.apple.product-type.app-extension";
                    buildConfigurationList = list; buildPhases = (src); productReference = product; };
                product = { isa = PBXFileReference; path = Widget.appex; sourceTree = BUILT_PRODUCTS_DIR; };
                copy = { isa = PBXCopyFilesBuildPhase; files = (embed); dstSubfolderSpec = 13; };
                embed = { isa = PBXBuildFile; fileRef = product; };
                src = { isa = PBXSourcesBuildPhase; files = (source); };
                source = { isa = PBXBuildFile; fileRef = input; };
                input = { isa = PBXFileReference; path = main.swift; sourceTree = SOURCE_ROOT; };
                script = { isa = PBXShellScriptBuildPhase; name = Relay; shellScript = "exit 1";
                    inputFileListPaths = ("$(SRCROOT)/Missing.xcfilelist"); };
            }; }
            """
        try Data(pbx.utf8).write(to: project.appending(path: "project.pbxproj"))
        try Data("print(0)".utf8).write(to: root.appending(path: "main.swift"))
        XCTAssertThrowsError(try Project.load(project, target: nil, configuration: "Debug", sdk: "iphonesimulator")) {
            XCTAssertTrue(String(describing: $0).contains("PBXCopyFilesBuildPhase"))
        }
        XCTAssertEqual(try Project.inventory(project, target: "App").first?.scriptNames, ["Relay"])
        let inspect = try Options(["inspect", "--project", project.path, "--sdk", "iphonesimulator"])
        let graph = try TuningGraph(inspect, scratch: root)
        XCTAssertTrue(graph.isWorkspace)
        XCTAssertEqual(graph.targets.map(\.name), ["Widget", "App"])
        XCTAssertEqual(graph.summary.last?.dependencies, [0])
        XCTAssertEqual(graph.targets.last?.scriptNames, ["Relay"])
        XCTAssertThrowsError(try graph.inputDigest()) {
            XCTAssertTrue(String(describing: $0).contains("--allow-scripts"))
        }
        for url in [project, workspace] {
            let check = try WorkspacePreflight.inspect(Options(["inspect", "--preflight"] + arguments(url)))
            XCTAssertTrue(check.ready, check.review)
            XCTAssertEqual(check.checks.compactMap(\.name), ["Widget", "App"])
            XCTAssertEqual(check.checks.last?.scriptNames, ["Relay"])
            do {
                _ = try await build(
                    Options(["build", "--build-dir", root.appending(path: "out").path] + arguments(url)))
                XCTFail("Expected rejection")
            } catch {
                XCTAssertTrue(String(describing: error).contains("--allow-scripts"), "\(error)")
                XCTAssertEqual(NativeResult(error: error), .scriptConsent)
                XCTAssertTrue(String(describing: error).contains("Relay"))
            }
        }
        let mac = try Options(["inspect", "--project", project.path, "--sdk", "macosx"])
        XCTAssertThrowsError(try TuningGraph(mac, scratch: root)) {
            XCTAssertTrue(String(describing: $0).contains("Incompatible SDK macosx"), "\($0)")
        }
    }

    func testLinkedFrameworkFallsBackToTheSameGraphForInspectAndPreflight() throws {
        let (root, project, _) = try fixture()
        let manifest = FrameworkTests.project
            .replacingOccurrences(of: "targets = (kit)", with: "targets = (kit, app)")
            .replacingOccurrences(
                of: "kit = {isa = PBXNativeTarget;",
                with: """
                    app = { isa = PBXNativeTarget; name = App; productType = "com.apple.product-type.application";
                        buildConfigurationList = defaults; buildPhases = (sources, link, copy); };
                    product = { isa = PBXFileReference; path = SampleKit.framework; sourceTree = BUILT_PRODUCTS_DIR; };
                    link = { isa = PBXFrameworksBuildPhase; files = (ref); };
                    ref = { isa = PBXBuildFile; fileRef = product; };
                    copy = { isa = PBXCopyFilesBuildPhase; files = (embed); dstSubfolderSpec = 10; };
                    embed = { isa = PBXBuildFile; fileRef = product; settings = { ATTRIBUTES = (CodeSignOnCopy); }; };
                    kit = {isa = PBXNativeTarget; productReference = product;
                    """)
        try Data(manifest.utf8).write(to: project.appending(path: "project.pbxproj"))
        try Data("public struct API {}".utf8).write(to: root.appending(path: "API.swift"))
        let args = ["inspect", "LD_RUNPATH_SEARCH_PATHS=@executable_path/Frameworks"] + arguments(project)
        XCTAssertThrowsError(try Project.load(project, target: "App", configuration: "Debug", sdk: "iphonesimulator")) {
            XCTAssertTrue(String(describing: $0).contains("Linked target SampleKit"))
        }
        let graph = try TuningGraph(Options(args), scratch: root)
        XCTAssertEqual(graph.targets.map(\.name), ["SampleKit", "App"])
        XCTAssertEqual(graph.targets.last?.embeddedFrameworks.map(\.source.lastPathComponent), ["SampleKit.framework"])
        let result = try WorkspacePreflight.inspect(Options(args + ["--preflight"]))
        XCTAssertTrue(result.ready, result.review)
        XCTAssertEqual(result.checks.compactMap(\.name), graph.targets.map(\.name))
    }

    func testAutomaticFamiliesAcceptDeviceSDKsAndCatalystWithoutLeakingFamilies() throws {
        let (_, project, workspace) = try fixture()
        func configure(_ supported: String, _ families: String) throws {
            try write(
                project, [:],
                settings: [
                    "SDKROOT": "auto", "SUPPORTED_PLATFORMS": supported, "TARGETED_DEVICE_FAMILY": families,
                ])
        }
        func resolve(_ sdk: String) throws -> String? {
            try ModernProject.load(project, target: "App", configuration: "Debug", sdk: sdk).last?
                .settings["TARGETED_DEVICE_FAMILY"]
        }
        try configure("iphoneos iphonesimulator xros", "1,2,7")
        XCTAssertEqual(try resolve("iphonesimulator"), "1,2")
        try configure("iphoneos appletvos watchos xrsimulator", "1,2,3,4,7")
        XCTAssertEqual(try resolve("xrsimulator"), "7")
        try configure("iphoneos iphonesimulator macosx", "1,2,6")
        XCTAssertEqual(try resolve("iphonesimulator"), "1,2")
        XCTAssertEqual(try resolve("macosx"), "1,2,6")
        try configure("iphoneos iphonesimulator", "1,2,6")
        XCTAssertThrowsError(try resolve("iphonesimulator")) {
            guard case ProjectError.invalid = $0 else { return XCTFail("Unexpected error \($0)") }
        }
        for url in [project, workspace] {
            let report = try WorkspacePreflight.inspect(Options(["inspect", "--preflight"] + arguments(url)))
            let check = try XCTUnwrap(report.checks.first)
            XCTAssertEqual(check.status, .invalid)
            XCTAssertEqual(check.stage, .sdk)
            XCTAssertNotNil(check.origin)
            XCTAssertTrue(check.detail?.contains("TARGETED_DEVICE_FAMILY") == true)
        }
    }

    func testWrongRootSDKIsActionableButUnsupportedPlatformsStayUnsupported() throws {
        let (_, project, workspace) = try fixture()
        for (settings, actionable) in [
            (["SDKROOT": "macosx"], true),
            (["SDKROOT": "auto", "SUPPORTED_PLATFORMS": "macosx"], true),
            (["SDKROOT": "macosx", "SUPPORTED_PLATFORMS": "macosx iphonesimulator"], false),
            (["SDKROOT": "auto", "SUPPORTED_PLATFORMS": "iphoneos"], false),
            (["SDKROOT": "driverkit"], false),
        ] {
            try write(project, [:], settings: settings)
            for url in [project, workspace] {
                let args = arguments(url)
                let report = try WorkspacePreflight.inspect(
                    Options(["inspect", "--preflight", "--summary-only"] + args))
                let failure = try XCTUnwrap(report.checks.first)
                XCTAssertEqual(failure.status, .unsupported)
                XCTAssertNil(failure.detail)
                let result = NativeResult(preflight: report)
                XCTAssertEqual(result.code, actionable ? 64 : 69, report.review)
                XCTAssertTrue(result.line.hasSuffix(actionable ? "reason=destination" : "reason=unsupported"))
            }
            XCTAssertThrowsError(
                try ModernProject.load(project, target: "App", configuration: "Debug", sdk: "iphonesimulator")
            ) {
                XCTAssertEqual(NativeResult(error: $0).code, actionable ? 64 : 69)
            }
        }
    }

    func testPBXAppHonorsItsDeclaredSDKWhenSupportedPlatformsIsAbsent() throws {
        let (root, project, workspace) = try fixture()
        try Data("print(1)".utf8).write(to: root.appending(path: "main.swift"))
        for (sdk, destination) in [
            ("macosx", "iphonesimulator"), ("iphoneos", "macosx"), ("appletvos", "iphonesimulator"),
            ("watchos", "macosx"), ("xros", "macosx"),
        ] {
            let pbx = """
                { rootObject = p; objects = {
                    p = { isa = PBXProject; mainGroup = group; targets = (app); buildConfigurationList = list; };
                    group = { isa = PBXGroup; };
                    list = { isa = XCConfigurationList; buildConfigurations = (debug); };
                    debug = { isa = XCBuildConfiguration; name = Debug; buildSettings = { SDKROOT = \(sdk); }; };
                    app = { isa = PBXNativeTarget; name = App; productType = "com.apple.product-type.application";
                        buildConfigurationList = list; buildPhases = (src); };
                    src = { isa = PBXSourcesBuildPhase; files = (input); };
                    input = { isa = PBXBuildFile; fileRef = main; };
                    main = { isa = PBXFileReference; path = main.swift; sourceTree = SOURCE_ROOT; };
                }; }
                """
            try Data(pbx.utf8).write(to: project.appending(path: "project.pbxproj"))
            for url in [project, workspace] {
                let args = arguments(url).map { $0 == "iphonesimulator" ? destination : $0 }
                let report = try WorkspacePreflight.inspect(Options(["inspect", "--preflight"] + args))
                XCTAssertFalse(report.ready, report.review)
                XCTAssertTrue(report.checks.contains { $0.detail?.contains("Incompatible SDK") == true }, report.review)
                XCTAssertEqual(NativeResult(preflight: report).code, 64, report.review)
                XCTAssertTrue(NativeResult(preflight: report).line.hasSuffix("reason=destination"))
            }
            if sdk == "iphoneos" {
                let multiple = pbx.replacingOccurrences(
                    of: "SDKROOT = iphoneos;",
                    with:
                        #"SDKROOT = iphoneos; SUPPORTED_PLATFORMS = "iphoneos iphonesimulator watchos watchsimulator";"#
                )
                try Data(multiple.utf8).write(to: project.appending(path: "project.pbxproj"))
                for url in [project, workspace] {
                    let args = arguments(url).map { $0 == "iphonesimulator" ? "watchsimulator" : $0 }
                    let report = try WorkspacePreflight.inspect(Options(["inspect", "--preflight"] + args))
                    XCTAssertEqual(NativeResult(preflight: report), .unsupported, report.review)
                }
            }
            if sdk == "macosx" {
                for fix in ["SDKROOT = auto;", #"SDKROOT = macosx; SUPPORTED_PLATFORMS = "macosx iphonesimulator";"#] {
                    let updated = pbx.replacingOccurrences(of: "SDKROOT = macosx;", with: fix)
                    try Data(updated.utf8).write(to: project.appending(path: "project.pbxproj"))
                    let args = ["inspect", "--preflight"] + arguments(project)
                    let report = try WorkspacePreflight.inspect(Options(args))
                    XCTAssertTrue(report.ready, report.review)
                }
            }
        }
    }

    private func writeFailingPBX(_ project: URL) throws {
        let pbx = """
            { rootObject = project; objects = {
                project = { isa = PBXProject; mainGroup = group; targets = (app); buildConfigurationList = list; };
                group = { isa = PBXGroup; };
                list = { isa = XCConfigurationList; buildConfigurations = (debug); };
                debug = { isa = XCBuildConfiguration; name = Debug; buildSettings = { SDKROOT = iphoneos; }; };
                app = { isa = PBXNativeTarget; name = App; productType = "com.apple.product-type.application";
                    buildConfigurationList = list; buildPhases = (script); };
                script = { isa = PBXShellScriptBuildPhase; name = Relay; shellPath = relative; };
            }; }
            """
        try Data(pbx.utf8).write(to: project.appending(path: "project.pbxproj"))
    }

    func testSinglePBXProductsCheckGeneratedScriptPathsWithAndWithoutWorkspace() throws {
        let (root, project, workspace) = try fixture()
        try Data("print(1)".utf8).write(to: root.appending(path: "main.swift"))
        let pbx = """
            { rootObject = p; objects = {
                p = { isa = PBXProject; mainGroup = g; targets = (app); buildConfigurationList = list; };
                g = { isa = PBXGroup; };
                list = { isa = XCConfigurationList; buildConfigurations = (debug); };
                debug = { isa = XCBuildConfiguration; name = Debug; buildSettings = { SDKROOT = iphoneos; }; };
                app = { isa = PBXNativeTarget; name = App; productType = "com.apple.product-type.application";
                    buildConfigurationList = list; buildPhases = (src,script); };
                src = { isa = PBXSourcesBuildPhase; files = (input); };
                input = { isa = PBXBuildFile; fileRef = main; };
                main = { isa = PBXFileReference; path = main.swift; sourceTree = SOURCE_ROOT; };
                script = { isa = PBXShellScriptBuildPhase; name = Relay; shellPath = "/bin/sh"; shellScript = "exit 1";
                    inputPaths = ("$(DERIVED_SOURCES_DIR)/$(SWIFT_OBJC_INTERFACE_HEADER_NAME)"); };
            }; }
            """
        for type in ["application", "app-extension", "framework"] {
            let input = pbx.replacingOccurrences(of: "product-type.application", with: "product-type." + type)
            try Data(input.utf8).write(to: project.appending(path: "project.pbxproj"))
            for url in [project, workspace] {
                let result = try WorkspacePreflight.inspect(Options(["inspect", "--preflight"] + arguments(url)))
                XCTAssertFalse(result.ready)
                XCTAssertEqual(result.checks.first?.stage, .script)
                XCTAssertEqual(result.checks.first?.scriptNames, ["Relay"])
                XCTAssertTrue(
                    result.checks.first?.detail?.contains("SWIFT_OBJC_INTERFACE_HEADER_NAME") == true,
                    "\(result.checks)")
                let options = try Options(["inspect"] + arguments(url))
                XCTAssertThrowsError(try TuningGraph(options, scratch: root)) {
                    XCTAssertTrue(String(describing: $0).contains("SWIFT_OBJC_INTERFACE_HEADER_NAME"), "\($0)")
                }
            }
        }
        let file = project.appending(path: "project.pbxproj")
        let tv = pbx.replacingOccurrences(of: "SDKROOT = iphoneos", with: "SDKROOT = appletvos")
        try Data(tv.utf8).write(to: file)
        let args = ["inspect", "--project", project.path, "--target", "App", "--sdk", "appletvsimulator"]
        let direct = try WorkspacePreflight.inspect(Options(args + ["--preflight"]))
        XCTAssertEqual(direct.checks.first?.stage, .script, direct.review)
        let invalidVersion = pbx.replacingOccurrences(of: "(src,script)", with: "(src)")
            .replacingOccurrences(
                of: "SDKROOT = iphoneos;",
                with: #"SDKROOT = iphoneos; VERSIONING_SYSTEM = "apple-generic"; CURRENT_PROJECT_VERSION = bad;"#)
        try Data(invalidVersion.utf8).write(to: file)
        for url in [project, workspace] {
            let result = try WorkspacePreflight.inspect(Options(["inspect", "--preflight"] + arguments(url)))
            XCTAssertEqual(result.checks.first?.stage, .compiler, result.review)
            let options = try Options(["inspect"] + arguments(url))
            XCTAssertThrowsError(try TuningGraph(options, scratch: root)) {
                XCTAssertTrue(String(describing: $0).contains("Apple Generic version settings"), "\($0)")
            }
        }
    }

    func testStandalonePBXFailureMatchesWorkspaceAndRedactsNames() throws {
        let (_, project, workspace) = try fixture()
        try writeFailingPBX(project)
        func failure(_ url: URL, summary: Bool = false) throws -> WorkspacePreflight.Check {
            let args = ["inspect", "--preflight"] + arguments(url) + (summary ? ["--summary-only"] : [])
            let result = try WorkspacePreflight.inspect(Options(args))
            XCTAssertNil(result.setupFailure)
            XCTAssertEqual(result.checks.count, 1)
            return try XCTUnwrap(result.checks.first)
        }
        let local = try failure(project)
        let wrapped = try failure(workspace)
        XCTAssertEqual(local.destination, wrapped.destination)
        XCTAssertEqual(local.status, .unsupported)
        XCTAssertEqual(local.stage, .script)
        XCTAssertEqual(local.name, "App")
        XCTAssertEqual(local.scriptNames, ["Relay"])
        XCTAssertNotNil(local.origin)
        XCTAssertEqual(local.origin, wrapped.origin)
        XCTAssertEqual(local.stage, wrapped.stage)
        XCTAssertEqual(local.status, wrapped.status)
        XCTAssertEqual(local.scriptNames, wrapped.scriptNames)
        let shared = try failure(project, summary: true)
        XCTAssertEqual(shared.origin, local.origin)
        XCTAssertNil(shared.scriptNames)
        XCTAssertNil(shared.detail)
        XCTAssertNil(shared.name)

        for url in [project, workspace] {
            let args = ["inspect", "--preflight", "--configuration", "Missing"] + arguments(url)
            let report = try WorkspacePreflight.inspect(Options(args))
            XCTAssertNil(report.setupFailure)
            XCTAssertEqual(report.checks.first?.stage, .settings)
            XCTAssertEqual(report.checks.first?.status, .configuration)
            XCTAssertEqual(report.checks.first?.scriptNames, ["Relay"])
        }
    }

    func testUnknownProjectTargetKeepsApplicationCandidates() throws {
        let (root, project, _) = try fixture()
        try writeFailingPBX(project)
        let options = try Options([
            "inspect", "--project", project.path, "--target", "Unknown", "--sdk", "iphonesimulator",
        ])
        XCTAssertThrowsError(try TuningGraph(options, scratch: root)) {
            guard case ProjectError.target(let detail, _, _) = $0 else { return XCTFail("Unexpected error \($0)") }
            XCTAssertEqual(detail, "Could not select \"Unknown\". Application targets: App")
        }
    }

    func testAggregateFailureReportsDependencyStageAndRetainsUniqueScripts() throws {
        let (_, project, workspace) = try fixture()
        let lint = [
            "kind": "script", "name": "SwiftLint", "shell": "/bin/sh",
            "script": #""$SRCROOT/Scripts/run_swiftlint.sh" --reporter xcode"#,
        ]
        let aggregate: [String: Any] = ["name": "Lint", "kind": "aggregate", "build-phases": [lint]]
        let args = ["inspect", "--preflight"] + arguments(workspace)
        try write(project, ["build-phases": [lint], "dependencies": ["Lint"]], other: [aggregate])
        let planned = try WorkspacePreflight.inspect(Options(args))
        XCTAssertTrue(planned.ready)
        XCTAssertEqual(planned.checks.first?.scriptNames, ["SwiftLint"])
        XCTAssertEqual(planned.checks.first?.scripts, 1)
        for phases: [Any] in [[], [lint, "compile-sources"]] {
            let other: [String: Any] = ["name": "Other", "kind": "aggregate", "build-phases": phases]
            try write(project, ["dependencies": ["Lint", "Other"]], other: [aggregate, other])
            let report = try WorkspacePreflight.inspect(Options(args))
            let failed = try XCTUnwrap(report.checks.first)
            XCTAssertEqual(failed.stage, .dependencies)
            XCTAssertEqual(failed.status, .unsupported)
            XCTAssertEqual(failed.scriptNames, ["SwiftLint"])
            let shared = try WorkspacePreflight.inspect(Options(args + ["--summary-only"]))
            XCTAssertNil(shared.checks.first?.scriptNames)
        }
    }

    func testMultiplatformFamilySelectionPreservesOnlySupportedDevices() throws {
        let (_, project, _) = try fixture()
        func family(_ sdk: String) throws -> String? {
            try ModernProject.load(project, target: nil, configuration: "Debug", sdk: sdk).last?
                .settings["TARGETED_DEVICE_FAMILY"]
        }
        let settings = ["SDKROOT": "auto", "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator macosx xros xrsimulator"]
        try write(project, ["build-settings": ["TARGETED_DEVICE_FAMILY": "1,2,7"]], settings: settings)
        XCTAssertEqual(try family("iphonesimulator"), "1,2")
        XCTAssertEqual(try family("xrsimulator"), "7")
        for raw in ["1,2", "1,2,7,99", "1,iPad,7"] {
            try write(project, ["build-settings": ["TARGETED_DEVICE_FAMILY": raw]], settings: settings)
            XCTAssertThrowsError(try family("xrsimulator"))
        }
    }

    func testMixedWorkspaceKeepsTargetSelectionAndRedactsModernFailures() throws {
        let (root, project, workspace) = try fixture()
        let kit = root.appending(path: "Kit.xcodeproj")
        try mkdir(kit)
        try Data(FrameworkTests.project.utf8).write(to: kit.appending(path: "project.pbxproj"))
        try write(project, ["package-product-members": [["product-name": "PrivateProduct"]]])
        let xml = """
            <Workspace><FileRef location="group:App.xcodeproj"/><FileRef location="group:Kit.xcodeproj"/></Workspace>
            """
        try Data(xml.utf8).write(to: workspace.appending(path: "contents.xcworkspacedata"))
        let graph = try WorkspaceGraph(workspace)
        XCTAssertEqual(try graph.project(for: "SampleKit").path, kit.path)
        XCTAssertEqual(try graph.project(for: "App").path, project.path)
        let report = try graph.report(target: nil, configuration: "Debug", sdk: "iphonesimulator", summaryOnly: false)
        XCTAssertEqual(report.summary.workspaceProjects, 2)
        XCTAssertEqual(report.summary.features["packageProduct"]?.occurrences, 1)
        let check = try graph.preflight(Options(["inspect", "--preflight", "--summary-only"] + arguments(workspace)))
        XCTAssertEqual(check.checks.first?.id, try graph.select("App"))
        XCTAssertEqual(check.checks.first?.stage, .packages)
        XCTAssertNil(check.checks.first?.detail)
        XCTAssertNil(check.checks.first?.name)
    }

    func testDestinationUsesResolvedSettingsAndRejectsWrongSDK() throws {
        let (_, project, _) = try fixture()
        func resolve(_ sdk: String, _ configuration: String = "Debug") throws -> String? {
            try ModernProject.load(project, target: nil, configuration: configuration, sdk: sdk).last?.settings[
                "SDKROOT"]
        }
        for (device, simulator) in [
            ("iphoneos", "iphonesimulator"), ("watchos", "watchsimulator"),
            ("appletvos", "appletvsimulator"), ("xros", "xrsimulator"), ("macosx", "macosx"),
        ] {
            try write(
                project, ["build-settings": ["SDKROOT[config=Debug]": "auto"]],
                settings: ["SDKROOT": device, "SUPPORTED_PLATFORMS": [device, simulator]])
            XCTAssertEqual(try resolve(simulator), simulator)
            XCTAssertEqual(try resolve(simulator, "Release"), simulator)
            let wrong = device == "iphoneos" ? "xrsimulator" : "iphonesimulator"
            XCTAssertThrowsError(try resolve(wrong)) {
                XCTAssertTrue(String(describing: $0).contains("SUPPORTED_PLATFORMS"))
            }
            XCTAssertThrowsError(try resolve(wrong, "Release")) {
                XCTAssertTrue(String(describing: $0).contains("SDK \(device)"))
            }
        }
        try write(
            project, ["build-settings": ["SUPPORTED_PLATFORMS": "$(inherited) xrsimulator"]],
            settings: ["SDKROOT": "auto", "SUPPORTED_PLATFORMS": "macosx iphonesimulator"])
        for sdk in ["macosx", "iphonesimulator", "xrsimulator"] { XCTAssertEqual(try resolve(sdk), sdk) }
        XCTAssertThrowsError(try resolve("watchsimulator"))
    }
}
