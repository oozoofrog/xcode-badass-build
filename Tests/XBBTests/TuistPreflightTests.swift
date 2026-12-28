import Foundation
import XCTest

@testable import XBB

final class TuistPreflightTests: XCTestCase {
    private struct Fixture {
        let root: URL
        var project: URL { root.appending(path: "Kit.xcodeproj") }
        var workspace: URL { root.appending(path: "Example.xcworkspace") }
        var api: URL { root.appending(path: "API.swift") }

        func write(_ text: String) throws {
            try Data(text.utf8).write(to: project.appending(path: "project.pbxproj"))
        }

        func inspect(_ text: String, sdk: SDK = .iphonesimulator) throws -> WorkspacePreflight {
            try write(text)
            return try WorkspacePreflight.inspect(
                Options([
                    "inspect", "--workspace", workspace.path, "--target", "SampleKit", "--sdk", sdk.rawValue,
                    "--preflight",
                ]))
        }

        func options(_ mode: String = "incremental") throws -> Options {
            try Options([
                "build", "--project", project.path, "--target", "SampleKit", "--sdk", "iphonesimulator",
                "--build-dir", root.appending(path: "products").path, "--mode", mode, "--no-profile",
            ])
        }
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "Tuist \(UUID())")
        let fixture = Fixture(root: root)
        try mkdir(fixture.project)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        try mkdir(fixture.workspace)
        try Data(#"<Workspace><FileRef location="group:Kit.xcodeproj"/></Workspace>"#.utf8)
            .write(to: fixture.workspace.appending(path: "contents.xcworkspacedata"))
        try Data("public func answer() -> Int { 42 }".utf8).write(to: fixture.api)
        return fixture
    }

    func testScriptPreflightUsesDSYMDefaultsAndRejectsUnknowns() throws {
        let f = try fixture()
        let base = "${DWARF_DSYM_FOLDER_PATH}/${DWARF_DSYM_FILE_NAME}"
        let pbx = FrameworkTests.project.replacingOccurrences(of: "sources, links", with: "sources, links, script")
            .replacingOccurrences(
                of: "x = {isa",
                with: """
                    script = {isa = PBXShellScriptBuildPhase; shellScript = "exit 1";
                        inputPaths = ("\(base)", "\(base)/Contents/Resources/DWARF/${PRODUCT_NAME}", "\(base)/Contents/Info.plist");
                        outputPaths = ("$(DWARF_DSYM_FOLDER_PATH)/$(DWARF_DSYM_FILE_NAME).stamp"); };
                    x = {isa
                    """)
        let check = try f.inspect(pbx)
        XCTAssertTrue(check.ready, check.review)
        for unknown in ["$(UNDEFINED)", "${UNKNOWN}", "$MISSING"] {
            let failed = try f.inspect(pbx.replacingOccurrences(of: base, with: unknown))
            XCTAssertEqual(failed.checks.first?.stage, .script, failed.review)
        }
        for key in ["FULL_PRODUCT_NAME", "WRAPPER_NAME", "EXECUTABLE_NAME"] {
            var env = [key: "Kit.framework", "CONFIGURATION": "Debug"]
            ScriptPhase.configure(&env, root: f.root)
            XCTAssertEqual(env["DWARF_DSYM_FILE_NAME"], "Kit.framework.dSYM")
            XCTAssertEqual(env["DWARF_DSYM_FOLDER_PATH"], f.root.appending(path: "Build/Debug").path)
        }
        var custom = [
            "DWARF_DSYM_FOLDER_PATH": "$(SRCROOT)/symbols", "DWARF_DSYM_FILE_NAME": "custom", "SRCROOT": f.root.path,
        ]
        ScriptPhase.configure(&custom, root: f.root)
        XCTAssertEqual(custom["DWARF_DSYM_FOLDER_PATH"], f.root.path + "/symbols")
        XCTAssertEqual(custom["DWARF_DSYM_FILE_NAME"], "custom")
    }

