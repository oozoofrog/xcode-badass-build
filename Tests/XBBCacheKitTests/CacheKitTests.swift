import CryptoKit
import Darwin
import Foundation
import SQLite3
import XCTest

@testable import XBBCacheKit

final class CacheKitTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var layout: CacheLayout { CacheLayout(root: root.path, environment: [:]) }

    override func setUpWithError() throws {
        let parent = ProcessInfo.processInfo.environment["EYEBUILD_ROOT"] ?? fm.temporaryDirectory.path
        let directory = try XCTUnwrap(realpath(parent, nil))
        defer { free(directory) }
        root = URL(fileURLWithPath: String(cString: directory)).appending(path: UUID().uuidString)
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

    func testStatementReuseNeverMixesKeysAcrossHitsAndMisses() throws {
        let cache = StatCache(layout: layout)
        let inputs = (0..<40).map { root.appending(path: "source-\($0)") }
        var reads = 0
        for index in inputs.indices {
            let input = inputs[index]
            let contents = Data("source-\(index)".utf8)
            try contents.write(to: input)
            for item in [input, inputs[index / 2], inputs[0], input] {
                let actual = try cache.hash(item) {
                    reads += 1
                    return try Data(contentsOf: item)
                }
                XCTAssertEqual(actual, Data(SHA256.hash(data: Data(item.lastPathComponent.utf8))))
            }
        }
        XCTAssertEqual(reads, inputs.count)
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
        XCTAssertEqual(trim(false), expected.union([cache.receipt("input").path]))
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

    func testRetirementRequiresKnownSelectionAndFreshChildSeedsAge() throws {
        let gc = CacheGC(layout: layout)
        let now = Date()
        let old = now.addingTimeInterval(-30 * 86400)
        let current = try XCTUnwrap(CachePlan.xcodeBuildVersion())
        let selected = [layout.cas(current), root.appending(path: ".pools/xcode/" + current)]
        let retired = [layout.cas("19A001_retired"), root.appending(path: ".pools/xcode/19A001_retired")]
        let warm = root.appending(path: ".pools/xcode/18A002")
        let modules = warm.appending(path: "ModuleCache.noindex")
        try fm.createDirectory(at: modules, withIntermediateDirectories: true)
        try Data("module".utf8).write(to: modules.appending(path: "active"))
        for url in selected + retired + [warm, modules] {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            try fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }
        var seeded = [String: Double]()
        func trim(_ build: String?) {
            gc.trim(
                keepDays: 14, now: now, dryRun: false, inUse: { false },
                selectedXcodeBuild: build, lastSeen: { $0 == current ? 1 : seeded[$0] },
                seed: { seeded[$0] = $1 }, report: { _, _ in })
        }
        trim(nil)
        trim("")
        for url in selected + retired + [warm] { XCTAssertTrue(fm.fileExists(atPath: url.path)) }
        XCTAssertTrue(seeded.isEmpty)
        trim(current)
        for url in selected + [warm] { XCTAssertTrue(fm.fileExists(atPath: url.path)) }
        for url in retired { XCTAssertFalse(fm.fileExists(atPath: url.path)) }
        XCTAssertGreaterThan(try XCTUnwrap(seeded["18A002"]), old.timeIntervalSince1970)
    }

    func testOrphanRecheckedUnderLock() throws {
        let file = root.appending(path: ".locks/purpose-123456789abcdef0.lock")
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: file)
        var calls = 0
        let removed = CacheGC(layout: layout).orphanLocks(
            existing: {
                calls += 1
                if calls == 1 { return [] }
                let fd = open(file.path, O_RDWR)
                defer { close(fd) }
                XCTAssertNotEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
                return [file.lastPathComponent]
            }, remove: true)
        XCTAssertTrue(removed.isEmpty)
        XCTAssertEqual(calls, 2)
        XCTAssertTrue(fm.fileExists(atPath: file.path))
        calls = 0
        let replaced = CacheGC(layout: layout).orphanLocks(
            existing: {
                calls += 1
                if calls == 2 {
                    do { try Data("replacement".utf8).write(to: file, options: .atomic) } catch {
                        XCTFail("Replacing lock failed with \(error)")
                    }
                }
                return []
            }, remove: true)
        XCTAssertTrue(replaced.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), Data("replacement".utf8))
    }

    func testOrphanActionPruningWithoutSizePressure() throws {
        let cache = ActionCache(layout: layout, identity: "tool")
        let file = root.appending(path: "output")
        for key in ["orphan", "kept"] {
            try Data(key.utf8).write(to: file)
            try cache.store(key, from: file)
        }
        try fm.removeItem(at: cache.blob(CacheLayout.sha(Data("orphan".utf8))))
        CacheGC(layout: layout).trim(keepDays: 14, now: Date(), dryRun: false, inUse: { false }) { _, _ in }
        XCTAssertFalse(fm.fileExists(atPath: cache.receipt("orphan").path))
        XCTAssertTrue(fm.fileExists(atPath: cache.receipt("kept").path))
    }

    func testStatCacheRetainsInsertAcrossShortWriteContention() throws {
        let file = root.appending(path: "input")
        let cache = StatCache(layout: layout)
        try Data("before".utf8).write(to: file)
        _ = try cache.hash(file) { try Data(contentsOf: file) }
        let uuid = try XCTUnwrap(file.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        let database = layout.statDatabase(uuid).path
        let locked = DispatchSemaphore(value: 0)
        let read = DispatchSemaphore(value: 0)
        let finished = DispatchGroup()
        DispatchQueue.global().async(group: finished) {
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_open(database, &db), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
            locked.signal()
            XCTAssertEqual(read.wait(timeout: .now() + 5), .success)
            // Release the competing writer while the cache insert waits for SQLite.
            usleep(100_000)
            XCTAssertEqual(sqlite3_exec(db, "COMMIT", nil, nil, nil), SQLITE_OK)
        }
        XCTAssertEqual(locked.wait(timeout: .now() + 5), .success)
        let data = Data("changed".utf8)
        try data.write(to: file)
        let digest = cache.hash(file) {
            read.signal()
            return data
        }
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(
            StatCache(layout: layout).hash(file) {
                XCTFail("A short writer conflict dropped the insert")
                return data
            }, digest)
    }
}
