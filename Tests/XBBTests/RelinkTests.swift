import Foundation
import XCTest

@testable import XBB

final class RelinkTests: XCTestCase {
    @MainActor func testTransitiveStaticLibraryRelink() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "XBB relink \(UUID())")
        defer { try? files.removeItem(at: root) }
        let project = root.appending(path: "Example.xcodeproj")
        try mkdir(project)
        try Data(Self.project.utf8).write(to: project.appending(path: "project.pbxproj"))
        try Data("import Model\npublic func result() -> Int { Int(number()) * 2 }".utf8)
            .write(to: root.appending(path: "Display.swift"))
        try Data("import Display\nprint(result())".utf8).write(to: root.appending(path: "main.swift"))
        let runner = Runner(directory: root, verbose: false)

        for mode in ["incremental", "whole"] {
            let out = root.appending(path: mode)
            var options = try Options(["build", "--project", project.path, "--build-dir", out.path, "--mode", mode])
            func run(_ value: Int, type: String = "Int", inlinable: Bool = false) async throws -> [CompileEvent] {
                let prefix = inlinable ? "@inlinable " : ""
                let source = "\(prefix)public func number() -> \(type) { \(value) }"
                try Data(source.utf8).write(to: root.appending(path: "Model.swift"))
                let trace = BuildTrace(["Model", "Display", "Example"])
                options.trace = trace
                let app = try await build(options)
                try runner.run("/usr/bin/codesign", ["--verify", "--strict", app.path])
                let executable = app.appending(path: "Contents/MacOS/Example")
                XCTAssertEqual(try runner.execute(executable.path, [], capture: true), String(value * 2), mode)
                return trace.snapshot().1
            }

            _ = try await run(21)
            let all = try XCTUnwrap(files.enumerator(at: out, includingPropertiesForKeys: nil)?.allObjects as? [URL])
            let objects = try ["Display", "Example"].map { name in
                let module = try XCTUnwrap(all.first { $0.lastPathComponent == "\(name).swiftmodule" })
                return module.deletingLastPathComponent().appending(path: mode == "whole" ? "module.o" : "swift-0.o")
            }
            func dates() throws -> [Date] {
                try objects.map { try XCTUnwrap(files.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date) }
            }
            let original = try dates()
            // Recreating the same archive must not force a consumer to link again.
            let archive = try XCTUnwrap(all.first { $0.lastPathComponent == "libModel.a" })
            let bytes = try Data(contentsOf: archive)
            let date = String(decoding: bytes.dropFirst(24).prefix(12), as: UTF8.self)
            XCTAssertEqual(date.trimmingCharacters(in: .whitespaces), "0", mode)
            try files.removeItem(at: archive)
            let repaired = try await run(21)
            XCTAssertEqual(repaired.map(\.reason), ["invalid-output", "unchanged", "unchanged"], mode)
            XCTAssertEqual(try Data(contentsOf: archive), bytes, mode)
            XCTAssertEqual(try dates(), original, mode)
            for value in [25, 21] {
                let edits = try await run(value)
                XCTAssertEqual(edits.dropFirst().map(\.reason), ["unchanged", "relink"], mode)
                XCTAssertTrue(edits.dropFirst().allSatisfy { $0.rewrittenObjects.isEmpty }, mode)
                XCTAssertEqual(try dates(), original, mode)
            }
            let unchanged = try await run(21)
            XCTAssertEqual(unchanged.map(\.reason), ["unchanged", "unchanged", "unchanged"], mode)

            // Even a body-only change must rebuild the caller if its object was damaged.
            try Data("broken".utf8).write(to: objects[1])
            let recovered = try await run(27)
            XCTAssertEqual(recovered.last?.reason, "invalid-output", mode)

            let changed = try await run(29, type: "Int32")
            let display = try XCTUnwrap(changed.first { $0.target == 1 })
            XCTAssertEqual(display.rewrittenObjects, [0], mode)

            // A serialized function body is itself a compiler input to the consumer.
            _ = try await run(31, inlinable: true)
            let serializedEdit = try await run(33, inlinable: true)
            XCTAssertEqual(serializedEdit[1].reason, "plan-change", mode)
            XCTAssertEqual(serializedEdit[1].rewrittenObjects, [0], mode)
        }
    }

    private static let project = """
        {rootObject = p; objects = {
            p = {isa = PBXProject; mainGroup = g; targets = (app,display,model); buildConfigurationList = list; };
            g = {isa = PBXGroup; children = (entry,helper,leaf); };
            list = {isa = XCConfigurationList; buildConfigurations = (conf); };
            conf = {isa = XCBuildConfiguration; name = Debug; buildSettings = {
                PRODUCT_BUNDLE_IDENTIFIER = org.example.Relink; MACOSX_DEPLOYMENT_TARGET = 14.0; SWIFT_VERSION = 5.0;
            }; };
            app = {isa = PBXNativeTarget; name = Example; productType = "com.apple.product-type.application";
                   buildConfigurationList = list; buildPhases = (a); dependencies = (displayDep); };
            display = {isa = PBXNativeTarget; name = Display; productType = "com.apple.product-type.library.static";
                       buildConfigurationList = list; buildPhases = (b); dependencies = (modelDep); };
            model = {isa = PBXNativeTarget; name = Model; productType = "com.apple.product-type.library.static";
                     buildConfigurationList = list; buildPhases = (c); };
            displayDep = {isa = PBXTargetDependency; target = display; };
            modelDep = {isa = PBXTargetDependency; target = model; };
            a = {isa = PBXSourcesBuildPhase; files = (x); };
            b = {isa = PBXSourcesBuildPhase; files = (y); };
            c = {isa = PBXSourcesBuildPhase; files = (z); };
            x = {isa = PBXBuildFile; fileRef = entry; };
            y = {isa = PBXBuildFile; fileRef = helper; };
            z = {isa = PBXBuildFile; fileRef = leaf; };
            entry = {isa = PBXFileReference; path = main.swift; };
            helper = {isa = PBXFileReference; path = Display.swift; };
            leaf = {isa = PBXFileReference; path = Model.swift; };
        }; }
        """
}
