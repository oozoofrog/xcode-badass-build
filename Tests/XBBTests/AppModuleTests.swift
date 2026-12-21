import Foundation
import XCTest

@testable import XBB

final class AppModuleTests: XCTestCase {
    @MainActor func testBalancedBuildPreservesSeedAndOnlyRewritesTheEditedObject() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "Batch test \(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try mkdir(root)
        let trace = BuildTrace(["Example"])
        let runner = Runner(directory: root, verbose: false, trace: trace, owner: "Example")
        let swift = try runner.execute("/usr/bin/xcrun", ["--find", "swiftc"], capture: true)
        let tools = try Toolchain(.macosx, bin: URL(fileURLWithPath: swift).deletingLastPathComponent(), runner: runner)
        let sources = (0..<30).map { root.appending(path: "File\($0).swift") }
        for (i, file) in sources.enumerated() {
            let padding = String(repeating: " ", count: i < 10 ? 1000 : 0)
            try Data("func value\(i)() -> Int { \(i) }\(padding)\n".utf8).write(to: file)
        }
        try Data("@main struct Main { static func main() { print(value21()) } }".utf8).write(to: sources[29])
        let target = BuildTarget(
            name: "Example", settings: ["SWIFT_COMPILATION_MODE": "singlefile"], sources: sources,
            resources: [], frameworks: [], dependencies: [], packages: [], isApp: true)
        let options = try Options([
            "build", "--project", root.appending(path: "App.xcodeproj").path,
            "--mode", "balanced", "--jobs", "3",
        ])
        let compiler = Compiler(
            target: target, settings: target.settings, options: options, tools: tools, runner: runner,
            work: root, triple: SDK.macosx.triple("14.0"), libraries: [])
        let initial = try await compiler.compile(generated: [])
        XCTAssertEqual(try runner.execute(initial.binary.path, [], capture: true), "21")
        let seed = try XCTUnwrap(trace.snapshot().1.first?.batchSeed)
        let edit = "func value21() -> Int { 888 }\n//" + String(repeating: "x", count: 30_000)
        try Data(edit.utf8).write(to: sources[21])
        let edited = try await compiler.compile(generated: [])
        XCTAssertEqual(try runner.execute(edited.binary.path, [], capture: true), "888")
        let events = trace.snapshot().1
        XCTAssertEqual(events.map(\.reason), ["fresh", "source-edit"])
        XCTAssertEqual(events.last?.batchSeed, seed)
        XCTAssertEqual(events.last?.rewrittenObjects, [21])
    }

    @MainActor func testBodyEditsMatchTheSwiftDriverAndDeclarationChangesReemit() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "Module test \(UUID())")
        defer { try? files.removeItem(at: root) }
        try mkdir(root)
        let runner = Runner(directory: root, verbose: false)
        let swift = try runner.execute("/usr/bin/xcrun", ["--find", "swiftc"], capture: true)
        let tools = try Toolchain(.macosx, bin: URL(fileURLWithPath: swift).deletingLastPathComponent(), runner: runner)
        let sources = (0...65).map { root.appending(path: "Source \($0).swift") }
        for (i, file) in sources.enumerated() {
            try Data("struct Item\(i) {}\n".utf8).write(to: file)
        }
        try Data("@main struct Main { static func main() { print(text(), count()) } }".utf8).write(to: sources[0])
        let target = BuildTarget(
            name: "Sample", settings: ["SWIFT_VERSION": "6.0", "SWIFT_COMPILATION_MODE": "singlefile"],
            sources: sources, resources: [], frameworks: [], dependencies: [], packages: [], isApp: true)
        func compile(_ mode: String) async throws -> Artifact {
            let options = try Options([
                "build", "--project", root.appending(path: "App.xcodeproj").path,
                "--mode", mode, "--jobs", "3",
            ])
            let work = root.appending(path: mode)
            if mode == "incremental" {
                // The reference must re-read all timestamps, even for a cache repair
                // after the same source bytes have been written again.
                try resetDirectory(work)
            } else {
                try mkdir(work)
            }
            let compiler = Compiler(
                target: target, settings: target.settings, options: options, tools: tools, runner: runner, work: work,
                triple: SDK.macosx.triple("14.0"), libraries: [])
            return try await compiler.compile(generated: [])
        }
        func check(_ text: String, _ value: Int, _ extra: String = "") async throws -> Date {
            try Data("func text() -> String { \"\(text)\" }\nstruct After {}\n\(extra)".utf8).write(to: sources[9])
            try Data("func count() -> Int { \(value) }\nstruct Last {}\n".utf8).write(to: sources[62])
            let app = try await compile("auto")
            XCTAssertEqual(try runner.execute(app.binary.path, [], capture: true), "\(text) \(value)")
            let module = try XCTUnwrap(app.module)
            let baseline = try await compile("incremental")
            for ext in ["swiftmodule", "swiftdoc", "swiftsourceinfo", "abi.json"] {
                let actual = module.deletingPathExtension().appendingPathExtension(ext)
                let reference = try XCTUnwrap(baseline.module).deletingPathExtension().appendingPathExtension(ext)
                XCTAssertEqual(try Data(contentsOf: actual), try Data(contentsOf: reference), ext)
            }
            return try XCTUnwrap(files.attributesOfItem(atPath: module.path)[.modificationDate] as? Date)
        }
        let clean = try await check("one", 1)
        let revised = try await check("변경된 문자열", 222)
        XCTAssertEqual(clean, revised)
        let restored = try await check("one", 1)
        XCTAssertEqual(clean, restored)
        let addition = try await check("two", 2, "@inlinable public func number() -> Int { 2 }")
        XCTAssertNotEqual(clean, addition)
        let inlined = try await check("two", 2, "@inlinable public func number() -> Int { 3 }")
        XCTAssertNotEqual(addition, inlined)
        let partial = root.appending(path: "auto/objects/partials/9.partial.swiftmodule")
        try Data("truncated".utf8).write(to: partial)
        let repaired = try await check("two", 2, "@inlinable public func number() -> Int { 3 }")
        XCTAssertNotEqual(inlined, repaired)
        XCTAssertGreaterThan(try Data(contentsOf: partial).count, 9)

        let index = try Data(contentsOf: root.appending(path: "auto/objects/Sample.swiftsourceinfo"))
        XCTAssertNotNil(SwiftSourceInfo(index, sources: sources))
        XCTAssertNil(SwiftSourceInfo(index, sources: sources.reversed()))
        for size in [0, 1, 10, 12, 255, index.count - 1] {
            XCTAssertNil(SwiftSourceInfo(Data(index.prefix(size)), sources: sources))
        }
        var damaged = index
        damaged[8..<12] = Data(repeating: 255, count: 4)
        XCTAssertNil(SwiftSourceInfo(damaged, sources: sources))
    }
}
