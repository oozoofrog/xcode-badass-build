import Foundation
import XCTest

@testable import XBB

final class SourceFilterTests: XCTestCase {
    func testPatternsMatchPathComponentsAndIncludesOnlyOverrideExclusions() throws {
        let filter = try SourceFileFilter(
            settings: [
                "EXCLUDED_SOURCE_FILE_NAMES": "Private/*.[mh] Test?.swift /Data/*.png 'Two Words.swift'",
                "INCLUDED_SOURCE_FILE_NAMES": "Keep.h Tests/Test2.swift",
            ], target: "Example")
        for path in ["/Sources/Private/File.m", "/Sources/Test2.swift", "/Data/a.png", "/tmp/Two Words.swift"] {
            XCTAssertTrue(filter.excludes(path), path)
        }
        for path in [
            "/Sources/Private/Keep.h", "/Private/Nested/File.m", "/Tests/Test2.swift",
            "/Data/B/b.png", "/tmp/Data/a.png", "/Sources/Main.swift",
        ] {
            XCTAssertFalse(filter.excludes(path), path)
        }
    }

    func testRejectsUnresolvedAndMalformedPatterns() {
        for key in ["EXCLUDED_SOURCE_FILE_NAMES", "INCLUDED_SOURCE_FILE_NAMES"] {
            for pattern in ["*.$UNKNOWN", "$(NOT_SET)/*.m", "Unclosed[.swift", "'Open", "a\0b.swift"] {
                XCTAssertThrowsError(try SourceFileFilter(settings: [key: pattern], target: "Example")) {
                    XCTAssertTrue(String(describing: $0).contains(key))
                }
            }
        }
    }

    func testLoadingFiltersExplicitAndSynchronizedFilesAfterConfigurationResolution() throws {
        let target = try load()
        XCTAssertEqual(target.sources.map(\.lastPathComponent), ["Main.swift", "Keep.swift"])
        XCTAssertEqual(target.resources.map(\.lastPathComponent), ["Images.xcassets", "Keep.txt"])
        XCTAssertEqual(target.frameworks, [])
    }

    func testCopyFilesForAnotherPlatformAreNotBuilt() throws {
        let target = try load(copyFiles: "otherPlatform")
        XCTAssertTrue(target.embeddedFrameworks.isEmpty)
    }

    func testRejectsCopyPhasesWithExplicitOrInferredInputs() {
        XCTAssertThrowsError(try load(copyFiles: "assetBuild")) {
            XCTAssertTrue(String(describing: $0).contains("PBXCopyFilesBuildPhase"))
        }
        XCTAssertThrowsError(try load(exception: "membership")) {
            XCTAssertTrue(String(describing: $0).contains("membership"))
        }
    }

    private func load(copyFiles: String = "", exception: String = "") throws -> BuildTarget {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "Sample \(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appending(path: "Example.xcodeproj", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        for path in ["Private/Keep.swift", "Private/Hide.swift", "Keep.txt", "Hide.txt", "Guide.docc/Intro.md"] {
            let file = root.appending(path: "Sync/\(path)")
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        let pbx = """
            {
                rootObject = project;
                objects = {
                    project = { isa = PBXProject; mainGroup = root; targets = (app); buildConfigurationList = projectList; };
                    root = { isa = PBXGroup; children = (main, drop, image, doc, txt, sync, sdk); };
                    app = { isa = PBXNativeTarget; name = Example; productType = "com.apple.product-type.application";
                        buildConfigurationList = targetList; buildPhases = (embed, sources, resources, links);
                        fileSystemSynchronizedGroups = (sync); };
                    sync = { isa = PBXFileSystemSynchronizedRootGroup; path = Sync; exceptions = (\(exception)); };
                    membership = { isa = PBXFileSystemSynchronizedGroupBuildPhaseMembershipExceptionSet;
                        buildPhase = embed; membershipExceptions = (Keep.txt); };
                    projectList = { isa = XCConfigurationList; buildConfigurations = (projectDebug); };
                    projectDebug = { isa = XCBuildConfiguration; name = Debug; buildSettings = {
                        EXCLUDED_SOURCE_FILE_NAMES = ("Private/*.swift", "*.framework", "Hide.txt");
                    }; };
                    targetList = { isa = XCConfigurationList; buildConfigurations = (targetDebug); };
                    targetDebug = { isa = XCBuildConfiguration; name = Debug; buildSettings = {
                        "EXCLUDED_SOURCE_FILE_NAMES[sdk=iphonesimulator*]" = ("$(inherited)", "Drop File.swift", "$(SRCROOT)/Other.txt");
                        INCLUDED_SOURCE_FILE_NAMES = "Keep.swift";
                    }; };
                    embed = { isa = PBXCopyFilesBuildPhase; files = (\(copyFiles)); buildActionMask = 8; runOnlyForDeploymentPostprocessing = 1; };
                    sources = { isa = PBXSourcesBuildPhase; files = (mainBuild, dropBuild, assetBuild, docBuild); };
                    resources = { isa = PBXResourcesBuildPhase; files = (txtBuild); };
                    links = { isa = PBXFrameworksBuildPhase; files = (sdkBuild); };
                    main = { isa = PBXFileReference; path = Main.swift; };
                    mainBuild = { isa = PBXBuildFile; fileRef = main; };
                    drop = { isa = PBXFileReference; path = "Drop File.swift"; };
                    dropBuild = { isa = PBXBuildFile; fileRef = drop; settings = { COMPILER_FLAGS = "-D SKIP"; }; };
                    image = { isa = PBXFileReference; path = Images.xcassets; };
                    otherPlatform = { isa = PBXBuildFile; fileRef = image; platformFilter = macos; };\n                    assetBuild = { isa = PBXBuildFile; fileRef = image; };
                    doc = { isa = PBXFileReference; path = Guide.docc; };
                    docBuild = { isa = PBXBuildFile; fileRef = doc; };
                    txt = { isa = PBXFileReference; path = Other.txt; };
                    txtBuild = { isa = PBXBuildFile; fileRef = txt; };
                    sdk = { isa = PBXFileReference; sourceTree = SDKROOT; path = System/Library/Frameworks/UIKit.framework; };
                    sdkBuild = { isa = PBXBuildFile; fileRef = sdk; };
                };
            }
            """
        try pbx.write(to: project.appending(path: "project.pbxproj"), atomically: true, encoding: .utf8)
        let targets = try Project.load(project, target: nil, configuration: "Debug", sdk: "iphonesimulator")
        return try XCTUnwrap(targets.last)
    }
}
