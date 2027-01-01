import CryptoKit
import Foundation
import XCTest

@testable import XBB

final class PackageBinaryTests: XCTestCase {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "Binary Fixture \(UUID())")
            .resolvingSymlinksInPath()
        try mkdir(root)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Kit/Vendor.xcframework")
        let library = folder.appending(path: "sim/Vendor.framework")
        try mkdir(library.appending(path: "Headers"))
        try mkdir(library.appending(path: "Modules"))
        let entry: [String: Any] = [
            "SupportedPlatform": "ios", "SupportedPlatformVariant": "simulator",
            "SupportedArchitectures": ["arm64", "x86_64"], "LibraryIdentifier": "sim",
            "LibraryPath": "Vendor.framework",
        ]
        try plist(["AvailableLibraries": [entry]], at: folder.appending(path: "Info.plist"))
        try plist(
            [
                "CFBundlePackageType": "FMWK", "CFBundleExecutable": "Vendor", "CFBundleVersion": "1",
                "CFBundleIdentifier": "org.example.Vendor", "MinimumOSVersion": "16.0",
                "CFBundleSupportedPlatforms": ["iPhoneSimulator"],
            ], at: library.appending(path: "Info.plist"))
        try plist(["NSPrivacyTracking": false], at: library.appending(path: "PrivacyInfo.xcprivacy"))
        try Data("int vendorAnswer(void);".utf8).write(to: library.appending(path: "Headers/Vendor.h"))
        try Data(#"framework module Vendor { umbrella header "Vendor.h" export * }"#.utf8)
            .write(to: library.appending(path: "Modules/module.modulemap"))
        try Data("!<arch>\n".utf8).write(to: library.appending(path: "Vendor"))
        return root
    }

    private func plist(_ value: [String: Any], at file: URL) throws {
        try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0).write(to: file)
    }

    func testOnlyVerifiedAndRegularArchiveContentsCanSupplyTheBinary() throws {
        let root = try fixture()
        let kit = root.appending(path: "Kit")
        let runner = Runner(directory: kit, verbose: false)
        let archive = root.appending(path: "https___example_invalid_Vendor_zip")
        let scratch = root.appending(path: "scratch")
        func target() throws -> PackageManifest.Target {
            let zip = root.appending(path: "Vendor.zip")
            try runner.run("/usr/bin/zip", ["-qry", zip.path, "Vendor.xcframework"])
            try FileManager.default.moveItem(at: zip, to: archive)
            let checksum = hex(SHA256.hash(data: try Data(contentsOf: archive)))
            let json = """
                {"type":"binary","name":"Vendor","url":"https://example.invalid/Vendor.zip",
                 "checksum":"\(checksum)","dependencies":[],"resources":[],"exclude":[],"settings":[]}
                """
            return try JSONDecoder().decode(PackageManifest.Target.self, from: Data(json.utf8))
        }
        func load(_ item: PackageManifest.Target) throws -> BinarySlice {
            try item.staticFramework(in: kit, scratch: scratch, runner: runner, artifacts: root)
        }
        let original = try target()
        let first = try load(original)
        XCTAssertFalse(first.dynamic)
        let privacy = first.library.appending(path: "PrivacyInfo.xcprivacy")
        let contents = try Data(contentsOf: privacy)
        try Data("changed".utf8).write(to: privacy)
        XCTAssertEqual(try load(original).library, first.library)
        XCTAssertEqual(try Data(contentsOf: privacy), contents)
        try Data("wrong checksum".utf8).write(to: archive)
        XCTAssertThrowsError(try load(original))
        try FileManager.default.removeItem(at: archive)
        try FileManager.default.createSymbolicLink(
            atPath: kit.appending(path: "Vendor.xcframework/escape").path, withDestinationPath: "../outside")
        let linked = try target()
        XCTAssertThrowsError(try load(linked))
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.appending(path: "outside").path))
    }

    @MainActor func testSimulatorAppLinksStaticCodeAndEmbedsOnlyTheSignedResourceFramework() async throws {
        let root = try fixture()
        let kit = root.appending(path: "Kit")
        let runner = Runner(directory: root, verbose: false)
        let binary = kit.appending(path: "Vendor.xcframework/sim/Vendor.framework/Vendor")
        func makeLibrary(returning answer: Int) throws {
            try Data("int vendorAnswer(void) { return \(answer); }".utf8).write(to: root.appending(path: "code.c"))
            try runner.run(
                "/usr/bin/xcrun",
                [
                    "--sdk", "iphonesimulator", "clang", "-target", SDK.iphonesimulator.triple("16.0"), "-c", "code.c",
                    "-o", "code.o",
                ])
            try runner.run("/usr/bin/xcrun", ["libtool", "-static", "code.o", "-o", binary.path])
        }
        try makeLibrary(returning: 42)
        try mkdir(kit.appending(path: "Sources/Adapter/include"))
        try Data("int packageAnswer(void);".utf8).write(to: kit.appending(path: "Sources/Adapter/include/Adapter.h"))
        try Data("#include <Vendor/Vendor.h>\nint packageAnswer(void) { return vendorAnswer(); }".utf8)
            .write(to: kit.appending(path: "Sources/Adapter/Adapter.c"))
        try Data(
            """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "Kit", products: [.library(name:"Adapter",targets:["Adapter"])], targets: [
                .binaryTarget(name:"Vendor", path:"Vendor.xcframework"),
                .target(name:"Adapter",dependencies:[.target(name:"Vendor")])
            ])
            """.utf8
        ).write(to: kit.appending(path: "Package.swift"))
        try Data("import Adapter\nprint(packageAnswer())".utf8).write(to: root.appending(path: "main.swift"))
        let project = root.appending(path: "Example.xcodeproj")
        try mkdir(project)
        try Data(
            """
            {"configurations":["Debug"], "packages":[{"kind":"local","path":"Kit"}],
             "files":[{"path":"main.swift","target-membership":["Example/compile-sources"]}],
             "targets":[{"name":"Example","product-type":"application","product":"Products/Example.app",
                "package-product-members":[{"product-name":"Adapter"}],
                "build-phases":["compile-sources","frameworks","resources"]}],
             "build-settings":{"SDKROOT":"iphoneos","PRODUCT_BUNDLE_IDENTIFIER":"org.example.Test",
                "IPHONEOS_DEPLOYMENT_TARGET":"16.0","SWIFT_VERSION":"6"}}
            """.utf8
        ).write(to: project.appending(path: "project.xcproj"))
        let args = ["--project", project.path, "--sdk", "iphonesimulator", "--target", "Example"]
        let report = try WorkspacePreflight.inspect(Options(["inspect", "--preflight", "--evaluate-packages"] + args))
        XCTAssertTrue(report.ready, report.review)
        let request = try Options(
            ["build"] + args + [
                "--state-dir", root.appending(path: "state").path, "--build-dir", root.appending(path: "out").path,
            ])
        let app = try await build(request)
        let embedded = app.appending(path: "Frameworks/Vendor.framework")
        let image = embedded.appending(path: "Vendor")
        XCTAssertTrue(try BinarySlice.isDynamic(image))
        XCTAssertFalse(try BinarySlice.isDynamic(binary))
        XCTAssertFalse(FileManager.default.fileExists(atPath: embedded.appending(path: "Headers").path))
        let symbols = try runner.execute("/usr/bin/nm", ["-gU", app.appending(path: "Example").path], capture: true)
        XCTAssertTrue(symbols.contains("_vendorAnswer"))
        let source = binary.deletingLastPathComponent().appending(path: "PrivacyInfo.xcprivacy")
        let installed = embedded.appending(path: source.lastPathComponent)
        let before = try Data(contentsOf: installed)
        XCTAssertEqual(try Data(contentsOf: source), before)
        try plist(["NSPrivacyTracking": true], at: source)
        _ = try await build(request)
        XCTAssertNotEqual(try Data(contentsOf: installed), before)
        XCTAssertEqual(try Data(contentsOf: source), try Data(contentsOf: installed))
        let executable = app.appending(path: "Example")
        let first = try Data(contentsOf: executable)
        try makeLibrary(returning: 43)
        _ = try await build(request)
        XCTAssertNotEqual(try Data(contentsOf: executable), first)
        XCTAssertEqual(try Data(contentsOf: source), try Data(contentsOf: installed))
        try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        try Data().write(to: binary.deletingLastPathComponent().appending(path: "Ignored.dat"))
        XCTAssertFalse(
            try WorkspacePreflight.inspect(Options(["inspect", "--preflight", "--evaluate-packages"] + args)).ready)
    }
}
