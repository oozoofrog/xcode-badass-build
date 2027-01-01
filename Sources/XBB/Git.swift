import Foundation

/// Git without hooks, prompts or the caller's GIT_ variables. Trials also ignore the
/// person's configuration. A package fetch needs it for credentials.
struct Git: Sendable {
    let directory: URL
    var usesUserConfiguration = false
    var trace: BuildTrace?

    func checkout(_ revision: String) throws {
        _ = try run(["checkout", "--quiet", "--detach", revision])
    }

    func requireClean() throws {
        let status = try run(["status", "--porcelain=v1", "--untracked-files=normal"])
        guard status.isEmpty else { throw BuildError("Trial requires a clean Git worktree at \(directory.path).") }
    }

    func run(_ arguments: [String]) throws -> String {
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        command.currentDirectoryURL = directory
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        if !usesUserConfiguration {
            environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
            environment["GIT_CONFIG_NOSYSTEM"] = "1"
        }
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        command.environment = environment
        command.arguments = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false"] + arguments
        let output = Pipe()
        command.standardOutput = output
        command.standardError = output
        let start = ContinuousClock.now
        let done = DispatchSemaphore(value: 0)
        command.terminationHandler = { _ in done.signal() }
        try command.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        done.wait()
        trace?.finished("git", arguments: [], target: nil, since: start, status: command.terminationStatus)
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard command.terminationStatus == 0 else {
            throw BuildError("Git command failed in \(directory.path). \(text)")
        }
        return text
    }
}
