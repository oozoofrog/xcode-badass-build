import Foundation
import XBBHost

struct BuildError: Error, CustomStringConvertible {
    let description: String
    let result: NativeResult
    let file: String
    let line: Int

    init(_ message: String, result: NativeResult = .internalError, file: String = #fileID, line: Int = #line) {
        description = message
        self.result = result
        self.file = file
        self.line = line
    }
}

enum SDK: String, Codable {
    case macosx, iphonesimulator, watchsimulator, appletvsimulator, xrsimulator

    static func destination(for sdk: String) -> Self? {
        switch sdk {
        case "iphoneos": .iphonesimulator
        case "watchos": .watchsimulator
        case "appletvos": .appletvsimulator
        case "xros": .xrsimulator
        default: Self(rawValue: sdk)
        }
    }

    var platform: (deployment: String, os: String) {
        switch self {
        case .macosx: ("MACOSX_DEPLOYMENT_TARGET", "macosx")
        case .iphonesimulator: ("IPHONEOS_DEPLOYMENT_TARGET", "ios")
        case .watchsimulator: ("WATCHOS_DEPLOYMENT_TARGET", "watchos")
        case .appletvsimulator: ("TVOS_DEPLOYMENT_TARGET", "tvos")
        case .xrsimulator: ("XROS_DEPLOYMENT_TARGET", "xros")
        }
    }

    func triple(_ minimumOS: String) -> String {
        #if arch(arm64)
            let arch = "arm64"
        #else
            let arch = "x86_64"
        #endif
        // Swift's unversioned module filename uses "macos", while the SDK spells it "macosx".
        let os = self == .macosx && minimumOS.isEmpty ? "macos" : platform.os
        return "\(arch)-apple-\(os)\(minimumOS)" + (self == .macosx ? "" : "-simulator")
    }
}

enum Mode: String, Codable { case auto, whole, incremental, balanced }

struct Options {
    static let usage = """
        xbb build|inspect|tune|profile|export [--project App.xcodeproj] [--target Name]
                  [--configuration Debug] [--sdk macosx|iphonesimulator|watchsimulator|appletvsimulator|xrsimulator]
                  [--build-dir DIR] [--state-dir DIR] [--verbose] [SETTING=value ...]
        xbb build   [--no-profile] [--mode auto|whole|incremental|balanced] [--jobs N] [--allow-scripts] [--report NEW_FILE]
        xbb inspect --project App.xcodeproj --target Name --preflight [--evaluate-packages] [--sdk SDK]
        xbb inspect --inventory [--project App.xcodeproj] [--target Name]
        xbb inspect --workspace App.xcworkspace [--target Name] [--configuration Debug] [--sdk iphonesimulator]
                    [--summary-only] [--preflight [--evaluate-packages] [--to NEW_DIRECTORY]]
        xbb build   --workspace App.xcworkspace --target Name --sdk iphonesimulator
        xbb tune    --workspace App.xcworkspace --target Name --sdk iphonesimulator [--allow-scripts]
                    [--candidates targets-6,targets-12,whole]
        xbb rebuild --project podcasts.xcodeproj --target podcasts --sdk iphonesimulator
                    --build-dir DIR --xcode-log TRUSTED_FULL_BUILD_LOG [--verbose]
        xbb tune    [--rounds 5] [--candidates incremental,whole,batch-4,balanced-5,T0:batch-6]
                    [--probe Relative/File.swift] [--probe-kind declaration|body] [--check-load]
        xbb export  --to NEW_DIRECTORY
        xbb review  --report DIRECTORY_OR_REPORT_JSON [--compare NEW_REPORT]
        xbb build | inspect --preflight [--diagnostics]  Report the engine and exit with 64, 65, 69 or 70 on failure.
        xbb lock | swift | xcodebuild                    Same managed commands as eyebuild.
        xbb --version

        Select a workspace target explicitly. A project defaults to its only app.
        For project.pbxproj builds, pass build settings such as BUILD_FLAVOR=ON after the command.
        Defaults to Debug, iphonesimulator for workspaces or macosx for projects,
        and <root>/<project>/xbb-<sha8>-<configuration>-<sdk>.
        Tune measures fresh builds and reversible edits on isolated copies. A short trial
        (--rounds 1 or 2) is diagnostic only. Manual build options bypass stored tuning.
        --check-load excludes whole rounds with other detected builds or unavailable samples.
        --preflight --to exports anonymized checks and an inventory without running project scripts.
        --evaluate-packages runs trusted SwiftPM manifests during preflight.
        Remote packages use the commits in Xcode's Package.resolved. XBB never selects a version.
        Only build trusted projects. Export contains timing and anonymized graph data.
        --allow-scripts runs project shell phases with your user privileges.
        """
    enum Command: String { case build, rebuild, inspect, tune, profile, export, review }
    let command: Command
    let inventory: Bool
    let summaryOnly: Bool
    let preflight: Bool
    let evaluatePackages: Bool
    let checkLoad: Bool
    var project: URL
    /// The workspace that owns Package.resolved when its project is built alone.
    var packageContainer: URL?
    var target: String?
    let configuration: String
    let overrides: [String: String]
    var output: URL
    var sdk: SDK
    let mode: Mode
    let jobs: Int
    let workers: BuildWorkers
    let verbose: Bool
    let stateDirectory: URL
    let rounds: Int
    let candidates: [Schedule]?
    let probe: String?
    let probeKind: ProbeKind
    let transfer: URL?
    let comparison: URL?
    let xcodeLog: URL?
    let useProfile: Bool
    let allowScripts: Bool
    var schedule = Schedule.baseline
    var scheduledTarget: String?
    var trace: BuildTrace?

