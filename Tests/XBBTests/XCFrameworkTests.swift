import Foundation
import XCTest

@testable import XBB

final class XCFrameworkTests: XCTestCase {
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
