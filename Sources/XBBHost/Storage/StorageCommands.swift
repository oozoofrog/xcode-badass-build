import Darwin
import Foundation
import XBBCacheKit

public enum StorageCommands {
    public struct ListRow: Codable, Sendable, Equatable {
        public let project: String
        public let purpose: String
        public let key: String
        public let path: String
        public let sizeBytes: Int64
        public let sizeHuman: String
        public let lastUsed: String
        public let source: String?
    }

    public struct UsageJSON: Codable, Sendable, Equatable {
        public let root: String
        public let freeGB: Int?
        public let topDirectories: [ListRow]
        public let sharedCaches: [String: Int64]
    }

    public static func run(_ parsed: ParsedCLI, _ context: HostContext) -> Int32? {
        do {
            return try dispatch(parsed, context)
        } catch let err as EyebuildError {
            writeStderr(err.stderrLine + "\n")
            return err.exitCode
        } catch {
            writeStderr("eyebuild: \(error.localizedDescription)\n")
            return 1
        }
    }

    static func dispatch(_ parsed: ParsedCLI, _ context: HostContext, walker: (String) -> Int64 = StorageSizes.walk)
        throws -> Int32?
    {
        let config = context.config
        let cwd = context.cwd
        let projectOverride = parsed.projectOverride
        switch parsed.command {
        case .list(let all, let json):
            _ = try Paths.requireRoot(config)
            let scope: String? = all ? nil : try Paths.resolveProjectName(override: projectOverride, cwd: cwd)
            let dirs = try Paths.managedDirectories(config: config, projectFilter: scope)
            let sizes = StorageSizes(config: config)
            if json {
                let rows = dirs.map { d -> ListRow in
                    let bytes = sizes.bytes(d, walker: walker)
                    return ListRow(
                        project: d.project,
                        purpose: d.purpose,
                        key: d.key,
                        path: d.path,
                        sizeBytes: bytes,
                        sizeHuman: Paths.formatHumanSize(bytes),
                        lastUsed: Paths.formatListDate(d.marker.mtime),
                        source: d.marker.source
                    )
                }
                writeStdout(CompactJSON.encode(rows) + "\n")
                return 0
            }
            if dirs.isEmpty {
                let suffix = scope.map { " for \($0)" } ?? ""
                writeStdout("no managed build directories\(suffix)\n")
                return 0
            }
            for d in dirs {
                let bytes = sizes.bytes(d, walker: walker)
                let sizeStr = Paths.formatHumanSize(bytes)
                let paddedSize =
                    sizeStr.count >= 8 ? sizeStr : String(repeating: " ", count: 8 - sizeStr.count) + sizeStr
                let dateStr = Paths.formatListDate(d.marker.mtime)
                writeStdout("\(paddedSize)  \(dateStr)  \(d.key)\n")
            }
            return 0

        case .rm(let purposes):
            _ = try Paths.requireRoot(config)
            let project = try Paths.resolveProjectName(override: projectOverride, cwd: cwd)
            let ledger = Ledger.openBestEffort(config: config)
            for purpose in purposes {
                let msg = try Cleaner.removePurpose(
                    config: config,
                    project: project,
                    purpose: purpose,
                    isLocked: { proj, purp, path in
                        LockManager.isPurposeLockHeld(config: config, project: proj, purpose: purp, purposePath: path)
                    },
                    ledger: ledger
                )
                writeStdout(msg + "\n")
            }
            return 0

        case .prune(let days, let all):
            _ = try Paths.requireRoot(config)
            let scope: String? = all ? nil : try Paths.resolveProjectName(override: projectOverride, cwd: cwd)
            let ledger = Ledger.openBestEffort(config: config)
            let messages = try Cleaner.prune(
                config: config,
                projectFilter: scope,
                days: days,
                isLocked: { proj, purp, path in
                    LockManager.isPurposeLockHeld(config: config, project: proj, purpose: purp, purposePath: path)
                },
                ledger: ledger
            )
            for m in messages {
                writeStdout(m + "\n")
            }
            return 0

        case .usage(let json):
            _ = try Paths.requireRoot(config)
            let dirs = try Paths.managedDirectories(config: config, projectFilter: nil)
            let sizes = StorageSizes(config: config)
            let shared = StorageSizes.shared(config)
            let sized: [(ManagedDirectory, Int64)] =
                dirs
                .map { ($0, sizes.bytes($0, walker: walker)) }
                .sorted { $0.1 > $1.1 }
            let top = Array(sized.prefix(10))
            if json {
                let rows = top.map { d, bytes in
                    ListRow(
                        project: d.project,
                        purpose: d.purpose,
                        key: d.key,
                        path: d.path,
                        sizeBytes: bytes,
                        sizeHuman: Paths.formatHumanSize(bytes),
                        lastUsed: Paths.formatListDate(d.marker.mtime),
                        source: d.marker.source
                    )
                }
                writeStdout(
                    CompactJSON.encode(
                        UsageJSON(
                            root: config.rootPath, freeGB: Paths.freeGB(at: config.rootPath), topDirectories: rows,
                            sharedCaches: shared)) + "\n")
                return 0
            }
            let dfOut = runDF(paths: [config.rootPath, "/"])
            if !dfOut.isEmpty {
                writeStdout(dfOut)
            }
            for (d, bytes) in top {
                let gb = Double(bytes) / (1024.0 * 1024.0 * 1024.0)
                writeStdout(String(format: "%7.1f GB  %@\n", gb, d.key))
            }
            for key in shared.keys.sorted() {
                writeStdout(String(format: "%7.1f GB  %@\n", Double(shared[key] ?? 0) / 1_073_741_824, key))
            }
            return 0

        case .clean(let dryRun, let background):
            _ = try Paths.requireRoot(config)
            let ledger = Ledger.openBestEffort(config: config)
            var cleanLockFd: Int32 = -1
            if background {
                guard !Paths.isSymlink(config.locksDir), !Paths.isSymlink(config.cleanLockPath) else { return 0 }
                if isInheritedCleanLock(fd: 3, expectedPath: config.cleanLockPath) {
                    cleanLockFd = 3
                } else {
                    try? FileManager.default.createDirectory(atPath: config.locksDir, withIntermediateDirectories: true)
                    cleanLockFd = open(config.cleanLockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
                    guard cleanLockFd >= 0 else { return 0 }
                    if flock(cleanLockFd, LOCK_EX | LOCK_NB) != 0 {
                        close(cleanLockFd)
                        return 0
                    }
                }
            }
            defer {
                if cleanLockFd >= 0 {
                    _ = flock(cleanLockFd, LOCK_UN)
                    close(cleanLockFd)
                }
            }
            let summary = try Cleaner.runClean(
                config: config,
                dryRun: dryRun,
                keepPath: nil, environment: context.environment,
                isLocked: { proj, purp, path in
                    LockManager.isPurposeLockHeld(config: config, project: proj, purpose: purp, purposePath: path)
                },
                ledger: ledger
            )
            for action in summary.actions {
                if dryRun {
                    let sz = action.sizeBytes.map(Paths.formatHumanSize) ?? "?"
                    writeStderr("would remove \(sz) \(action.path) (\(action.reason))\n")
                } else if action.removed {
                    writeStderr("eyebuild: cleaned \(action.path) (\(action.reason))\n")
                }
            }
            if !background {
                let freeStr = summary.freeGB.map(String.init) ?? "?"
                writeStdout("free: \(freeStr)GB on \(summary.rootLabel)\n")
            }
            return 0
        case .xcodeCheck(let container, let scheme, let json):
            let res = try XcodeSupport.check(
                config: config, container: container, scheme: scheme,
                noCache: context.environment["XBB_XCODE_CHECK_NO_CACHE"] == "1")
            if json {
                writeStdout(CompactJSON.encode(res) + "\n")
            } else {
                writeStdout(res.stdout + "\n")
            }
            return res.exitCode

        case .xcodePin(let container):
            _ = try Paths.requireRoot(config)
            let res = try XcodeSupport.pin(config: config, container: container)
            if !res.gitIgnored {
                writeStderr("eyebuild: warning: \(res.settingsPath) is not ignored by Git\n")
            }
            writeStdout("pinned \(container)\n")
            writeStdout("  settings: \(res.settingsPath)\n")
            writeStdout("  builds:   \(res.buildBase)\n")
            writeStdout(
                "Close and reopen this project in Xcode before building, then run: eyebuild xcode-check '\(container)'\n"
            )
            return 0
        case .doctor(let fix, let json):
            let ledger = Ledger.openBestEffort(config: config)
            let report = Doctor.runDoctor(
                config: config,
                fix: fix,
                ledger: ledger,
                isLockFileBusy: { lockPath in
                    LockManager.probeHeld(path: lockPath)
                }
            )
            writeStdout(Doctor.formatDoctor(report, json: json) + "\n")
            return report.ok ? 0 : 1
        default: return nil
        }
    }

    private static func isInheritedCleanLock(fd: Int32, expectedPath: String) -> Bool {
        var fdStat = stat()
        var pathStat = stat()
        guard fstat(fd, &fdStat) == 0, lstat(expectedPath, &pathStat) == 0 else { return false }
        return fdStat.st_dev == pathStat.st_dev && fdStat.st_ino == pathStat.st_ino
    }

    private static func runDF(paths: [String]) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/df")
        proc.arguments = ["-h"] + paths
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            let text = String(data: data, encoding: .utf8) ?? ""
            // Deduplicate identical filesystem lines (e.g. when EYEBUILD_ROOT is on `/`)
            var seen = Set<String>()
            let unique = text.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
                let s = String(line)
                if s.isEmpty { return false }
                return seen.insert(s).inserted
            }
            return unique.joined(separator: "\n") + "\n"
        } catch {
            return ""
        }
    }

    private static func writeStdout(_ s: String) {
        if let data = s.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
        }
    }

    private static func writeStderr(_ s: String) {
        if let data = s.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}

// M1's ParsedCLI has no bypass field. Handle the extra flag at the shim entry
// point only. The normal parser still validates all other options and commands.
extension CommandRunner {
    public static func run(arguments: [String]) -> Int32 {
        var environment = ProcessInfo.processInfo.environment
        if arguments.contains("--no-cache") {
            let filtered = arguments.filter { $0 != "--no-cache" }
            if case .xcodeCheck = (try? CLI.parse(filtered))?.command {
                environment["XBB_XCODE_CHECK_NO_CACHE"] = "1"
                return run(arguments: filtered, environment: environment)
            }
        }
        return run(arguments: arguments, environment: environment)
    }
}
