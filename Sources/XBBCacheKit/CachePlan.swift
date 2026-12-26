import CryptoKit
import Darwin
import Foundation
import SQLite3

public struct CacheRequest: Sendable {
    public enum Mode: Sendable { case run, xcodebuild, swift }
    public let mode: Mode
    public let rootPath: String
    public let project: String
    public let cwd: String
    public let callerArgs: [String]
    public let environment: [String: String]

    public init(
        mode: Mode, rootPath: String, project: String, cwd: String, callerArgs: [String], environment: [String: String]
    ) {
        self.mode = mode
        self.rootPath = rootPath
        self.project = project
        self.cwd = cwd
        self.callerArgs = callerArgs
        self.environment = environment
    }

    var poolsDir: String { (rootPath as NSString).appendingPathComponent(".pools") }
    var locksDir: String { (rootPath as NSString).appendingPathComponent(".locks") }
    var poolsEnabled: Bool { environment["EYEBUILD_POOLS"] != "0" }
    var sharedSPMEnabled: Bool { environment["EYEBUILD_SHARED_SPM"] == "1" }
    var indexStoreEnabled: Bool { environment["EYEBUILD_INDEX"] == "1" }
}

public struct CacheInjection: Sendable, Equatable {
    public var xcodeFlags: [String] = []
    public var xcodeSettings: [String] = []
    public var swiftArguments: [String] = []
    public var environment: [String: String] = [:]
    public var lockPaths: [String] = []
    public var poolsUsed: [String] = []

    public init() {}
}

public enum CachePlan {
    public static func prepare(_ request: CacheRequest) -> CacheInjection {
        guard request.poolsEnabled else { return CacheInjection() }
        var injection = CacheInjection()
        switch request.mode {
        case .swift:
            let indexFlags = ["--enable-index-store", "--disable-index-store", "--auto-index-store"]
            if let command = request.callerArgs.first, ["build", "test", "run"].contains(command),
                !request.indexStoreEnabled, !request.callerArgs.contains(where: indexFlags.contains)
            {
                injection.swiftArguments = ["--disable-index-store"]
            }
            return injection
        case .run:
            if request.environment["GOCACHE", default: ""].isEmpty {
                let path = (request.poolsDir as NSString).appendingPathComponent("go-build")
                if CacheLayout(root: request.rootPath).safe(URL(fileURLWithPath: path)), ensureDirectory(path) {
                    injection.environment["GOCACHE"] = path
                    injection.poolsUsed.append("go-build")
                }
            }
            return injection
        case .xcodebuild:
            return prepareXcode(request, project: request.project, cwd: request.cwd, callerArgs: request.callerArgs)
        }
    }

