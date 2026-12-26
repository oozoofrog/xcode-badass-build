import Darwin
import Foundation
import SQLite3
import XBBCacheKit

public enum Doctor {
    private static var domain: String { "gui/\(getuid())" }

    private static func launchctl(_ args: [String]) -> Bool {
        guard ProcessInfo.processInfo.environment["EYEBUILD_DOCTOR_SKIP_LAUNCHCTL"] != "1" else { return false }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return false }
        proc.waitUntilExit()
        return proc.terminationStatus == 0
    }

    public static func isLaunchAgentLoaded(label: String = "com.oozoofrog.eyebuild.clean") -> Bool {
        launchctl(["print", domain + "/" + label])
    }

    public static func launchAgentPlistPath() -> String {
        NSHomeDirectory() + "/Library/LaunchAgents/com.oozoofrog.eyebuild.clean.plist"
    }

    private static func launchCheck(fix: Bool, now: Date) -> DoctorCheck {
        let path = launchAgentPlistPath()
        let exists = FileManager.default.fileExists(atPath: path)
        var loaded = isLaunchAgentLoaded()
        let fixable = exists && !loaded
        if fix && fixable && launchctl(["bootstrap", domain, path]) { loaded = isLaunchAgentLoaded() }
        let log = NSHomeDirectory() + "/Library/Logs/eyebuild-clean.log"
        let attrs = try? FileManager.default.attributesOfItem(atPath: log)
        let modified = attrs?[.modificationDate] as? Date
        let fresh = modified.map { now.timeIntervalSince($0) < 2 * 86400 } ?? false
        let summary =
            "plist \(exists ? "present" : "missing"), \(loaded ? "loaded" : "unloaded"), log \(fresh ? "fresh" : "stale or missing")"
        return DoctorCheck(
            id: "launch_agent", status: exists && loaded && fresh ? .ok : .warn,
            summary: summary, detail: log, fixable: fixable, fixed: fixable && loaded,
            action: fixable && !loaded ? "eyebuild doctor --fix" : nil)
    }

    public static func runDoctor(
        config: EyebuildConfig, fix: Bool, ledger: Ledger?,
        isLockFileBusy: (String) -> Bool, now: Date = Date()
    ) -> DoctorReport {
        let fm = FileManager.default
        let mounted = config.explicitRoot || Paths.isVolumeMounted()
        let free = mounted ? Paths.freeGB(at: config.rootPath) : nil
        let label = config.explicitRoot ? "explicit EYEBUILD_ROOT" : (mounted ? "mounted" : "not mounted")
        let volumeStatus: Severity = !mounted ? .fail : ((free ?? -1) < config.minFreeGB ? .warn : .ok)
        var checks = [
            DoctorCheck(
                id: "volume_mount", status: volumeStatus,
                summary: "\(label) \(config.rootPath), \(free.map(String.init) ?? "?")GB free"),
            config.explicitRoot && Paths.realpathOrStandardized(config.rootPath) != EyebuildConfig.defaultRoot
                ? DoctorCheck(id: "launch_agent", status: .info, summary: "skipped for explicit build root")
                : launchCheck(fix: fix, now: now),
        ]
        func inventory(_ id: String, _ paths: [String], removed: Int = 0, fixable: Bool = false, action: String? = nil)
        {
            let left = paths.count - removed
            checks.append(
                DoctorCheck(
                    id: id, status: left > 0 ? .warn : .ok,
                    summary: "\(paths.count) found" + (removed > 0 ? ", \(removed) removed" : ""),
                    detail: paths.isEmpty ? nil : paths.sorted().joined(separator: "\n"),
                    fixable: fixable && !paths.isEmpty, fixed: removed > 0,
                    action: left > 0 ? action : nil))
        }

        var locks = [String]()
        var removedLocks = 0
        if mounted && !Paths.isSymlink(config.locksDir) {
            for name in (try? fm.contentsOfDirectory(atPath: config.locksDir)) ?? [] {
                let path = config.locksDir + "/" + name
                var st = stat()
                guard name.hasPrefix("xcodebuild-"), name.hasSuffix(".lock"),
                    lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG
                else { continue }
                locks.append(path)
                if fix && !isLockFileBusy(path) {
                    _ = Cleaner.whileIdle(path, allowMissing: false) {
                        if !Paths.isSymlink(config.locksDir), unlink(path) == 0 { removedLocks += 1 }
                    }
                }
            }
        }
        inventory("stale_hash_locks", locks, removed: removedLocks, fixable: true, action: "eyebuild doctor --fix")

        var unmanaged = [String]()
        let root = Paths.realpathOrStandardized(config.rootPath)
        if mounted {
            for project in Cleaner.directories(root) {
                let parent = root + "/" + project
                for purpose in Cleaner.directories(parent) where purpose.lowercased() != "xcode" {
                    let path = parent + "/" + purpose
                    if Paths.readMarker(at: path + "/.eyebuild") == nil { unmanaged.append(path) }
                }
            }
        }
        inventory("unmanaged_dirs", unmanaged, action: "Review unmanaged directories manually")

        func quote(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let recent = ledger?.recentRuns(project: nil, purpose: nil, limit: 500) ?? []
        let repos = Set(Set(recent.map(\.cwd)).compactMap { Paths.gitTopLevel(cwd: $0) })
        var leaks = [String]()
        var advice = [String]()
        for repo in repos.sorted() {
            let build = repo + "/Build"
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: build, isDirectory: &isDir), isDir.boolValue, !Paths.isSymlink(build) else {
                continue
            }
            leaks.append(build)
            let containers = Cleaner.directories(repo).filter {
                $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace")
            }
            let pin = containers.first.map { quote(repo + "/" + $0) } ?? "<container>"
            advice.append("Verify generated files before rm -rf -- \(quote(build)), then eyebuild xcode-pin \(pin)")
        }
        inventory("source_build_leaks", leaks, action: advice.joined(separator: "\n"))
        inventory(
            "dead_xcode_pins", mounted ? Cleaner.deadPins(config).map(\.path) : [], action: "eyebuild clean --dry-run")

        var caches = [String]()
        var removedCaches = 0
        if mounted && config.poolsEnabled {
            for dir in (try? Paths.managedDirectories(config: config)) ?? [] {
                let cache = dir.path + "/go-cache"
                var isDir: ObjCBool = false
                guard !Paths.isSymlink(cache), fm.fileExists(atPath: cache, isDirectory: &isDir), isDir.boolValue else {
                    continue
                }
                caches.append(cache)
                let lock = dir.path + "/.eyebuild.lock"
                guard fix, !isLockFileBusy(lock) else { continue }
                _ = Cleaner.whilePurposeIdle(config, project: dir.project, purpose: dir.purpose, path: dir.path) {
                    guard
                        (try? Cleaner.verify(config, project: dir.project, purpose: dir.purpose, path: dir.path))
                            != nil,
                        !Paths.isSymlink(cache)
                    else { return }
                    if (try? fm.removeItem(atPath: cache)) != nil { removedCaches += 1 }
                }
            }
        }
        inventory("legacy_go_caches", caches, removed: removedCaches, fixable: true, action: "eyebuild doctor --fix")
        let shim = NSHomeDirectory() + "/.local/bin/eyebuild"
        let target = Paths.realpathOrStandardized(shim)
        let valid = fm.isExecutableFile(atPath: target) && (target as NSString).lastPathComponent == "xbb"
        checks.append(DoctorCheck(id: "shim_target", status: valid ? .ok : .warn, summary: target))
        let layout = CacheLayout(root: config.rootPath)
        let stale =
            mounted ? CacheGC(layout: layout).orphanLocks(existing: { Cleaner.existingLocks(config) }, remove: fix) : []
        inventory(
            "stale_purpose_locks", stale, removed: fix ? stale.count : 0, fixable: true, action: "eyebuild doctor --fix"
        )
        let size = mounted ? CacheGC(layout: layout).cacheBytes(measure: StorageSizes.walk) : 0
        checks.append(
            DoctorCheck(
                id: "cache_size", status: size > layout.limitBytes ? .warn : .ok,
                summary: Paths.formatHumanSize(size)))
        var version: Int32?
        if mounted { StorageSizes.read(config, sql: "PRAGMA user_version") { version = sqlite3_column_int($0, 0) } }
        checks.append(
            DoctorCheck(
                id: "ledger_user_version", status: version == 1 ? .ok : (version == nil ? .warn : .fail),
                summary: version.map(String.init) ?? "unavailable"))
        return DoctorReport(ok: !checks.contains { $0.status == .fail }, root: config.rootPath, checks: checks)
    }

    public static func formatDoctor(_ report: DoctorReport, json: Bool) -> String {
        if json { return CompactJSON.encode(report) }
        return report.checks.map { check in
            var line = "[\(check.status.rawValue)] \(check.id) \(check.summary)"
            if let detail = check.detail {
                line += " " + detail.split(separator: "\n").prefix(3).joined(separator: ", ")
            }
            if let action = check.action { line += " → " + action }
            return line.split(whereSeparator: \.isNewline).joined(separator: " ")
        }.joined(separator: "\n")
    }

}
