import Darwin
import Foundation
import XBBCacheKit

public struct CleanAction: Codable, Sendable, Equatable {
    public let path: String
    public let reason: String
    public let sizeBytes: Int64?
    public let removed: Bool
}

public struct CleanSummary: Codable, Sendable, Equatable {
    public let dryRun: Bool
    public let actions: [CleanAction]
    public let skippedInUse: [String]
    public let freeGB: Int?
    public let rootLabel: String
}

public enum Cleaner {
    private static var fm: FileManager { .default }
    public typealias LockProbe = (_ project: String, _ purpose: String, _ path: String) -> Bool

    private static func checkVolume(_ config: EyebuildConfig) throws {
        if !config.explicitRoot && !Paths.isVolumeMounted() {
            throw EyebuildError.volumeNotMounted(EyebuildConfig.defaultVolume)
        }
    }

    static func verify(_ config: EyebuildConfig, project: String, purpose: String, path: String) throws {
        try Paths.validateName(project)
        try Paths.validateName(purpose)
        try Paths.assertPurposeDoesNotCollideWithXcodePins(purpose: purpose)
        try Paths.assertStrictContainment(
            rootPath: config.rootPath,
            projectPath: (path as NSString).deletingLastPathComponent, purposePath: path)
        guard Paths.readMarker(at: path + "/.eyebuild") != nil else {
            throw EyebuildError.unsafeOperation("'\(path)' was not created by eyebuild; remove it yourself if intended")
        }
    }

    static func whileIdle(_ lock: String, allowMissing: Bool, work: () throws -> Void) rethrows -> Bool {
        try CacheGC.whileIdle(lock, allowMissing: allowMissing, work: work)
    }

    // Preserve v2 and legacy lock ordering, holding both through the final marker check.
    static func whilePurposeIdle(
        _ config: EyebuildConfig, project: String, purpose: String,
        path: String, work: () throws -> Void
    ) rethrows -> Bool {
        guard !Paths.isSymlink(config.locksDir) else { return false }
        let lock = LockManager.purposeLockPath(config: config, project: project, purpose: purpose)
        var idle = false
        _ = try whileIdle(lock, allowMissing: true) {
            idle = try whileIdle(path + "/.eyebuild.lock", allowMissing: true, work: work)
        }
        return idle
    }

    static func existingLocks(_ config: EyebuildConfig) -> Set<String>? {
        // Preserve even unmarked directories. A failed listing is not proof of absence.
        var result = Set<String>()
        do {
            for project in try fm.contentsOfDirectory(atPath: config.rootPath) where !project.hasPrefix(".") {
                let parent = config.rootPath + "/" + project
                var info = stat()
                guard lstat(parent, &info) == 0 else { return nil }
                guard info.st_mode & S_IFMT == S_IFDIR else { continue }
                for purpose in try fm.contentsOfDirectory(atPath: parent) {
                    let path = LockManager.purposeLockPath(config: config, project: project, purpose: purpose)
                    result.insert((path as NSString).lastPathComponent)
                }
            }
        } catch { return nil }
        return result
    }

    private static func delete(
        _ config: EyebuildConfig, project: String, purpose: String,
        path: String, ledger: Ledger?
    ) throws {
        try verify(config, project: project, purpose: purpose, path: path)
        try fm.removeItem(atPath: path)
        rmdir((path as NSString).deletingLastPathComponent)
        ledger?.deletePurpose(project: project, purpose: purpose)
    }

    public static func removePurpose(
        config: EyebuildConfig, project: String, purpose: String,
        isLocked: LockProbe, ledger: Ledger? = nil
    ) throws -> String {
        try Paths.validateName(project)
        let path = try Paths.purposeDirectory(config: config, projectOverride: project, purpose: purpose).path
        try checkVolume(config)
        defer {
            // Reopen and lock even when no v2 lock existed at the start of rm.
            // A concurrently created lock must pass the same inode check.
            let lock = LockManager.purposeLockPath(config: config, project: project, purpose: purpose)
            if !Paths.isSymlink(config.locksDir) {
                _ = whileIdle(lock, allowMissing: false) {
                    var info = stat()
                    guard lstat(path, &info) != 0, errno == ENOENT, !Paths.isSymlink(config.locksDir) else { return }
                    unlink(lock)
                }
            }
        }
        guard fm.fileExists(atPath: path) || Paths.isSymlink(path) else { return "not found: \(path)" }
        try verify(config, project: project, purpose: purpose, path: path)
        guard !isLocked(project, purpose, path),
            try whilePurposeIdle(
                config, project: project, purpose: purpose, path: path,
                work: {
                    try delete(config, project: project, purpose: purpose, path: path, ledger: ledger)
                })
        else {
            throw EyebuildError.unsafeOperation("refusing to remove '\(path)': build is currently active")
        }
        return "removed \(path)"
    }

