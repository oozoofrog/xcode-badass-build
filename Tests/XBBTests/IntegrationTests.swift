import Foundation
import XCTest

@testable import XBB

final class IntegrationTests: XCTestCase {
    @MainActor func testLocalPackageTransitiveEditAndClangHeader() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("XBB integration \(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        func write(_ path: String, _ text: String) throws {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        try write(
            "Example.xcodeproj/project.pbxproj",
            """
            {rootObject = p; objects = {
                p = {isa = PBXProject; mainGroup = g; targets = (app); buildConfigurationList = list; packageReferences = (local); };
                g = {isa = PBXGroup; children = (entry, helper); };
                list = {isa = XCConfigurationList; buildConfigurations = (conf); };
                conf = {isa = XCBuildConfiguration; name = Debug; buildSettings = {
                    PRODUCT_BUNDLE_IDENTIFIER = org.example.Integration; MACOSX_DEPLOYMENT_TARGET = 14.0;
                    SWIFT_OBJC_BRIDGING_HEADER = Bridge.h; SWIFT_VERSION = 6.0;
                }; };
                app = {isa = PBXNativeTarget; name = Example; productType = "com.apple.product-type.application";
                       buildConfigurationList = list; buildPhases = (sources, links); packageProductDependencies = (pkg); };
                sources = {isa = PBXSourcesBuildPhase; files = (s,c); };
                links = {isa = PBXFrameworksBuildPhase; files = (lib); };
                entry = {isa = PBXFileReference; path = main.swift; };
                helper = {isa = PBXFileReference; path = Helper.c; };
                s = {isa = PBXBuildFile; fileRef = entry; };
                c = {isa = PBXBuildFile; fileRef = helper; };
                lib = {isa = PBXBuildFile; productRef = pkg; };
                local = {isa = XCLocalSwiftPackageReference; relativePath = Math; };
                pkg = {isa = XCSwiftPackageProductDependency; productName = Arithmetic; package = local; };
            }; }
            """)
        try write(
            "Math/Package.swift",
            """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "Math", products: [.library(name:"Arithmetic",targets:["Display"])],
                targets: [.target(name:"Model"),.target(name:"Display", dependencies:["Model"], swiftSettings:[.define("SELECTED")])])
            """)
        try write("Math/Sources/Model/Model.swift", "package func number() -> Int { 21 }")
        try write(
            "Math/Sources/Display/Display.swift",
            "import Model\n#if SELECTED\npublic func result() -> Int { number() * 2 }\n#endif")
        try write("main.swift", "import Display\nprint(result() + Int(offset()))")
        try write("Bridge.h", "int offset(void);\n#define OFFSET 1")
        try write("Helper.c", "#include \"Bridge.h\"\nint offset(void) { return OFFSET; }")
        var options = try Options(["build", "--project", root.appendingPathComponent("Example.xcodeproj").path])
        let runner = Runner(directory: root, verbose: false)
        func run(_ expected: String) async throws -> String {
            let trace = BuildTrace(["Model", "Display", "Example"])
            options.trace = trace
            let app = try await build(options)
            let event = try XCTUnwrap(trace.snapshot().1.last)
            XCTAssertEqual(event.reason, expected)
            XCTAssertEqual(event.rewrittenObjects.isEmpty, expected == "relink")
            try runner.run("/usr/bin/codesign", ["--verify", "--strict", app.path])
            return try runner.execute(app.appendingPathComponent("Contents/MacOS/Example").path, [], capture: true)
        }
        let value43 = try await run("fresh")
        XCTAssertEqual(value43, "43")
        try write("Math/Sources/Model/Model.swift", "package func number() -> Int { 25 }")
        let value51 = try await run("relink")
        XCTAssertEqual(value51, "51")
        try write("Helper.c", "#include \"Bridge.h\"\nint offset(void) { return 2 * OFFSET; }")
        let value52 = try await run("relink")
        XCTAssertEqual(value52, "52")
        try write("Bridge.h", "int offset(void);\n#define OFFSET 5")
        let value60 = try await run("plan-change")
        XCTAssertEqual(value60, "60")
    }
}
