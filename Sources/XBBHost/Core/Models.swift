import Foundation


// MARK: - Core Telemetry & State Models

public enum RunKind: String, Codable, Sendable, Equatable {
    case swift
    case xcodebuild
    case run
    case lock
    case query
    case session
}

public struct WarningCodeCount: Codable, Sendable, Equatable {
    public let code: String
    public let count: Int

    public init(code: String, count: Int) {
        self.code = code
        self.count = count
    }
}

public struct FailureRecord: Codable, Sendable, Equatable {
    public let runId: Int64
    public let fingerprint: String
    public let sample: String
    public let count: Int

    public init(runId: Int64 = 0, fingerprint: String, sample: String, count: Int) {
        self.runId = runId
        self.fingerprint = fingerprint
        self.sample = sample
        self.count = count
    }
}

public struct ScanSummary: Codable, Sendable, Equatable {
    public let warnings: Int
    public let errors: Int
    public let topWarningCodes: [WarningCodeCount]
    public let failures: [FailureRecord]
    public let fingerprintSet: String?
    public let slowSteps: [SlowStepRecord]

    public init(
        warnings: Int = 0,
        errors: Int = 0,
        topWarningCodes: [WarningCodeCount] = [],
        failures: [FailureRecord] = [],
        fingerprintSet: String? = nil,
        slowSteps: [SlowStepRecord] = []
    ) {
        self.warnings = warnings
        self.errors = errors
        self.topWarningCodes = topWarningCodes
        self.failures = failures
        self.fingerprintSet = fingerprintSet
        self.slowSteps = slowSteps
    }
}

public struct SlowStepRecord: Codable, Sendable, Equatable {
    public let name: String
    public let durationMs: Int

    public init(name: String, durationMs: Int) {
        self.name = name
        self.durationMs = durationMs
    }
}

public struct GitContext: Codable, Sendable, Equatable {
    public let head: String?
    public let branch: String?
    public let dirty: Bool?

    public init(head: String? = nil, branch: String? = nil, dirty: Bool? = nil) {
        self.head = head
        self.branch = branch
        self.dirty = dirty
    }
}

public struct AgentIdentity: Codable, Sendable, Equatable {
    public let agent: String?
    public let session: String?

    public init(agent: String? = nil, session: String? = nil) {
        self.agent = agent
        self.session = session
    }
}

public struct RunRecord: Codable, Sendable, Equatable {
    public var id: Int64
    public var parentId: Int64?
    public var kind: RunKind
    public var project: String
    public var purpose: String?
    public var label: String?
    public var signature: String
    public var argvSummary: String
    public var cwd: String
    public var agent: String?
    public var session: String?
    public var pid: Int32
    public var pidStart: Int64
    public var gitHead: String?
    public var gitBranch: String?
    public var gitDirty: Bool?
    public var warm: Bool
    public var startedAt: Double
    public var lockWaitMs: Int
    public var durationMs: Int?
    public var exitCode: Int32?
    public var signal: Int32?
    public var warnings: Int
    public var errors: Int
    public var topWarningCodes: [WarningCodeCount]
    public var fingerprintSet: String?
    public var freeGBBefore: Int?
    public var freeGBAfter: Int?
    public var logPath: String?
    public var envHash: String?
    public var poolsUsed: [String]
    public var slowSteps: [SlowStepRecord]

