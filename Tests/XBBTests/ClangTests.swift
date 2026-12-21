import Foundation
import XCTest

@testable import XBB

final class ClangTests: XCTestCase {
    @MainActor func testParallelClangHonorsJobLimitAndRebuildsHeaderConsumers() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "C workers \(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try mkdir(root)
        let runner = Runner(directory: root, verbose: false)
        let driver = try runner.execute("/usr/bin/xcrun", ["--find", "swiftc"], capture: true)
        let tools = try Toolchain(
            .macosx, bin: URL(fileURLWithPath: driver).deletingLastPathComponent(), runner: runner)
        let prefix = root.appending(path: "Prefix.h")
        let group = root.appending(path: "Group.h")
        let sources = (0..<12).map { root.appending(path: "Part \($0).c") }
        for (i, source) in sources.enumerated() {
            let include = i < 3 ? "#include \"Group.h\"\n" : ""
            let value = i < 3 ? "GROUP" : "0"
            try Data("\(include)int part\(i)(void) { return OFFSET + \(value); }\n".utf8).write(to: source)
        }
        let main = root.appending(path: "main.c")
        let declarations = sources.indices.map { "int part\($0)(void);" }.joined()
        let sum = sources.indices.map { "part\($0)()" }.joined(separator: " + ")
        try Data("#include <stdio.h>\n\(declarations)\nint main(void) { printf(\"%d\", \(sum)); }\n".utf8).write(
            to: main)
        let settings = ["GCC_PREFIX_HEADER": prefix.path, "CLANG_ENABLE_MODULES": "NO"]
        let target = BuildTarget(
            name: "Parts", settings: settings, sources: sources + [main], resources: [],
            frameworks: [], headers: [try Header(group, attributes: [])], dependencies: [],
            packages: [], isApp: true)
        let options = try Options(["build", "--project", root.appending(path: "App.xcodeproj").path, "--jobs", "3"])
        for (offset, value, count) in [(1, 1, 13), (1, 1, 0), (1, 2, 3), (2, 2, 13)] {
            try Data("#define OFFSET \(offset)\n".utf8).write(to: prefix)
            try Data("#define GROUP \(value)\n".utf8).write(to: group)
            var instrumented = runner
            let trace = BuildTrace(["Parts"])
            instrumented.trace = trace
            let compiler = Compiler(
                target: target, settings: settings, options: options, tools: tools,
                runner: instrumented, work: root, triple: SDK.macosx.triple("14.0"), libraries: [])
            let result = try await compiler.compile(generated: [])
            XCTAssertEqual(try runner.execute(result.binary.path, [], capture: true), String(12 * offset + 3 * value))
            let events = trace.snapshot().0.filter { $0.tool == "clang" }
            XCTAssertEqual(events.count, count == 0 ? 0 : count + 1)  // Includes the final link.
            for event in events {
                let active = events.filter { $0.startMs <= event.startMs && $0.startMs + $0.elapsedMs > event.startMs }
                XCTAssertLessThanOrEqual(active.count, 3)
            }
        }
    }

    func testClangMakefileQuotingAndMalformedInputs() throws {
        let base = URL(fileURLWithPath: "/folder", isDirectory: true)
        let rule = "xbb: file.c \\\n Path\\ With\\ Spaces.h name\\#2.h Cash$$.h\n"
        XCTAssertEqual(
            try Compiler.dependencies(rule, relativeTo: base).map(\.path),
            ["/folder/file.c", "/folder/Path With Spaces.h", "/folder/name#2.h", "/folder/Cash$.h"])
        for invalid in ["", "other: file.c", "xbb: \n"] {
            XCTAssertThrowsError(try Compiler.dependencies(invalid, relativeTo: base))
        }
        XCTAssertThrowsError(try Header(base.appending(path: "Name.h"), attributes: ["Private", "Public"]))
    }

    @MainActor func testStaticCModuleFromSynchronizedFolder() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "C Library \(UUID())")
        defer { try? files.removeItem(at: root) }
        let project = root.appending(path: "Fixture.xcodeproj")
        try mkdir(project)
        try mkdir(root.appending(path: "Kit"))
        func write(_ path: String, _ content: String) throws {
            try Data(content.utf8).write(to: root.appending(path: path))
        }
        try write(
            "Fixture.xcodeproj/project.pbxproj",
            """
            {rootObject = p; objects = {
                p = {isa = PBXProject; mainGroup = g; targets = (app,kit); buildConfigurationList = defaults; };
                g = {isa = PBXGroup; children = (entry,folder); };
                defaults = {isa = XCConfigurationList; buildConfigurations = (conf); };
                conf = {isa = XCBuildConfiguration; name = Debug; buildSettings = {
                    PRODUCT_BUNDLE_IDENTIFIER = org.example.Headers; MACOSX_DEPLOYMENT_TARGET = 14.0;
                }; };
                kitList = {isa = XCConfigurationList; buildConfigurations = (k); };
                k = {isa = XCBuildConfiguration; name = Debug; buildSettings = {
                    MODULEMAP_FILE = "$(SRCROOT)/Custom.modulemap"; DEFINES_MODULE = YES;
                }; };
                app = {isa = PBXNativeTarget; name = Example; productType = "com.apple.product-type.application";
                       buildConfigurationList = defaults; buildPhases = (sources); dependencies = (dep); };
                sources = {isa = PBXSourcesBuildPhase; files = (s); };
                s = {isa = PBXBuildFile; fileRef = entry; };
                entry = {isa = PBXFileReference; path = main.swift; };
                dep = {isa = PBXTargetDependency; target = kit; };
                kit = {isa = PBXNativeTarget; name = Kit; productType = "com.apple.product-type.library.static";
                       buildConfigurationList = kitList; fileSystemSynchronizedGroups = (folder); };
                folder = {isa = PBXFileSystemSynchronizedRootGroup; path = Kit; exceptions = (attributes); };
                attributes = {isa = PBXFileSystemSynchronizedBuildFileExceptionSet; target = kit;
                    publicHeaders = (Data.h); privateHeaders = (Hidden.h);
                    platformFiltersByRelativePath = { "Device.c" = (ios); };
                    additionalCompilerFlagsByRelativePath = { "Data.c" = "-DVALUE=42"; }; };
            }; }
            """)
        try write("Custom.modulemap", "module Kit { header \"Data.h\" export * }\n")
        try write("Kit/Hidden.h", "#define INTERNAL 1\n")
        try write("Kit/Data.h", "int result(void);\n")
        try write("Kit/Data.c", "#include \"Hidden.h\"\nint result(void) { return VALUE + INTERNAL; }")
        try write("Kit/Device.c", "#error should be excluded for macOS")
        try write("main.swift", "import Kit\nprint(result())")
        var options = try Options(["build", "--project", project.path, "--no-profile"])
        let runner = Runner(directory: root, verbose: false)
        for (value, reason) in [(1, "fresh"), (1, "unchanged"), (3, "plan-change")] {
            try write("Kit/Hidden.h", "#define INTERNAL \(value)\n")
            let trace = BuildTrace(["Kit", "Example"])
            options.trace = trace
            let app = try await build(options)
            let result = try runner.execute(app.appending(path: "Contents/MacOS/Example").path, [], capture: true)
            XCTAssertEqual(result, String(42 + value))
            XCTAssertEqual(trace.snapshot().1.first?.reason, reason)
        }
    }
}
