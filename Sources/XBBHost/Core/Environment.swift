import Darwin
import Foundation

public enum EnvironmentBuilder {
    /// Essential toolchain, auth, and eyebuild coordination keys allowed through in clean build mode.
    public static let defaultAllowedPassthroughKeys: [String] = [
        "XBB_ROOT", "XBB_JOBS_MAX", "XBB_GOVERNOR", "XBB_PRESSURE_WAIT_MAX",
        "XBB_EXTERNAL_WAIT_MAX", "XBB_CAS", "XBB_CACHE_LIMIT_GB", "XBB_SESSION_LOCK",
        "DEVELOPER_DIR",
        "TOOLCHAINS",
        "SDKROOT",
        "SSH_AUTH_SOCK",
        "EYEBUILD_ROOT",
        "EYEBUILD_SEAT",
        "EYEBUILD_POOLS",
        "EYEBUILD_SHARED_SPM",
        "EYEBUILD_INDEX",
        "EYEBUILD_QUIET",
        "EYEBUILD_DEBUG",
        "EYEBUILD_RAW_PASSTHROUGH",
        "EYEBUILD_PASS_ENV",
        "EYEBUILD_INHERIT_ENV",
        "EYEBUILD_KEEP_DAYS",
        "EYEBUILD_XCODE_KEEP_DAYS",
        "EYEBUILD_MIN_FREE_GB",
        // Agent identity markers (propagated so nested runs attribute accurately)
        "CLAUDECODE",
        "CLAUDE_SESSION_ID",
        "ANTIGRAVITY_AGENT",
        "ANTIGRAVITY_CONVERSATION_ID",
        "CODEX_THREAD_ID",
        "CODEX_SANDBOX",
        "PASEO_AGENT_ID",
        "ORCA_BOT_NAME",
    ]

    public static func defaultTmpDir(from env: [String: String]) -> String {
        if let t = env["TMPDIR"], !t.isEmpty { return t }
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let len = confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count)
        if len > 0 {
            let path = buf.withUnsafeBufferPointer { ptr -> String in
                ptr.baseAddress.map { String(cString: $0) } ?? "/tmp"
            }
            if !path.isEmpty { return path }
        }
        return "/tmp"
    }

    /// Builds child environment for `swift`, `xcodebuild`, `run`, or `lock`.
    public static func buildChildEnvironment(
        mode: RunKind,
        config: EyebuildConfig,
        baseEnv: [String: String] = ProcessInfo.processInfo.environment,
        purposeDir: String?,
        globalLockHeld: Bool,
        globalLockToken: String?,
        seatLockName: String? = nil,
        runId: Int64?,
        pooledGoCache: String?
    ) -> (env: [String: String], envHash: String) {
        var env: [String: String]
        if mode == .lock || config.inheritEnv {
            env = baseEnv
        } else {
            env = [
                "HOME": baseEnv["HOME"] ?? NSHomeDirectory(),
                "PATH": baseEnv["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin",
                "TMPDIR": defaultTmpDir(from: baseEnv),
                "LANG": "en_US.UTF-8",
            ]
            for key in defaultAllowedPassthroughKeys {
                if let v = baseEnv[key] {
                    env[key] = v
                }
            }
            for key in config.passEnvNames {
                if let v = baseEnv[key] {
                    env[key] = v
                }
            }
        }

        if config.explicitRoot {
            env["EYEBUILD_ROOT"] = config.rootPath
        }
        if globalLockHeld {
            env["EYEBUILD_GLOBAL_LOCK_HELD"] = "1"
            if let token = globalLockToken {
                env["EYEBUILD_GLOBAL_LOCK_TOKEN"] = token
            }
            if let seatLockName {
                env["EYEBUILD_LOCK_SEAT"] = seatLockName
            }
        }
        if let runId {
            env["EYEBUILD_RUN_ID"] = String(runId)
        }

        if mode == .run, let outDir = purposeDir {
            env["SWIFTPM_SCRATCH_PATH"] = (outDir as NSString).appendingPathComponent("swiftpm")
            env["EYEBUILD_DIR"] = outDir
            env["CARGO_TARGET_DIR"] = (outDir as NSString).appendingPathComponent("cargo-target")
            if let pooledGoCache {
                env["GOCACHE"] = pooledGoCache
            } else {
                env["GOCACHE"] = (outDir as NSString).appendingPathComponent("go-cache")
            }
        }

        // Compute deterministic hash of toolchain-relevant keys (never storing secrets/raw env)
        let hashKeys = ["PATH", "DEVELOPER_DIR", "TOOLCHAINS", "SDKROOT", "EYEBUILD_POOLS", "EYEBUILD_INDEX", "GOCACHE", "CARGO_TARGET_DIR"]
        let hashInput = hashKeys.map { "\($0)=\(env[$0] ?? "")" }.joined(separator: "\n")
        return (env, Paths.sha256Hex(hashInput, prefixLength: 12))
    }

    /// Probes agent harness identity from standard environment markers (never fails).
    public static func detectAgentIdentity(from env: [String: String] = ProcessInfo.processInfo.environment) -> AgentIdentity {
        if let conv = env["ANTIGRAVITY_CONVERSATION_ID"], !conv.isEmpty {
            return AgentIdentity(agent: "antigravity", session: conv)
        }
        if env["ANTIGRAVITY_AGENT"] != nil {
            return AgentIdentity(agent: "antigravity", session: env["PASEO_AGENT_ID"])
        }
        if env["CLAUDECODE"] != nil || env["CLAUDE_CODE_ENTRYPOINT"] != nil {
            return AgentIdentity(agent: "claude", session: env["CLAUDE_SESSION_ID"] ?? env["PASEO_AGENT_ID"])
        }
        if let thread = env["CODEX_THREAD_ID"], !thread.isEmpty {
            return AgentIdentity(agent: "codex", session: thread)
        }
        if env["CODEX_SANDBOX"] != nil || env["CODEX_CI"] != nil {
            return AgentIdentity(agent: "codex", session: env["PASEO_AGENT_ID"])
        }
        if let paseo = env["PASEO_AGENT_ID"], !paseo.isEmpty {
            return AgentIdentity(agent: "paseo", session: paseo)
        }
        if let bot = env["ORCA_BOT_NAME"], !bot.isEmpty {
            return AgentIdentity(agent: "orca:\(bot)", session: nil)
        }
        return AgentIdentity(agent: nil, session: nil)
    }
}