    public init(
        id: Int64 = 0,
        parentId: Int64? = nil,
        kind: RunKind,
        project: String,
        purpose: String? = nil,
        label: String? = nil,
        signature: String,
        argvSummary: String,
        cwd: String,
        agent: String? = nil,
        session: String? = nil,
        pid: Int32,
        pidStart: Int64,
        gitHead: String? = nil,
        gitBranch: String? = nil,
        gitDirty: Bool? = nil,
        warm: Bool = false,
        startedAt: Double,
        lockWaitMs: Int = 0,
        durationMs: Int? = nil,
        exitCode: Int32? = nil,
        signal: Int32? = nil,
        warnings: Int = 0,
        errors: Int = 0,
        topWarningCodes: [WarningCodeCount] = [],
        fingerprintSet: String? = nil,
        freeGBBefore: Int? = nil,
        freeGBAfter: Int? = nil,
        logPath: String? = nil,
        envHash: String? = nil,
        poolsUsed: [String] = [],
        slowSteps: [SlowStepRecord] = []
    ) {
        self.id = id
        self.parentId = parentId
        self.kind = kind
        self.project = project
        self.purpose = purpose
        self.label = label
        self.signature = signature
        self.argvSummary = argvSummary
        self.cwd = cwd
        self.agent = agent
        self.session = session
        self.pid = pid
        self.pidStart = pidStart
        self.gitHead = gitHead
        self.gitBranch = gitBranch
        self.gitDirty = gitDirty
        self.warm = warm
        self.startedAt = startedAt
        self.lockWaitMs = lockWaitMs
        self.durationMs = durationMs
        self.exitCode = exitCode
        self.signal = signal
        self.warnings = warnings
        self.errors = errors
        self.topWarningCodes = topWarningCodes
        self.fingerprintSet = fingerprintSet
        self.freeGBBefore = freeGBBefore
        self.freeGBAfter = freeGBAfter
        self.logPath = logPath
        self.envHash = envHash
        self.poolsUsed = poolsUsed
        self.slowSteps = slowSteps
    }
}

public struct PurposeRecord: Codable, Sendable, Equatable {
    public let project: String
    public let purpose: String
    public let path: String
    public let createdAt: Double
    public let lastUsed: Double
    public let source: String?
    public let sizeBytes: Int64?
    public let sizeAt: Double?

    public init(
        project: String,
        purpose: String,
        path: String,
        createdAt: Double,
        lastUsed: Double,
        source: String? = nil,
        sizeBytes: Int64? = nil,
        sizeAt: Double? = nil
    ) {
        self.project = project
        self.purpose = purpose
        self.path = path
        self.createdAt = createdAt
        self.lastUsed = lastUsed
        self.source = source
        self.sizeBytes = sizeBytes
        self.sizeAt = sizeAt
    }
}

public struct LockOwnerInfo: Codable, Sendable, Equatable {
    public let pid: Int32
    public let label: String
    public let startedAtText: String
    public let token: String?

    public init(pid: Int32, label: String, startedAtText: String, token: String? = nil) {
        self.pid = pid
        self.label = label
        self.startedAtText = startedAtText
        self.token = token
    }

    public var legacySummary: String {
        "\(pid) | \(label) | \(startedAtText)"
    }
}

public struct LockEventRecord: Codable, Sendable, Equatable {
    public let lockName: String
    public let pid: Int32
    public let pidStart: Int64
    public let state: String // "waiting" | "holding"
    public let runId: Int64?
    public let label: String
    public let since: Double

    public init(
        lockName: String,
        pid: Int32,
        pidStart: Int64,
        state: String,
        runId: Int64? = nil,
        label: String,
        since: Double
    ) {
        self.lockName = lockName
        self.pid = pid
        self.pidStart = pidStart
        self.state = state
        self.runId = runId
        self.label = label
        self.since = since
    }
}

public struct ExternalBuildProcess: Codable, Sendable, Equatable {
    public let pid: Int32
    public let name: String
    public let commandLine: String
    public let startedAt: Double?
    public var phase: ExternalPhase?

    public init(pid: Int32, name: String, commandLine: String, startedAt: Double? = nil) {
        self.pid = pid
        self.name = name
        self.commandLine = commandLine
        self.startedAt = startedAt
    }
}

public struct ThrashAlert: Codable, Sendable, Equatable {
    public let project: String
    public let fingerprintSet: String
    public let occurrences: Int
    public let spanMinutes: Int
    public let sample: String
    public let lastRunId: Int64

    public init(
        project: String,
        fingerprintSet: String,
        occurrences: Int,
        spanMinutes: Int,
        sample: String,
        lastRunId: Int64
    ) {
        self.project = project
        self.fingerprintSet = fingerprintSet
        self.occurrences = occurrences
        self.spanMinutes = spanMinutes
        self.sample = sample
        self.lastRunId = lastRunId
    }
}

public enum Severity: String, Codable, Sendable, Equatable {
    case ok
    case info
    case warn
    case fail
}