    init(_ args: [String]) throws {
        guard let first = args.first, let action = Command(rawValue: first) else { throw BuildError(Self.usage) }
        command = action
        var it = args.dropFirst().makeIterator()
        var flags: [String: String] = [:]
        var settings: [String: String] = [:]
        var allowed: Set<String> = [
            "--project", "--target", "--configuration", "--sdk", "--build-dir", "--state-dir", "--verbose",
        ]
        switch action {
        case .build:
            allowed.formUnion(["--mode", "--jobs", "--no-profile", "--workspace", "--allow-scripts", "--report"])
        case .rebuild: allowed = ["--project", "--target", "--sdk", "--build-dir", "--xcode-log", "--verbose"]
        case .inspect:
            if args.contains("--workspace") {
                allowed = [
                    "--workspace", "--inventory", "--summary-only", "--preflight", "--target", "--sdk",
                    "--configuration", "--to", "--evaluate-packages",
                ]
                if args.contains("--preflight") { allowed.insert("--build-dir") }
            } else if args.contains("--preflight") {
                allowed.formUnion(["--preflight", "--summary-only", "--to", "--evaluate-packages"])
            } else if args.contains("--inventory") {
                allowed = ["--inventory", "--project", "--target"]
            } else {
                allowed.formUnion(["--candidates", "--probe"])
            }
        case .tune:
            allowed.formUnion([
                "--rounds", "--candidates", "--probe", "--probe-kind", "--workspace", "--allow-scripts", "--check-load",
            ])
        case .export: allowed.formUnion(["--to", "--workspace"])
        case .profile: allowed.formUnion(["--workspace", "--allow-scripts"])
        case .review: allowed = ["--report", "--compare"]
        }
        while let key = it.next() {
            if !key.hasPrefix("-"), let separator = key.firstIndex(of: "=") {
                let name = String(key[..<separator])
                guard action != .review, action != .rebuild,
                    name.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil,
                    !name.hasPrefix("XBB_"), !["SDKROOT", "PLATFORM_NAME", "HOST_PLATFORM"].contains(name),
                    settings[name] == nil
                else { throw BuildError("Invalid or repeated build setting \(name)") }
                settings[name] = String(key[key.index(after: separator)...])
                continue
            }
            guard allowed.contains(key), flags[key] == nil else {
                throw BuildError("Unknown or repeated option \(key)\n\(Self.usage)")
            }
            if [
                "--verbose", "--no-profile", "--inventory", "--summary-only", "--preflight", "--allow-scripts",
                "--check-load", "--evaluate-packages",
            ]
            .contains(key) {
                flags[key] = "true"
                continue
            }
            guard let value = it.next(), !value.hasPrefix("--"), !value.isEmpty else {
                throw BuildError("Missing value for \(key)")
            }
            flags[key] = value
        }
        guard let runs = Int(flags["--rounds"] ?? "5"), (1...30).contains(runs) else {
            throw BuildError("Expected 1...30 rounds")
        }
        let workspace = flags["--workspace"].map { URL(fileURLWithPath: $0).standardizedFileURL }
        if workspace != nil && flags["--project"] != nil { throw BuildError("Choose --workspace or --project") }
        inventory =
            flags["--inventory"] != nil || (action == .inspect && (workspace != nil || flags["--preflight"] != nil))
        if flags["--inventory"] != nil && workspace == nil && !settings.isEmpty {
            throw BuildError("Project inventory reads declarations without build settings")
        }
        overrides = settings
        preflight = flags["--preflight"] != nil
        evaluatePackages = flags["--evaluate-packages"] != nil
        if evaluatePackages && (!preflight || flags["--inventory"] != nil) {
            throw BuildError("--evaluate-packages requires --preflight without --inventory")
        }
        if action == .inspect, flags["--to"] != nil, !preflight {
            throw BuildError("Use --preflight when exporting workspace checks")
        }
        summaryOnly = flags["--summary-only"] != nil || (preflight && flags["--to"] != nil)
        checkLoad = flags["--check-load"] != nil
        if preflight, flags["--target"] == nil { throw BuildError("Choose a preflight target with --target") }
        allowScripts = flags["--allow-scripts"] != nil
        rounds = runs
        probe = flags["--probe"]
        guard let kind = ProbeKind(rawValue: flags["--probe-kind"] ?? "declaration") else {
            throw BuildError("Choose --probe-kind declaration or body")
        }
        probeKind = kind
        candidates = try flags["--candidates"].map { text in
            let items = try text.split(separator: ",", omittingEmptySubsequences: false).map {
                try Schedule.parse(String($0))
            }
            guard items.count <= 10, Set(items).count == items.count, !items.contains(.baseline) else {
                throw BuildError("Choose up to ten distinct candidates. The baseline is always included.")
            }
            return items
        }
        comparison = flags["--compare"].map { URL(fileURLWithPath: $0).standardizedFileURL }
        transfer = (flags["--report"] ?? flags["--to"]).map { URL(fileURLWithPath: $0).standardizedFileURL }
        if (action == .review || action == .export) && transfer == nil { throw BuildError(Self.usage) }
        xcodeLog = flags["--xcode-log"].map { URL(fileURLWithPath: $0).standardizedFileURL }
        if action == .rebuild {
            guard xcodeLog != nil, flags["--build-dir"] != nil, flags["--target"] == "podcasts",
                flags["--sdk"] == "iphonesimulator", flags["--project"] != nil
            else { throw BuildError(Self.usage) }
        }
        stateDirectory =
            flags["--state-dir"].map { URL(fileURLWithPath: $0).standardizedFileURL }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/XBB")
        useProfile =
            action == .build && flags["--no-profile"] == nil && flags["--mode"] == nil && flags["--jobs"] == nil
        guard let platform = SDK(rawValue: flags["--sdk"] ?? (workspace == nil ? "macosx" : "iphonesimulator")),
            let method = Mode(rawValue: flags["--mode"] ?? "auto"),
            let count = Int(flags["--jobs"] ?? String(Self.defaultJobs)),
            (1...1024).contains(count)
        else { throw BuildError(Self.usage) }
        sdk = platform
        mode = method
        jobs = count
        workers = BuildWorkers(Self.liveJobs(for: count))
        verbose = flags["--verbose"] != nil
        target = flags["--target"]
        configuration = try component(flags["--configuration"] ?? "Debug")
        if action == .review {
            project = URL(fileURLWithPath: "/unused.xcodeproj")
        } else if let workspace {
            guard workspace.pathExtension == "xcworkspace" else {
                throw BuildError("Expected an .xcworkspace directory")
            }
            if inventory || action == .build {
                if action == .build && target == nil { throw BuildError("Select a workspace target with --target") }
                project = workspace
            } else {
                guard let target else { throw BuildError("Select a workspace target with --target") }
                let graph = try WorkspaceGraph(workspace, overrides: settings)
                let index = try graph.select(target)
                let node = graph.nodes[index]
                if let modern = graph.modernProjects[node.project] {
                    project = modern.project
                } else {
                    let owner = graph.projects[node.project]
                    let app = try owner.object(node.id).isApplication
                    let linked =
                        try app
                        && !graph.inspect(index, configuration: configuration, sdk: sdk.rawValue, planning: true).edges
                            .isEmpty
                    project = linked ? workspace : owner.file
                }
            }
        } else if let path = flags["--project"] {
            project = URL(fileURLWithPath: path).standardizedFileURL
        } else {
            let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let candidates = try FileManager.default.contentsOfDirectory(at: cwd, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "xcodeproj" }
            guard candidates.count == 1 else { throw BuildError("Select one .xcodeproj with --project") }
            project = candidates[0]
        }
        guard project.pathExtension == "xcodeproj" || project == workspace else {
            throw BuildError("Expected an .xcodeproj directory")
        }
        output =
            flags["--build-dir"].map { URL(fileURLWithPath: $0).standardizedFileURL }
            ?? defaultOutput(project: project, configuration: configuration, sdk: platform)
    }
}

