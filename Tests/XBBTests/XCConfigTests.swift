import Foundation
import XCTest

@testable import XBB

final class XCConfigTests: XCTestCase {
    func testNestedSettingNamesUseTheSelectedValueAndEmptySelectorDefault() throws {
        try fixture(files: [
            "Config/Project.xcconfig": """
            DROP_ = Default.framework
            DROP_ON = Feature.framework
            DROP_OFF =
            KEY = DROP
            EXCLUDED_SOURCE_FILE_NAMES = *.ignore.swift
            """,
            "Target.xcconfig": """
            EXCLUDED_SOURCE_FILE_NAMES = $(inherited) $(DROP_$(BUILD_FLAVOR))
            DEFAULT = ${${KEY}_$(MISSING):upper}
            HOST = $(HOST_PLATFORM)
            """,
        ]) { project in
            let values = try settings(project, sdk: "iphonesimulator")
            XCTAssertEqual(values["EXCLUDED_SOURCE_FILE_NAMES"], "*.ignore.swift Default.framework")
            XCTAssertEqual(values["DEFAULT"], "DEFAULT.FRAMEWORK")
            XCTAssertEqual(values["HOST"], "macosx")
            XCTAssertEqual(BuildSettings.substitute("$(DROP_$(KEY))", values: ["KEY": "ON", "DROP_ON": "yes"]), "yes")
            XCTAssertEqual(BuildSettings.substitute("$(MISSING)", values: values), "$(MISSING)")
        }
    }

    func testNestedVariableCyclesRemainErrors() throws {
        try fixture(files: [
            "Config/Project.xcconfig": "FLAG = ON",
            "Target.xcconfig": "VALUE_ON = $(VALUE_$(FLAG))",
        ]) { project in
            XCTAssertThrowsError(try settings(project)) { error in
                guard case ProjectError.invalid = error else { return XCTFail("Unexpected error \(error)") }
            }
        }
    }

    func testBareVersionSettingsResolveAcrossLayers() throws {
        try fixture(files: [
            "Config/Project.xcconfig": "MARKETING_VERSION = $VERSION_SHORT\nCURRENT_PROJECT_VERSION = $VERSION_LONG",
            "Target.xcconfig": "VERSION_LONG = $VERSION_SHORT.0.1\nVERSION_SHORT = 26.3",
        ]) { project in
            let values = try settings(project)
            XCTAssertEqual(values["MARKETING_VERSION"], "26.3")
            XCTAssertEqual(values["CURRENT_PROJECT_VERSION"], "26.3.0.1")
            XCTAssertEqual(BuildSettings.substitute("$UNSET/$VERSION_SHORT/$5", values: values), "$UNSET/26.3/$5")
        }
    }

    func testLayersAndRelativeIncludes() throws {
        try fixture(files: [
            "Config/Project.xcconfig": """
            // Project defaults
            #include "Shared/Defaults.xcconfig"
            #include? "Missing.xcconfig"
            FLAGS = $(inherited) project-base
            FLAGS[sdk=macosx*] = $(inherited) mac
            FLAGS[sdk=iphoneos*] = $(inherited) device
            ORDER[sdk=macosx*] = mac-first
            ORDER = later-unconditional
            """,
            "Config/Shared/Defaults.xcconfig": """
            FLAGS = shared // trailing comment
            #include "../Optional.xcconfig"
            """,
            "Config/Optional.xcconfig": "OTHER_SETTING = from-include",
            "Target.xcconfig": """
            FLAGS = ${inherited} target-base
            PRODUCT_NAME = Configured App
            """,
        ]) { project in
            let mac = try settings(project, sdk: "macosx")
            let phone = try settings(project, sdk: "iphoneos")
            XCTAssertEqual(mac["FLAGS"], "shared project-base mac project target-base target")
            XCTAssertEqual(phone["FLAGS"], "shared project-base device project target-base target")
            XCTAssertEqual(mac["ORDER"], "later-unconditional")
            XCTAssertEqual(mac["OTHER_SETTING"], "from-include")
            XCTAssertEqual(mac["PRODUCT_NAME"], "Configured App")
            XCTAssertEqual(mac["FULL_PRODUCT_NAME"], "Configured App.app")
        }
    }

    func testMissingRequiredIncludeReportsItsPath() throws {
        try fixture(files: [
            "Config/Project.xcconfig": "#include \"Missing.xcconfig\""
        ]) { project in
            XCTAssertThrowsError(try settings(project)) { error in
                guard case ProjectError.invalid(let detail, _, _) = error else {
                    return XCTFail("Unexpected error \(error)")
                }
                XCTAssertTrue(detail.contains("Config/Project.xcconfig:1"))
                XCTAssertTrue(detail.contains("Config/Missing.xcconfig"))
            }
        }
    }

    func testIncludeCycleReportsTheFiles() throws {
        try fixture(files: [
            "Config/Project.xcconfig": "#include \"Nested.xcconfig\"",
            "Config/Nested.xcconfig": "#include? \"../Config/Project.xcconfig\"",
        ]) { project in
            XCTAssertThrowsError(try settings(project)) { error in
                guard case ProjectError.invalid(let detail, _, _) = error else {
                    return XCTFail("Unexpected error \(error)")
                }
                XCTAssertTrue(detail.contains("cycle"))
                XCTAssertTrue(detail.contains("Config/Project.xcconfig"))
                XCTAssertTrue(detail.contains("Config/Nested.xcconfig"))
            }
        }
    }

