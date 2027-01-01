import CryptoKit
import Foundation
import XBBCacheKit
import XBBHost
import XCTest

@testable import XBB

final class CacheKeyTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var layout: CacheLayout { CacheLayout(root: root.path) }

    override func setUpWithError() throws {
        let parent = ProcessInfo.processInfo.environment["EYEBUILD_ROOT"] ?? fm.temporaryDirectory.path
        root = URL(fileURLWithPath: Paths.realpathOrStandardized(parent)).appending(path: "cache-" + UUID().uuidString)
        try mkdir(root)
    }

    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    func testFingerprintPreservesPermissionsAndNeverFollowsLinks() throws {
        let file = root.appending(path: "Payload")
        let data = Data("example".utf8)
        try data.write(to: file)
        let cache = NativeCache(layout: layout, identity: "metadata")
        for mode in [0o644, 0o755, 0o600] {
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
            let permissions = try XCTUnwrap(fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)
            let header = Data("\(file.path)\0\(permissions.intValue)\0".utf8) + Data([1])
            let expected = hex(SHA256.hash(data: header + Data(SHA256.hash(data: data))))
            XCTAssertEqual(try fingerprint([file]), expected)
            try NativeCache.$current.withValue(cache) {
                XCTAssertEqual(try fingerprint([file]), expected)
                XCTAssertEqual(try fingerprint([file]), expected)
            }
        }
        let link = root.appending(path: "Link")
        try fm.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try fingerprint([link]))
        let original = try fingerprint([link], links: true)
        try fm.removeItem(at: file)
        XCTAssertEqual(try fingerprint([link], links: true), original)
        XCTAssertThrowsError(try fingerprint([file]))
    }

    @MainActor func testWorkersInheritOnlyTheCurrentPlansCache() async throws {
        let cache = NativeCache(layout: layout, identity: "worker")
        let workers = BuildWorkers(2)
        let first = try await NativeCache.$current.withValue(cache) {
            try await workers.map(Array(0..<12)) { _ in NativeCache.current === cache }
        }
        let next = try await workers.map(Array(0..<4)) { _ in NativeCache.current == nil }
        XCTAssertTrue(first.allSatisfy { $0 })
        XCTAssertTrue(next.allSatisfy { $0 })
    }

    func testDefaultAndExplicitOutput() throws {
        XCTAssertTrue(Options.usage.contains("<root>/<project>/xbb-<sha8>-<configuration>-<sdk>"))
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
        XCTAssertEqual(
            output.path,
            root.appending(
                path: root.lastPathComponent + "/xbb-"
                    + Paths.sha256Hex(Paths.realpathOrStandardized(root.path), prefixLength: 8) + "-Debug-macosx"
            ).path)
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

    func testSiblingProjectsAndImplicitXCTestRoot() throws {
        try mkdir(root.appending(path: ".git/refs/heads"))
        try Data("ref: refs/heads/main\n".utf8).write(to: root.appending(path: ".git/HEAD"))
        let a = root.appending(path: "one/App.xcodeproj")
        let b = root.appending(path: "two/App.xcodeproj")
        try mkdir(a)
        try mkdir(b)
        func output(_ project: URL) -> URL {
            defaultOutput(project: project, configuration: "Debug", sdk: .macosx, environment: ["XBB_ROOT": root.path])
        }
        XCTAssertEqual(output(a), output(a))
        XCTAssertEqual(output(a).deletingLastPathComponent(), output(b).deletingLastPathComponent())
        XCTAssertNotEqual(output(a), output(b))
        let alias = root.appending(path: "alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: a.deletingLastPathComponent())
        XCTAssertEqual(output(alias.appending(path: "App.xcodeproj")), output(a))
        let testEnv = ["XCTestConfigurationFilePath": "config", "EYEBUILD_ROOT": " ", "XBB_ROOT": ""]
        let isolated = nativeConfig(environment: testEnv)
        XCTAssertTrue(isolated.rootPath.hasSuffix("/xbb-xctest-\(getpid())"))
        XCTAssertEqual(nativeConfig(environment: [:]).rootPath, EyebuildConfig.defaultRoot)
        XCTAssertTrue(
            defaultOutput(project: a, configuration: "Debug", sdk: .macosx, environment: testEnv)
                .path.hasPrefix(isolated.rootPath + "/"))
        XCTAssertEqual(
            nativeConfig(environment: [
                "EYEBUILD_ROOT": "", "XBB_ROOT": root.path,
                "XCTestConfigurationFilePath": "config",
            ]).rootPath, root.path)
    }

    func testCanonicalWorkspaceLockAndFinishRefresh() async throws {
        let real = root.appending(path: "builds")
        let alias = root.appending(path: "symlink")
        try mkdir(real)
        try fm.createSymbolicLink(at: alias, withDestinationURL: real)
        let previous = ProcessInfo.processInfo.environment["EYEBUILD_ROOT"]
        setenv("EYEBUILD_ROOT", alias.path, 1)
        defer { if let previous { setenv("EYEBUILD_ROOT", previous, 1) } else { unsetenv("EYEBUILD_ROOT") } }
        let output = real.appending(path: "Demo/xbb-12345678-Debug-macosx")
        try mkdir(output)
        let marker = output.appending(path: ".eyebuild-purpose").path
        try await withWorkspace(output) { _ in
            XCTAssertNotNil(Paths.readMarker(at: marker))
            let fd = open(output.appending(path: ".eyebuild.lock").path, O_RDWR)
            defer { close(fd) }
            XCTAssertGreaterThanOrEqual(fd, 0)
            XCTAssertNotEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: marker)
        }
        let after = try XCTUnwrap(Paths.readMarker(at: marker))
        XCTAssertGreaterThan(after.mtime.timeIntervalSince1970, 1)
        XCTAssertEqual(Paths.readMarker(at: output.appending(path: ".eyebuild").path)?.mtime, after.mtime)
    }

    func testWorkspaceRepairsCopiedPurposeMarker() async throws {
        let previous = ProcessInfo.processInfo.environment["EYEBUILD_ROOT"]
        setenv("EYEBUILD_ROOT", root.path, 1)
        defer { if let previous { setenv("EYEBUILD_ROOT", previous, 1) } else { unsetenv("EYEBUILD_ROOT") } }
        let output = root.appending(path: "Demo/xbb-12345678-Debug-macosx")
        let marker = output.appending(path: ".eyebuild")
        let alias = output.appending(path: ".eyebuild-purpose")
        try mkdir(output)
        try Data("source=original\n".utf8).write(to: marker)
        try fm.copyItem(at: marker, to: alias)
        func inode(_ url: URL) throws -> UInt64 {
            try XCTUnwrap(fm.attributesOfItem(atPath: url.path)[.systemFileNumber] as? UInt64)
        }
        let original = try inode(marker)
        XCTAssertNotEqual(try inode(alias), original)
        try await withWorkspace(output) { _ in
            XCTAssertEqual(try inode(alias), original)
            XCTAssertEqual(try inode(marker), original)
        }
    }

    func testClipsStayLocalAndIntentTrainingKeySurvivesRestore() throws {
        let cache = NativeCache(layout: layout, identity: "tool")
        try NativeCache.$current.withValue(cache) {
            let first = root.appending(path: "debug")
            let second = root.appending(path: "release")
            try mkdir(first.appending(path: "packed"))
            let clip = first.appending(path: "packed/MateClips.pack")
            try Data("clip".utf8).write(to: clip)
            try Record(input: "same", output: fingerprint([clip])).write(to: first.appending(path: "clips.json"))
            XCTAssertTrue(Record.read(first.appending(path: "clips.json"))?.matches("same", [clip]) == true)
            XCTAssertNil(Record.read(second.appending(path: "clips.json")))
            let intents = first.appending(path: "intent-products")
            try mkdir(intents)
            try Data("intent".utf8).write(to: intents.appending(path: "actions"))
            try Record(input: "intent", output: fingerprint([intents]), trainingKey: "train")
                .write(to: first.appending(path: "intents.json"))
            let stamp = second.appending(path: "intents.json")
            let restored = try XCTUnwrap(Record.read(stamp))
            XCTAssertTrue(restored.matches("intent", [second.appending(path: "intent-products")]))
            XCTAssertEqual(restored.trainingKey, "train")
            XCTAssertEqual(Record.read(stamp)?.trainingKey, "train")
        }
    }
}