    @MainActor func testDistributionBuildInstallsBothInterfacesAndInvalidatesCache() async throws {
        let f = try fixture()
        for (type, mode) in [("staticlib", "incremental"), ("mh_dylib", "whole")] {
            let text = FrameworkTests.project.replacingOccurrences(of: "mh_dylib", with: type)
            for value in ["YES", "NO"] {
                let pbx = text.replacingOccurrences(
                    of: "DEFINES_MODULE = YES;",
                    with: """
                        DEFINES_MODULE = YES; BUILD_LIBRARY_FOR_DISTRIBUTION = \(value);
                        """)
                let check = try f.inspect(pbx)
                XCTAssertTrue(check.ready, check.review)
                let framework = try await build(f.options(mode))
                let module = framework.appending(path: "Modules/SampleKit.swiftmodule")
                for ext in ["swiftinterface", "private.swiftinterface"] {
                    let file = module.appending(path: SDK.iphonesimulator.triple("") + "." + ext)
                    XCTAssertEqual(FileManager.default.fileExists(atPath: file.path), value == "YES")
                    if value == "YES" {
                        let interface = try String(contentsOf: file, encoding: .utf8)
                        XCTAssertTrue(interface.contains("-enable-library-evolution"))
                        XCTAssertTrue(interface.contains("public func answer()"))
                    }
                }
            }
        }
    }

    @MainActor func testModelCompilationCodegenAndCurrentVersionChanges() async throws {
        let f = try fixture()
        let pbx = FrameworkTests.project.replacingOccurrences(of: "files = (x)", with: "files = (x, model, single)")
            .replacingOccurrences(
                of: "x = {isa",
                with: """
                    model = {isa = PBXBuildFile; fileRef = group; };
                    group = {isa = XCVersionGroup; versionGroupType = wrapper.xcdatamodel;
                        currentVersion = b; path = Store.xcdatamodeld; children = (a, b); };
                    a = {isa = PBXFileReference; path = A.xcdatamodel; };
                    b = {isa = PBXFileReference; path = B.xcdatamodel; };
                    single = {isa = PBXBuildFile; fileRef = standalone; };
                    standalone = {isa = PBXFileReference; path = Single.xcdatamodel; };
                    x = {isa
                    """)
        let store = f.root.appending(path: "Store.xcdatamodeld")
        let marker = store.appending(path: ".xccurrentversion")
        func model(_ package: URL, property: String, generate: Bool = true) throws {
            try mkdir(package)
            let xml = """
                <model type="com.apple.IDECoreDataModeler.DataModel" documentVersion="1.0" sourceLanguage="Swift">
                <entity name="Item" representedClassName="Item" syncable="YES" \(generate ? "codeGenerationType=\"class\"" : "")>
                <attribute name="\(property)" optional="YES" attributeType="String"/></entity></model>
                """
            try Data(xml.utf8).write(to: package.appending(path: "contents"))
        }
        try model(store.appending(path: "A.xcdatamodel"), property: "first")
        try model(store.appending(path: "B.xcdatamodel"), property: "second")
        try model(f.root.appending(path: "Single.xcdatamodel"), property: "alone", generate: false)
        try Data("public func item(_ value: Item) -> Item { value }".utf8).write(to: f.api)
        try PropertyListSerialization.data(
            fromPropertyList: ["_XCCurrentVersionName": "B.xcdatamodel"], format: .xml, options: 0
        ).write(to: marker)
        let invalid = try f.inspect(pbx.replacingOccurrences(of: "currentVersion = b", with: "currentVersion = x"))
        XCTAssertEqual(invalid.checks.first?.status, .invalid)
        let check = try f.inspect(pbx)
        XCTAssertTrue(check.ready, check.review)
        var options = try f.options()
        let trace = BuildTrace(["SampleKit"])
        options.trace = trace
        func verify(_ kit: URL, current: String) throws -> Data {
            let output = kit.appending(path: "Store.momd")
            XCTAssertEqual(try CoreDataModel.currentVersion(at: output), current + ".xcdatamodel")
            let info = try PropertyListSerialization.propertyList(
                from: Data(contentsOf: output.appending(path: "VersionInfo.plist")), format: nil)
            XCTAssertEqual((info as? [String: Any])?["NSManagedObjectModel_CurrentVersionName"] as? String, current)
            for path in ["Store.momd/A.mom", "Store.momd/B.mom", "Single.mom"] {
                XCTAssertFalse(try Data(contentsOf: kit.appending(path: path)).isEmpty)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: kit.appending(path: "Store.xcdatamodeld").path))
            return try Data(contentsOf: output.appending(path: "A.mom"))
        }
        let initial = try verify(await build(options), current: "B")
        XCTAssertEqual(trace.snapshot().0.filter { $0.tool == "momc" }.count, 4)
        _ = try verify(await build(options), current: "B")
        XCTAssertEqual(trace.snapshot().0.filter { $0.tool == "momc" }.count, 4)
        try model(store.appending(path: "A.xcdatamodel"), property: "changed")
        let changed = try verify(await build(options), current: "B")
        XCTAssertNotEqual(initial, changed)
        try FileManager.default.removeItem(at: marker)
        _ = try verify(await build(options), current: "B")
        try f.write(pbx.replacingOccurrences(of: "currentVersion = b", with: "currentVersion = a"))
        _ = try verify(await build(options), current: "A")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testWatchPreflightLinksSharedFrameworkOnlyIfPresent() throws {
        let f = try fixture()
        let text = FrameworkTests.project.replacingOccurrences(of: "Security.framework", with: "CFNetwork.framework")
        let check = try f.inspect(text, sdk: .watchsimulator)
        XCTAssertTrue(check.ready, check.review)
        let missing = try f.inspect(
            text.replacingOccurrences(of: "CFNetwork", with: "XBBMissing"), sdk: .watchsimulator)
        XCTAssertEqual(missing.checks.first?.stage, .links, missing.review)
    }

