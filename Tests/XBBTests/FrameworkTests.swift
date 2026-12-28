import Foundation
import XCTest

@testable import XBB

final class FrameworkTests: XCTestCase {
    func testLinkerInputsDistinguishLoadedFrameworksFromSearchMisses() {
        let output = URL(fileURLWithPath: "/Build/App")
        let version = "\0@(#)PROGRAM:ld PROJECT:ld-27200\n\0"
        let input = "\u{10}/Build/Imports/Kit.framework/Kit\0"
        let missing = "\u{11}/Build/Unused.framework/Unused\0"
        let end = "\u{40}/Build/App\0"
        func read(_ bytes: String) -> Set<String>? {
            Compiler.loadedFrameworks(Data(bytes.utf8), output: output)
        }
        XCTAssertEqual(read(version + input + missing + end), ["kit.framework"])
        XCTAssertEqual(read(version + "\u{10}/Build/main.o\0" + end), [])
        for malformed in [
            "", version, input + end, version + missing + end, version + input, version + input + "@wrong\0",
            version + input + "\u{12}/path\0" + end, version + input + end + "extra", version + input + end + end,
            version + input + "\u{11}relative\0" + end, version + input + "\0" + end,
        ] {
            XCTAssertNil(read(malformed))
        }
    }

    func testModuleHeadersWithEqualTimestampsCannotReuseAStaleClangModule() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "XBB pcm \(UUID())")
        defer { try? files.removeItem(at: root) }
        try mkdir(root)
        let header = root.appending(path: "Time.h")
        let staged = root.appending(path: "Time.next")
        let client = root.appending(path: "client.m")
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        let runner = Runner(directory: root, verbose: false)
        try Data("module Stamp { header \"Time.h\" }".utf8).write(to: root.appending(path: "module.modulemap"))
        for (i, value) in [1, 2, 2, 3, 1].enumerated() {
            try Data("#define VALUE \(value)\n".utf8).write(to: staged)
            try files.setAttributes([.modificationDate: time], ofItemAtPath: staged.path)
            try Header.distinguish(staged, from: header)
            if i > 0 { try files.removeItem(at: header) }
            try files.moveItem(at: staged, to: header)
            let stamp = try files.attributesOfItem(atPath: header.path)[.modificationDate] as? Date
            XCTAssertEqual(stamp, time.addingTimeInterval([0, 1, 1, 2, 3][i]))
            if i == 3 { continue }  // The client skips an intermediate revision.
            try Data("@import Stamp;\n_Static_assert(VALUE == \(value), \"stale module\");\n".utf8).write(to: client)
            try runner.run(
                "/usr/bin/xcrun",
                [
                    "clang", "-fsyntax-only", "-fmodules", "-fmodules-validate-input-files-content",
                    "-fmodules-cache-path=" + root.appending(path: "cache").path, "-I", root.path, client.path,
                ])
        }
    }

    func testAppleVersionSymbolsValidateInputAndSeparateNumericAndDisplayVersions() throws {
        var settings = [
            "VERSIONING_SYSTEM": "apple-generic", "CURRENT_PROJECT_VERSION": "03.040.005",
            "VERSION_INFO_PREFIX": "Pre_", "VERSION_INFO_SUFFIX": "_End",
            "PROJECT_NAME": "Example\"Project",
        ]
        let data = try XCTUnwrap(VersionInfo.source(product: "Name With Spaces", settings: settings))
        let generated = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(generated.contains("Pre_Name_With_SpacesVersionNumber_End"))
        XCTAssertTrue(generated.contains("= 03.40;"))
        XCTAssertFalse(generated.contains("Example\"Project"))
        settings["VERSION_INFO_PREFIX"] = "bad; injected"
        XCTAssertThrowsError(try VersionInfo.source(product: "Example", settings: settings))
        XCTAssertNil(try VersionInfo.source(product: "Example", settings: [:]))
    }

    func testWideSearchPathExposesOnlyCurrentImportsAndRepairsChangedLinks() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "XBB imports \(UUID())")
        defer { try? files.removeItem(at: root) }
        let imports = (0..<10).map { root.appending(path: "\($0)/Kit\($0).framework") }
        for kit in imports { try mkdir(kit) }
        let args = try Compiler.frameworkSearchPaths(imports, in: root)
        XCTAssertEqual(args.count, 2)
        XCTAssertEqual(args.first, "-F")
        let directory = URL(fileURLWithPath: try XCTUnwrap(args.last))
        let first = directory.appending(path: imports[0].lastPathComponent)
        try files.removeItem(at: first)
        try files.createSymbolicLink(at: first, withDestinationURL: imports[1])
        XCTAssertEqual(try Compiler.frameworkSearchPaths(imports, in: root), args)
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: first.path), imports[0].path)
        XCTAssertEqual(try Compiler.frameworkSearchPaths(Array(imports.dropFirst()), in: root), args)
        XCTAssertFalse(files.fileExists(atPath: first.path))
        XCTAssertTrue(files.fileExists(atPath: imports[0].path))
        XCTAssertThrowsError(try Compiler.frameworkSearchPaths(imports + [imports[0]], in: root))
    }

    @MainActor func testSignedFrameworkCanBeImportedAndLinkedAfterAnEdit() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "XBB framework \(UUID())")
        defer { try? files.removeItem(at: root) }
        let project = root.appending(path: "Kit.xcodeproj")
        try mkdir(project)
        try Data(Self.project.utf8).write(to: project.appending(path: "project.pbxproj"))
        let runner = Runner(directory: root, verbose: false)
        let sdk = SDK.iphonesimulator
        let sdkPath = try runner.execute("/usr/bin/xcrun", ["--sdk", sdk.rawValue, "--show-sdk-path"], capture: true)
        let consumer = root.appending(path: "client.swift")
        let client = root.appending(path: "client")
        let source = root.appending(path: "API.swift")
        let library = "@rpath/SampleKit.framework/SampleKit"

        for mode in ["incremental", "whole"] {
            let out = root.appending(path: mode)
            var options = try Options([
                "build", "--project", project.path, "--target", "SampleKit", "--build-dir", out.path,
                "--sdk", sdk.rawValue, "--mode", mode,
            ])
            for (method, reason) in [("first", "fresh"), ("first", "unchanged"), ("other", "source-edit")] {
                try Data(
                    """
                    import Foundation
                    @objc public final class SampleBox: NSObject { @objc public func \(method)() -> Int { 42 } }
                    public func \(method)() -> Int { 42 }
                    """.utf8
                ).write(to: source)
                let trace = BuildTrace(["SampleKit"])
                options.trace = trace
                let kit = try await build(options)
                XCTAssertEqual(trace.snapshot().1.map(\.reason), [reason], mode)
                XCTAssertEqual(kit.lastPathComponent, "SampleKit.framework")
                try runner.run("/usr/bin/codesign", ["--verify", "--strict", kit.path])
                let info =
                    try PropertyListSerialization.propertyList(
                        from: Data(contentsOf: kit.appending(path: "Info.plist")), format: nil) as? [String: Any]
                XCTAssertEqual(info?["CFBundlePackageType"] as? String, "FMWK")
                XCTAssertNil(info?["LSRequiresIPhoneOS"])
                let sidecars = kit.appending(path: "Modules/SampleKit.swiftmodule")
                for file in [sdk.triple("") + ".abi.json", "Project/" + sdk.triple("") + ".swiftsourceinfo"] {
                    XCTAssertTrue(files.fileExists(atPath: sidecars.appending(path: file).path))
                }
                if reason == "unchanged" { continue }
                let binary = kit.appending(path: "SampleKit")
                let symbols = try runner.execute("/usr/bin/nm", ["-gjU", binary.path], capture: true)
                XCTAssertTrue(symbols.contains("_SampleKitVersionNumber"))
                XCTAssertTrue(symbols.contains("_SampleKitVersionString"))
                XCTAssertNotNil(
                    try Data(contentsOf: binary).range(of: Data("@(#)PROGRAM:SampleKit  PROJECT:Kit-2.15.7\n".utf8)))
                let objc = root.appending(path: "client.m")
                let header = kit.appending(path: "Headers/SampleKit-Swift.h")
                XCTAssertTrue(try String(contentsOf: header, encoding: .utf8).contains(method))
                try Data("@import SampleKit;\nint test(SampleBox *box) { return (int)[box \(method)]; }\n".utf8)
                    .write(to: objc)
                try runner.run(
                    "/usr/bin/xcrun",
                    [
                        "clang", "-fsyntax-only", "-Werror", "-fmodules", "-isysroot", sdkPath, "-target",
                        sdk.triple("16.0"),
                        "-F", out.path, objc.path,
                    ])
                let imports = try runner.execute(
                    "/usr/bin/xcrun", ["otool", "-L", kit.appending(path: "SampleKit").path], capture: true)
                XCTAssertTrue(imports.contains("/Security.framework/Security"), imports)
                XCTAssertTrue(imports.contains("/usr/lib/libz."), imports)
                // The client receives only the final product search path, never the compiler's intermediate module.
                try Data("import SampleKit\nprint(\(method)())".utf8).write(to: consumer)
                try runner.run(
                    "/usr/bin/xcrun",
                    [
                        "swiftc", "-sdk", sdkPath, "-target", sdk.triple("16.0"),
                        "-Xclang-linker", "-isysroot", "-Xclang-linker", sdkPath,
                        "-F", out.path, "-framework", "SampleKit", consumer.path, "-o", client.path,
                    ])
                let linked = try runner.execute("/usr/bin/xcrun", ["otool", "-L", client.path], capture: true)
                XCTAssertTrue(linked.contains(library), linked)
            }
        }
    }

    @MainActor func testStaticFrameworkExportsAUsableArchiveAndSwiftModule() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "XBB static \(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appending(path: "Kit.xcodeproj")
        try mkdir(project)
        let text = Self.project.replacingOccurrences(of: "mh_dylib", with: "staticlib")
        try Data(text.utf8).write(to: project.appending(path: "project.pbxproj"))
        let runner = Runner(directory: root, verbose: false)
        let sdk = SDK.iphonesimulator
        let path = try runner.execute("/usr/bin/xcrun", ["--sdk", sdk.rawValue, "--show-sdk-path"], capture: true)
        let client = root.appending(path: "main.swift")
        try Data("import SampleKit\nprint(message())\n".utf8).write(to: client)
        let output = root.appending(path: "products")
        for mode in ["whole", "incremental"] {
            let options = try Options([
                "build", "--project", project.path, "--target", "SampleKit", "--build-dir", output.path,
                "--sdk", sdk.rawValue, "--mode", mode,
            ])
            for marker in ["original", "modified"] {
                try Data("public func message() -> String { \"static-kit-\(marker)\" }\n".utf8)
                    .write(to: root.appending(path: "API.swift"))
                let kit = try await build(options)
                let binary = kit.appending(path: "SampleKit")
                XCTAssertFalse(try BinarySlice.isDynamic(binary))
                XCTAssertTrue(
                    FileManager.default.fileExists(atPath: kit.appending(path: "Headers/SampleKit-Swift.h").path))
                let image = root.appending(path: "client")
                try runner.run(
                    "/usr/bin/xcrun",
                    [
                        "swiftc", "-sdk", path, "-target", sdk.triple("16.0"),
                        "-Xclang-linker", "-isysroot", "-Xclang-linker", path,
                        "-F", output.path, "-framework", "SampleKit", client.path, "-o", image.path,
                    ])
                let linked = try runner.execute("/usr/bin/otool", ["-L", image.path], capture: true)
                XCTAssertFalse(linked.contains("SampleKit.framework"))
                XCTAssertNotNil(try Data(contentsOf: image).range(of: Data("static-kit-\(marker)".utf8)))
            }
        }
    }

    func testFrameworkRejectsUnknownLinkageAndInvalidDistributionValues() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "XBB validation \(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appending(path: "Kit.xcodeproj")
        try mkdir(project)
        for (text, message) in [
            (Self.project.replacingOccurrences(of: "mh_dylib", with: "mh_bundle"), "MACH_O_TYPE"),
            (
                Self.project.replacingOccurrences(
                    of: "MACH_O_TYPE = mh_dylib", with: "BUILD_LIBRARY_FOR_DISTRIBUTION = INVALID"),
                "BUILD_LIBRARY_FOR_DISTRIBUTION"
            ),
        ] {
            try Data(text.utf8).write(to: project.appending(path: "project.pbxproj"))
            XCTAssertThrowsError(
                try Project.load(project, target: "SampleKit", configuration: "Debug", sdk: "iphonesimulator")
            ) { error in
                XCTAssertTrue(String(describing: error).contains(message), "\(error)")
            }
        }
    }

    static let project = """
        {rootObject = p; objects = {
            p = {isa = PBXProject; mainGroup = g; targets = (kit); buildConfigurationList = defaults; };
            g = {isa = PBXGroup; children = (source); };
            defaults = {isa = XCConfigurationList; buildConfigurations = (empty); };
            empty = {isa = XCBuildConfiguration; name = Debug; };
            list = {isa = XCConfigurationList; buildConfigurations = (conf); };
            conf = {isa = XCBuildConfiguration; name = Debug; buildSettings = {
                PRODUCT_BUNDLE_IDENTIFIER = org.example.SampleKit; IPHONEOS_DEPLOYMENT_TARGET = 16.0;
                SWIFT_INSTALL_OBJC_HEADER = YES; DEFINES_MODULE = YES;
                VERSIONING_SYSTEM = "apple-generic"; CURRENT_PROJECT_VERSION = "2.15.7";
                MACH_O_TYPE = mh_dylib; DYLIB_CURRENT_VERSION = 2; DYLIB_COMPATIBILITY_VERSION = 1;
                OTHER_LDFLAGS = ("$(inherited)", "-L$(DT_TOOLCHAIN_DIR)/usr/lib/swift/$(PLATFORM_NAME)");
            }; };
            kit = {isa = PBXNativeTarget; name = SampleKit; productType = "com.apple.product-type.framework";
                   buildConfigurationList = list; buildPhases = (sources, links); };
            sources = {isa = PBXSourcesBuildPhase; files = (x); };
            links = {isa = PBXFrameworksBuildPhase; files = (securityBuild, zlibBuild); };
            securityBuild = {isa = PBXBuildFile; fileRef = security; };
            security = {isa = PBXFileReference; sourceTree = DEVELOPER_DIR;
                        path = Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk/System/Library/Frameworks/Security.framework; };
            zlibBuild = {isa = PBXBuildFile; fileRef = zlib; };
            zlib = {isa = PBXFileReference; sourceTree = SDKROOT; path = usr/lib/libz.tbd; };
            x = {isa = PBXBuildFile; fileRef = source; };
            source = {isa = PBXFileReference; path = API.swift; };
        }; }
        """
}