public struct InsightItem: Codable, Sendable, Equatable {
    public let category: String
    public let severity: Severity
    public let project: String?
    public let summary: String
    public let evidence: String
    public let action: String

    public init(
        category: String,
        severity: Severity,
        project: String? = nil,
        summary: String,
        evidence: String,
        action: String
    ) {
        self.category = category
        self.severity = severity
        self.project = project
        self.summary = summary
        self.evidence = evidence
        self.action = action
    }
}

public struct DoctorCheck: Codable, Sendable, Equatable {
    public let id: String
    public let status: Severity
    public let summary: String
    public let detail: String?
    public let fixable: Bool
    public let fixed: Bool
    public let action: String?

    public init(
        id: String,
        status: Severity,
        summary: String,
        detail: String? = nil,
        fixable: Bool = false,
        fixed: Bool = false,
        action: String? = nil
    ) {
        self.id = id
        self.status = status
        self.summary = summary
        self.detail = detail
        self.fixable = fixable
        self.fixed = fixed
        self.action = action
    }
}

public struct DoctorReport: Codable, Sendable, Equatable {
    public let ok: Bool
    public let root: String
    public let checks: [DoctorCheck]

    public init(ok: Bool, root: String, checks: [DoctorCheck]) {
        self.ok = ok
        self.root = root
        self.checks = checks
    }
}

public struct SeatConfig: Codable, Sendable, Equatable {
    public var projects: [String: String]

    public init(projects: [String: String] = [:]) {
        self.projects = projects
    }
}

public struct SeatStatusReport: Codable, Sendable, Equatable {
    public let name: String
    public let projects: [String]
    public let lockState: String
    public let lockHolder: LockOwnerInfo?
    public let lockAgeSeconds: Int?
    public let waiters: [LockEventRecord]

    public init(
        name: String,
        projects: [String],
        lockState: String,
        lockHolder: LockOwnerInfo?,
        lockAgeSeconds: Int?,
        waiters: [LockEventRecord]
    ) {
        self.name = name
        self.projects = projects
        self.lockState = lockState
        self.lockHolder = lockHolder
        self.lockAgeSeconds = lockAgeSeconds
        self.waiters = waiters
    }
}

public struct BuildStatusReport: Codable, Sendable, Equatable {
    public let root: String
    public let volumeMounted: Bool
    public let freeGB: Int?
    public let lockState: String
    public let lockHolder: LockOwnerInfo?
    public let lockAgeSeconds: Int?
    public let lastOutputAgeSeconds: Int?
    public let waiters: [LockEventRecord]
    public var sessions: [ManagedLease] = []
    public let externalBuilds: [ExternalBuildProcess]
    public let lastCleanAt: Double?
    public let launchAgentLoaded: Bool
    public let thrashAlerts: [ThrashAlert]
    public let seats: [SeatStatusReport]

    public init(
        root: String,
        volumeMounted: Bool,
        freeGB: Int?,
        lockState: String,
        lockHolder: LockOwnerInfo?,
        lockAgeSeconds: Int?,
        lastOutputAgeSeconds: Int?,
        waiters: [LockEventRecord],
        externalBuilds: [ExternalBuildProcess],
        lastCleanAt: Double?,
        launchAgentLoaded: Bool,
        thrashAlerts: [ThrashAlert],
        seats: [SeatStatusReport] = []
    ) {
        self.root = root
        self.volumeMounted = volumeMounted
        self.freeGB = freeGB
        self.lockState = lockState
        self.lockHolder = lockHolder
        self.lockAgeSeconds = lockAgeSeconds
        self.lastOutputAgeSeconds = lastOutputAgeSeconds
        self.waiters = waiters
        self.externalBuilds = externalBuilds
        self.lastCleanAt = lastCleanAt
        self.launchAgentLoaded = launchAgentLoaded
        self.thrashAlerts = thrashAlerts
        self.seats = seats
    }
}

// MARK: - JSON Encoding Helper

public enum CompactJSON {
    public static func encode<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}

public struct ManagedLease: Codable, Sendable, Equatable {
    public let pid: Int32
    public let pidStart: Int64
    public let seat: String
    public let kind: RunKind
    public let jobs: Int
    public let destination: String?
}