    private static func prepareXcode(
        _ config: CacheRequest, project: String, cwd: String, callerArgs: [String]
    ) -> CacheInjection {
        var injection = CacheInjection()

        let layout = CacheLayout(root: config.rootPath, environment: config.environment)
        func prepare(_ path: String) -> Bool {
            layout.safe(URL(fileURLWithPath: path)) && ensureDirectory(path)
        }
        if let build = xcodeBuildVersion(environment: config.environment) {
            let xcodePoolRoot = [config.poolsDir, "xcode", build]
                .reduce("") { ($0 as NSString).appendingPathComponent($1) }
            if !hasSetting("MODULE_CACHE_DIR", in: callerArgs) {
                let path = (xcodePoolRoot as NSString).appendingPathComponent("ModuleCache.noindex")
                if prepare(path) {
                    injection.xcodeSettings.append("MODULE_CACHE_DIR=\(path)")
                    injection.poolsUsed.append("xcode-modulecache")
                }
            }
            if !hasSetting("SDK_EXPLICIT_MODULES_OUTPUT_PATH", in: callerArgs) {
                let path = (xcodePoolRoot as NSString).appendingPathComponent("SDKExplicitPrecompiledModules")
                if prepare(path) {
                    injection.xcodeSettings.append("SDK_EXPLICIT_MODULES_OUTPUT_PATH=\(path)")
                    injection.poolsUsed.append("xcode-sdk-modules")
                }
            }
            if !hasSetting("SDK_STAT_CACHE_DIR", in: callerArgs) {
                if prepare(xcodePoolRoot) {
                    injection.xcodeSettings.append("SDK_STAT_CACHE_DIR=\(xcodePoolRoot)")
                    injection.poolsUsed.append("xcode-sdk-statcache")
                }
            }
            if config.environment["XBB_CAS"] == "1",
                !hasSetting("COMPILATION_CACHE_ENABLE_CACHING", in: callerArgs),
                !hasSetting("COMPILATION_CACHE_CAS_PATH", in: callerArgs)
            {
                if (try? layout.prepare(layout.cas(build))) != nil {
                    injection.xcodeSettings += [
                        "COMPILATION_CACHE_ENABLE_CACHING=YES",
                        "COMPILATION_CACHE_CAS_PATH=" + layout.cas(build).path,
                    ]
                    injection.poolsUsed.append("xcode-cas")
                    _ = utimes(layout.cas(build).path, nil)
                }
            }
            if !injection.poolsUsed.isEmpty { markUsed(build, layout: layout) }
            if injection.poolsUsed.contains(where: { $0 != "xcode-cas" }) {
                _ = utimes(xcodePoolRoot, nil)
            }
        }

        if !config.indexStoreEnabled, !hasSetting("COMPILER_INDEX_STORE_ENABLE", in: callerArgs) {
            injection.xcodeSettings.append("COMPILER_INDEX_STORE_ENABLE=NO")
        }

        if config.sharedSPMEnabled, !callerArgs.contains("-clonedSourcePackagesDirPath"),
            isSafePathComponent(project),
            let resolved = locatePackageResolved(cwd: cwd, callerArgs: callerArgs),
            let data = FileManager.default.contents(atPath: resolved)
        {
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(8)
            var path = (config.poolsDir as NSString).appendingPathComponent("spm")
            path = (path as NSString).appendingPathComponent(project)
            path = (path as NSString).appendingPathComponent(String(digest))
            if prepare(path) {
                injection.xcodeFlags += ["-clonedSourcePackagesDirPath", path]
                injection.lockPaths.append(
                    (config.locksDir as NSString).appendingPathComponent("pool-spm-\(project)-\(digest).lock")
                )
                injection.poolsUsed.append("spm")
            }
        }
        return injection
    }

    // M1 records pool names but no build ID. Add a last-use marker to its existing
    // meta table, without creating a ledger or blocking builds on a busy writer.
    private static func markUsed(_ build: String, layout: CacheLayout) {
        let path = layout.root.appending(path: ".state/eyebuild.sqlite")
        guard layout.safe(path), FileManager.default.fileExists(atPath: path.path) else { return }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else {
            return
        }
        var statement: OpaquePointer?
        let sql = "INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, "xbb.xcode." + build, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_double(statement, 2, Date().timeIntervalSince1970)
        sqlite3_step(statement)
    }

    // MARK: Xcode build version

    private final class VersionCache: @unchecked Sendable {
        private let mutex = NSLock()
        private var entries: [String: String?] = [:]

        func value(for key: String, compute: () -> String?) -> String? {
            mutex.lock()
            defer { mutex.unlock() }
            if let cached = entries[key] { return cached }
            let computed = compute()
            entries[key] = .some(computed)
            return computed
        }
    }

    private static let versionCache = VersionCache()

    /// `ProductBuildVersion` of the selected Xcode (e.g. `17A400`). Read straight from
    /// `Xcode.app/Contents/version.plist` (no subprocess); `xcodebuild -version` is only a fallback.
    /// Cached per developer directory for the life of the process.
    public static func xcodeBuildVersion(environment: [String: String] = ProcessInfo.processInfo.environment) -> String?
    {
        let developerDir = environment["DEVELOPER_DIR"].flatMap { $0.isEmpty ? nil : $0 } ?? selectedDeveloperDir()
        return versionCache.value(for: developerDir ?? "") {
            if let developerDir, let fast = buildVersionFromPlist(developerDir: developerDir) {
                return fast
            }
            return buildVersionFromXcodebuild()
        }
    }