    private func vendor(_ f: Fixture, framework: Bool, dynamic: Bool) throws -> URL {
        let root = f.root.appending(path: "Vendor.xcframework")
        let library = framework ? "Vendor.framework" : (dynamic ? "libVendor.dylib" : "libVendor.a")
        let image = root.appending(path: "sim/" + library + (framework ? "/Vendor" : ""))
        try mkdir(image.deletingLastPathComponent())
        if dynamic {
            let source = f.root.appending(path: "vendor.c")
            try Data("int vendor(void) { return 42; }".utf8).write(to: source)
            try Runner(directory: f.root, verbose: false).run(
                "/usr/bin/xcrun",
                [
                    "--sdk", "iphonesimulator", "clang", "-target", SDK.iphonesimulator.triple("16.0"),
                    "-dynamiclib", "-install_name", "@rpath/" + (framework ? "Vendor.framework/Vendor" : library),
                    source.path, "-o", image.path,
                ])
        } else {
            try Data("!<arch>\n".utf8).write(to: image)
        }
        let entry: [String: Any] = [
            "LibraryPath": library, "LibraryIdentifier": "sim", "SupportedArchitectures": ["arm64", "x86_64"],
            "SupportedPlatform": "ios", "SupportedPlatformVariant": "simulator",
        ]
        try PropertyListSerialization.data(fromPropertyList: ["AvailableLibraries": [entry]], format: .xml, options: 0)
            .write(to: root.appending(path: "Info.plist"))
        return image
    }

    func testInstallOnlyCopyAllowsOnlyStaticProductsAndBundles() throws {
        let f = try fixture()
        _ = try vendor(f, framework: false, dynamic: false)
        let framework = f.root.appending(path: "Local.framework")
        try mkdir(framework)
        try Data("!<arch>\n".utf8).write(to: framework.appending(path: "Local"))
        try mkdir(f.root.appending(path: "Data.bundle"))
        let text = FrameworkTests.project.replacingOccurrences(of: "mh_dylib", with: "staticlib")
            .replacingOccurrences(of: "sources, links", with: "sources, links, copy")
            .replacingOccurrences(
                of: "x = {isa",
                with: """
                    copy = {isa = PBXCopyFilesBuildPhase; files = (vendor, local, data);
                        name = "Static XCFramework Dependencies"; buildActionMask = 8; dstSubfolderSpec = 16;
                        dstPath = "_StaticXCFrameworkDependencies/SampleKit"; runOnlyForDeploymentPostprocessing = 1; };
                    vendor = {isa = PBXBuildFile; fileRef = xc; };
                    xc = {isa = PBXFileReference; path = Vendor.xcframework; };
                    local = {isa = PBXBuildFile; fileRef = localRef; };
                    localRef = {isa = PBXFileReference; path = Local.framework; };
                    data = {isa = PBXBuildFile; fileRef = dataRef; };
                    dataRef = {isa = PBXFileReference; path = Data.bundle; };
                    x = {isa
                    """)
        let check = try f.inspect(text)
        XCTAssertTrue(check.ready, check.review)
        for (from, to) in [
            ("runOnlyForDeploymentPostprocessing = 1", "runOnlyForDeploymentPostprocessing = 0"),
            ("dstSubfolderSpec = 16", "dstSubfolderSpec = 10"), ("buildActionMask = 8", "buildActionMask = 1"),
            ("DEFINES_MODULE = YES", "DEPLOYMENT_POSTPROCESSING = YES"),
        ] {
            let invalid = try f.inspect(text.replacingOccurrences(of: from, with: to))
            XCTAssertEqual(invalid.checks.first?.stage, .copy, invalid.review)
        }
        _ = try vendor(f, framework: true, dynamic: true)
        let dynamic = try f.inspect(text)
        XCTAssertEqual(dynamic.checks.first?.stage, .copy, dynamic.review)
    }

