import Foundation

/// Track where the planner stopped without copying a project-controlled
/// identifier, path or error message into the shareable report.
final class PlanContext {
    enum Stage: String, Codable {
        case product, sdk, dependencies, settings, sources, headers, resources, links, copy, script
        case phase, fileSettings, synchronizedGroups, intents, packages, compiler, embed, output

        init(phase: String) {
            switch phase {
            case "PBXSourcesBuildPhase": self = .sources
            case "PBXHeadersBuildPhase": self = .headers
            case "PBXResourcesBuildPhase": self = .resources
            case "PBXFrameworksBuildPhase": self = .links
            case "PBXCopyFilesBuildPhase": self = .copy
            case "PBXShellScriptBuildPhase": self = .script
            default: self = .phase
            }
        }
    }
    var stage = Stage.product
    var target: String?
    var sdk: SDK?
    var scriptNames: [String] = []
    // Distinct failing target/SDK pairs, even when several paths lead to one failure.
    var blockers = Set<WorkspaceGraph.Destination>()
    // Defer these errors until the remaining independent edges have been visited.
    var dependencyError: Error?
    var settingsError: Error?
}

/// Each row is an inventory node paired with its actual build SDK. Local
/// package manifest evaluation is opt-in. No user script or product is needed.
struct WorkspacePreflight: Codable {
    enum Format: String, Codable { case v1 = "xbb.preflight.1" }
    enum Status: String, Codable {
        case planned, blocked, unsupported, invalid, configuration, target, error

        init(_ error: Error) {
            switch error as? ProjectError {
            case .invalid: self = .invalid
            case .configuration: self = .configuration
            case .target: self = .target
            case .unsupported: self = .unsupported
            case nil:
                switch (error as? BuildError)?.result {
                case .unsupported: self = .unsupported
                case .project, .compiler, .script: self = .invalid
                default: self = .error
                }
            }
        }
    }
    struct SetupFailure: Codable {
        let status: Status
        let origin: XBBSource?
        let detail: String?
        var request: ProjectError.Request?
    }
    struct Check: Codable {
        let id: Int
        let sdk: SDK
        let status: Status
        let stage: PlanContext.Stage?
        let scripts: Int
        var scriptNames: [String]?
        let name: String?
        let detail: String?
        let blockedBy: [WorkspaceGraph.Destination]?
        var origin: XBBSource?
        var request: ProjectError.Request?

        var destination: WorkspaceGraph.Destination { .init(target: id, sdk: sdk) }
        var issue: String { status.rawValue + (stage.map { "  " + $0.rawValue } ?? "") }
    }
    let format: Format
    let checks: [Check]
    var xbbID: String?
    var setupFailure: SetupFailure?
    var ready: Bool { !checks.isEmpty && checks.allSatisfy { $0.status == .planned } }

    // The v1 offline reader decodes request as a closed enum. Keep new hints
    // on the diagnostic channel without making existing readers reject a report.
    var legacyOutput: Self {
        func diagnosticOnly(_ request: ProjectError.Request?) -> Bool {
            request == .scriptConsent || request == .packageResolution
        }
        guard diagnosticOnly(setupFailure?.request) || checks.contains(where: { diagnosticOnly($0.request) })
        else { return self }
        var rows = checks
        var failure = setupFailure
        for i in rows.indices where diagnosticOnly(rows[i].request) { rows[i].request = nil }
        if diagnosticOnly(failure?.request) { failure?.request = nil }
        return Self(format: format, checks: rows, xbbID: xbbID, setupFailure: failure)
    }

    static func inspect(_ options: Options) throws -> Self {
        let report: Self
        var workspace: WorkspaceGraph?
        do {
            let graph = try WorkspaceGraph(options.project, overrides: options.overrides)
            workspace = graph
            report = try graph.preflight(options)
        } catch {
            // A missing project or ambiguous root has no target ID. Keep this
            // separate from per-target checks and never invent an inventory row.
            report = Self(
                format: .v1, checks: [], xbbID: try? executableID(),
                setupFailure: SetupFailure(
                    status: Status(error), origin: XBBSource(error),
                    detail: options.summaryOnly ? nil : String(describing: error),
                    request: (error as? ProjectError)?.request))
        }
        if let destination = options.transfer {
            guard options.summaryOnly else { throw BuildError("Only anonymized preflight reports may be exported") }
            let summary = try? workspace?.report(
                target: options.target, configuration: options.configuration,
                sdk: options.sdk.rawValue, summaryOnly: true
            ).summary
            var text = "# XBB workspace preflight\n\n"
            text += "~~~\n\(report.review)\n~~~\n\n"
            text += "Run `xbb review --report .` to review the checks offline. "
            text += "Use the matching XBB revision for source lines. Blocked targets can share several causes.\n"
            if let summary { text += summary.markdown }
            try exportReview(report.legacyOutput, review: text, inventory: summary, to: destination)
        }
        return report
    }

