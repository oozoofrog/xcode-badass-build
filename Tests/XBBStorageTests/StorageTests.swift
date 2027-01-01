import Darwin
import Foundation
import SQLite3
import XBBCacheKit
import XCTest

@testable import XBBHost

final class StorageTests: XCTestCase {
    private let fm = FileManager.default
    private var sandbox = ""
    private var config: EyebuildConfig!
    private let unlocked: Cleaner.LockProbe = { _, _, _ in false }
    private let now = Date()

    override func setUpWithError() throws {
        let repo = URL(
            fileURLWithPath: ProcessInfo.processInfo.environment["EYEBUILD_ROOT"] ?? fm.temporaryDirectory.path)
        sandbox =
            URL(fileURLWithPath: Paths.realpathOrStandardized(repo.path))
            .appendingPathComponent("ledger-tests-" + UUID().uuidString).path
        config = EyebuildConfig(environment: ["EYEBUILD_ROOT": sandbox + "/root", "EYEBUILD_MIN_FREE_GB": "0"])
        try mkdir(config.rootPath)
    }

    override func tearDownWithError() throws {
        if !sandbox.isEmpty { try fm.removeItem(atPath: sandbox) }
    }

    private func mkdir(_ path: String) throws {
        try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    private func write(_ text: String, _ path: String) throws {
        try text.write(toFile: path, atomically: false, encoding: .utf8)
    }

    private func ledger() throws -> Ledger { try XCTUnwrap(Ledger.openBestEffort(config: config)) }

    private func record(_ age: Double = 0) -> RunRecord {
        RunRecord(
            kind: .swift, project: "Demo", purpose: "dev", signature: "build", argvSummary: "swift build",
            cwd: sandbox, agent: "codex", pid: 42, pidStart: 123, startedAt: now.timeIntervalSince1970 - age,
            envHash: "abc", poolsUsed: ["go"])
    }

    private func managed(_ name: String, days: Double = 5) throws -> String {
        let dir = try Paths.ensurePurposeDirectory(config: config, projectOverride: "Demo", purpose: name)
        try fm.setAttributes(
            [.modificationDate: now.addingTimeInterval(-days * 86400)], ofItemAtPath: dir.path + "/.eyebuild")
        return dir.path
    }

    func testPruneTraversalSymlinkAndAge() throws {
        let path = try managed("dev")
        let l = try ledger()
        l.upsertPurpose(
            PurposeRecord(
                project: "Demo", purpose: "dev", path: path, createdAt: 1, lastUsed: now.timeIntervalSince1970))
        XCTAssertThrowsError(try Cleaner.prune(config: config, projectFilter: "../Demo", days: 0, isLocked: unlocked))
        XCTAssertEqual(
            try Cleaner.prune(config: config, projectFilter: "Demo", days: 3, isLocked: unlocked, ledger: l), [])
        let symlink = config.rootPath + "/Demo/link"
        try fm.createSymbolicLink(atPath: symlink, withDestinationPath: path)
        XCTAssertThrowsError(
            try Cleaner.removePurpose(config: config, project: "Demo", purpose: "link", isLocked: unlocked))
        try mkdir(config.rootPath + "/Demo/bad")
        try fm.createSymbolicLink(
            atPath: config.rootPath + "/Demo/bad/.eyebuild", withDestinationPath: path + "/.eyebuild")
        XCTAssertThrowsError(
            try Cleaner.removePurpose(config: config, project: "Demo", purpose: "bad", isLocked: unlocked))
        XCTAssertEqual(
            try Cleaner.prune(config: config, projectFilter: nil, days: 0, isLocked: unlocked, ledger: l),
            ["removed " + path])
        XCTAssertNil(l.purposeLastUsed(project: "Demo", purpose: "dev"))
        XCTAssertEqual(
            try Cleaner.removePurpose(config: config, project: "Demo", purpose: "dev", isLocked: unlocked),
            "not found: " + path)
    }

    func testActiveLocksDryRunAndUnmanagedProtection() throws {
        let busy = try managed("busy")
        let old = try managed("old")
        let keep = try managed("keep")
        let unmanaged = config.rootPath + "/Demo/manual"
        try mkdir(unmanaged)
        let l = try ledger()
        let lock: Cleaner.LockProbe = { _, purpose, _ in purpose == "busy" }
        XCTAssertThrowsError(
            try Cleaner.removePurpose(config: config, project: "Demo", purpose: "busy", isLocked: lock)
        ) {
            XCTAssertEqual(
                $0 as? EyebuildError, .unsafeOperation("refusing to remove '\(busy)': build is currently active"))
        }
        let dry = try Cleaner.clean(
            config: config, dryRun: true, keepPath: keep, isLocked: lock, ledger: l, derived: sandbox + "/DD")
        XCTAssertEqual(dry.actions.map(\.path), [old])
        XCTAssertFalse(try XCTUnwrap(dry.actions.first).removed)
        XCTAssertTrue(fm.fileExists(atPath: old))
        XCTAssertNil(l.getMeta("last_clean_at"))
        let live = try Cleaner.clean(
            config: config, dryRun: false, keepPath: keep, isLocked: lock, ledger: l, derived: sandbox + "/DD")
        XCTAssertEqual(live.skippedInUse, [busy])
        XCTAssertFalse(fm.fileExists(atPath: old))
        XCTAssertTrue(fm.fileExists(atPath: keep))
        XCTAssertNotNil(l.getMeta("last_clean_at"))
        XCTAssertEqual(
            try Cleaner.prune(config: config, projectFilter: nil, days: 0, isLocked: lock), ["removed " + keep])
        XCTAssertTrue(fm.fileExists(atPath: busy))
        XCTAssertTrue(fm.fileExists(atPath: unmanaged))
    }

    func testDerivedDataAndPinVolumeGuardsAndLowSpace() throws {
        let dd = sandbox + "/DD"
        let missing = sandbox + "/missing"
        let offline = "/Volumes/unmounted-\(UUID().uuidString)/App.xcodeproj"
        for (name, workspace) in [("gone", missing), ("offline", offline), ("stale", sandbox)] {
            let path = dd + "/" + name
            try mkdir(path)
            let data = try PropertyListSerialization.data(
                fromPropertyList: ["WorkspacePath": workspace], format: .binary, options: 0)
            try data.write(to: URL(fileURLWithPath: path + "/info.plist"))
            try fm.setAttributes(
                [.modificationDate: now.addingTimeInterval(-20 * 86400)], ofItemAtPath: path + "/info.plist")
            let pin = config.rootPath + "/Demo/xcode/" + name
            try mkdir(pin)
            try write("workspace=\(workspace)\n", pin + "/.eyebuild-xcode")
        }
        let old = try managed("old", days: 2)
        let young = try managed("young", days: 0)
        let low = EyebuildConfig(environment: [
            "EYEBUILD_ROOT": config.rootPath, "EYEBUILD_MIN_FREE_GB": String(Int.max),
        ])
        let result = try Cleaner.clean(config: low, dryRun: false, isLocked: unlocked, derived: dd)
        XCTAssertEqual(
            Set(result.actions.map(\.path)), [dd + "/gone", dd + "/stale", config.rootPath + "/Demo/xcode/gone", old])
        for path in [young, dd + "/offline", config.rootPath + "/Demo/xcode/offline"] {
            XCTAssertTrue(fm.fileExists(atPath: path))
        }
    }

    func testPinPreservesSettingsAndRejectsInvalidPlist() throws {
        let container = sandbox + "/Demo.xcodeproj"
        let dir = container + "/project.xcworkspace/xcuserdata/\(NSUserName()).xcuserdatad"
        try mkdir(dir)
        let settings = dir + "/WorkspaceSettings.xcsettings"
        let data = try PropertyListSerialization.data(fromPropertyList: ["other": [1, 2]], format: .binary, options: 0)
        try data.write(to: URL(fileURLWithPath: settings))
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: settings))
        defer { try? handle.close() }
        let result = try XcodeSupport.pin(config: config, container: container)
        XCTAssertEqual(try handle.readToEnd(), data)
        let updated = try XCTUnwrap(XcodeSupport.plist(settings))
        XCTAssertEqual(updated["other"] as? [Int], [1, 2])
        XCTAssertEqual(updated.count, 7)
        XCTAssertEqual(updated["CustomBuildProductsPath"] as? String, result.buildBase + "/Build/Products")
        let marker = result.buildBase + "/.eyebuild-xcode"
        XCTAssertTrue(fm.fileExists(atPath: marker))
        try fm.removeItem(atPath: marker)
        try write("invalid", settings)
        XCTAssertThrowsError(try XcodeSupport.pin(config: config, container: container))
        XCTAssertFalse(fm.fileExists(atPath: marker))
        XCTAssertEqual(try String(contentsOfFile: settings, encoding: .utf8), "invalid")
    }

    func testAllXcodeTargetsAndSourceContainment() throws {
        let output = config.rootPath + "/out"
        let source = config.rootPath + "/source"
        let good = ["SYMROOT": output, "OBJROOT": output, "SHARED_PRECOMPS_DIR": output]
        let ok = XcodeSupport.inspect(config: config, scheme: "Demo", source: source, settings: [good])
        XCTAssertEqual(
            ok.stdout,
            "scheme: Demo\nSYMROOT = \(output)\nOBJROOT = \(output)\nSHARED_PRECOMPS_DIR = \(output)\nresult: OK")
        XCTAssertEqual(ok.exitCode, 0)
        let bad = ["SYMROOT": source + "/Build", "OBJROOT": config.rootPath + "-other"]
        let result = XcodeSupport.inspect(config: config, scheme: "Demo", source: source, settings: [good, bad])
        XCTAssertEqual(result.targetCount, 2)
        XCTAssertEqual(result.exitCode, 3)
        XCTAssertEqual(result.problems.count, 3)
        XCTAssertTrue(result.stdout.contains("inside the source tree"))
        XCTAssertTrue(result.stdout.contains("result: FAIL"))
    }

    func testDoctorFixOnlyUnlockedManagedItems() throws {
        let previous = ProcessInfo.processInfo.environment["EYEBUILD_DOCTOR_SKIP_LAUNCHCTL"]
        setenv("EYEBUILD_DOCTOR_SKIP_LAUNCHCTL", "1", 1)
        defer {
            if let previous {
                setenv("EYEBUILD_DOCTOR_SKIP_LAUNCHCTL", previous, 1)
            } else {
                unsetenv("EYEBUILD_DOCTOR_SKIP_LAUNCHCTL")
            }
        }
        try mkdir(config.locksDir)
        let busy = try managed("busy")
        let idle = try managed("idle")
        let manual = config.rootPath + "/Demo/manual"
        for path in [busy, idle, manual] { try mkdir(path + "/go-cache") }
        let active = config.locksDir + "/xcodebuild-active.lock"
        let stale = config.locksDir + "/xcodebuild-stale.lock"
        for path in [active, stale, config.globalLockPath] { try write("", path) }
        let report = Doctor.runDoctor(
            config: config, fix: true, ledger: nil,
            isLockFileBusy: {
                $0 == active || $0 == busy + "/.eyebuild.lock"
            })
        XCTAssertEqual(
            report.checks.map(\.id),
            [
                "volume_mount", "launch_agent", "stale_hash_locks", "unmanaged_dirs",
                "source_build_leaks", "dead_xcode_pins", "legacy_go_caches", "shim_target", "stale_purpose_locks",
                "cache_size", "ledger_user_version",
            ])
        XCTAssertEqual(report.checks.first { $0.id == "unmanaged_dirs" }?.detail, manual)
        for path in [manual + "/go-cache", busy + "/go-cache", active, config.globalLockPath] {
            XCTAssertTrue(fm.fileExists(atPath: path))
        }
        XCTAssertFalse(fm.fileExists(atPath: stale))
        XCTAssertFalse(fm.fileExists(atPath: idle + "/go-cache"))
        try verifyView(Doctor.formatDoctor(report, json: false), Doctor.formatDoctor(report, json: true), limit: 11)
    }

    private func verifyView(_ text: String, _ json: String, limit: Int) throws {
        XCTAssertFalse(text.isEmpty)
        XCTAssertLessThanOrEqual(text.split(separator: "\n").count, limit)
        XCTAssertFalse(json.contains("\n"))
        XCTAssertNotEqual(json, "{}")
        _ = try JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
    }
    func testBackgroundCleanThrottleAndLockLifetime() throws {
        let l = try ledger()
        let script = sandbox + "/clean-stub"
        try write(
            """
            #!/bin/sh
            echo "$1 $2"
            echo "stderr" >&2
            sleep 0.4
            echo finished
            """, script)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script)
        l.setMeta("last_clean_at", value: String(now.timeIntervalSince1970))
        _ = CommandRunner.run(
            arguments: ["-p", "Demo", "dir", "trigger"], executablePath: script,
            environment: ["EYEBUILD_ROOT": config.rootPath])
        XCTAssertFalse(fm.fileExists(atPath: config.cleanLogPath))
        l.setMeta("last_clean_at", value: "0")
        func log() -> String { (try? String(contentsOfFile: config.cleanLogPath, encoding: .utf8)) ?? "" }
        _ = CommandRunner.run(
            arguments: ["-p", "Demo", "dir", "trigger"], executablePath: script,
            environment: ["EYEBUILD_ROOT": config.rootPath])
        for _ in 0..<200 where !log().contains("stderr") { usleep(10000) }
        XCTAssertTrue(log().contains("stderr"))
        _ = CommandRunner.run(
            arguments: ["-p", "Demo", "dir", "trigger"], executablePath: script,
            environment: ["EYEBUILD_ROOT": config.rootPath])
        for _ in 0..<200 where !log().contains("finished") { usleep(10000) }
        XCTAssertEqual(log(), "clean --background\nstderr\nfinished\n")
    }

    func testSchemeSelectionAndSwiftPMFallback() throws {
        let container = sandbox + "/Some-App.xcworkspace"
        try mkdir(container)
        let pin = try XcodeSupport.pin(config: config, container: container)
        let script = sandbox + "/xcodebuild"
        try write(
            """
            #!/bin/sh
            case "$1" in
              -list) echo '{"workspace":{"schemes":["Other","SomeApp-Package"]}}' ;;
              -showBuildSettings)
                if [ "$6" = missing ]; then
                  echo "error: does not contain a scheme named missing" >&2
                  exit 1
                fi
                echo '[]' ;;
              *) exit 2 ;;
            esac
            """, script)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script)
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["PATH"])
        setenv("PATH", sandbox + ":" + path, 1)
        defer { setenv("PATH", path, 1) }
        let result = try XcodeSupport.check(config: config, container: container, scheme: nil)
        XCTAssertEqual(result.sourceNote, " (workspace settings; SwiftPM scheme)")
        XCTAssertEqual(result.scheme, "SomeApp-Package")
        XCTAssertEqual(result.symroot, pin.buildBase + "/Build/Products")
        XCTAssertEqual(result.objroot, pin.buildBase + "/Build/Intermediates.noindex")
        XCTAssertThrowsError(try XcodeSupport.check(config: config, container: container, scheme: "missing")) {
            XCTAssertEqual($0 as? EyebuildError, .message("scheme 'missing' not found in " + container))
        }
    }

    func testRealFlockAndMarkerRefreshDuringClean() throws {
        let path = try managed("locked")
        let refreshed = try managed("newer")
        let fd = open(path + "/.eyebuild.lock", O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        let summary = try Cleaner.clean(
            config: config, dryRun: false,
            isLocked: { _, _, candidate in
                if candidate == refreshed { Paths.touchMarker(in: candidate) }
                return false
            }, derived: sandbox + "/DD")
        XCTAssertEqual(summary.skippedInUse, [path])
        XCTAssertTrue(summary.actions.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: refreshed))
        XCTAssertThrowsError(
            try Cleaner.removePurpose(config: config, project: "Demo", purpose: "locked", isLocked: unlocked))
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        XCTAssertEqual(
            try Cleaner.removePurpose(config: config, project: "Demo", purpose: "locked", isLocked: unlocked),
            "removed " + path)
    }

    func testPublicDryRunAndProjectFilter() throws {
        let path = try managed("old")
        let l = try ledger()
        let summary = try Cleaner.runClean(
            config: config, dryRun: true,
            isLocked: { _, _, candidate in
                candidate != path
            }, ledger: l)
        XCTAssertTrue(summary.actions.contains { $0.path == path && !$0.removed })
        XCTAssertTrue(fm.fileExists(atPath: path))
        XCTAssertNil(l.getMeta("last_clean_at"))
        let runs = [record(3600), record(3660), record(3720)]
        for var r in runs {
            r.exitCode = 1
            r.fingerprintSet = "earlier"
            r.durationMs = 10
            XCTAssertNotNil(l.recordRunStart(r))
        }
        XCTAssertEqual(l.recentRuns(project: "Demo", purpose: nil, limit: 10).count, 3)
        XCTAssertTrue(l.recentRuns(project: "Other", purpose: nil, limit: 10).isEmpty)
    }

    func testPhysicalSizeAndListMarkerInvalidation() throws {
        let path = try managed("bytes")
        try mkdir(path + "/nested")
        try write(String(repeating: "a", count: 16000), path + "/nested/file")
        try fm.linkItem(atPath: path + "/nested/file", toPath: path + "/copy")
        try fm.createSymbolicLink(atPath: path + "/external", withDestinationPath: sandbox)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/du")
        process.arguments = ["-sk", path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let line = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let kb = try XCTUnwrap(Int64(line.prefix(while: \.isNumber)))
        XCTAssertEqual(StorageSizes.walk(path), kb * 1024)
        let context = HostContext(config: config, executablePath: "", environment: [:], cwd: sandbox)
        var count = 0
        func list(_ args: [String]) throws {
            let status = try StorageCommands.dispatch(CLI.parse(args), context) {
                count += 1
                return StorageSizes.walk($0)
            }
            XCTAssertEqual(status, 0)
        }
        try list(["list", "--all"])
        try list(["list", "--all", "--json"])
        XCTAssertEqual(count, 1)
        Paths.touchMarker(in: path)
        try list(["list", "--all"])
        XCTAssertEqual(count, 2)
    }

    func testOrphansAndPurposeLocks() throws {
        try mkdir(config.locksDir)
        let path = try managed("live", days: 0)
        func lock(_ purpose: String) -> String {
            LockManager.purposeLockPath(config: config, project: "Demo", purpose: purpose)
        }
        for p in ["live", "idle", "busy"] { try write("", lock(p)) }
        try fm.createSymbolicLink(atPath: lock("link"), withDestinationPath: lock("live"))
        let fd = open(lock("busy"), O_RDWR)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        func clean(_ dry: Bool) throws {
            _ = try Cleaner.clean(config: config, dryRun: dry, isLocked: unlocked, derived: sandbox + "/dd")
        }
        try clean(true)
        XCTAssertTrue(fm.fileExists(atPath: lock("idle")))
        try clean(false)
        XCTAssertFalse(fm.fileExists(atPath: lock("idle")))
        for p in ["live", "busy", "link"] { XCTAssertTrue(fm.fileExists(atPath: lock(p))) }
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        try clean(false)
        XCTAssertFalse(fm.fileExists(atPath: lock("busy")))
        let active = open(lock("live"), O_RDWR)
        defer { close(active) }
        XCTAssertEqual(flock(active, LOCK_EX | LOCK_NB), 0)
        XCTAssertThrowsError(
            try Cleaner.removePurpose(config: config, project: "Demo", purpose: "live", isLocked: unlocked))
        XCTAssertEqual(flock(active, LOCK_UN), 0)
        XCTAssertEqual(
            try Cleaner.removePurpose(config: config, project: "Demo", purpose: "live", isLocked: unlocked),
            "removed " + path)
        XCTAssertFalse(fm.fileExists(atPath: lock("live")))
        XCTAssertTrue(Paths.isSymlink(lock("link")))
    }

    func testContainmentAndLockTypeGuards() throws {
        let path = try managed("live")
        let project = config.rootPath + "/Demo"
        try fm.createSymbolicLink(atPath: config.rootPath + "/Alias", withDestinationPath: project)
        XCTAssertThrowsError(
            try Cleaner.removePurpose(config: config, project: "Alias", purpose: "live", isLocked: unlocked))
        for name in ["..", "/outside", "Xcode"] {
            XCTAssertThrowsError(
                try Cleaner.removePurpose(config: config, project: "Demo", purpose: name, isLocked: unlocked))
        }
        for outside in [sandbox, project, path + "/extra"] {
            XCTAssertThrowsError(try Cleaner.verify(config, project: "Demo", purpose: "live", path: outside))
        }
        try fm.createSymbolicLink(atPath: path + "/.eyebuild.lock", withDestinationPath: path + "/.eyebuild")
        XCTAssertThrowsError(
            try Cleaner.removePurpose(config: config, project: "Demo", purpose: "live", isLocked: unlocked))
        try fm.removeItem(atPath: path + "/.eyebuild.lock")
        try mkdir(path + "/.eyebuild.lock")
        XCTAssertThrowsError(
            try Cleaner.removePurpose(config: config, project: "Demo", purpose: "live", isLocked: unlocked))
        XCTAssertTrue(fm.fileExists(atPath: path))
    }

    func testXcodeSettingsCacheAndBypass() throws {
        let container = sandbox + "/App.xcworkspace"
        try mkdir(container)
        let script = sandbox + "/xcodebuild"
        let calls = sandbox + "/calls"
        try write(
            """
            #!/bin/sh
            echo called >> "\(calls)"
            echo '[{"buildSettings":{"SYMROOT":"/bad","OBJROOT":"/bad","SHARED_PRECOMPS_DIR":"/bad"}}]'
            """, script)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script)
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["PATH"])
        setenv("PATH", sandbox + ":" + path, 1)
        defer { setenv("PATH", path, 1) }
        func check(_ count: Int, bypass: Bool = false) throws {
            let result = try XcodeSupport.check(config: config, container: container, scheme: "Demo", noCache: bypass)
            XCTAssertEqual(result.exitCode, 3)
            XCTAssertEqual(try String(contentsOfFile: calls, encoding: .utf8).split(separator: "\n").count, count)
        }
        try check(1)
        try check(1)
        try check(2, bypass: true)
        try write("<Workspace/>", container + "/contents.xcworkspacedata")
        try check(3)
        _ = try XcodeSupport.pin(config: config, container: container)
        try check(4)
        try check(4)
        let project = sandbox + "/Projects/Member.xcodeproj"
        try mkdir(project)
        try write(
            """
            <Workspace><Group location="group:Projects"><FileRef location="group:Member.xcodeproj"/></Group></Workspace>
            """, container + "/contents.xcworkspacedata")
        try write("one", project + "/project.pbxproj")
        try check(5)
        try write("two", project + "/project.pbxproj")
        try check(6)
        try write("one", sandbox + "/App.xcconfig")
        try check(7)
        try write("two", sandbox + "/App.xcconfig")
        try check(8)
        for (index, directory) in ["xcshareddata", "xcuserdata/me.xcuserdatad"].enumerated() {
            let schemes = project + "/" + directory + "/xcschemes"
            try mkdir(schemes)
            try write("scheme", schemes + "/Demo.xcscheme")
            try check(9 + index)
        }
        for skipped in [".git", ".build", "DerivedData"] {
            try mkdir(sandbox + "/" + skipped)
            try write("skip", sandbox + "/" + skipped + "/ignored.xcconfig")
        }
        try check(10)
        let alias = sandbox + "/Alias.xcworkspace"
        for target in ["App.xcworkspace", "./App.xcworkspace"] {
            try fm.createSymbolicLink(atPath: alias, withDestinationPath: target)
            _ = try XcodeSupport.check(config: config, container: alias, scheme: "Demo")
            _ = try XcodeSupport.check(config: config, container: alias, scheme: "Demo")
            try fm.removeItem(atPath: alias)
        }
        try check(12)
    }

    private func command(_ args: [String], reference: String? = nil, exit: Int32 = 0) throws -> (
        out: String, err: String
    ) {
        let shim = sandbox + "/eyebuild"
        if !fm.fileExists(atPath: shim) {
            let xbb = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "xbb")
            try fm.createSymbolicLink(atPath: shim, withDestinationPath: xbb.path)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: reference ?? shim)
        process.currentDirectoryURL = URL(fileURLWithPath: sandbox)
        process.arguments = ["-p", "Demo"] + args
        process.environment = [
            "EYEBUILD_ROOT": config.rootPath, "PATH": sandbox + ":/usr/bin:/bin",
            "EYEBUILD_DOCTOR_SKIP_LAUNCHCTL": "1", "EYEBUILD_MIN_FREE_GB": "0",
        ]
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let out = output.fileHandleForReading.readDataToEndOfFile()
        let err = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: err, as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, exit, "\(args) \(text)")
        return (String(decoding: out, as: UTF8.self), text)
    }

    func testOriginalEyebuildParity() throws {
        let reference =
            ProcessInfo.processInfo.environment["XBB_TEST_EYEBUILD"] ?? NSHomeDirectory() + "/.local/bin/eyebuild"
        try XCTSkipUnless(
            fm.isExecutableFile(atPath: reference)
                && URL(fileURLWithPath: Paths.realpathOrStandardized(reference)).lastPathComponent != "xbb",
            "Set XBB_TEST_EYEBUILD to the original eyebuild executable")
        _ = try managed("old")
        for args in [["list"], ["list", "--all", "--json"]] {
            XCTAssertEqual(try command(args).out, try command(args, reference: reference).out)
        }
        XCTAssertEqual(
            try command(["rm", "xcode"], exit: 1).err, try command(["rm", "xcode"], reference: reference, exit: 1).err)
    }

    func testShimParityAndExitCodes() throws {
        let path = try managed("old")
        let size = Paths.formatHumanSize(StorageSizes.walk(path))
        let list = try command(["list"])
        XCTAssertTrue(list.out.hasSuffix("  Demo/old\n"))
        let usage = try command(["usage", "--json"])
        let rows = try JSONDecoder().decode(StorageCommands.UsageJSON.self, from: Data(usage.out.utf8))
        XCTAssertEqual(rows.topDirectories.map(\.key), ["Demo/old"])
        XCTAssertEqual(rows.freeGB, Paths.freeGB(at: config.rootPath))
        XCTAssertEqual(rows.sharedCaches, [".cache": 0, ".pools": 0])
        let text = try command(["usage"]).out
        XCTAssertTrue(text.hasPrefix("Filesystem"))
        XCTAssertTrue(text.contains(" GB  .cache\n"))
        let dry = try command(["clean", "--dry-run"])
        XCTAssertEqual(dry.err, "would remove \(size) \(path) (unused for more than 3 days)\n")
        XCTAssertEqual(dry.out, "free: \(try XCTUnwrap(Paths.freeGB(at: config.rootPath)))GB on \(config.rootPath)\n")
        XCTAssertEqual(try command(["prune", "--all", "--days", "3"]).out, "removed \(path)\n")
        _ = try managed("old")
        XCTAssertEqual(
            try command(["rm", "old", "absent"]).out, "removed \(path)\nnot found: \(config.rootPath)/Demo/absent\n")
        XCTAssertEqual(try command(["list"]).out, "no managed build directories for Demo\n")
        _ = try command(["rm", "xcode"], exit: 1)
        let doctor = try command(["doctor", "--json"])
        let report = try JSONDecoder().decode(DoctorReport.self, from: Data(doctor.out.utf8))
        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.checks.count, 11)
        XCTAssertEqual(report.checks.last?.status, .ok)
        XCTAssertEqual(try command(["clean", "--background"]).out, "")
    }

    func testShimXcodeNoCacheAndPin() throws {
        let container = sandbox + "/App.xcworkspace"
        try mkdir(container)
        let script = sandbox + "/xcodebuild"
        try write(
            """
            #!/bin/sh
            echo called >> "\(sandbox)/calls"
            echo '[{"buildSettings":{"SYMROOT":"/bad","OBJROOT":"/bad","SHARED_PRECOMPS_DIR":"/bad"}}]'
            """, script)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script)
        let args = ["xcode-check", container, "App"]
        let result = try command(args, exit: 3)
        XCTAssertTrue(result.out.contains("result: FAIL"))
        let json = try command(args + ["--json"], exit: 3)
        XCTAssertFalse(try JSONDecoder().decode(XcodeCheckResult.self, from: Data(json.out.utf8)).ok)
        XCTAssertEqual(try command(args + ["--no-cache"], exit: 3).out, result.out)
        XCTAssertEqual(try String(contentsOfFile: sandbox + "/calls", encoding: .utf8), "called\ncalled\n")
        let pin = try command(["xcode-pin", container])
        XCTAssertTrue(pin.out.hasPrefix("pinned \(container)\n"))
        XCTAssertTrue(pin.err.contains("is not ignored by Git"))
    }

    func testRecentXcodeLedgerUseOverridesStalePoolMtime() throws {
        let l = try ledger()
        let build = try XCTUnwrap(CachePlan.xcodeBuildVersion())
        _ = CachePlan.prepare(
            .init(
                mode: .xcodebuild, rootPath: config.rootPath, project: "Demo", cwd: sandbox,
                callerArgs: [], environment: ["XBB_CAS": "1"]))
        XCTAssertNotNil(l.getMeta("xbb.xcode." + build))
        let pool = config.poolsDir + "/xcode/" + build
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: pool)
        _ = try Cleaner.clean(config: config, dryRun: false, isLocked: unlocked, ledger: l, derived: sandbox + "/dd")
        XCTAssertTrue(fm.fileExists(atPath: pool))
        l.setMeta("xbb.xcode." + build, value: "1")
        _ = try Cleaner.clean(config: config, dryRun: false, isLocked: unlocked, ledger: l, derived: sandbox + "/dd")
        XCTAssertTrue(fm.fileExists(atPath: pool))
        XCTAssertTrue(fm.fileExists(atPath: config.rootPath + "/.cache/v1/cas/" + build))
        let retired = config.poolsDir + "/xcode/19A001_retired"
        let active = config.poolsDir + "/xcode/18B100"
        let module = active + "/ModuleCache.noindex"
        try mkdir(retired)
        try mkdir(module)
        try write("used", module + "/child")
        for path in [retired, active, module] {
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: path)
        }
        _ = try Cleaner.clean(config: config, dryRun: false, isLocked: unlocked, ledger: nil, derived: sandbox + "/dd")
        XCTAssertTrue(fm.fileExists(atPath: retired))
        _ = try Cleaner.clean(config: config, dryRun: false, isLocked: unlocked, ledger: l, derived: sandbox + "/dd")
        XCTAssertFalse(fm.fileExists(atPath: retired))
        XCTAssertTrue(fm.fileExists(atPath: active))
        XCTAssertGreaterThan(try XCTUnwrap(l.getMeta("xbb.xcode.18B100").flatMap(Double.init)), 1)
    }

    func testDoctorLedgerMismatchAndSymlinkLock() throws {
        _ = try ledger()
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(config.sqlitePath, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA user_version=7", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let output = try command(["doctor", "--json"], exit: 1)
        let report = try JSONDecoder().decode(DoctorReport.self, from: Data(output.out.utf8))
        XCTAssertEqual(report.checks.last?.status, .fail)
        let live = try managed("live")
        let lock = LockManager.purposeLockPath(config: config, project: "Demo", purpose: "live")
        try mkdir(config.locksDir)
        try fm.createSymbolicLink(atPath: lock, withDestinationPath: live + "/.eyebuild")
        XCTAssertThrowsError(
            try Cleaner.removePurpose(config: config, project: "Demo", purpose: "live", isLocked: unlocked))
        XCTAssertTrue(fm.fileExists(atPath: live))
    }

    func testDoctorIsolatedRootAndCacheSize() throws {
        try mkdir(config.rootPath + "/.cache/v1/stat")
        try write(String(repeating: "x", count: 16384), config.rootPath + "/.cache/v1/stat/db")
        func checks() -> [DoctorCheck] {
            Doctor.runDoctor(config: config, fix: true, ledger: nil, isLockFileBusy: { _ in false }).checks
        }
        let launch = try XCTUnwrap(checks().first { $0.id == "launch_agent" })
        XCTAssertEqual(launch.status, .info)
        XCTAssertFalse(launch.fixable)
        XCTAssertEqual(checks().first { $0.id == "cache_size" }?.summary, Paths.formatHumanSize(0))
        let cas = config.rootPath + "/.cache/v1/cas"
        let blobs = config.rootPath + "/.cache/v1/xbb/0123456789abcdef/blobs"
        for directory in [cas, blobs] {
            try mkdir(directory)
            try write(String(repeating: "x", count: 8192), directory + "/data")
        }
        XCTAssertEqual(
            checks().first { $0.id == "cache_size" }?.summary,
            Paths.formatHumanSize(StorageSizes.walk(cas) + StorageSizes.walk(blobs)))
    }

    func testPlistCanonicalization() throws {
        let date = Date(timeIntervalSince1970: 123)
        let first = try XcodeSupport.preferenceData(["a": date, "b": [Data([1, 2]), ["style": 1], true] as [Any]])
        let second = try XcodeSupport.preferenceData(["b": [Data([1, 2]), ["style": 1], true] as [Any], "a": date])
        XCTAssertEqual(first, second)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(try JSONSerialization.jsonObject(with: first)))
        XCTAssertNotEqual(first, try XcodeSupport.preferenceData(["a": date, "b": Data([1, 2])]))
    }

    func testFullRunnerBypassAndExpiration() throws {
        let container = sandbox + "/App.xcworkspace"
        try mkdir(container)
        let calls = sandbox + "/calls"
        let script = sandbox + "/xcodebuild"
        try write(
            """
            #!/bin/sh
            echo called >> "\(calls)"
            echo '[{"buildSettings":{"SYMROOT":"/bad","OBJROOT":"/bad","SHARED_PRECOMPS_DIR":"/bad"}}]'
            """, script)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script)
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["PATH"])
        setenv("PATH", sandbox + ":" + path, 1)
        defer { setenv("PATH", path, 1) }
        func check(_ count: Int, flags: [String] = [], env: [String: String] = [:]) throws {
            let status = CommandRunner.run(
                arguments: ["xcode-check"] + flags + [container, "App"], readOnly: false,
                executablePath: "eyebuild",
                environment: env.merging(["EYEBUILD_ROOT": config.rootPath]) { _, new in new }, cwd: sandbox)
            XCTAssertEqual(status, 3)
            XCTAssertEqual(try String(contentsOfFile: calls, encoding: .utf8).split(separator: "\n").count, count)
        }
        try check(1)
        try check(1)
        try check(2, flags: ["--no-cache"])
        try check(3, env: ["XBB_XCODE_CHECK_NO_CACHE": "1"])
        try check(4, env: ["XBB_XCODE_CHECK_TTL_SECONDS": "0"])
        let stale = config.stateDir + "/xcode-check-" + String(repeating: "a", count: 64) + ".json"
        let unrelated = config.stateDir + "/xcode-check-not-owned.json"
        for file in [stale, unrelated] {
            try write("{}", file)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: file)
        }
        let previous = Set(try fm.contentsOfDirectory(atPath: config.stateDir))
        try write("<Workspace/>", container + "/contents.xcworkspacedata")
        try check(5)
        XCTAssertFalse(fm.fileExists(atPath: stale))
        let json = try XCTUnwrap(
            fm.contentsOfDirectory(atPath: config.stateDir).first {
                !previous.contains($0) && $0.hasPrefix("xcode-check-") && $0.hasSuffix(".json")
            })
        let entry = config.stateDir + "/" + json
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-86401)], ofItemAtPath: entry)
        try check(6)
        try check(6)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: entry)
        _ = try Cleaner.clean(config: config, dryRun: true, isLocked: unlocked, derived: sandbox + "/dd")
        XCTAssertTrue(fm.fileExists(atPath: entry))
        _ = try Cleaner.clean(config: config, dryRun: false, isLocked: unlocked, derived: sandbox + "/dd")
        XCTAssertFalse(fm.fileExists(atPath: entry))
        XCTAssertTrue(fm.fileExists(atPath: unrelated))
    }
}
