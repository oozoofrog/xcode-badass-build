import Foundation
import XCTest

@testable import XBB

final class WorkspaceGraphTests: XCTestCase {
    func testScriptPathsAndExcludedXCFrameworksAreResolvedBeforeValidatingPhases() throws {
        let app = project(
            "Client", "Client.app", type: "application", phases: "script,src,link,copy",
            objects: """
                script = { isa = PBXShellScriptBuildPhase; shellScript = "exit 1"; };
                src = { isa = PBXSourcesBuildPhase; files = (source); };
                source = { isa = PBXBuildFile; fileRef = entry; };
                entry = { isa = PBXFileReference; path = main.swift; sourceTree = SOURCE_ROOT; };
                link = { isa = PBXFrameworksBuildPhase; files = (binary); };
                binary = { isa = PBXBuildFile; fileRef = vendor; };
                copy = { isa = PBXCopyFilesBuildPhase; dstSubfolderSpec = 10; files = (embed); };
                embed = { isa = PBXBuildFile; fileRef = vendor; settings = { ATTRIBUTES = (CodeSignOnCopy); }; };
                vendor = { isa = PBXFileReference; sourceTree = SOURCE_ROOT; path = Vendor.xcframework;
                    expectedSignature = broken; };
                """
        ).replacingOccurrences(
            of: "name = Debug;",
            with: """
                name = Debug; buildSettings = {
                    EXCLUDED_SOURCE_FILE_NAMES = ("$(DERIVED_FILE_DIR)/Generated.swift", "Vendor.xcframework");
                };
                """)
        let graph = try workspace(["Client": app])
        let root = graph.projects[0].root
        try Data("print(0)".utf8).write(to: root.appending(path: "main.swift"))
        let args = [
            "inspect", "--workspace", root.appending(path: "Example.xcworkspace").path,
            "--target", "Client", "--preflight",
        ]
        let check = try WorkspacePreflight.inspect(Options(args))
        XCTAssertTrue(check.ready, check.review)
        XCTAssertEqual(check.checks.first?.scripts, 1)
        let required = try WorkspacePreflight.inspect(Options(args + ["INCLUDED_SOURCE_FILE_NAMES=Vendor.xcframework"]))
        XCTAssertFalse(required.ready)
        XCTAssertEqual(required.checks.first?.stage, .links)
    }

