import Foundation
import XCTest

@testable import XBB

final class ClangTests: XCTestCase {
    @MainActor func testBuildsStaticLibraryWithAnExistingSourceModuleMap() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let headers = root.appending(path: "include")
        let file = headers.appending(path: "Value.h")
        let source = root.appending(path: "Value.c")
        try mkdir(headers)
        try Data("module Value { header \"Value.h\" export * }\n".utf8).write(
            to: headers.appending(path: "module.modulemap"))
        try Data("int value(void);\n".utf8).write(to: file)
        try Data("#include \"Value.h\"\nint value(void) { return 42; }\n".utf8).write(to: source)
        let runner = Runner(directory: root, verbose: false)
        let driver = try runner.execute("/usr/bin/xcrun", ["--find", "swiftc"], capture: true)
        let tools = try Toolchain(
            .macosx, bin: URL(fileURLWithPath: driver).deletingLastPathComponent(), runner: runner)
        let settings = ["CLANG_ENABLE_MODULES": "YES", "DEFINES_MODULE": "YES", "PRODUCT_NAME": "Value"]
        let target = BuildTarget(
            name: "Value", settings: settings, sources: [source], resources: [], frameworks: [],
            headers: [try Header(file, attributes: ["Public"])], dependencies: [], packages: [], isApp: false)
        let options = try Options(["build", "--project", root.appending(path: "Value.xcodeproj").path])
        let compiler = Compiler(
            target: target, settings: settings, options: options, tools: tools, runner: runner,
            work: root.appending(path: "work"), triple: SDK.macosx.triple("14.0"), libraries: [])
        let result = try await compiler.compile(generated: [])
        let archive = try Data(contentsOf: result.binary)
        XCTAssertTrue(archive.starts(with: Data("!<arch>\n".utf8)))
        // Check the object as well as the symbol table. Each ar header is 60 bytes.
        var offset = 8
        for _ in 0..<2 {
            let header = archive.dropFirst(offset).prefix(60)
            let date = String(decoding: header.dropFirst(16).prefix(12), as: UTF8.self)
            XCTAssertEqual(date.trimmingCharacters(in: .whitespaces), "0")
            let size = String(decoding: header.dropFirst(48).prefix(10), as: UTF8.self)
            let count = try XCTUnwrap(Int(size.trimmingCharacters(in: .whitespaces)))
            offset += 60 + count + count % 2
        }
        XCTAssertEqual(offset, archive.count)
        let exported = try XCTUnwrap(result.headers)
        XCTAssertEqual(try Data(contentsOf: exported.appending(path: "Value.h")), try Data(contentsOf: file))
    }

    @MainActor func testExplicitMapsTrackNestedHeadersAcrossSameSizeEditsWithPreservedTimes() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "XBB module maps \(UUID())")
        defer { try? files.removeItem(at: root) }
        let kit = root.appending(path: "External API", directoryHint: .isDirectory)
        try mkdir(kit)
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        func write(_ path: String, _ text: String) throws {
            let url = kit.appending(path: path)
            try Data(text.utf8).write(to: url)
            try files.setAttributes([.modificationDate: time], ofItemAtPath: url.path)
        }
        try write("User.modulemap", "module ExternalValue { header \"Value.h\" export * }\n")
        let map = "-fmodule-map-file=\"\(kit.path)/User.modulemap\""
        let runner = Runner(directory: root, verbose: false)
        let driver = try runner.execute("/usr/bin/xcrun", ["--find", "swiftc"], capture: true)
        let tools = try Toolchain(
            .macosx, bin: URL(fileURLWithPath: driver).deletingLastPathComponent(), runner: runner)
        let options = try Options(["build", "--project", root.appending(path: "Client.xcodeproj").path])
        for (ext, code) in [
            ("swift", "import ExternalValue\nprint(externalValue())\n"),
            ("m", "@import ExternalValue;\n#include <stdio.h>\nint main(void) { printf(\"%d\", externalValue()); }\n"),
        ] {
            let work = root.appending(path: ext)
            try mkdir(work)
            let source = root.appending(path: "main." + ext)
            try Data(code.utf8).write(to: source)
            let settings = ["OTHER_SWIFT_FLAGS": "-Xcc " + map, "OTHER_CFLAGS": map, "CLANG_ENABLE_MODULES": "YES"]
            let target = BuildTarget(
                name: "Client", settings: settings, sources: [source], resources: [],
                frameworks: [], dependencies: [], packages: [], isApp: true)
            let compiler = Compiler(
                target: target, settings: settings, options: options, tools: tools,
                runner: runner, work: work, triple: SDK.macosx.triple("14.0"), libraries: [])
            for (leaf, value) in [("A", 1), ("A", 2), ("B", 3), ("B", 4), ("A", 1)] {
                try write("Value.h", "#include \"\(leaf).h\"\nstatic inline int externalValue(void) {return VALUE;}\n")
                try write("\(leaf).h", "#define VALUE \(value)\n")
                let product = try await compiler.compile(generated: [])
                XCTAssertEqual(try runner.execute(product.binary.path, [], capture: true), String(value))
                let stamp = try files.attributesOfItem(atPath: kit.appending(path: "Value.h").path)[.modificationDate]
                XCTAssertEqual(stamp as? Date, time)
                let again = try await compiler.compile(generated: [])
                XCTAssertEqual(again.signature, product.signature)
            }
        }
        XCTAssertEqual(
            try files.contentsOfDirectory(atPath: kit.path).sorted(), ["A.h", "B.h", "User.modulemap", "Value.h"])
    }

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
        try write("Kit/Device.c", "#error should be excluded for macOS")
        try write("main.swift", "import Kit\nprint(result() + adjustment())")
        var options = try Options(["build", "--project", project.path, "--no-profile"])
        let runner = Runner(directory: root, verbose: false)
        let generated = root.appending(path: "Generated.h")
        for (value, offset, adjustment, external, reason, consumer) in [
            (1, 0, 0, 0, "fresh", "fresh"), (1, 0, 0, 0, "unchanged", "unchanged"),
            (3, 0, 0, 0, "plan-change", "plan-change"), (3, 1, 0, 0, "plan-change", "relink"),
            (3, 1, 2, 0, "plan-change", "plan-change"), (3, 0, 2, 0, "plan-change", "relink"),
            (3, 0, 2, 1, "plan-change", "plan-change"), (3, 0, 2, 0, "plan-change", "plan-change"),
        ] {
            try write("Kit/Hidden.h", "#define INTERNAL \(value)\n")
            try write("Generated.h", "#define GENERATED \(external)\n")
            try write(
                "Kit/Data.h",
                """
                #include "\(generated.path)"
                int result(void);
                static inline int adjustment(void) { return \(adjustment) + GENERATED; }
                """)
            try write(
                "Kit/Data.c",
                """
                #include "Data.h"
                #include "Hidden.h"
                int result(void) { return VALUE + INTERNAL + \(offset) + GENERATED; }
                """)
            for name in ["Kit/Data.h", "Kit/Data.c", "Generated.h"] {
                try files.setAttributes(
                    [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
                    ofItemAtPath: root.appending(path: name).path)
            }
            let trace = BuildTrace(["Kit", "Example"])
            options.trace = trace
            let app = try await build(options)
            let result = try runner.execute(app.appending(path: "Contents/MacOS/Example").path, [], capture: true)
            XCTAssertEqual(result, String(42 + value + offset + adjustment + 2 * external))
            XCTAssertEqual(trace.snapshot().1.map(\.reason), [reason, consumer])
        }
    }
}