    static func readIfPresent(_ file: URL) throws -> Self? {
        let data = try Data(contentsOf: file)
        guard let report = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        var seen = Set<WorkspaceGraph.Destination>()
        var failures = Set<WorkspaceGraph.Destination>()
        guard report.checks.isEmpty == (report.setupFailure != nil),
            report.setupFailure?.status != .planned, report.setupFailure?.status != .blocked,
            report.xbbID.map({ $0.count == 64 && $0.allSatisfy(\.isHexDigit) }) ?? true
        else { throw BuildError("Invalid preflight report") }
        for check in report.checks {
            guard check.id >= 0, seen.insert(check.destination).inserted, check.scripts >= 0,
                check.status == .planned || check.scripts == 0,
                check.origin == nil || check.stage != nil,
                check.stage == nil || (check.status != .planned && check.status != .blocked)
            else { throw BuildError("Invalid preflight check") }
            if let causes = check.blockedBy {
                guard check.status == .blocked, !causes.isEmpty, Set(causes).count == causes.count,
                    causes.allSatisfy(failures.contains)
                else { throw BuildError("Invalid preflight dependencies") }
            }
            if check.status != .planned && check.status != .blocked { failures.insert(check.destination) }
        }
        return report
    }

    private var planned: String { "\(checks.filter { $0.status == .planned }.count)/\(checks.count)" }
    private var blocked: Int { checks.filter { $0.status == .blocked }.count }
    private var scripts: Int { checks.filter { $0.scripts > 0 }.count }
    private var errors: [Check] { checks.filter { $0.status != .planned && $0.status != .blocked } }

    var review: String {
        if let failure = setupFailure {
            let site = failure.origin.map { "  \($0.label)" } ?? ""
            return "Preflight failed before target planning (\(failure.status.rawValue)).\(site)"
        }
        var lines = ["Preflight planned \(planned) target and SDK pairs. No products were built."]
        if scripts > 0 { lines.append("\(scripts) planned targets require trusted scripts during the build.") }
        guard !ready else { return lines.joined(separator: "\n") }
        lines.append("Direct failures \(errors.count)  blocked \(blocked)")
        var impact = [WorkspaceGraph.Destination: Int]()
        for check in checks {
            for cause in check.blockedBy ?? [] { impact[cause, default: 0] += 1 }
        }
        for check in errors.sorted(by: { impact[$0.destination, default: 0] > impact[$1.destination, default: 0] }) {
            let count = impact[check.destination].map { "  blocks \($0)" } ?? ""
            let site = check.origin.map { "  \($0.label)" } ?? ""
            lines.append("inspect id \(check.id)  \(check.sdk.rawValue)  \(check.issue)\(count)\(site)")
        }
        for check in checks where check.status == .blocked {
            lines.append("inspect id \(check.id)  \(check.sdk.rawValue)  blocked")
        }
        return lines.joined(separator: "\n")
    }

    /// Inventory IDs can change when a generator reorders or adds targets.
    /// Compare totals by category without claiming a match between individual rows.
    func compare(to other: Self) -> String {
        if setupFailure != nil || other.setupFailure != nil {
            func outcome(_ report: Self) -> String {
                report.setupFailure == nil ? "planned \(report.planned)" : report.review
            }
            return "Preflight setup  \(outcome(self)) -> \(outcome(other))"
        }
        var lines = [
            "Preflight counts by target and SDK pair",
            "Planned  \(planned) -> \(other.planned)",
            "Blocked  \(blocked) -> \(other.blocked)",
            "Planned with scripts  \(scripts) -> \(other.scripts)",
            "Direct failures  \(errors.count) -> \(other.errors.count)",
        ]
        let before = Dictionary(grouping: errors, by: \.issue)
        if let xbbID, let next = other.xbbID {
            lines.append("XBB binary " + (xbbID == next ? "unchanged" : "changed"))
        }
        let after = Dictionary(grouping: other.errors, by: \.issue)
        for issue in Set(before.keys).union(after.keys).sorted() {
            lines.append("  \(issue)  \(before[issue]?.count ?? 0) -> \(after[issue]?.count ?? 0)")
        }
        return lines.joined(separator: "\n")
    }
}

