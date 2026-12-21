import Foundation
import XCTest

@testable import XBB

final class ResourceBundleTests: XCTestCase {
    @MainActor func testCodelessBundleUpdatesOnlyWhenInputsOrOutputChange() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "XBB resources \(UUID())")
        defer { try? files.removeItem(at: root) }
        let project = root.appending(path: "Pack.xcodeproj")
        try mkdir(project)
        try Data(Self.project.utf8).write(to: project.appending(path: "project.pbxproj"))
        let options = try Options([
            "build", "--project", project.path, "--target", "Pack", "--sdk", "iphonesimulator",
            "--build-dir", root.appending(path: "out").path, "--no-profile",
        ])
        let source = root.appending(path: "Message.txt")
        let metadata = root.appending(path: "Pack-Info.plist")
        func writeInfo(_ values: [String: String]) throws {
            try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: metadata)
        }
        try writeInfo(["CFBundleVersion": "1"])
        try Data("start".utf8).write(to: source)
        let bundle = try await build(options)
        let resource = bundle.appending(path: "Message.txt")
        let info = bundle.appending(path: "Info.plist")
        XCTAssertEqual(bundle.lastPathComponent, "Pack.bundle")
        XCTAssertEqual(
            try Set(files.contentsOfDirectory(atPath: bundle.path)), ["Info.plist", "Message.txt", "_CodeSignature"])
        try Runner(directory: root, verbose: false).run("/usr/bin/codesign", ["--verify", "--strict", bundle.path])
        let inode = try XCTUnwrap(files.attributesOfItem(atPath: info.path)[.systemFileNumber] as? NSNumber)
        _ = try await build(options)
        XCTAssertEqual(try files.attributesOfItem(atPath: info.path)[.systemFileNumber] as? NSNumber, inode)
        try Data("stale".utf8).write(to: resource)
        _ = try await build(options)
        XCTAssertEqual(try Data(contentsOf: resource), Data("start".utf8))
        try Data("other".utf8).write(to: source)
        _ = try await build(options)
        XCTAssertEqual(try Data(contentsOf: resource), Data("other".utf8))
        try writeInfo(["CFBundleVersion": "2"])
        _ = try await build(options)
        let plist =
            try PropertyListSerialization.propertyList(from: Data(contentsOf: info), format: nil) as? [String: Any]
        XCTAssertEqual(plist?["CFBundlePackageType"] as? String, "BNDL")
        XCTAssertEqual(plist?["CFBundleVersion"] as? String, "2")
        XCTAssertNil(plist?["CFBundleExecutable"])
        XCTAssertNil(plist?["LSRequiresIPhoneOS"])

        let previous = try fingerprint([bundle])
        try writeInfo(["CFBundleExecutable": "Pack"])
        do {
            _ = try await build(options)
            XCTFail("A resource bundle must not claim to contain an executable")
        } catch {
            XCTAssertTrue(String(describing: error).contains("CFBundleExecutable"), "\(error)")
        }
        XCTAssertEqual(try fingerprint([bundle]), previous)
    }

    private static let project = """
        {rootObject = p; objects = {
            p = {isa = PBXProject; mainGroup = g; targets = (pack); buildConfigurationList = list; };
            g = {isa = PBXGroup; children = (text); };
            list = {isa = XCConfigurationList; buildConfigurations = (conf); };
            conf = {isa = XCBuildConfiguration; name = Debug; buildSettings = {
                PRODUCT_BUNDLE_IDENTIFIER = org.example.Pack; INFOPLIST_FILE = "Pack-Info.plist";
            }; };
            pack = {isa = PBXNativeTarget; name = Pack; productType = "com.apple.product-type.bundle";
                    buildConfigurationList = list; buildPhases = (resources); };
            resources = {isa = PBXResourcesBuildPhase; files = (x); };
            x = {isa = PBXBuildFile; fileRef = text; };
            text = {isa = PBXFileReference; path = Message.txt; };
        }; }
        """
}