func component(_ value: String) throws -> String {
    guard !["", ".", ".."].contains(value), !value.contains("/"), !value.contains("\0")
    else { throw BuildError("Invalid path component: \(value)") }
    return value
}

@main
enum CLI {
    static func main() async {
        // A tool such as actool can inherit stdout and write between two
        // buffer flushes. Keep short progress records intact in redirected logs.
        setlinebuf(stdout)
        let args = Array(CommandLine.arguments.dropFirst())
        if (CommandLine.arguments[0] as NSString).lastPathComponent == "eyebuild" {
            exit(CommandRunner.run(arguments: args))
        }
        var host = args[...]
        while let first = host.first, ["-p", "--project", "--seat"].contains(first) { host = host.dropFirst(2) }
        if ["lock", "swift", "xcodebuild"].contains(host.first ?? "") || args == ["clean", "--background"] {
            let executable = Bundle.main.executableURL?.path ?? CommandLine.arguments[0]
            exit(CommandRunner.run(arguments: args, executablePath: executable))
        }
        if args == ["--version"] {
            print("xbb commit=\(NativeResult.revision)")
            return
        }
        if args.first == "host" {
            exit(CommandRunner.run(arguments: Array(args.dropFirst()), readOnly: true))
        }
        if args.contains("--help") || args.contains("-h") {
            if args.first == "project" {
                print(ProjectCommand.usage)
                return
            }
            print(Options.usage)
            print(ProjectCommand.usage)
            print("xbb host <help|status|list|usage|last|history|insights|doctor|lock status|seat list>")
            print(XBBHost.CLI.usageText())
            return
        }
        let diagnostics = args.contains("--diagnostics")
        var parsing = true
        do {
            var nativeArgs = args
            if let index = nativeArgs.firstIndex(of: "--diagnostics") {
                guard args.first == "build" || (args.first == "inspect" && args.contains("--preflight")) else {
                    throw BuildError("--diagnostics requires build or inspect --preflight")
                }
                nativeArgs.remove(at: index)
            }
            if nativeArgs.first == "project" {
                try ProjectCommand.run(Array(args.dropFirst()))
                return
            }
            let start = ContinuousClock.now
            let options = try Options(nativeArgs)
            parsing = false
            if options.command == .build {
                guard let executable = Bundle.main.executableURL else { throw BuildError("Missing xbb executable") }
                if let status = try CommandRunner.superviseNativeBuild(
                    executable: executable.path, arguments: args,
                    projectDirectory: options.project.deletingLastPathComponent().path)
                {
                    exit(status)
                }
            }
            if options.inventory {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data: Data
                if options.preflight {
                    let check = try WorkspacePreflight.inspect(options)
                    if let destination = options.transfer {
                        print("Preflight \(check.ready ? "ready" : "failed"). Exported \(destination.path)")
                    } else {
                        let output = diagnostics ? check : check.legacyOutput
                        print(String(decoding: try encoder.encode(output), as: UTF8.self))
                    }
                    NativeResult(preflight: check).finish(diagnostics: diagnostics)
                }
                if options.project.pathExtension == "xcworkspace" {
                    let graph = try WorkspaceGraph(options.project, overrides: options.overrides)
                    data = try encoder.encode(
                        graph.report(
                            target: options.target, configuration: options.configuration, sdk: options.sdk.rawValue,
                            summaryOnly: options.summaryOnly))
                } else {
                    data = try encoder.encode(Project.inventory(options.project, target: options.target))
                }
                print(String(decoding: data, as: UTF8.self))
                return
            }
            if let log = options.xcodeLog {
                let product = try await rebuildPodcasts(options, log: log)
                print("\(product.path) (\(start.duration(to: .now)))")
                return
            }
            if options.command != .build {
                try await Tuner.run(options)
                return
            }

            let product = try await build(options)
            print("\(product.path) (\(start.duration(to: .now)))")
            NativeResult.built.finish(diagnostics: diagnostics)
        } catch let error as EyebuildError {
            FileHandle.standardError.write(Data((error.stderrLine + "\n").utf8))
            if error.exitCode >= 128 { exit(error.exitCode) }
            if case .usage = error { NativeResult.usage.finish(diagnostics: diagnostics) }
            NativeResult.internalError.finish(diagnostics: diagnostics)
        } catch {
            FileHandle.standardError.write(Data("xbb: \(error)\n".utf8))
            let result = parsing ? NativeResult.usage : NativeResult(error: error)
            result.finish(diagnostics: diagnostics)
        }
    }
}
