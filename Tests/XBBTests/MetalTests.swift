import Foundation
import Metal
import XCTest

@testable import XBB

final class MetalTests: XCTestCase {
    func testProjectRoutesExplicitAndSynchronizedShadersToResources() throws {
        try withFixture { root in
            let project = root.appending(path: "Sample.xcodeproj", directoryHint: .isDirectory)
            try write(
                """
                {
                    rootObject = p;
                    objects = {
                        p = { isa = PBXProject; mainGroup = g; targets = (app); buildConfigurationList = list; };
                        g = { isa = PBXGroup; children = (main, shader, synced); };
                        list = { isa = XCConfigurationList; buildConfigurations = (debug); };
                        debug = { isa = XCBuildConfiguration; name = Debug; buildSettings = {}; };
                        app = { isa = PBXNativeTarget; name = Sample; productType = "com.apple.product-type.application";
                                buildConfigurationList = list; buildPhases = (sources); fileSystemSynchronizedGroups = (synced); };
                        sources = { isa = PBXSourcesBuildPhase; files = (mainBuild, shaderBuild); };
                        main = { isa = PBXFileReference; path = Main.swift; };
                        shader = { isa = PBXFileReference; path = Explicit.metal; lastKnownFileType = sourcecode.metal; };
                        mainBuild = { isa = PBXBuildFile; fileRef = main; };
                        shaderBuild = { isa = PBXBuildFile; fileRef = shader; };
                        synced = { isa = PBXFileSystemSynchronizedRootGroup; path = Synced; exceptions = (excluded); };
                        excluded = { isa = PBXFileSystemSynchronizedBuildFileExceptionSet; target = app;
                                     membershipExceptions = (Excluded.metal); };
                    };
                }
                """, to: project.appending(path: "project.pbxproj"))
            try write("", to: root.appending(path: "Synced/Shaders/Inferred.METAL"))
            try write("", to: root.appending(path: "Synced/Excluded.metal"))
            try write("", to: root.appending(path: "Synced/Shaders/Constants.h"))
            let app = try XCTUnwrap(Project.load(project, target: nil, configuration: "Debug", sdk: "macosx").last)
            XCTAssertEqual(app.sources.map(\.path), [root.appending(path: "Main.swift").path])
            XCTAssertEqual(
                app.resources.map(\.path),
                [
                    root.appending(path: "Explicit.metal").path,
                    root.appending(path: "Synced/Shaders/Inferred.METAL").path,
                ])
        }
    }

    func testBuildsLoadableMacLibrary() throws {
        try checkLibrary(sdk: "macosx", minimumOS: "14.0")
    }

    func testBuildsSimulatorLibrary() throws {
        try checkLibrary(sdk: "iphonesimulator", minimumOS: "17.0")
    }

    private func checkLibrary(sdk: String, minimumOS: String) throws {
        try withFixture { root in
            let runner = Runner(directory: root, verbose: false)
            for tool in ["metal", "metallib"] {
                guard (try? runner.execute("/usr/bin/xcrun", ["--sdk", sdk, tool, "--version"], capture: true)) != nil
                else {
                    throw XCTSkip("\(tool) is unavailable for \(sdk)")
                }
            }
            let headerDirectory = root.appending(path: "Shared Headers")
            try write("#define OFFSET 7", to: headerDirectory.appending(path: "Constants.h"))
            let names = ["writeFirst", "writeSecond"]
            let sources = try names.map { name in
                let source = root.appending(path: "\(name)/Compute.METAL")
                try write(
                    """
                    #include <metal_stdlib>
                    #include <Constants.h>
                    kernel void \(name)(device int *output [[buffer(0)]]) { *output = OFFSET + ADJUSTMENT + EXTRA; }
                    """, to: source)
                return source
            }
            func metal(_ adjustment: Int) -> XBB.Metal {
                XBB.Metal(
                    sources: sources, sdk: sdk, minimumOS: minimumOS,
                    settings: [
                        "MTL_HEADER_SEARCH_PATHS": "\"\(headerDirectory.path)\"",
                        "MTL_PREPROCESSOR_DEFINITIONS": "ADJUSTMENT=\(adjustment)",
                        "MTL_COMPILER_FLAGS": "-DEXTRA=1",
                        "MTL_LANGUAGE_REVISION": "Metal31",
                    ], identity: "tools", root: root, work: root.appending(path: "work"))
            }
            var commands = 0
            func build(_ metal: XBB.Metal) throws -> Int {
                commands = 0
                try metal.build {
                    commands += 1
                    try runner.run($0, $1)
                }
                return commands
            }
            let destination = metal(4).library
            XCTAssertThrowsError(try metal(4).signature())
            XCTAssertEqual(try build(metal(4)), 3)
            let first = try metal(4).signature()
            XCTAssertEqual(try build(metal(4)), 0)
            // A header is not an input of the target. Only the compiler knows that the shaders read it.
            try write("#define OFFSET 8", to: headerDirectory.appending(path: "Constants.h"))
            XCTAssertNotEqual(try metal(4).signature(), first)
            XCTAssertEqual(try build(metal(4)), 3)
            XCTAssertEqual(try build(metal(5)), 3)
            try Data().write(to: destination)
            XCTAssertEqual(try build(metal(5)), 3)
            XCTAssertThrowsError(
                try metal(6).build { tool, arguments in
                    try runner.run(tool, arguments)
                    try self.write("#define OFFSET 9", to: headerDirectory.appending(path: "Constants.h"))
                }
            ) { XCTAssertEqual("\($0)", "Constants.h changed while building shaders") }
            XCTAssertEqual(try build(metal(6)), 3)
            try runner.run("/usr/bin/xcrun", ["--sdk", sdk, "metallib", "--app-store-validate", destination.path])
            let bytes = try Data(contentsOf: destination)
            XCTAssertEqual(bytes.prefix(4), Data("MTLB".utf8))
            for name in names { XCTAssertNotNil(bytes.range(of: Data(name.utf8))) }
            if sdk == "macosx", let device = MTLCreateSystemDefaultDevice() {
                let library = try device.makeLibrary(URL: destination)
                XCTAssertEqual(Set(library.functionNames), Set(names))
            }
        }
    }

    private func withFixture(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "XBB Metal \(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func write(_ contents: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }
}
