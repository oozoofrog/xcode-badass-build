import Foundation

// MARK: - Errors & Exit Codes

public enum EyebuildError: Error, Sendable, Equatable {
    case message(String, exitCode: Int32 = 1)
    case usage(String, exitCode: Int32 = 1)
    case unknownCommand(String)
    case volumeNotMounted(String)
    case unsafeOperation(String)

    public var exitCode: Int32 {
        switch self {
        case .message(_, let code): return code
        case .usage(_, let code): return code
        case .unknownCommand: return 2
        case .volumeNotMounted: return 1
        case .unsafeOperation: return 1
        }
    }

    public var stderrLine: String {
        switch self {
        case .message(let msg, _): return "eyebuild: \(msg)"
        case .usage(let msg, _): return "eyebuild: \(msg)"
        case .unknownCommand(let cmd): return "eyebuild: unknown command '\(cmd)'"
        case .volumeNotMounted(let vol): return "eyebuild: \(vol) is not mounted; refusing to build on the internal disk"
        case .unsafeOperation(let msg): return "eyebuild: \(msg)"
        }
    }
}

// MARK: - Config

public struct EyebuildConfig: Sendable, Equatable {
    public static let defaultVolume = "/Volumes/InternalFast"
    public static let defaultRoot = "/Volumes/InternalFast/build"
    public static let markerFilename = ".eyebuild"
    public static let xcodePinMarkerFilename = ".eyebuild-xcode"

    public let rootPath: String
    public let explicitRoot: Bool
    public let keepDays: Int
    public let xcodeKeepDays: Int
    public let minFreeGB: Int
    public let noGlobalLock: Bool
    public let seatOverride: String?
    public let poolsEnabled: Bool
    public let sharedSPMEnabled: Bool
    public let indexStoreEnabled: Bool
    public let quiet: Bool
    public let debug: Bool
    public let rawPassthrough: Bool
    public let inheritEnv: Bool
    public let passEnvNames: [String]

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        let rawRoot =
            ["EYEBUILD_ROOT", "XBB_ROOT"].lazy.compactMap {
                environment[$0]?.trimmingCharacters(in: .whitespacesAndNewlines)
            }.first { !$0.isEmpty } ?? ""
        if !rawRoot.isEmpty {
            self.rootPath = (rawRoot as NSString).standardizingPath
            self.explicitRoot = true
        } else {
            self.rootPath = Self.defaultRoot
            self.explicitRoot = false
        }
        self.keepDays = Self.parseNonNegativeInt(environment["EYEBUILD_KEEP_DAYS"], default: 3)
        self.xcodeKeepDays = Self.parseNonNegativeInt(environment["EYEBUILD_XCODE_KEEP_DAYS"], default: 14)
        self.minFreeGB = Self.parseNonNegativeInt(environment["EYEBUILD_MIN_FREE_GB"], default: 20)
        self.noGlobalLock = environment["EYEBUILD_NO_GLOBAL_LOCK"] == "1"
        let rawSeat = environment["EYEBUILD_SEAT"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.seatOverride = rawSeat.isEmpty ? nil : rawSeat
        self.poolsEnabled = environment["EYEBUILD_POOLS"] != "0"
        self.sharedSPMEnabled = environment["EYEBUILD_SHARED_SPM"] == "1"
        self.indexStoreEnabled = environment["EYEBUILD_INDEX"] == "1"
        self.quiet = environment["EYEBUILD_QUIET"] == "1"
        self.debug = environment["EYEBUILD_DEBUG"] == "1"
        self.rawPassthrough = environment["EYEBUILD_RAW_PASSTHROUGH"] == "1"
        self.inheritEnv = environment["EYEBUILD_INHERIT_ENV"] == "1"
        let passRaw = environment["EYEBUILD_PASS_ENV"] ?? ""
        self.passEnvNames = passRaw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private static func parseNonNegativeInt(_ raw: String?, default fallback: Int) -> Int {
        guard let raw, let val = Int(raw.trimmingCharacters(in: .whitespaces)), val >= 0 else {
            return fallback
        }
        return val
    }

    public var locksDir: String { (rootPath as NSString).appendingPathComponent(".locks") }
    public var stateDir: String { (rootPath as NSString).appendingPathComponent(".state") }
    public var poolsDir: String { (rootPath as NSString).appendingPathComponent(".pools") }
    public var sqlitePath: String { (stateDir as NSString).appendingPathComponent("eyebuild.sqlite") }
    public var globalLockPath: String { (locksDir as NSString).appendingPathComponent("global-build.lock") }
    public var globalOwnerPath: String { globalLockPath + ".owner" }
    public var seatsPath: String { (stateDir as NSString).appendingPathComponent("seats.json") }
    public func seatLockPath(seat: String?) -> String {
        guard let seat, !seat.isEmpty, seat != "global" else { return globalLockPath }
        return (locksDir as NSString).appendingPathComponent("seat-\(seat).lock")
    }
    public func seatOwnerPath(seat: String?) -> String { seatLockPath(seat: seat) + ".owner" }
    public func seatLockName(seat: String?) -> String {
        (seatLockPath(seat: seat) as NSString).lastPathComponent
    }
    public var cleanLockPath: String { (locksDir as NSString).appendingPathComponent("clean.lock") }
    public var cleanLogPath: String { (stateDir as NSString).appendingPathComponent("clean.log") }
}

public enum Command: Sendable, Equatable {
    case help
    case dir(purpose: String)
    case xcodebuild(purpose: String, args: [String])
    case swift(purpose: String, args: [String])
    case run(purpose: String, args: [String])
    case list(all: Bool, json: Bool)
    case rm(purposes: [String])
    case prune(days: Int, all: Bool)
    case usage(json: Bool)
    case clean(dryRun: Bool, background: Bool)
    case lockStatus(json: Bool)
    case lockRun(label: String, args: [String])
    case seatList(json: Bool)
    case seatAdd(seat: String, projects: [String])
    case seatRemove(projects: [String], seat: String?)
    case xcodeCheck(container: String, scheme: String?, json: Bool)
    case xcodePin(container: String)
    // Agentic v2 commands
    case status(json: Bool)
    case last(purpose: String?, mode: LastViewMode, logLines: Int, json: Bool)
    case history(all: Bool, limit: Int, json: Bool)
    case insights(all: Bool, days: Int, json: Bool)
    case doctor(fix: Bool, json: Bool)
}

public enum LastViewMode: String, Sendable, Equatable {
    case summary
    case errors
    case warnings
    case log
}

public struct ParsedCLI: Sendable, Equatable {
    public let projectOverride: String?
    public let seatOverride: String?
    public let command: Command
    public var noCache: Bool = false

    public init(projectOverride: String?, seatOverride: String? = nil, command: Command) {
        self.init(projectOverride: projectOverride, seatOverride: seatOverride, command: command, noCache: false)
    }

    public init(projectOverride: String?, seatOverride: String? = nil, command: Command, noCache: Bool = false) {
        self.noCache = noCache
        self.projectOverride = projectOverride
        self.seatOverride = seatOverride
        self.command = command
    }
}

public struct HostContext: Sendable {
    public let config: EyebuildConfig
    public let executablePath: String
    public let environment: [String: String]
    public let cwd: String

    public init(config: EyebuildConfig, executablePath: String, environment: [String: String], cwd: String) {
        self.config = config
        self.executablePath = executablePath
        self.environment = environment
        self.cwd = cwd
    }
}