    func testMacroAndSimulatorBuildSeparateFrameworksAndCheckHostPlatform() throws {
        let source = """
            src = { isa = PBXSourcesBuildPhase; files = (source); };
            source = { isa = PBXBuildFile; fileRef = input; };
            input = { isa = PBXFileReference; path = Source.swift; sourceTree = SOURCE_ROOT; };
            """
        let client = project(
            "Client", "Client.app", type: "application", phases: "src,link",
            objects: source + link("Helpers.framework")
        ).replacingOccurrences(
            of: "name = Debug;",
            with: #"name = Debug; buildSettings = { OTHER_SWIFT_FLAGS = "-load-plugin-executable Say#Say"; };"#)
        let tool = project(
            "Say", "Say", type: "tool.host-build", phases: "src,link", objects: source + link("Helpers.framework")
        ).replacingOccurrences(
            of: "name = Debug;", with: #"name = Debug; buildSettings = { SUPPORTED_PLATFORMS = "$(HOST_PLATFORM)"; };"#)
        let helpers = project("Helpers", "Helpers.framework", phases: "src", objects: source)
        for supported in ["iphonesimulator macosx", "iphonesimulator"] {
            let framework = helpers.replacingOccurrences(
                of: "name = Debug;",
                with: """
                    name = Debug; buildSettings = { MACH_O_TYPE = staticlib; SUPPORTED_PLATFORMS = "\(supported)"; };
                    """)
            let graph = try workspace(["Client": client, "Say": tool, "Helpers": framework])
            let root = graph.projects[0].root
            try Data("public func helper() {}".utf8).write(to: root.appending(path: "Source.swift"))
            let result = try graph.preflight(
                Options([
                    "inspect", "--workspace", root.appending(path: "Example.xcworkspace").path,
                    "--target", "Client", "--preflight",
                ]))
            let rows = result.checks.filter { $0.name == "Helpers" }
            XCTAssertEqual(Set(rows.map(\.sdk)), [.iphonesimulator, .macosx])
            XCTAssertEqual(rows.first { $0.sdk == .iphonesimulator }?.status, .planned)
            XCTAssertEqual(result.checks.first { $0.name == "Say" }?.sdk, .macosx)
            if supported.contains("macosx") {
                XCTAssertTrue(result.ready, result.review)
            } else {
                XCTAssertEqual(rows.first { $0.sdk == .macosx }?.status, .unsupported)
                XCTAssertEqual(result.checks.last?.status, .blocked)
            }
        }
    }

    @MainActor func testNestedExclusionsRemoveImplicitLinksAndEmbedsButKeepExplicitDependencies() async throws {
        let sources = """
            sources = { isa = PBXSourcesBuildPhase; files = (source); };
            source = { isa = PBXBuildFile; fileRef = input; };
            input = { isa = PBXFileReference; path = main.swift; sourceTree = SOURCE_ROOT; };
            """
        let app = project(
            "Client", "Client.app", type: "application", phases: "sources,link,copy", dependencies: "order",
            objects: sources + link("Feature.framework") + """
                order = { isa = PBXTargetDependency; targetProxy = proxy; };
                proxy = { isa = PBXContainerItemProxy; containerPortal = projectRef; proxyType = 1;
                    remoteGlobalIDString = target; };
                projectRef = { isa = PBXFileReference; path = Data.xcodeproj; sourceTree = SOURCE_ROOT; };
                copy = { isa = PBXCopyFilesBuildPhase; dstSubfolderSpec = 10; files = (embed); };
                embed = { isa = PBXBuildFile; fileRef = ref; settings = { ATTRIBUTES = (CodeSignOnCopy); }; };
                """
        ).replacingOccurrences(
            of: "name = Debug;",
            with: """
                name = Debug; buildSettings = {
                    LD_RUNPATH_SEARCH_PATHS = "@executable_path/Frameworks";
                    EXCLUDED_SOURCE_FILE_NAMES = ("$(inherited)", "$(DROP_$(BUILD_FLAVOR))");
                    DROP_ON = "Feature.framework"; DROP_OFF = ""; DROP_ = "";
                };
                """)
        let graph = try workspace([
            "Client": app, "Data": project("Data", "Data.bundle", type: "bundle"),
            "Feature": project(
                "Feature", "Feature.framework", phases: "sources",
                objects: sources.replacingOccurrences(of: "main.swift", with: "Feature.swift")),
        ])
        let root = graph.projects[0].root
        try Data("print(0)".utf8).write(to: root.appending(path: "main.swift"))
        try Data("public func feature() {}".utf8).write(to: root.appending(path: "Feature.swift"))
        let runner = Runner(directory: root, verbose: false)
        let args = [
            "--workspace", root.appending(path: "Example.xcworkspace").path, "--target", "Client",
            "--sdk", "iphonesimulator", "PRODUCT_BUNDLE_IDENTIFIER=org.example.$(PRODUCT_NAME:rfc1034identifier)",
        ]
        for overrides in [
            [], ["BUILD_FLAVOR=ON"], ["BUILD_FLAVOR=OFF"], ["BUILD_FLAVOR=ON"], ["BUILD_FLAVOR="],
            ["BUILD_FLAVOR=ON", "INCLUDED_SOURCE_FILE_NAMES=Feature.framework"],
        ] {
            let check = try WorkspacePreflight.inspect(Options(["inspect", "--preflight"] + args + overrides))
            XCTAssertTrue(check.ready, check.review)
            let linked = overrides != ["BUILD_FLAVOR=ON"]
            XCTAssertEqual(
                check.checks.compactMap(\.name), linked ? ["Data", "Feature", "Client"] : ["Data", "Client"])
            let app = try await build(Options(["build", "--no-profile"] + args + overrides))
            let image = app.appending(path: "Client")
            let imports = try runner.execute("/usr/bin/otool", ["-L", image.path], capture: true)
            XCTAssertEqual(imports.contains("@rpath/Feature.framework/Feature"), linked)
            XCTAssertEqual(
                FileManager.default.fileExists(atPath: app.appending(path: "Frameworks/Feature.framework").path), linked
            )
            try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        }
        for invalid in [["BUILD_FLAVOR=ON", "BUILD_FLAVOR=OFF"], ["--unknown=ON"], ["=ON"], ["BAD-NAME=ON"]] {
            XCTAssertThrowsError(try Options(["inspect"] + args + invalid))
        }
    }

    func testOneStepExportRedactsInventoryAndFailuresEvenBeforeTargetSelection() throws {
        let client = project(
            "SecretClient", "SecretClient.app", type: "application", phases: "script,bad",
            objects: """
                script = { isa = PBXShellScriptBuildPhase; name = SecretScript; shellScript = "touch unexpected"; };
                bad = { isa = PBXUnsupportedBuildPhase; files = (); };
                """)
        let graph = try workspace(["SecretProject": client])
        let root = graph.projects[0].root
        let directory = root.appending(path: "Example.xcworkspace")
        let command = ["inspect", "--workspace", directory.path, "--target", "SecretClient"]
        let destination = root.appending(path: "Share")
        let output = ["--to", destination.path]
        XCTAssertThrowsError(try Options(command + output))
        let options = try Options(command + ["--preflight"] + output)
        XCTAssertTrue(options.summaryOnly)
        let check = try WorkspacePreflight.inspect(options)
        XCTAssertEqual(check.checks.first?.status, .unsupported)
        XCTAssertThrowsError(try WorkspacePreflight.inspect(options), "Do not replace a previous report")
        let files = FileManager.default
        XCTAssertFalse(files.fileExists(atPath: root.appending(path: "unexpected").path))
        let names = try files.contentsOfDirectory(atPath: destination.path)
        XCTAssertEqual(Set(names), ["inventory.json", "review.md", "report.json"])
        for name in names {
            let text = try String(contentsOf: destination.appending(path: name), encoding: .utf8)
            for value in ["Secret", "PBXUnsupportedBuildPhase", "unexpected", root.path] {
                XCTAssertFalse(text.contains(value))
            }
        }
        let json = try Data(contentsOf: destination.appending(path: "inventory.json"))
        let inventory = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertNotNil(inventory["summary"])
        XCTAssertNil(inventory["targets"])
        let review = try String(contentsOf: destination.appending(path: "review.md"), encoding: .utf8)
        XCTAssertTrue(review.contains("| `application` | 1 |"))
        XCTAssertTrue(review.contains("| `script` | 1 | 1 |"))
        XCTAssertTrue(review.contains("| `otherPhase` | 1 | 1 |"))
        try files.removeItem(at: directory)
        let early = root.appending(path: "Early")
        let args = command + ["--preflight"]
        let local = try WorkspacePreflight.inspect(Options(args))
        XCTAssertTrue(local.setupFailure?.detail?.contains(directory.path) == true)
        let missing = try WorkspacePreflight.inspect(Options(args + ["--to", early.path]))
        XCTAssertFalse(missing.ready)
        XCTAssertTrue(missing.checks.isEmpty)
        let decoded = try XCTUnwrap(WorkspacePreflight.readIfPresent(early.appending(path: "report.json")))
        XCTAssertEqual(decoded.setupFailure?.status, .invalid)
        XCTAssertNil(decoded.setupFailure?.detail)
        XCTAssertFalse(files.fileExists(atPath: early.appending(path: "inventory.json").path))
        XCTAssertFalse(
            try String(contentsOf: early.appending(path: "review.md"), encoding: .utf8).contains("| Product"))
        XCTAssertTrue(decoded.review.contains("XBB WorkspaceFiles.swift:"))
        XCTAssertTrue(decoded.compare(to: check).contains("before target planning"))
    }

    func testPreflightChecksIndependentBranchesWithoutRunningScripts() throws {
        let host = project(
            "Client", "Client.app", type: "application", phases: "link,src,resources",
            objects: """
                link = { isa = PBXFrameworksBuildPhase; files = (a,b); };
                resources = { isa = PBXResourcesBuildPhase; files = (c); };
                a = { isa = PBXBuildFile; fileRef = x; };
                b = { isa = PBXBuildFile; fileRef = y; };
                c = { isa = PBXBuildFile; fileRef = z; };
                x = { isa = PBXFileReference; path = One.framework; sourceTree = BUILT_PRODUCTS_DIR; };
                y = { isa = PBXFileReference; path = Two.framework; sourceTree = BUILT_PRODUCTS_DIR; };
                z = { isa = PBXFileReference; path = Ready.bundle; sourceTree = BUILT_PRODUCTS_DIR; };
                src = { isa = PBXSourcesBuildPhase; files = (entry); };
                entry = { isa = PBXBuildFile; fileRef = main; };
                main = { isa = PBXFileReference; path = main.swift; sourceTree = SOURCE_ROOT; };
                """)
        let invalid = project(
            "One", "One.framework", phases: "bad",
            objects: "bad = { isa = PBXUnsupportedBuildPhase; files = (); };")
        let missing = project("Two", "Two.framework").replacingOccurrences(of: "name = Debug;", with: "name = Release;")
        let ready = project(
            "Ready", "Ready.bundle", type: "bundle", phases: "script",
            objects: #"script = { isa = PBXShellScriptBuildPhase; name = Phase; shellScript = "touch unexpected"; };"#)
        let graph = try workspace(["Client": host, "One": invalid, "Two": missing, "Assets": ready])
        let root = graph.projects[0].root
        try Data("print(0)".utf8).write(to: root.appending(path: "main.swift"))
        let args = ["inspect", "--workspace", root.appending(path: "Example.xcworkspace").path, "--preflight"]
        XCTAssertThrowsError(try Options(args))
        let options = try Options(args + ["--target", "Client", "--summary-only"])
        let check = try graph.preflight(options)
        XCTAssertFalse(check.ready)
        XCTAssertEqual(check.checks.map(\.status), [.unsupported, .configuration, .planned, .blocked])
        XCTAssertEqual(check.checks.map(\.stage), [.phase, .settings, nil, nil])
        XCTAssertEqual(check.checks.map(\.scripts), [0, 0, 1, 0])
        XCTAssertEqual(check.xbbID, try executableID())
        XCTAssertTrue(check.checks.prefix(2).allSatisfy { $0.origin?.rawValue.hasPrefix("Project:") == true })
        XCTAssertTrue(check.checks.suffix(2).allSatisfy { $0.origin == nil })
        XCTAssertTrue(check.review.contains("XBB Project.swift:"))
        XCTAssertEqual(
            check.checks.last?.blockedBy, check.checks.prefix(2).map(\.destination).sorted { $0.target < $1.target })
        XCTAssertEqual(check.review.components(separatedBy: "blocks 1").count, 3)
        let report = try JSONEncoder().encode(check)
        for word in ["Client", "One.framework", "Two", "PBXUnsupported", root.path] {
            XCTAssertFalse(String(decoding: report, as: UTF8.self).contains(word))
        }
        XCTAssertTrue(try JSONDecoder().decode(WorkspacePreflight.self, from: report).review.contains("planned 1/4"))
        let file = root.appending(path: "plan.json")
        try report.write(to: file)
        let decoded = try XCTUnwrap(WorkspacePreflight.readIfPresent(file))
        let good = WorkspacePreflight(format: .v1, checks: [check.checks[2]])
        let comparison = decoded.compare(to: good)
        for text in ["Planned  1/4 -> 1/1", "Blocked  1 -> 0", "Direct failures  2 -> 0", "unsupported  phase  1 -> 0"]
        {
            XCTAssertTrue(comparison.contains(text))
        }
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: report) as? [String: Any])
        var checks = try XCTUnwrap(json["checks"] as? [[String: Any]])
        checks[3]["blockedBy"] = nil
        json["checks"] = checks
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        XCTAssertNotNil(
            try WorkspacePreflight.readIfPresent(file), "Reports written before blocker tracking remain readable")
        checks[3]["blockedBy"] = [["target": checks[2]["id"]!, "sdk": "iphonesimulator"]]
        json["checks"] = checks
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        XCTAssertThrowsError(try WorkspacePreflight.readIfPresent(file), "A planned target cannot be a failure")
        XCTAssertFalse(FileManager.default.fileExists(atPath: options.output.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "unexpected").path))
    }