    private static func unused(_ dir: ManagedDirectory, ledger: Ledger?, days: Int, now: Date) -> Bool {
        guard let marker = Paths.readMarker(at: dir.markerPath) else { return false }
        let last = ledger?.purposeLastUsed(project: dir.project, purpose: dir.purpose) ?? 0
        return days == 0
            || max(marker.mtime.timeIntervalSince1970, last) < now.timeIntervalSince1970 - Double(days) * 86400
    }

    public static func prune(
        config: EyebuildConfig, projectFilter: String?, days: Int, isLocked: LockProbe,
        ledger: Ledger? = nil, now: Date = Date()
    ) throws -> [String] {
        if let projectFilter { try Paths.validateName(projectFilter) }
        guard days >= 0 else { throw EyebuildError.usage("--days needs a non-negative number") }
        try checkVolume(config)
        var lines = [String]()
        for dir in try Paths.managedDirectories(config: config, projectFilter: projectFilter) {
            guard unused(dir, ledger: ledger, days: days, now: now),
                !isLocked(dir.project, dir.purpose, dir.path)
            else { continue }
            _ = try whilePurposeIdle(config, project: dir.project, purpose: dir.purpose, path: dir.path) {
                guard unused(dir, ledger: ledger, days: days, now: now) else { return }
                try delete(config, project: dir.project, purpose: dir.purpose, path: dir.path, ledger: ledger)
                lines.append("removed " + dir.path)
            }
        }
        return lines
    }

    static func directories(_ parent: String) -> [String] {
        guard !Paths.isSymlink(parent) else { return [] }
        return ((try? fm.contentsOfDirectory(atPath: parent)) ?? []).sorted().filter { name in
            var isDir: ObjCBool = false
            let path = parent + "/" + name
            return !name.hasPrefix(".") && !Paths.isSymlink(path) && fm.fileExists(atPath: path, isDirectory: &isDir)
                && isDir.boolValue
        }
    }

    // nil means the volume or checkout cannot be checked safely.
    private static func workspaceExists(_ path: String) -> Bool? {
        guard path.hasPrefix("/"), !path.contains("\0"), !(path as NSString).pathComponents.contains("..") else {
            return nil
        }
        let parts = path.split(separator: "/")
        if parts.first == "Volumes" {
            guard parts.count > 1, Paths.isVolumeMounted(at: "/Volumes/" + parts[1]) else { return nil }
        }
        var st = stat()
        if stat(path, &st) == 0 { return true }
        return errno == ENOENT ? false : nil
    }

    private static func isDeadPin(_ path: String) -> Bool {
        let marker = path + "/.eyebuild-xcode"
        guard Paths.readMarker(at: marker) != nil,
            let contents = try? String(contentsOfFile: marker, encoding: .utf8),
            let line = contents.split(separator: "\n").first(where: { $0.hasPrefix("workspace=") })
        else { return false }
        return workspaceExists(String(line.dropFirst("workspace=".count))) == false
    }

    static func deadPins(_ config: EyebuildConfig) -> [(project: String, path: String)] {
        var pins = [(String, String)]()
        let root = Paths.realpathOrStandardized(config.rootPath)
        for project in directories(root) {
            let parent = root + "/" + project + "/xcode"
            for name in directories(parent) {
                let path = parent + "/" + name
                guard isDeadPin(path) else { continue }
                pins.append((project, path))
            }
        }
        return pins
    }

    public static func runClean(
        config: EyebuildConfig, dryRun: Bool, keepPath: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment, isLocked: LockProbe, ledger: Ledger? = nil,
        now: Date = Date()
    ) throws -> CleanSummary {
        let custom =
            UserDefaults.standard.persistentDomain(forName: "com.apple.dt.Xcode")?["IDECustomDerivedDataLocation"]
            as? String
        let derived =
            custom.flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
            ?? NSHomeDirectory() + "/Library/Developer/Xcode/DerivedData"
        return try clean(
            config: config, dryRun: dryRun, keepPath: keepPath, isLocked: isLocked,
            ledger: ledger, now: now, derived: config.explicitRoot ? "" : derived, environment: environment)
    }