    func testUnsupportedConditionInOptionalIncludeReportsItsLocation() throws {
        try fixture(files: [
            "Config/Project.xcconfig": "#include? \"Optional.xcconfig\"",
            "Config/Optional.xcconfig": "// Comment\nFLAGS[arch=arm64] = unsupported",
        ]) { project in
            XCTAssertThrowsError(try settings(project)) { error in
                guard case ProjectError.unsupported(let detail, _, _, _) = error else {
                    return XCTFail("Unexpected error \(error)")
                }
                XCTAssertTrue(detail.contains("Config/Optional.xcconfig:2"))
                XCTAssertTrue(detail.contains("FLAGS[arch=arm64]"))
            }
        }
    }

    func testAnchoredConfigurationUsesSynchronizedFolderAndRelativeIncludes() throws {
        for folder in ["config", "../config"] {
            try fixture(
                files: [
                    "Config/Project.xcconfig": "FLAGS = base",
                    "\(folder)/Nested/Debug.xcconfig": "#include \"../Shared.xcconfig\"\nFLAGS = $(inherited) debug",
                    "\(folder)/Shared.xcconfig": "FLAGS = $(inherited) shared",
                ], folder: folder,
                targetReference: """
                    baseConfigurationReferenceAnchor = sync;
                    baseConfigurationReferenceRelativePath = "Nested/Debug.xcconfig";
                    """
            ) { project in
                XCTAssertEqual(try settings(project)["FLAGS"], "base project shared debug target")
            }
        }
    }

    func testInvalidAnchoredConfigurations() throws {
        let anchor = "baseConfigurationReferenceAnchor = sync;"
        let path = "baseConfigurationReferenceRelativePath = Debug.xcconfig;"
        let invalid = "invalid anchored xcconfig reference"
        for (reference, diagnostic) in [
            (anchor, invalid), (path, invalid),
            ("\(anchor) baseConfigurationReferenceRelativePath = \"\";", invalid),
            ("\(anchor) baseConfigurationReferenceRelativePath = \"/Debug.xcconfig\";", invalid),
            ("\(anchor) \(path) baseConfigurationReference = targetFile;", invalid),
            ("baseConfigurationReferenceAnchor = unknown; \(path)", "Missing or malformed object unknown"),
            ("baseConfigurationReferenceAnchor = targetFile; \(path)", "Expected PBXFileSystemSynchronizedRootGroup"),
            ("\(anchor) \(path)", "Cannot read xcconfig"),
        ] {
            try fixture(files: ["Config/Project.xcconfig": "", "Target.xcconfig": ""], targetReference: reference) {
                project in
                XCTAssertThrowsError(try settings(project), reference) { error in
                    guard case ProjectError.invalid(let detail, _, _) = error else {
                        return XCTFail("Unexpected error \(error)")
                    }
                    XCTAssertTrue(detail.contains(diagnostic), detail)
                }
            }
        }
    }

    private func settings(_ project: URL, sdk: String = "macosx") throws -> [String: String] {
        let targets = try Project.load(project, target: nil, configuration: "Debug", sdk: sdk)
        return try XCTUnwrap(targets.last).settings
    }

    private func fixture(
        files: [String: String], folder: String = "config",
        targetReference: String = "baseConfigurationReference = targetFile;", run: (URL) throws -> Void
    ) throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: "XBB XCConfig \(UUID())", directoryHint: .isDirectory)
        let checkout = root.appending(path: "Checkout", directoryHint: .isDirectory)
        let project = checkout.appending(path: "Sample.xcodeproj", directoryHint: .isDirectory)
        try manager.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }

        let pbx = """
            {
                objects = {
                    project = { isa = PBXProject; mainGroup = root; targets = (app); buildConfigurationList = projectList; };
                    root = { isa = PBXGroup; sourceTree = "<group>"; children = (configGroup, targetFile, sync); };
                    sync = { isa = PBXFileSystemSynchronizedRootGroup; sourceTree = "<group>"; path = "\(folder)"; };
                    configGroup = { isa = PBXGroup; sourceTree = "<group>"; path = Config; children = (projectFile); };
                    projectFile = { isa = PBXFileReference; sourceTree = "<group>"; path = Project.xcconfig; };
                    targetFile = { isa = PBXFileReference; sourceTree = SOURCE_ROOT; path = Target.xcconfig; };
                    app = { isa = PBXNativeTarget; name = Sample; productType = "com.apple.product-type.application"; buildConfigurationList = appList; };
                    projectList = { isa = XCConfigurationList; buildConfigurations = (projectDebug); };
                    appList = { isa = XCConfigurationList; buildConfigurations = (appDebug); };
                    projectDebug = { isa = XCBuildConfiguration; name = Debug; baseConfigurationReference = projectFile; buildSettings = { FLAGS = "$(inherited) project"; }; };
                    appDebug = { isa = XCBuildConfiguration; name = Debug; \(targetReference) buildSettings = { FLAGS = "$(inherited) target"; }; };
                };
                rootObject = project;
            }
            """
        try pbx.write(to: project.appending(path: "project.pbxproj"), atomically: true, encoding: .utf8)
        for (path, content) in files {
            let url = checkout.appending(path: path).standardizedFileURL
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
        try run(project)
    }
}