extension WorkspaceGraph.Summary {
    fileprivate var markdown: String {
        var text = """

            ## Declared graph

            The selected target reaches \(targets) targets in \(reachableProjects) of \(workspaceProjects) projects.
            Counts include declarations before platform filters. A target can contribute to several rows.
            See `inventory.json` for the same counts.

            | Product | Targets |
            | --- | ---: |

            """
        for (kind, count) in products.sorted(by: { $0.key < $1.key }) {
            text += "| `\(kind)` | \(count) |\n"
        }
        text += "\n| Feature | Targets | Occurrences |\n| --- | ---: | ---: |\n"
        for (kind, count) in features.sorted(by: { $0.key < $1.key }) {
            text += "| `\(kind)` | \(count.targets) | \(count.occurrences) |\n"
        }
        if features["standalonePlanRejected"] != nil {
            text += "\n`standalonePlanRejected` counts targets that could not be planned in isolation. "
            text += "Their dependencies may resolve in the full workspace.\n"
        }
        return text
    }
}

extension WorkspaceGraph {
    private func projectChecks(
        _ targets: [BuildTarget], project: Int, options: Options, context: PlanContext, tools: Toolchain? = nil
    ) throws -> WorkspacePreflight {
        var planned = targets
        let evaluate = options.evaluatePackages && targets.contains(where: { !$0.packages.isEmpty })
        let editor = targets.first(where: \.isXcodeExtension)
        if evaluate || editor != nil {
            // Lint and source paths belong to the member project. The
            // workspace still owns Package.resolved through options.project.
            let container = modernProjects[project]?.project ?? options.project
            let runner = Runner(directory: container.deletingLastPathComponent(), verbose: false)
            let platform: Toolchain
            if let tools {
                platform = tools
            } else {
                let swift = try runner.execute("/usr/bin/xcrun", ["--find", "swiftc"], capture: true)
                platform = try Toolchain(
                    options.sdk, bin: URL(fileURLWithPath: swift).deletingLastPathComponent(), runner: runner)
            }
            if let editor {
                context.target = editor.name
                context.stage = .links
                _ = try Toolchain.xcodeExtensionInputs(bin: platform.bin)
            }
            if evaluate {
                let packages = LocalPackages(
                    tools: platform, runner: runner,
                    scratch: stateDirectory(for: options.output).appending(path: "manifests"), options: options,
                    modernTargets: modernProjects[project] == nil ? nil : targets)
                planned = try Array(packages.expand(targets, context: context).suffix(targets.count))
            }
        }
        var failures = [String: Set<Destination>]()
        let checks = try planned.map { target -> WorkspacePreflight.Check in
            let key = Key(project: project, id: target.name)
            let id = try modernProjects[project] == nil ? select(target.name) : nodes.firstIndex(of: key)
            guard let id else { throw ProjectError.target(target.name) }
            let sdk = SDK(rawValue: target.settings["PLATFORM_NAME"] ?? "") ?? options.sdk
            if !target.packages.isEmpty && !options.evaluatePackages {
                let error = LocalPackages.deferred
                failures[target.name] = [Destination(target: id, sdk: sdk)]
                return .init(
                    id: id, sdk: sdk, status: .unsupported, stage: .packages, scripts: 0,
                    scriptNames: options.summaryOnly ? nil : target.scriptNames,
                    name: options.summaryOnly ? nil : target.name,
                    detail: options.summaryOnly ? nil : error.description,
                    blockedBy: nil, origin: XBBSource(error), request: error.request)
            }
            let blockers = Set(target.dependencies.flatMap { failures[$0] ?? [] })
            if !blockers.isEmpty {
                failures[target.name] = blockers
                return .init(
                    id: id, sdk: sdk, status: .blocked, stage: nil, scripts: 0,
                    scriptNames: options.summaryOnly ? nil : target.scriptNames,
                    name: options.summaryOnly ? nil : target.name, detail: nil,
                    blockedBy: blockers.sorted { $0.target < $1.target })
            }
            return .init(
                id: id, sdk: sdk, status: .planned, stage: nil, scripts: target.scriptNames.count,
                scriptNames: options.summaryOnly ? nil : target.scriptNames,
                name: options.summaryOnly ? nil : target.name, detail: nil, blockedBy: nil)
        }
        return WorkspacePreflight(format: .v1, checks: checks, xbbID: try? executableID())
    }

