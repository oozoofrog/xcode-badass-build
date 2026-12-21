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

    func testSynchronizedPhaseMembershipAddsToDefaultAndFiltersByPlatform() throws {
        let target = try load(
            exception: "membership, sourcesAgain, resourcesAgain, attributes", destination: "Extra/Data")
        XCTAssertEqual(target.sources.map(\.lastPathComponent), ["Main.swift", "Keep.swift", "Route.intentdefinition"])
        XCTAssertEqual(target.resources.map(\.lastPathComponent), ["Images.xcassets", "Keep.txt"])
        XCTAssertEqual(target.copies.map(\.source.lastPathComponent), ["Keep.txt"])
        XCTAssertEqual(target.copies.map(\.directory), ["Extra/Data"])
        let shared = try load(exception: "membership, attributes", destination: "Shared", owned: false)
        XCTAssertEqual(shared.sources.map(\.lastPathComponent), ["Main.swift"])
        XCTAssertEqual(shared.resources.map(\.lastPathComponent), ["Images.xcassets"])
        XCTAssertEqual(shared.copies.map(\.source.lastPathComponent), ["Keep.txt"])
    }

    func testExplicitCopyIsSeparateFromInferredResources() throws {
        let target = try load(copyFiles: "copyBuild", destination: "Extra")
        XCTAssertEqual(target.copies.map(\.source.lastPathComponent), ["Sample.json"])
        XCTAssertEqual(target.resourceInputs.map(\.lastPathComponent), ["Images.xcassets", "Keep.txt", "Sample.json"])
    }

    func testRejectsUnsafeAndUnknownSynchronizedPhaseInputs() {
        for path in ["../outside", "A/../B", "/absolute", "a//b", "Frameworks", "_CodeSignature/Sub", "$(UNKNOWN)"] {
            XCTAssertThrowsError(try load(exception: "membership", destination: path), path)
        }
        for exception in ["escape", "invalidAttribute", "wrongPhase"] {
            XCTAssertThrowsError(try load(exception: exception, destination: "Extra"), exception)
        }
    }

    private func load(
        copyFiles: String = "", exception: String = "", destination: String? = nil, owned: Bool = true
    ) throws -> BuildTarget {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "Sample \(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appending(path: "Example.xcodeproj", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        var files = ["Private/Keep.swift", "Private/Hide.swift", "Keep.txt", "Hide.txt", "Guide.docc/Intro.md"]
        if exception.contains("attributes") { files += ["Route.intentdefinition", "Mac.txt"] }
        for path in files {
            let file = root.appending(path: "Sync/\(path)")
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        let copySettings =
            destination.map { "dstSubfolderSpec = 7; dstPath = \"\($0)\";" }
            ?? "buildActionMask = 8; runOnlyForDeploymentPostprocessing = 1;"
        let pbx = """
            {
                rootObject = project;
                objects = {
                    project = { isa = PBXProject; mainGroup = root; targets = (app); buildConfigurationList = projectList; };
                    root = { isa = PBXGroup; children = (main, drop, image, doc, txt, sync, sdk, json); };
                    app = { isa = PBXNativeTarget; name = Example; productType = "com.apple.product-type.application";
                        buildConfigurationList = targetList; buildPhases = (embed, sources, resources, links);
                        fileSystemSynchronizedGroups = (\(owned ? "sync" : "")); };
                    sync = { isa = PBXFileSystemSynchronizedRootGroup; path = Sync; exceptions = (\(exception)); };
                    membership = { isa = PBXFileSystemSynchronizedGroupBuildPhaseMembershipExceptionSet;
                        buildPhase = embed; membershipExceptions = (Keep.txt, Hide.txt\(exception.contains("attributes") ? ", Mac.txt" : "")); };
                    sourcesAgain = { isa = PBXFileSystemSynchronizedGroupBuildPhaseMembershipExceptionSet;
                        buildPhase = sources; membershipExceptions = ("Private/Keep.swift", Route.intentdefinition); };
                    resourcesAgain = { isa = PBXFileSystemSynchronizedGroupBuildPhaseMembershipExceptionSet;
                        buildPhase = resources; membershipExceptions = (Keep.txt); };
                    attributes = { isa = PBXFileSystemSynchronizedBuildFileExceptionSet; target = app;
                        attributesByRelativePath = { Route.intentdefinition = (codegen); };
                        platformFiltersByRelativePath = { Mac.txt = (macos); }; };
                    escape = { isa = PBXFileSystemSynchronizedGroupBuildPhaseMembershipExceptionSet;
                        buildPhase = embed; membershipExceptions = ("../Keep.txt"); };
                    invalidAttribute = { isa = PBXFileSystemSynchronizedBuildFileExceptionSet; target = app;
                        attributesByRelativePath = { Keep.txt = (codegen); }; };
                    wrongPhase = { isa = PBXFileSystemSynchronizedGroupBuildPhaseMembershipExceptionSet;
                        buildPhase = sources; membershipExceptions = (Keep.txt); };
                    projectList = { isa = XCConfigurationList; buildConfigurations = (projectDebug); };
                    projectDebug = { isa = XCBuildConfiguration; name = Debug; buildSettings = {
                        EXCLUDED_SOURCE_FILE_NAMES = ("Private/*.swift", "*.framework", "Hide.txt");
                    }; };
                    targetList = { isa = XCConfigurationList; buildConfigurations = (targetDebug); };
                    targetDebug = { isa = XCBuildConfiguration; name = Debug; buildSettings = {
                        "EXCLUDED_SOURCE_FILE_NAMES[sdk=iphonesimulator*]" = ("$(inherited)", "Drop File.swift", "$(SRCROOT)/Other.txt");
                        INCLUDED_SOURCE_FILE_NAMES = "Keep.swift";
                    }; };
                    embed = { isa = PBXCopyFilesBuildPhase; files = (\(copyFiles)); \(copySettings) };
                    json = { isa = PBXFileReference; path = Sample.json; };
                    copyBuild = { isa = PBXBuildFile; fileRef = json; };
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
