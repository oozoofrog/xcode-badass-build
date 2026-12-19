import Foundation
import XCTest

@testable import XBB

final class XCConfigTests: XCTestCase {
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
                guard case ProjectError.invalid(let detail) = error else {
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
                guard case ProjectError.invalid(let detail) = error else {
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
                guard case ProjectError.unsupported(let detail) = error else {
                    return XCTFail("Unexpected error \(error)")
                }
                XCTAssertTrue(detail.contains("Config/Optional.xcconfig:2"))
                XCTAssertTrue(detail.contains("FLAGS[arch=arm64]"))
            }
        }
    }

    private func settings(_ project: URL, sdk: String = "macosx") throws -> [String: String] {
        let targets = try Project.load(project, target: nil, configuration: "Debug", sdk: sdk)
        return try XCTUnwrap(targets.last).settings
    }

    private func fixture(files: [String: String], run: (URL) throws -> Void) throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: "XBB XCConfig \(UUID())", directoryHint: .isDirectory)
        let project = root.appending(path: "Sample.xcodeproj", directoryHint: .isDirectory)
        try manager.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }

        let pbx = """
            {
                objects = {
                    project = { isa = PBXProject; mainGroup = root; targets = (app); buildConfigurationList = projectList; };
                    root = { isa = PBXGroup; sourceTree = "<group>"; children = (configGroup, targetFile); };
                    configGroup = { isa = PBXGroup; sourceTree = "<group>"; path = Config; children = (projectFile); };
                    projectFile = { isa = PBXFileReference; sourceTree = "<group>"; path = Project.xcconfig; };
                    targetFile = { isa = PBXFileReference; sourceTree = SOURCE_ROOT; path = Target.xcconfig; };
                    app = { isa = PBXNativeTarget; name = Sample; productType = "com.apple.product-type.application"; buildConfigurationList = appList; };
                    projectList = { isa = XCConfigurationList; buildConfigurations = (projectDebug); };
                    appList = { isa = XCConfigurationList; buildConfigurations = (appDebug); };
                    projectDebug = { isa = XCBuildConfiguration; name = Debug; baseConfigurationReference = projectFile; buildSettings = { FLAGS = "$(inherited) project"; }; };
                    appDebug = { isa = XCBuildConfiguration; name = Debug; baseConfigurationReference = targetFile; buildSettings = { FLAGS = "$(inherited) target"; }; };
                };
                rootObject = project;
            }
            """
        try pbx.write(to: project.appending(path: "project.pbxproj"), atomically: true, encoding: .utf8)
        for (path, content) in files {
            let url = root.appending(path: path)
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
        try run(project)
    }
}