    static func clean(
        config: EyebuildConfig, dryRun: Bool, keepPath: String? = nil, isLocked: LockProbe,
        ledger: Ledger? = nil, now: Date = Date(), derived: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> CleanSummary {
        try checkVolume(config)
        var actions = [CleanAction]()
        var skipped = [String]()
        let keep = keepPath.map(Paths.realpathOrStandardized)
        let dirs = try Paths.managedDirectories(config: config)

        func consider(
            _ path: String, project: String, purpose: String, reason: String,
            eligible: () -> Bool, remove: () throws -> Void
        ) throws {
            guard Paths.realpathOrStandardized(path) != keep else { return }
            guard !isLocked(project, purpose, path) else {
                skipped.append(path)
                return
            }
            let idle = try whilePurposeIdle(config, project: project, purpose: purpose, path: path) {
                guard !Paths.isSymlink(path), Paths.realpathOrStandardized(path) == path, eligible() else { return }
                let size = dryRun ? StorageSizes.walk(path) : nil
                if !dryRun { try remove() }
                actions.append(CleanAction(path: path, reason: reason, sizeBytes: size, removed: !dryRun))
            }
            if !idle { skipped.append(path) }
        }

        func managed(_ dir: ManagedDirectory, days: Int, reason: String) throws {
            try verify(config, project: dir.project, purpose: dir.purpose, path: dir.path)
            try consider(
                dir.path, project: dir.project, purpose: dir.purpose, reason: reason,
                eligible: {
                    unused(dir, ledger: ledger, days: days, now: now)
                }
            ) {
                try delete(config, project: dir.project, purpose: dir.purpose, path: dir.path, ledger: ledger)
            }
        }

        var remaining = [ManagedDirectory]()
        for dir in dirs {
            if unused(dir, ledger: ledger, days: config.keepDays, now: now) {
                try managed(dir, days: config.keepDays, reason: "unused for more than \(config.keepDays) days")
            } else {
                remaining.append(dir)
            }
        }

        let root = Paths.realpathOrStandardized(config.rootPath)
        let cache = Paths.realpathOrStandardized(derived)
        if derived.hasPrefix("/"), cache != "/", !Paths.isSymlink(derived),
            cache != root, !cache.hasPrefix(root + "/"), !root.hasPrefix(cache + "/")
        {
            for name in directories(cache) {
                let path = cache + "/" + name
                let info = path + "/info.plist"
                guard let metadata = Paths.readMarker(at: info),
                    let workspace = XcodeSupport.plist(info)?["WorkspacePath"] as? String,
                    let exists = workspaceExists(workspace)
                else { continue }
                let age = now.timeIntervalSince(metadata.mtime)
                guard !exists || age > Double(config.xcodeKeepDays) * 86400 else { continue }
                let reason =
                    exists
                    ? "Xcode cache unused for more than \(config.xcodeKeepDays) days" : "project no longer exists"
                try consider(
                    path, project: name, purpose: "xcode", reason: reason,
                    eligible: {
                        Paths.readMarker(at: info)?.mtime == metadata.mtime && workspaceExists(workspace) == exists
                    }
                ) {
                    try fm.removeItem(atPath: path)
                }
            }
        }
        for pin in deadPins(config) {
            try consider(
                pin.path, project: pin.project, purpose: "xcode", reason: "pinned checkout no longer exists",
                eligible: { isDeadPin(pin.path) }
            ) {
                try fm.removeItem(atPath: pin.path)
            }
        }

        if let free = Paths.freeGB(at: config.rootPath), free < config.minFreeGB {
            for dir in remaining where unused(dir, ledger: ledger, days: 1, now: now) {
                try managed(dir, days: 1, reason: "less than \(config.minFreeGB)GB free")
            }
        }
        let gc = CacheGC(layout: CacheLayout(root: config.rootPath, environment: environment))
        func report(_ path: String, _ reason: String) {
            actions.append(
                CleanAction(
                    path: path, reason: reason,
                    sizeBytes: dryRun ? StorageSizes.walk(path) : nil, removed: !dryRun))
        }
        gc.trim(
            keepDays: config.xcodeKeepDays, now: now, dryRun: dryRun,
            inUse: { ledger?.liveLeases().isEmpty != true },
            lastSeen: { ledger?.getMeta("xbb.xcode." + $0).flatMap(Double.init) },
            seed: { ledger?.setMeta("xbb.xcode." + $0, value: String($1)) }, report: report)
        for path in gc.orphanLocks(existing: { existingLocks(config) }, remove: !dryRun) {
            report(path, "orphan purpose lock")
        }
        if !dryRun {
            XcodeSupport.pruneExpired(config, environment: environment, now: now)
            ledger?.setMeta("last_clean_at", value: String(now.timeIntervalSince1970))
            ledger?.pruneOldRuns(olderThanDays: 30)
        }
        return CleanSummary(
            dryRun: dryRun, actions: actions, skippedInUse: skipped,
            freeGB: Paths.freeGB(at: config.rootPath),
            rootLabel: config.explicitRoot ? config.rootPath : EyebuildConfig.defaultVolume)
    }

}