    func testInvalidPlatformFilterDoesNotHideIndependentProductsOrChooseAnUnknownPlatform() throws {
        for dependency in [true, false] {
            let host = project(
                "Client", "Client.app", type: "application", phases: "resources",
                dependencies: dependency ? "dep" : "",
                objects: """
                    dep = { isa = PBXTargetDependency; target = target; platformFilter = unknown; };
                    resources = { isa = PBXResourcesBuildPhase; files = (\(dependency ? "" : "bad,") good); };
                    bad = { isa = PBXBuildFile; fileRef = unsafe; platformFilter = unknown; };
                    good = { isa = PBXBuildFile; fileRef = safe; };
                    unsafe = { isa = PBXFileReference; path = Unknown.bundle; sourceTree = BUILT_PRODUCTS_DIR; };
                    safe = { isa = PBXFileReference; path = Ready.bundle; sourceTree = BUILT_PRODUCTS_DIR; };
                    """)
            let graph = try workspace([
                "Client": host, "Unknown": project("Unknown", "Unknown.bundle", type: "bundle"),
                "Ready": project("Ready", "Ready.bundle", type: "bundle"),
            ])
            let file = graph.projects[0].root.appending(path: "Example.xcworkspace")
            let options = try Options(["inspect", "--workspace", file.path, "--target", "Client", "--preflight"])
            let checks = try graph.preflight(options).checks
            XCTAssertEqual(checks.compactMap(\.name), ["Ready", "Client"])
            XCTAssertEqual(checks.map(\.status), [.planned, .unsupported])
            XCTAssertEqual(checks.last?.stage, .dependencies)
            XCTAssertTrue(checks.last?.detail?.contains("Platform filter") == true)
            XCTAssertThrowsError(
                try graph.inspect(
                    try graph.select("Client"), configuration: "Debug", sdk: "iphonesimulator", planning: true))
        }
    }