    public static func selectedDeveloperDir() -> String? {
        if let env = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !env.isEmpty { return env }
        // `xcode-select -p` is just this symlink.
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = readlink("/var/db/xcode_select_link", &buffer, buffer.count - 1)
        guard length > 0 else { return selectedByTool }
        return String(decoding: buffer.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static let selectedByTool: String? = {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        proc.arguments = ["-p"]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }()

    private static func buildVersionFromPlist(developerDir: String) -> String? {
        var url = URL(fileURLWithPath: developerDir, isDirectory: true)
        // <Xcode.app>/Contents/Developer → <Xcode.app>/Contents/version.plist
        for _ in 0..<3 {
            let plist = url.deletingLastPathComponent().appendingPathComponent("version.plist")
            if let data = try? Data(contentsOf: plist),
                let object = try? PropertyListSerialization.propertyList(from: data, format: nil),
                let dict = object as? [String: Any],
                let build = dict["ProductBuildVersion"] as? String, isSafePathComponent(build)
            {
                return build
            }
            url = url.deletingLastPathComponent()
        }
        return nil
    }

    private static func buildVersionFromXcodebuild() -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcodebuild")
        proc.arguments = ["-version"]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") where line.hasPrefix("Build version ")
        {
            let build = String(line.dropFirst("Build version ".count)).trimmingCharacters(in: .whitespaces)
            return isSafePathComponent(build) ? build : nil
        }
        return nil
    }

    // MARK: Helpers

    private static func hasSetting(_ key: String, in args: [String]) -> Bool {
        args.contains { $0.hasPrefix("\(key)=") }
    }

    private static func isSafePathComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".."
            && value.unicodeScalars.allSatisfy {
                $0.isASCII
                    && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || $0 == "." || $0 == "_" || $0 == "-")
            }
    }

    private static func ensureDirectory(_ path: String) -> Bool {
        var info = stat()
        if lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK { return false }
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            return true
        } catch {
            return false
        }
    }

    /// `Package.resolved` of the build's container: next to `cwd`, inside the explicit `-workspace` /
    /// `-project`, or inside the first workspace/project found in `cwd`.
    private static func locatePackageResolved(cwd: String, callerArgs: [String]) -> String? {
        let fm = FileManager.default
        func absolute(_ path: String) -> String {
            path.hasPrefix("/") ? path : (cwd as NSString).appendingPathComponent(path)
        }
        func resolvedInside(container: String) -> String? {
            let ext = (container as NSString).pathExtension
            let candidates: [String]
            if ext == "xcworkspace" {
                candidates = [(container as NSString).appendingPathComponent("xcshareddata/swiftpm/Package.resolved")]
            } else if ext == "xcodeproj" {
                candidates = [
                    (container as NSString).appendingPathComponent(
                        "project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
                ]
            } else {
                candidates = []
            }
            return candidates.first { fm.fileExists(atPath: $0) }
        }

        var containers: [String] = []
        for flag in ["-workspace", "-project"] {
            if let index = callerArgs.firstIndex(of: flag), index + 1 < callerArgs.count {
                containers.append(absolute(callerArgs[index + 1]))
            }
        }
        if containers.isEmpty {
            let direct = (cwd as NSString).appendingPathComponent("Package.resolved")
            if fm.fileExists(atPath: direct) { return direct }
            let entries = ((try? fm.contentsOfDirectory(atPath: cwd)) ?? []).sorted()
            containers += entries.filter { $0.hasSuffix(".xcworkspace") }.map {
                (cwd as NSString).appendingPathComponent($0)
            }
            containers += entries.filter { $0.hasSuffix(".xcodeproj") }.map {
                (cwd as NSString).appendingPathComponent($0)
            }
        }
        for container in containers {
            if let found = resolvedInside(container: container) { return found }
            let sibling = ((container as NSString).deletingLastPathComponent as NSString).appendingPathComponent(
                "Package.resolved")
            if fm.fileExists(atPath: sibling) { return sibling }
        }
        return nil
    }
}
