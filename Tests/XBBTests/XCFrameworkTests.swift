import Foundation
import XCTest

@testable import XBB

final class XCFrameworkTests: XCTestCase {
    func testExpectedSignatureRejectsMalformedUnsignedAndAdHocReferences() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let projectURL = root.appending(path: "App.xcodeproj")
        try mkdir(projectURL)
        try """
        { rootObject = P; objects = {
            P = { isa = PBXProject; mainGroup = G; };
            G = { isa = PBXGroup; };
        }; }
        """.write(to: projectURL.appending(path: "project.pbxproj"), atomically: true, encoding: .utf8)
        let project = try Project(projectURL)
        let container = root.appending(path: "Vendor.xcframework")
        try mkdir(container.appending(path: "mac"))
        let archive = container.appending(path: "mac/libVendor.a")
        try Data("!<arch>\n".utf8).write(to: archive)
        let entry: [String: Any] = [
            "SupportedArchitectures": ["arm64", "x86_64"], "LibraryIdentifier": "mac", "SupportedPlatform": "macos",
            "LibraryPath": "libVendor.a",
        ]
        let manifest: [String: Any] = ["CFBundlePackageType": "XFWK", "AvailableLibraries": [entry]]
        try PropertyListSerialization.data(fromPropertyList: manifest, format: .xml, options: 0)
            .write(to: container.appending(path: "Info.plist"))
        func select(_ expectedSignature: Any? = nil) throws -> BinarySlice? {
            var fields: [String: Any] = ["isa": "PBXFileReference", "path": container.lastPathComponent]
            fields["expectedSignature"] = expectedSignature
            return try project.binarySlice(PBXObject(id: "B", fields: fields), settings: ["PLATFORM_NAME": "macosx"])
        }
        func reject(_ expected: Any, reason: String, line: UInt = #line) {
            XCTAssertThrowsError(try select(expected), line: line) { error in
                guard case ProjectError.invalid(let message, _, _) = error else {
                    return XCTFail("Unexpected error \(error)", line: line)
                }
                XCTAssertTrue(message.contains(reason), message, line: line)
            }
        }
        XCTAssertNotNil(try select())
        for malformed: Any in [
            "", [], "Other:ABCDE12345", "AppleDeveloperProgram::ABCDE12345", "AppleDeveloperProgram:AB",
            "SelfSigned:AB", "SelfSigned:" + String(repeating: "Z", count: 64),
        ] {
            reject(malformed, reason: "expectedSignature")
        }
        let team = "AppleDeveloperProgram:ABCDE12345:Vendor"
        let fingerprint = "SelfSigned:" + String(repeating: "F", count: 64)
        reject(team, reason: "expected identity")
        reject(fingerprint, reason: "expected identity")
        try Runner(directory: root, verbose: false).run(
            "/usr/bin/codesign", ["--sign", "-", "--timestamp=none", container.path])
        reject(team, reason: "expected identity")
        reject(fingerprint, reason: "expected identity")
        try Data("!<arch>\nmodified".utf8).write(to: archive)
        reject(fingerprint, reason: "Cannot verify signature")
    }

    func testVersionedFrameworkRequiresTheDeclaredBinaryAndConfinesModuleLinks() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let container = root.appending(path: "Vendor.xcframework")
        let framework = container.appending(path: "mac/Vendor.framework")
        let version = framework.appending(path: "Versions/A")
        try mkdir(version.appending(path: "Modules"))
        try Data("!<arch>\n".utf8).write(to: version.appending(path: "Vendor"))
        let files = FileManager.default
        try files.createSymbolicLink(
            atPath: framework.appending(path: "Versions/Current").path, withDestinationPath: "A")
        for name in ["Modules", "Vendor"] {
            try files.createSymbolicLink(
                atPath: framework.appending(path: name).path, withDestinationPath: "Versions/Current/" + name)
        }
        let entry: [String: Any] = [
            "SupportedArchitectures": ["arm64", "x86_64"], "LibraryIdentifier": "mac", "SupportedPlatform": "macos",
            "LibraryPath": "Vendor.framework", "BinaryPath": "Vendor.framework/Versions/A/Vendor",
        ]
        try PropertyListSerialization.data(fromPropertyList: ["AvailableLibraries": [entry]], format: .xml, options: 0)
            .write(to: container.appending(path: "Info.plist"))
        let selected = try BinarySlice(container, sdk: .macosx)
        XCTAssertNoThrow(try fingerprint([selected.binary]))
        let original = try BinaryModules([selected])
        try Data("module Vendor {}".utf8).write(to: version.appending(path: "Modules/module.modulemap"))
        XCTAssertNotEqual(try BinaryModules([selected]).key, original.key)
        let modules = framework.appending(path: "Modules")
        try files.removeItem(at: modules)
        try files.createSymbolicLink(at: modules, withDestinationURL: root)
        XCTAssertThrowsError(try BinaryModules([selected]))
        try files.removeItem(at: framework.appending(path: "Vendor"))
        try Data("!<arch>\n".utf8).write(to: framework.appending(path: "Vendor"))
        XCTAssertThrowsError(try BinarySlice(container, sdk: .macosx))
    }

    func testSelectsOnlyTheMatchingSimulatorVariantAndConfinesPaths() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let container = root.appending(path: "Vendor.xcframework")
        let dir = container.appending(path: "sim")
        let headers = dir.appending(path: "Headers")
        try mkdir(headers)
        let image = dir.appending(path: "libVendor.a")
        try Data("!<arch>\n".utf8).write(to: image)
        let entry: [String: Any] = [
            "SupportedArchitectures": ["arm64", "x86_64"], "LibraryIdentifier": "sim", "SupportedPlatform": "ios",
            "LibraryPath": "libVendor.a", "SupportedPlatformVariant": "simulator", "HeadersPath": "Headers",
        ]
        func select(_ entries: [[String: Any]]) throws -> BinarySlice {
            try PropertyListSerialization.data(
                fromPropertyList: ["AvailableLibraries": entries], format: .xml, options: 0
            )
            .write(to: container.appending(path: "Info.plist"))
            return try BinarySlice(container, sdk: .iphonesimulator)
        }
        var device = entry
        device.removeValue(forKey: "SupportedPlatformVariant")
        let library = try select([device, entry])
        XCTAssertEqual(library.binary.path, image.path)
        XCTAssertEqual(library.headers?.path, headers.path)
        XCTAssertFalse(library.dynamic)
        XCTAssertThrowsError(try select([entry, entry]))
        XCTAssertThrowsError(try select([device]))
        for (field, value) in [
            ("LibraryIdentifier", ".."), ("LibraryPath", "../sim/libVendor.a"), ("HeadersPath", "/tmp"),
            ("SupportedPlatform", "watchos"), ("BinaryPath", "Headers"),
        ] {
            var changed = entry
            changed[field] = value
            XCTAssertThrowsError(try select([changed]), field)
        }
        try FileManager.default.removeItem(at: headers)
        try FileManager.default.createSymbolicLink(at: headers, withDestinationURL: root)
        XCTAssertThrowsError(try select([entry]))
    }

    func testMalformedUniversalBinaryFailsWithoutOutOfBoundsAccess() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        for data in [Data(), Data([0xca, 0xfe, 0xba, 0xbe]), Data([0xca, 0xfe, 0xba, 0xbf, 255, 255, 255, 255])] {
            try data.write(to: file)
            XCTAssertThrowsError(try BinarySlice.isDynamic(file))
        }
    }
}
