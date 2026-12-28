import XCTest

@testable import XBB

final class SDKLinkTests: XCTestCase {
    private let prefix = "Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk/"
    private let security = "System/Library/Frameworks/Security.framework"

    private func resolve(_ tree: String, _ path: String, sdk: String = "iphonesimulator") throws -> SDKLink? {
        let ref = PBXObject(id: "sdk", fields: ["isa": "PBXFileReference", "sourceTree": tree, "path": path])
        return try SDKLink.resolve(ref, sdk: sdk)
    }

    func testSystemLinksResolveByNameForActiveSDK() throws {
        for (tree, root) in [("SDKROOT", ""), ("DEVELOPER_DIR", prefix)] {
            XCTAssertEqual(try resolve(tree, root + security), .framework("Security"))
            XCTAssertEqual(try resolve(tree, root + "usr/lib/libc++.tbd"), .library("c++"))
            XCTAssertEqual(try resolve(tree, root + "usr/lib/libz.1.tbd"), .library("z.1"))
        }
    }

    func testDeviceFrameworkMustExistInActiveSDK() throws {
        XCTAssertEqual(try resolve("DEVELOPER_DIR", prefix + security, sdk: "macosx"), .framework("Security"))
        let path = prefix + "System/Library/Frameworks/CFNetwork.framework"
        XCTAssertEqual(try resolve("DEVELOPER_DIR", path, sdk: "watchsimulator"), .framework("CFNetwork"))
        let missing = prefix + "System/Library/Frameworks/XBBMissing.framework"
        XCTAssertEqual(try resolve("DEVELOPER_DIR", missing, sdk: "watchsimulator"), .framework("XBBMissing"))
        let absent = PBXObject(
            id: "absent", fields: ["isa": "PBXFileReference", "sourceTree": "DEVELOPER_DIR", "path": missing])
        XCTAssertThrowsError(try SDKLink.resolve(absent, sdk: "watchsimulator", sdkRoot: "/missing-sdk")) {
            XCTAssertTrue(String(describing: $0).contains("XBBMissing.framework in active SDK watchsimulator"))
        }
        let ref = PBXObject(
            id: "ref", fields: ["isa": "PBXFileReference", "sourceTree": "DEVELOPER_DIR", "path": path])
        XCTAssertThrowsError(try SDKLink.resolve(ref, sdk: "watchsimulator", sdkRoot: "/missing-sdk"))
    }

    func testRejectsForeignLibraryStubsAndNonSystemPaths() throws {
        XCTAssertNil(try resolve("DEVELOPER_DIR", prefix + "usr/lib/libz.tbd", sdk: "macosx"))
        XCTAssertNil(
            try resolve("DEVELOPER_DIR", prefix.replacingOccurrences(of: "iPhoneOS.sdk", with: "Other.sdk") + security))
        XCTAssertNil(try resolve("DEVELOPER_DIR", security))
        XCTAssertNil(try resolve("BUILT_PRODUCTS_DIR", security))
        for path in [
            "Vendor/SDK.framework", "System/Library/PrivateFrameworks/Kit.framework",
            "System/Library/Frameworks/../Kit.framework", "System/Library/Frameworks/Kit.xcframework",
            "usr/lib/lib.tbd", "usr/lib/libz.dylib", "usr/lib/libz -evil.tbd", "usr/lib/../lib/libz.tbd",
        ] {
            XCTAssertNil(try resolve("SDKROOT", path))
            XCTAssertNil(try resolve("DEVELOPER_DIR", prefix + path))
        }
    }
}
