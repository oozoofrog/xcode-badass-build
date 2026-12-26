import Foundation
import XBBCacheKit
import XCTest

@testable import XBB

final class CacheKeyTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var layout: CacheLayout { CacheLayout(root: root.path) }

    override func setUpWithError() throws {
        let parent = ProcessInfo.processInfo.environment["EYEBUILD_ROOT"] ?? fm.temporaryDirectory.path
        root = URL(fileURLWithPath: parent).appending(path: "cache-" + UUID().uuidString)
        try mkdir(root)
    }

    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    func testDefaultAndExplicitOutput() throws {
        let project = root.appending(path: "App.xcodeproj")
        try mkdir(project)
        let env = ProcessInfo.processInfo.environment
        let previous = env["EYEBUILD_ROOT"]
        let previousXBB = env["XBB_ROOT"]
        setenv("XBB_ROOT", root.appending(path: "other").path, 1)
        setenv("EYEBUILD_ROOT", root.path, 1)
        defer {
            if let previousXBB { setenv("XBB_ROOT", previousXBB, 1) } else { unsetenv("XBB_ROOT") }
            if let previous { setenv("EYEBUILD_ROOT", previous, 1) } else { unsetenv("EYEBUILD_ROOT") }
        }
        let args = ["build", "--project", project.path, "--sdk", "macosx"]
        let output = try Options(args).output
        XCTAssertEqual(output.path, root.appending(path: root.lastPathComponent + "/xbb-Debug-macosx").path)
        XCTAssertEqual(stateDirectory(for: output).path, output.path + "/.xbb-state")
        unsetenv("EYEBUILD_ROOT")
        XCTAssertTrue(try Options(args).output.path.hasPrefix(root.appending(path: "other").path + "/"))
        let explicit = root.appending(path: "explicit")
        XCTAssertEqual(try Options(args + ["--build-dir", explicit.path]).output.path, explicit.path)
        XCTAssertEqual(stateDirectory(for: explicit).path, explicit.path + "/.xbb-state")
    }

    func testRelativeActionRebasesGeneratedSourcesAndRejectsCorruption() throws {
        let data = Data("cached".utf8)
        var keys = [String]()
        for index in 0...2 {
            let source = root.appending(path: "checkout-\(index)")
            let file = source.appending(path: "App.strings")
            let work = root.appending(path: "work-\(index)")
            let output = work.appending(path: "resources")
            let generated = output.appending(path: "generated/Symbols.swift")
            let stamp = work.appending(path: "resources.json")
            try mkdir(source)
            try data.write(to: file)
            let reference = try fingerprint([file])
            let cache = NativeCache(layout: layout, identity: "test")
            try NativeCache.$current.withValue(cache) {
                _ = locationKey(source.appending(path: "App.xcodeproj"))
                let absolute = try fingerprint([file])
                XCTAssertEqual(absolute, reference)
                XCTAssertEqual(cache.relative(absolute), try fingerprint([file], relativeTo: source))
                let key = try digest(["tool", digest(["SRCROOT": source.path]), absolute])
                keys.append(key)
                XCTAssertNil(Record.read(work.appending(path: "objects.json")))
                if index == 0 {
                    try mkdir(generated.deletingLastPathComponent())
                    try data.write(to: generated)
                    try Record(input: key, output: fingerprint([output]), generated: [generated]).write(to: stamp)
                } else {
                    if index == 2 {
                        let native = layout.native("test").appending(path: "blobs")
                        let blobs = try XCTUnwrap(fm.enumerator(at: native, includingPropertiesForKeys: nil))
                        let blob = try XCTUnwrap(
                            blobs.compactMap { $0 as? URL }.first { $0.lastPathComponent.count == 64 })
                        try Data("broken".utf8).write(to: blob, options: .atomic)
                    }
                    let record = try XCTUnwrap(Record.read(stamp))
                    XCTAssertEqual(record.matches(key, [output]), index == 1)
                    if index == 1 {
                        XCTAssertEqual(record.generated.map(\.path), [generated.path])
                        XCTAssertEqual(try Data(contentsOf: generated), data)
                        XCTAssertEqual(try fingerprint([output]), record.output)
                        XCTAssertTrue(Record.read(stamp)?.matches(key, [output]) == true)
                    } else {
                        XCTAssertFalse(fm.fileExists(atPath: output.path))
                    }
                }
            }
        }
        XCTAssertEqual(Set(keys).count, 3)
    }
}
