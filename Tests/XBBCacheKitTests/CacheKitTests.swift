import CryptoKit
import Darwin
import Foundation
import XCTest

@testable import XBBCacheKit

final class CacheKitTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var layout: CacheLayout { CacheLayout(root: root.path, environment: [:]) }

    override func setUpWithError() throws {
        let parent = ProcessInfo.processInfo.environment["EYEBUILD_ROOT"] ?? fm.temporaryDirectory.path
        root = URL(fileURLWithPath: parent).appending(path: UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    private func plan(_ mode: CacheRequest.Mode, _ args: [String], _ env: [String: String] = [:]) -> CacheInjection {
        CachePlan.prepare(
            .init(
                mode: mode, rootPath: root.path, project: "Demo", cwd: root.path,
                callerArgs: args, environment: env))
    }

    func testPoolsAndOverrides() throws {
        let build = try XCTUnwrap(CachePlan.xcodeBuildVersion())
        let pool = root.path + "/.pools/xcode/" + build
        try Data("abc".utf8).write(to: root.appending(path: "Package.resolved"))
        let spm = ["EYEBUILD_SHARED_SPM": "1"]
        let result = plan(.xcodebuild, ["build"], spm)
        XCTAssertEqual(
            result.xcodeSettings,
            [
                "MODULE_CACHE_DIR=\(pool)/ModuleCache.noindex",
                "SDK_EXPLICIT_MODULES_OUTPUT_PATH=\(pool)/SDKExplicitPrecompiledModules", "SDK_STAT_CACHE_DIR=\(pool)",
                "COMPILER_INDEX_STORE_ENABLE=NO",
            ])
        XCTAssertEqual(result.xcodeFlags, ["-clonedSourcePackagesDirPath", root.path + "/.pools/spm/Demo/ba7816bf"])
        XCTAssertEqual(result.lockPaths, [root.path + "/.locks/pool-spm-Demo-ba7816bf.lock"])
        XCTAssertEqual(result.poolsUsed, ["xcode-modulecache", "xcode-sdk-modules", "xcode-sdk-statcache", "spm"])
        XCTAssertEqual(plan(.xcodebuild, result.xcodeSettings + result.xcodeFlags, spm), CacheInjection())
        XCTAssertEqual(plan(.run, []).environment["GOCACHE"], root.path + "/.pools/go-build")
        XCTAssertEqual(plan(.run, [], ["GOCACHE": "/custom"]), CacheInjection())
    }

    func testCASIsOptInAndAtomic() throws {
        let build = try XCTUnwrap(CachePlan.xcodeBuildVersion())
        let enabled = ["XBB_CAS": "1"]
        let normal = plan(.xcodebuild, [])
        let result = plan(.xcodebuild, [], enabled)
        XCTAssertEqual(
            result.xcodeSettings.filter { $0.hasPrefix("COMPILATION_CACHE_") },
            ["COMPILATION_CACHE_ENABLE_CACHING=YES", "COMPILATION_CACHE_CAS_PATH=\(root.path)/.cache/v1/cas/\(build)"])
        XCTAssertTrue(fm.fileExists(atPath: layout.manifest.path))
        for setting in ["COMPILATION_CACHE_ENABLE_CACHING=NO", "COMPILATION_CACHE_CAS_PATH=/custom"] {
            XCTAssertEqual(plan(.xcodebuild, [setting], enabled), normal)
        }
        for mode in [CacheRequest.Mode.xcodebuild, .swift, .run] {
            XCTAssertEqual(plan(mode, ["build"], ["EYEBUILD_POOLS": "0", "XBB_CAS": "1"]), CacheInjection())
        }
    }

    func testSwiftIndex() {
        for command in ["build", "test", "run"] {
            XCTAssertEqual(plan(.swift, [command]).swiftArguments, ["--disable-index-store"])
            XCTAssertEqual(plan(.swift, [command], ["EYEBUILD_INDEX": "1"]), CacheInjection())
            for flag in ["--auto-index-store", "--enable-index-store", "--disable-index-store"] {
                XCTAssertEqual(plan(.swift, [command, flag]), CacheInjection())
            }
        }
        XCTAssertEqual(plan(.swift, ["package", "resolve"]), CacheInjection())
        XCTAssertEqual(plan(.swift, ["--version"]), CacheInjection())
    }

    func testStatCacheRestoredMtime() throws {
        let file = root.appending(path: "input")
        let time = Date(timeIntervalSince1970: 1000)
        var reads = 0
        func hash(_ cache: StatCache) throws -> Data {
            try cache.hash(file) {
                reads += 1
                return try Data(contentsOf: file)
            }
        }
        let cache = StatCache(layout: layout)
        for (index, text) in ["abc", "xyz"].enumerated() {
            try Data(text.utf8).write(to: file)
            try fm.setAttributes([.modificationDate: time], ofItemAtPath: file.path)
            let expected = Data(SHA256.hash(data: Data(text.utf8)))
            XCTAssertEqual(try hash(cache), expected)
            XCTAssertEqual(try hash(StatCache(layout: layout)), expected)
            XCTAssertEqual(reads, index + 1)
        }
    }

    func testCloneAndToolIdentity() throws {
        let file = root.appending(path: "source")
        try Data("original".utf8).write(to: file)
        let copy = root.appending(path: "copy")
        XCTAssertTrue(try Clone.file(file, to: copy))
        try Data("modified".utf8).write(to: copy)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original")
        var lookups = 0
        func resolve(_ developer: String, _ build: String) -> String {
            ToolPaths(layout: layout, developerDir: developer, build: build).resolve("echo") {
                lookups += 1
                return "/bin/echo"
            }
        }
        XCTAssertEqual(resolve("/A", "1"), "/bin/echo")
        XCTAssertEqual(resolve("/A", "1"), "/bin/echo")
        _ = resolve("/A", "2")
        _ = resolve("/B", "2")
        XCTAssertEqual(lookups, 3)
    }

    func testGCLocksAgeSizeAndSymlinks() throws {
        let zero = CacheLayout(root: root.path, environment: ["XBB_CACHE_LIMIT_GB": "0"])
        let gc = CacheGC(layout: zero)
        let old = layout.cas("1A1")
        let new = layout.cas("2B2")
        let pool = root.appending(path: ".pools/xcode/1A1")
        let locks = root.appending(path: ".locks")
        for dir in [old, new, pool, locks] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        for dir in [old, pool] {
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: dir.path)
        }
        let link = layout.cas("3C3")
        try fm.createSymbolicLink(at: link, withDestinationURL: new)
        let data = Data("abc".utf8)
        let file = root.appending(path: "input")
        try data.write(to: file)
        let cache = ActionCache(layout: layout, identity: "tool")
        try cache.store("input", from: file)
        let blob = cache.blob(CacheLayout.sha(data))
        func trim(_ dry: Bool) -> Set<String> {
            var result = Set<String>()
            gc.trim(keepDays: 14, now: Date(), dryRun: dry, inUse: { false }) { path, _ in result.insert(path) }
            return result
        }
        for lock in ["cache-gc.lock", "seat-busy.lock", "global-build.lock"] {
            let fd = open(locks.appending(path: lock).path, O_CREAT | O_RDWR, 0o600)
            defer { close(fd) }
            XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
            XCTAssertTrue(trim(false).isEmpty)
        }
        let expected = Set([old.path, pool.path, blob.path])
        XCTAssertEqual(trim(true), expected)
        XCTAssertEqual(trim(false), expected)
        XCTAssertTrue(fm.fileExists(atPath: new.path))
        XCTAssertTrue(fm.fileExists(atPath: link.path))
        for path in expected { XCTAssertFalse(fm.fileExists(atPath: path)) }
    }

    func testLRUAndUnknownBlobNames() throws {
        let one = CacheLayout(root: root.path, environment: ["XBB_CACHE_LIMIT_GB": "1"])
        XCTAssertEqual(layout.limitBytes, 20 << 30)
        let cache = ActionCache(layout: one, identity: "test")
        let cold = cache.blob(String(repeating: "a", count: 64))
        let warm = cache.blob(String(repeating: "b", count: 64))
        let other = warm.deletingLastPathComponent().appending(path: "notes")
        for url in [cold, warm, other] {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fd = open(url.path, O_CREAT | O_RDWR, 0o600)
            defer { close(fd) }
            XCTAssertEqual(ftruncate(fd, 600 << 20), 0)
        }
        var times = [timeval(tv_sec: 1, tv_usec: 0), timeval(tv_sec: 1, tv_usec: 0)]
        XCTAssertEqual(utimes(cold.path, &times), 0)
        var trimmed = [String]()
        CacheGC(layout: one).trim(keepDays: 14, now: Date(), dryRun: false, inUse: { false }) { path, _ in
            trimmed.append(path)
        }
        XCTAssertEqual(trimmed, [cold.path])
        XCTAssertTrue(fm.fileExists(atPath: warm.path))
        XCTAssertTrue(fm.fileExists(atPath: other.path))
    }
}
