import Foundation

/// Parse list-valued Xcode settings. No shell expansion or command execution.
func words(_ text: String) throws -> [String] {
    var result = [String]()
    var token = ""
    var quote: Character?
    var escaped = false
    for char in text {
        if escaped {
            token.append(char)
            escaped = false
        } else if char == "\\", quote != "'" {
            escaped = true
        } else if let closing = quote {
            if char == closing { quote = nil } else { token.append(char) }
        } else if char == "\"" || char == "'" {
            quote = char
        } else if char.isWhitespace {
            if !token.isEmpty {
                result.append(token)
                token = ""
            }
        } else {
            token.append(char)
        }
    }
    guard !escaped, quote == nil else { throw BuildError("Malformed setting: \(text)") }
    if !token.isEmpty { result.append(token) }
    return result
}

struct Runner: Sendable {
    @TaskLocal static var fallbackTrace: BuildTrace?
    let directory: URL
    let verbose: Bool
    var trace: BuildTrace?
    var owner: String?
    var job: Int?
    var traceID: Int? { job ?? owner.flatMap { trace?.id(for: $0) } }
    func owned(by name: String) -> Runner {
        Runner(directory: directory, verbose: verbose, trace: trace, owner: name)
    }

    func run(_ command: String, _ arguments: [String]) throws {
        _ = try execute(command, arguments, capture: false)
    }

    func execute(
        _ command: String, _ arguments: [String], capture: Bool, environment: [String: String] = [:],
        script: Bool = false, suppressDiagnostics: Bool = false
    ) throws
        -> String
    {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command)
        if !environment.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let pipe = capture ? Pipe() : nil
        if let pipe { process.standardOutput = pipe }
        if suppressDiagnostics { process.standardError = FileHandle.nullDevice }
        if verbose {
            // A child such as actool shares stdout. Write a long command as one
            // record instead of leaving a partial line in the stdio buffer.
            let line = "+ " + ([command] + arguments).joined(separator: " ") + "\n"
            fflush(nil)
            try? FileHandle.standardOutput.write(contentsOf: Data(line.utf8))
        }
        let start = ContinuousClock.now
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        let data = pipe?.fileHandleForReading.readDataToEndOfFile()
        done.wait()
        (trace ?? Self.fallbackTrace)?.finished(
            script ? "script" : command, arguments: arguments, target: traceID, since: start,
            status: process.terminationStatus)
        let tool = URL(fileURLWithPath: command).lastPathComponent
        if verbose { print("[\(tool)] \(start.duration(to: .now))") }
        guard process.terminationStatus == 0 else {
            let result: NativeResult =
                process.terminationReason == .exit
                ? .toolFailure(tool, arguments: arguments, script: script) : .internalError
            throw BuildError("\(tool) exited with \(process.terminationStatus)", result: result)
        }
        return data.map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
    }
}

struct Toolchain {
    static let searchEnvironment = [
        "CPATH", "C_INCLUDE_PATH", "CPLUS_INCLUDE_PATH", "OBJC_INCLUDE_PATH", "LIBRARY_PATH",
    ]
    let sdk: SDK
    let root: String
    let version: String
    let bin: URL
    let identity: String

    static func xcodeExtensionInputs(bin: URL) throws -> (framework: URL, archive: URL) {
        let developer = (0..<4).reduce(bin) { url, _ in url.deletingLastPathComponent() }
        let kit = developer.appending(path: "Library/Frameworks/XcodeKit.framework")
        let entry = developer.appending(path: "usr/lib/libXcodeExtension.a")
        for input in [kit.appending(path: "XcodeKit"), entry] {
            let file = input.resolvingSymlinksInPath()
            guard FileManager.default.isReadableFile(atPath: file.path),
                (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            else { throw ProjectError.unsupported("Missing source editor extension input \(file.path)") }
        }
        return (kit, entry)
    }

    func minimumOS(_ settings: [String: String]) -> String {
        guard let minimum = settings[sdk.platform.deployment], !minimum.isEmpty else { return version }
        return minimum
    }

    func xcodeBuildVersion() throws -> String {
        let xcode = (0..<5).reduce(bin) { url, _ in url.deletingLastPathComponent() }
        let version =
            try PropertyListSerialization.propertyList(
                from: Data(contentsOf: xcode.appendingPathComponent("version.plist")), format: nil) as? [String: Any]
        guard let build = version?["ProductBuildVersion"] as? String else {
            throw BuildError("No Xcode build version")
        }
        return build
    }

    init(_ sdk: SDK, bin: URL, runner: Runner) throws {
        self.sdk = sdk
        self.bin = bin
        root = try runner.execute("/usr/bin/xcrun", ["--sdk", sdk.rawValue, "--show-sdk-path"], capture: true)
        let settings = URL(fileURLWithPath: root).appendingPathComponent("SDKSettings.json")
        let info = try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any]
        guard let number = info?["Version"] as? String else {
            throw BuildError("Missing SDK version in \(settings.path)")
        }
        version = number
        let tools = ["swift-frontend", "clang", "ld", "tapi"].compactMap { name -> URL? in
            let url = bin.appendingPathComponent(name).resolvingSymlinksInPath()
            return name == "tapi" && !FileManager.default.isExecutableFile(atPath: url.path) ? nil : url
        }
        let stamps = try tools.map { url in
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            return "\(url.path):\(attrs[.modificationDate] ?? ""):\(attrs[.size] ?? "")"
        }
        let env = ProcessInfo.processInfo.environment
        let keys = ["DEVELOPER_DIR", "TOOLCHAINS", "SDKROOT", "SWIFT_EXEC"] + Self.searchEnvironment
        guard let executable = Bundle.main.executableURL else { throw BuildError("Cannot locate xbb executable") }
        identity = try digest(
            stamps + [fingerprint([settings, executable.resolvingSymlinksInPath()])] + keys.map { env[$0] ?? "" })
    }
}