    @MainActor func testWeakLinksReachMachOAndBecomeRequiredAfterEdit() async throws {
        for framework in [true, false] {
            let f = try fixture()
            let image = try vendor(f, framework: framework, dynamic: true)
            let strong = FrameworkTests.project
                .replacingOccurrences(of: "securityBuild, zlibBuild", with: "securityBuild, zlibBuild, vendor")
                .replacingOccurrences(
                    of: "x = {isa",
                    with: """
                        vendor = {isa = PBXBuildFile; fileRef = xc; };
                        xc = {isa = PBXFileReference; path = Vendor.xcframework; };
                        x = {isa
                        """)
            let weak = ["security", "zlib", "xc"].reduce(strong) { text, ref in
                text.replacingOccurrences(
                    of: "fileRef = \(ref);", with: "fileRef = \(ref); settings = { ATTRIBUTES = (Weak, ); };")
            }
            let check = try f.inspect(weak)
            XCTAssertTrue(check.ready, check.review)
            func target() throws -> BuildTarget {
                try XCTUnwrap(
                    Project.load(f.project, target: "SampleKit", configuration: "Debug", sdk: "iphonesimulator").first)
            }
            let planned = try target()
            let flags = planned.linkage
            XCTAssertEqual(flags.framework("Security"), ["-Xlinker", "-weak_framework", "-Xlinker", "Security"])
            XCTAssertEqual(flags.library("z"), ["-Xlinker", "-weak-lz"])
            if framework {
                XCTAssertEqual(flags.framework("Vendor"), ["-Xlinker", "-weak_framework", "-Xlinker", "Vendor"])
            } else {
                XCTAssertEqual(flags.file(image), ["-Xlinker", "-weak_library", "-Xlinker", image.path])
            }
            for (text, command) in [(weak, "LC_LOAD_WEAK_DYLIB"), (strong, "LC_LOAD_DYLIB")] {
                try f.write(text)
                let kit = try await build(f.options())
                let output = try Runner(directory: f.root, verbose: false).execute(
                    "/usr/bin/otool", ["-l", kit.appending(path: "SampleKit").path], capture: true)
                let loads = output.components(separatedBy: "Load command").filter { $0.contains("cmd " + command) }
                for path in [
                    "Security.framework/Security", "/libz.", framework ? "Vendor.framework/Vendor" : "libVendor.dylib",
                ] {
                    XCTAssertTrue(loads.contains { $0.contains(path) }, "\(command) \(path) \(loads)")
                }
            }
            let required = try target()
            XCTAssertNotEqual(try planned.sdkLinkDigest(), try required.sdkLinkDigest())
            var merged = flags
            merged.merge(required.linkage)
            XCTAssertTrue(merged.weakInputs.isEmpty)
            let app = weak.replacingOccurrences(of: "product-type.framework", with: "product-type.application")
            let unembedded = try f.inspect(app)
            XCTAssertEqual(unembedded.checks.first?.stage, .embed, unembedded.review)
            let invalid = try f.inspect(weak.replacingOccurrences(of: "Weak,", with: "Weak, Unknown,"))
            XCTAssertEqual(invalid.checks.first?.stage, .fileSettings, invalid.review)
        }
    }
}