    func testPreflightFollowsDeclaredEdgesEvenWhenTheParentCannotResolveMacroSettings() throws {
        let app = project(
            "Client", "Client.app", type: "application", phases: "resources",
            objects: """
                resources = { isa = PBXResourcesBuildPhase; files = (entry); };
                entry = { isa = PBXBuildFile; fileRef = ref; };
                ref = { isa = PBXFileReference; path = Data.bundle; sourceTree = BUILT_PRODUCTS_DIR; };
                """
        ).replacingOccurrences(of: "name = Debug;", with: "name = Release;")
        let bundle = project(
            "Data", "Data.bundle", type: "bundle", phases: "script",
            objects: """
                script = { isa = PBXShellScriptBuildPhase; name = PrivateScript;
                    inputPaths = ("$(UNDECLARED_PRIVATE_SETTING)/secret");
                    outputPaths = ("$(TARGET_BUILD_DIR)/$(INFOPLIST_PATH)");
                    shellScript = "touch unexpected"; };
                """)
        let tool = project("Host", "Host", type: "tool.host-build")
        let graph = try workspace(["Client": app, "Data": bundle, "Macro": tool])
        let root = graph.projects[0].root
        let args = [
            "inspect", "--workspace", root.appending(path: "Example.xcworkspace").path,
            "--preflight", "--target", "Client",
        ]
        let local = try graph.preflight(Options(args))
        XCTAssertEqual(local.checks.map(\.stage), [.script, .settings])
        XCTAssertTrue(local.checks.first?.detail?.contains("UNDECLARED_PRIVATE_SETTING") == true)
        let shared = try graph.preflight(Options(args + ["--summary-only"]))
        let text = String(decoding: try JSONEncoder().encode(shared), as: UTF8.self)
        XCTAssertTrue(shared.review.contains("error  script"))
        for word in ["PrivateScript", "PRIVATE_SETTING", "secret", root.path] {
            XCTAssertFalse(text.contains(word))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "unexpected").path))
    }

    func testOnlyKnownEmbedDestinationsAreAccepted() throws {
        let app = project(
            "Client", "Client.app", type: "application", phases: "extensions, watches",
            objects: """
                extensions = { isa = PBXCopyFilesBuildPhase; files = (a); dstSubfolderSpec = 13; };
                watches = { isa = PBXCopyFilesBuildPhase; files = (b); dstSubfolderSpec = 16;
                    dstPath = "$(CONTENTS_FOLDER_PATH)/Watch"; };
                a = { isa = PBXBuildFile; settings = { ATTRIBUTES = (RemoveHeadersOnCopy); }; };
                b = { isa = PBXBuildFile; };
                """)
        let ext = URL(fileURLWithPath: "/products/Extension.appex")
        let watch = URL(fileURLWithPath: "/products/Companion.app")
        func load(_ text: String, _ products: [String: URL]) throws -> [URL] {
            let client = try workspace(["Client": text]).projects[0]
            let targets = try client.buildTargets(
                named: "Client", configuration: "Debug", sdk: "iphonesimulator", sdkRoot: nil,
                sdkVersion: nil, workspace: WorkspaceInputs(products: products))
            return try XCTUnwrap(targets.first).embeddedProducts
        }
        XCTAssertEqual(try load(app, ["a": ext, "b": watch]), [ext, watch])
        XCTAssertThrowsError(try load(app, ["a": watch, "b": ext]))
        XCTAssertThrowsError(
            try load(app.replacingOccurrences(of: "/Watch", with: "/../Watch"), ["a": ext, "b": watch]))
    }

    func testInstallOnlyProductsExposeModulesWithoutRequiringTheirRuntimeEmbeds() throws {
        let sources = """
            src = { isa = PBXSourcesBuildPhase; files = (source); };
            source = { isa = PBXBuildFile; fileRef = swift; };
            swift = { isa = PBXFileReference; path = Source.swift; sourceTree = SOURCE_ROOT; };
            """
        let client = project(
            "Client", "Client.app", type: "application", phases: "src,copy",
            objects: sources + """
                copy = { isa = PBXCopyFilesBuildPhase; files = (core,shim,vendor);
                    dstPath = "_StaticXCFrameworkDependencies/Client";
                    buildActionMask = 8; dstSubfolderSpec = 16; runOnlyForDeploymentPostprocessing = 1; };
                core = { isa = PBXBuildFile; fileRef = first; };
                shim = { isa = PBXBuildFile; fileRef = second; };
                vendor = { isa = PBXBuildFile; fileRef = third; };
                first = { isa = PBXFileReference; path = Core.framework; sourceTree = BUILT_PRODUCTS_DIR; };
                second = { isa = PBXFileReference; path = libShim.a; sourceTree = BUILT_PRODUCTS_DIR; };
                third = { isa = PBXFileReference; path = Vendor.xcframework; sourceTree = SOURCE_ROOT; };
                """)
        let core = project("Core", "Core.framework", phases: "src,link", objects: sources + link("Runtime.framework"))
            .replacingOccurrences(
                of: "name = Debug;", with: "name = Debug; buildSettings = { MACH_O_TYPE = staticlib; };")
        let graph = try workspace([
            "Client": client, "Core": core,
            "Runtime": project("Runtime", "Runtime.framework", phases: "src", objects: sources),
            "Shim": project("Shim", "libShim.a", type: "library.static", phases: "src", objects: sources),
        ])
        let root = graph.projects[0].root
        try Data("public let flag = 1".utf8).write(to: root.appending(path: "Source.swift"))
        let vendor = root.appending(path: "Vendor.xcframework")
        try mkdir(vendor.appending(path: "sim"))
        try Data("!<arch>\n".utf8).write(to: vendor.appending(path: "sim/libVendor.a"))
        let slice: [String: Any] = [
            "LibraryIdentifier": "sim", "LibraryPath": "libVendor.a", "SupportedArchitectures": ["arm64", "x86_64"],
            "SupportedPlatform": "ios", "SupportedPlatformVariant": "simulator",
        ]
        try PropertyListSerialization.data(fromPropertyList: ["AvailableLibraries": [slice]], format: .xml, options: 0)
            .write(to: vendor.appending(path: "Info.plist"))
        let options = try Options([
            "inspect", "--workspace", root.appending(path: "Example.xcworkspace").path, "--target", "Client",
            "--preflight",
        ])
        let result = try graph.preflight(options)
        XCTAssertTrue(result.ready, result.review)
        XCTAssertEqual(Set(result.checks.compactMap(\.name)), ["Client", "Core", "Runtime", "Shim"])
    }

    func testInstallOnlyDependenciesRequireStaticFrameworksAndTheTuistDestination() throws {
        let sources = """
            src = { isa = PBXSourcesBuildPhase; files = (source); };
            source = { isa = PBXBuildFile; fileRef = swift; };
            swift = { isa = PBXFileReference; path = Source.swift; sourceTree = SOURCE_ROOT; };
            """
        for (linkage, folder, mask, deployment, valid) in [
            ("staticlib", "16", "8", "1", true), ("mh_dylib", "16", "8", "1", false),
            ("staticlib", "10", "8", "1", false), ("staticlib", "16", "8", "0", false),
            ("staticlib", "16", "1", "1", false), ("staticlib", "10", "2147483647", "0", false),
        ] {
            let client = project(
                "Client", "Client.app", type: "application", phases: "src,copy",
                objects: sources + """
                    copy = { isa = PBXCopyFilesBuildPhase; name = Dependencies; files = (dep);
                        dstPath = "_StaticXCFrameworkDependencies/Client";
                        buildActionMask = \(mask); dstSubfolderSpec = \(folder);
                        runOnlyForDeploymentPostprocessing = \(deployment); };
                    dep = { isa = PBXBuildFile; fileRef = ref; settings = { ATTRIBUTES = (CodeSignOnCopy); }; };
                    ref = { isa = PBXFileReference; path = Core.framework; sourceTree = BUILT_PRODUCTS_DIR; };
                    """)
            let core = project("Core", "Core.framework", phases: "src", objects: sources)
                .replacingOccurrences(
                    of: "name = Debug;", with: "name = Debug; buildSettings = { MACH_O_TYPE = \(linkage); };")
            let graph = try workspace(["Client": client, "Core": core])
            let root = graph.projects[0].root
            try Data("public let a = 1".utf8).write(to: root.appending(path: "Source.swift"))
            let options = try Options([
                "inspect", "--workspace", root.appending(path: "Example.xcworkspace").path,
                "--target", "Client", "--preflight",
            ])
            let check = try graph.preflight(options)
            XCTAssertEqual(check.checks.compactMap(\.name), ["Core", "Client"])
            XCTAssertEqual(check.ready, valid, check.review)
            XCTAssertEqual(check.checks.last?.stage, valid ? nil : .copy)
            if valid {
                let broken = core.replacingOccurrences(of: "PBXSourcesBuildPhase", with: "PBXUnsupportedBuildPhase")
                let unavailable = try workspace(["Client": client, "Core": broken])
                try Data("print(0)".utf8).write(to: unavailable.projects[0].root.appending(path: "Source.swift"))
                let failed = try unavailable.preflight(options)
                XCTAssertEqual(failed.checks.map(\.status), [.unsupported, .blocked])
                let badSettings = core.replacingOccurrences(
                    of: "MACH_O_TYPE = staticlib", with: #"MACH_O_TYPE = "$(MACH_O_TYPE)""#)
                let unresolved = try workspace(["Client": client, "Core": badSettings])
                try Data("print(0)".utf8).write(to: unresolved.projects[0].root.appending(path: "Source.swift"))
                let blocked = try unresolved.preflight(options)
                XCTAssertEqual(blocked.checks.first?.stage, .settings, blocked.review)
                XCTAssertEqual(blocked.checks.last?.status, .blocked, blocked.review)
            }
        }
    }

    func testWorkspaceLinkSettingsAndStaticFrameworkStrength() throws {
        let product = URL(fileURLWithPath: "/products/Core.framework")
        for flag in ["", "Weak", "Weak, Unknown"] {
            let objects = link("Core.framework").replacingOccurrences(
                of: "fileRef = ref;", with: "fileRef = ref; settings = { ATTRIBUTES = (\(flag)); };")
            let client = project("Client", "Client.app", type: "application", phases: "link", objects: objects)
            let graph = try workspace(["Client": client])
            let context = PlanContext()
            func load(_ isStatic: Bool) throws -> BuildTarget {
                let inputs = WorkspaceInputs(products: ["file": product], staticProducts: isStatic ? [product] : [])
                let targets = try graph.projects[0].buildTargets(
                    named: "Client", configuration: "Debug", sdk: "iphonesimulator", sdkRoot: nil,
                    sdkVersion: nil, workspace: inputs, context: context)
                return try XCTUnwrap(targets.first)
            }
            if flag.contains("Unknown") {
                XCTAssertThrowsError(try load(false))
                XCTAssertEqual(context.stage, .fileSettings)
            } else {
                XCTAssertEqual(try load(true).linkage.framework("Core"), ["-framework", "Core"])
                XCTAssertEqual(try load(false).linkage.weakInputs, flag.isEmpty ? [] : ["Core.framework"])
            }
        }
    }

    func testRemoteTargetAndProductProxiesUseThePortalAndScopedIDs() throws {
        let app = project(
            "Client", "Client.app", type: "application", phases: "link", dependencies: "dep",
            objects: """
                dep = { isa = PBXTargetDependency; targetProxy = targetProxy; };
                targetProxy = { isa = PBXContainerItemProxy; containerPortal = assets; proxyType = 1;
                    remoteGlobalIDString = target; remoteInfo = Wrong; };
                assets = { isa = PBXFileReference; path = Assets.xcodeproj; sourceTree = SOURCE_ROOT; };
                link = { isa = PBXFrameworksBuildPhase; files = (file); };
                file = { isa = PBXBuildFile; fileRef = proxy; };
                proxy = { isa = PBXReferenceProxy; remoteRef = productProxy; path = Core.framework; };
                productProxy = { isa = PBXContainerItemProxy; containerPortal = core; proxyType = 2;
                    remoteGlobalIDString = product; remoteInfo = Wrong; };
                core = { isa = PBXFileReference; path = Core.xcodeproj; sourceTree = SOURCE_ROOT; };
                """)
        let graph = try workspace([
            "Client": app, "Assets": project("Assets", "Assets.bundle", type: "bundle"),
            "Core": project("Core", "Core.framework"), "Shadow": project("Wrong", "Core.framework"),
        ])
        XCTAssertEqual(try graph.project(for: "Core").lastPathComponent, "Core.xcodeproj")
        let report = try inspect(graph)
        let rows = try XCTUnwrap(report.targets)
        let client = try XCTUnwrap(rows.first { $0.target == "Client" })
        XCTAssertEqual(report.summary.workspaceProjects, 4)
        XCTAssertEqual(report.summary.reachableProjects, 3)
        XCTAssertEqual(client.edges.map(\.kind), ["explicit", "link"])
        let names = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.target) })
        XCTAssertEqual(client.edges.compactMap(\.destination).compactMap { names[$0] }, ["Assets", "Core"])
    }

    func testImplicitProductsTraverseTransitiveCyclesOnceAndRetainSeparateEmbedEdges() throws {
        let app = project(
            "Client", "Client.app", type: "application", phases: "link, copy, resources",
            objects: link("Feature.framework") + """
                copy = { isa = PBXCopyFilesBuildPhase; files = (embed); };
                embed = { isa = PBXBuildFile; fileRef = ref; };
                resources = { isa = PBXResourcesBuildPhase; files = (asset); };
                asset = { isa = PBXBuildFile; fileRef = bundle; };
                bundle = { isa = PBXFileReference; path = Assets.bundle; sourceTree = BUILT_PRODUCTS_DIR; };
                """)
        let graph = try workspace([
            "Client": app, "Assets": project("Assets", "Assets.bundle", type: "bundle"),
            "Feature": project("Feature", "Feature.framework", phases: "link", objects: link("Base.framework")),
            "Base": project("Base", "Base.framework", phases: "link", objects: link("Feature.framework")),
        ])
        let report = try inspect(graph)
        XCTAssertEqual(report.summary.targets, 4)
        XCTAssertEqual(report.summary.products["framework"], 2)
        XCTAssertEqual(report.summary.features["crossProject.link"]?.occurrences, 3)
        XCTAssertEqual(report.summary.features["crossProject.resource"]?.targets, 1)
        XCTAssertEqual(report.summary.features["crossProject.copy"]?.targets, 1)
        let client = try XCTUnwrap(report.targets?.first { $0.target == "Client" })
        XCTAssertEqual(client.edges.map(\.kind), ["link", "copy", "resource"])
        let feature = try XCTUnwrap(report.targets?.first { $0.target == "Feature" })
        XCTAssertEqual(client.edges.prefix(2).compactMap(\.destination), [feature.id, feature.id])
    }

    func testInventoryUsesDeclaredSDKForWatchCompanion() throws {
        let watch = project("Companion", "Companion.app", type: "application")
            .replacingOccurrences(of: "name = Debug;", with: "name = Debug; buildSettings = { SDKROOT = watchos; };")
        let graph = try workspace(["Watch": watch])
        let report = try inspect(graph, target: nil)
        XCTAssertNil(report.summary.features["settingsError"])
        XCTAssertThrowsError(
            try graph.projects[0].buildTargets(
                named: "Companion", configuration: "Debug", sdk: "iphonesimulator", sdkRoot: nil, sdkVersion: nil
            ))
    }

    func testAmbiguousOrMissingReferencesNeverSelectAnArbitraryOwner() throws {
        let app = project(
            "Client", "Client.app", type: "application", phases: "link",
            objects: """
                link = { isa = PBXFrameworksBuildPhase; files = (first, second, third, broken); };
                first = { isa = PBXBuildFile; fileRef = duplicate; };
                second = { isa = PBXBuildFile; fileRef = missing; };
                third = { isa = PBXBuildFile; fileRef = missing; };
                broken = { isa = PBXBuildFile; };
                duplicate = { isa = PBXFileReference; path = Core.framework; sourceTree = BUILT_PRODUCTS_DIR; };
                missing = { isa = PBXFileReference; path = Missing.framework; sourceTree = BUILT_PRODUCTS_DIR; };
                """)
        let core = project("Core", "Core.framework")
        let graph = try workspace(["A": core, "B": core, "Client": app])
        XCTAssertThrowsError(try graph.project(for: "Core"))
        XCTAssertThrowsError(try graph.project(for: "Missing"))
        XCTAssertThrowsError(try inspect(graph, target: "Core"))
        XCTAssertEqual(try inspect(graph, target: nil).summary.targets, 3)
        let report = try inspect(graph)
        XCTAssertEqual(report.summary.targets, 1)
        let edges = try XCTUnwrap(report.targets?.first?.edges)
        XCTAssertEqual(edges.compactMap(\.issue), ["ambiguous", "unresolved", "unresolved"])
        XCTAssertTrue(edges.compactMap(\.destination).isEmpty)
        XCTAssertEqual(report.summary.features["missingFileRef"]?.occurrences, 1)
        XCTAssertEqual(report.summary.features["ambiguousDependency"]?.occurrences, 1)
        XCTAssertEqual(report.summary.features["unresolvedDependency"]?.targets, 1)
        XCTAssertEqual(report.summary.features["unresolvedDependency"]?.occurrences, 2)
    }

    func testSummaryContainsNoProjectTargetScriptOrCustomProductNames() throws {
        let target = project(
            "PrivateTarget", "PrivateProduct.bundle", type: "PrivateType", phases: "script",
            objects: """
                script = { isa = PBXShellScriptBuildPhase; name = PrivateScript; shellScript = "echo PrivateBody"; };
                """)
        let graph = try workspace(["PrivateProject": target])
        let full = try inspect(graph, target: nil)
        XCTAssertEqual(full.targets?.first?.scripts, ["PrivateScript"])
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(full), as: UTF8.self).contains("PrivateBody"))
        let summary = try inspect(graph, target: nil, summaryOnly: true)
        XCTAssertNil(summary.targets)
        XCTAssertEqual(summary.summary.features["script"]?.targets, 1)
        XCTAssertEqual(summary.summary.products["other"], 1)
        let json = String(decoding: try JSONEncoder().encode(summary), as: UTF8.self)
        XCTAssertFalse(json.contains("Private"))
        XCTAssertFalse(json.contains(".xcodeproj"))
    }

    private func inspect(_ graph: WorkspaceGraph, target: String? = "Client", summaryOnly: Bool = false) throws
        -> WorkspaceGraph.Report
    {
        try graph.report(target: target, configuration: "Debug", sdk: "iphonesimulator", summaryOnly: summaryOnly)
    }

    private func link(_ product: String) -> String {
        """
        link = { isa = PBXFrameworksBuildPhase; files = (file); };
        file = { isa = PBXBuildFile; fileRef = ref; };
        ref = { isa = PBXFileReference; path = \(product); sourceTree = BUILT_PRODUCTS_DIR; };
        """
    }

    // Every project deliberately reuses the same target and product IDs.
    private func project(
        _ name: String, _ product: String, type: String = "framework", phases: String = "",
        dependencies: String = "", objects: String = ""
    ) -> String {
        """
        { rootObject = project; objects = {
            project = { isa = PBXProject; mainGroup = root; targets = (target); buildConfigurationList = list; };
            root = { isa = PBXGroup; };
            list = { isa = XCConfigurationList; buildConfigurations = (debug); };
            debug = { isa = XCBuildConfiguration; name = Debug; };
            target = { isa = PBXNativeTarget; name = \(name); productType = "com.apple.product-type.\(type)";
                buildConfigurationList = list; buildPhases = (\(phases)); dependencies = (\(dependencies));
                productReference = product; };
            product = { isa = PBXFileReference; path = \(product); sourceTree = BUILT_PRODUCTS_DIR; };
            \(objects)
        }; }
        """
    }

    private func workspace(_ projects: [String: String]) throws -> WorkspaceGraph {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let workspace = root.appending(path: "Example.xcworkspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        var xml = "<Workspace>"
        for (name, contents) in projects.sorted(by: { $0.key < $1.key }) {
            let file = root.appending(path: "\(name).xcodeproj")
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: file.appending(path: "project.pbxproj"))
            xml += #"<FileRef location="group:\#(name).xcodeproj"/>"#
        }
        try Data((xml + "</Workspace>").utf8).write(to: workspace.appending(path: "contents.xcworkspacedata"))
        return try WorkspaceGraph(workspace)
    }
}