    func preflight(_ options: Options) throws -> WorkspacePreflight {
        guard options.preflight, let name = options.target else { throw BuildError("Choose a preflight target") }
        let root = try select(name)
        let key = nodes[root]
        func failedTarget(_ error: Error, context: PlanContext) -> WorkspacePreflight {
            let failed = context.target ?? name
            let index: Int
            let scripts: [String]?
            if let modern = modernProjects[key.project] {
                index = nodes.firstIndex(of: Key(project: key.project, id: failed)) ?? root
                scripts = options.summaryOnly ? nil : try? modern.declaredScripts(in: failed)
            } else {
                index = (try? select(failed)) ?? root
                scripts =
                    options.summaryOnly
                    ? nil
                    : try? inspect(
                        index, configuration: options.configuration, sdk: options.sdk.rawValue, planning: true
                    ).scripts
            }
            let check = WorkspacePreflight.Check(
                id: index, sdk: context.sdk ?? options.sdk, status: .init(error), stage: context.stage,
                scripts: 0, scriptNames: scripts, name: options.summaryOnly ? nil : failed,
                detail: options.summaryOnly ? nil : String(describing: error), blockedBy: nil,
                origin: XBBSource(error), request: (error as? ProjectError)?.request)
            return WorkspacePreflight(format: .v1, checks: [check], xbbID: try? executableID())
        }
        if let modern = modernProjects[key.project] {
            let context = PlanContext()
            do {
                guard options.overrides.isEmpty else { throw BuildError("Setting overrides require project.pbxproj") }
                let targets = try modern.plan(
                    target: name, configuration: options.configuration,
                    sdk: options.sdk.rawValue, consent: .planning, context: context)
                for target in targets {
                    context.target = target.name
                    try target.validateProjectLinks(root: modern.project.deletingLastPathComponent(), context: context)
                }
                return try projectChecks(targets, project: key.project, options: options, context: context)
            } catch {
                return failedTarget(error, context: context)
            }
        }
        let parent = options.project.deletingLastPathComponent()
        let runner = Runner(directory: parent, verbose: false)
        let swift = try runner.execute("/usr/bin/xcrun", ["--find", "swiftc"], capture: true)
        let tools = try Toolchain(
            options.sdk, bin: URL(fileURLWithPath: swift).deletingLastPathComponent(), runner: runner)
        // Plan PBX bundles through the workspace path whenever that SDK and
        // product are supported there, even when the project has no edges.
        let selected = try projects[key.project].object(key.id)
        let workspaceRoot =
            (selected.isHostTool || selected.isBundle) && supportsWorkspaceRoot(selected, sdk: options.sdk)
        if options.project.pathExtension == "xcodeproj" && !workspaceRoot {
            let context = PlanContext()
            do {
                let targets = try projects[key.project].buildTargets(
                    named: name, configuration: options.configuration,
                    sdk: options.sdk.rawValue, sdkRoot: tools.root, sdkVersion: tools.version,
                    scriptRoot: options.output.appending(path: "scripts"), consent: .planning, context: context)
                try Compiler.validateStandalonePBX(
                    targets, options: options, tools: tools, runner: runner, scratch: options.output, context: context)
                return try projectChecks(
                    targets, project: key.project, options: options, context: context, tools: tools)
            } catch let error as ProjectError {
                do {
                    _ = try options.workspaceFallback(after: error, graph: self)
                } catch let failure as ProjectError {
                    return failedTarget(failure, context: context)
                }
            } catch {
                return failedTarget(error, context: context)
            }
        }
        try validateWorkspaceRoot(selected, sdk: options.sdk)
        var checks = [WorkspacePreflight.Check]()
        _ = try plan(
            root: root, options: options, tools: tools, directory: options.output,
            state: stateDirectory(for: options.output)
        ) { destination, job, error, context in
            let id = destination.target
            let key = nodes[id]
            let local = options.summaryOnly ? nil : try? projects[key.project].object(key.id).name
            let status = error.map(WorkspacePreflight.Status.init) ?? (job == nil ? .blocked : .planned)
            checks.append(
                .init(
                    id: id, sdk: destination.sdk, status: status, stage: error == nil ? nil : context.stage,
                    scripts: job?.compiler.target.scriptNames.count ?? 0,
                    scriptNames: options.summaryOnly ? nil : (job?.compiler.target.scriptNames ?? context.scriptNames),
                    name: local, detail: options.summaryOnly ? nil : error.map { String(describing: $0) },
                    blockedBy: status != .blocked
                        ? nil
                        : context.blockers.sorted {
                            $0.target == $1.target ? $0.sdk.rawValue < $1.sdk.rawValue : $0.target < $1.target
                        }, origin: error.flatMap(XBBSource.init), request: (error as? ProjectError)?.request))
        }
        return WorkspacePreflight(format: .v1, checks: checks, xbbID: try? executableID())
    }
}
