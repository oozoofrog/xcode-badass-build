import Foundation

struct ActiveProfile: Codable {
    let schema: Int
    let signature: String
    let runID: UUID
    let selected: Schedule
    let evidenceDigest: String
    init(_ report: TuningReport) throws {
        schema = report.schema
        signature = report.signature
        runID = report.runID
        selected = report.selected
        evidenceDigest = try digest([String(schema), signature, runID.uuidString, selected.label])
    }
    func matches(_ graph: TuningGraph) throws -> Bool {
        if case .parallelTargets = selected, !graph.isWorkspace { return false }
        guard schema == TuningReport.schemaVersion, signature == graph.signature, selected.supports(graph.summary),
            try Schedule.parse(selected.label) == selected
        else { return false }
        return try digest([String(schema), signature, runID.uuidString, selected.label]) == evidenceDigest
    }
}

enum Tuner {
    private static func storage(_ options: Options, target: String) throws -> URL {
        var identity = [
            options.project.resolvingSymlinksInPath().path, target, options.configuration,
            options.sdk.rawValue,
        ]
        if !options.overrides.isEmpty { identity.append(try digest(options.overrides)) }
        let key = try digest(identity)
        return options.stateDirectory.appendingPathComponent(key)
    }

    static func applyFrameworkProfile(to options: inout Options, scratch: URL) throws {
        guard options.useProfile, let target = options.target else { return }
        let file = try storage(options, target: target).appending(path: "active.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let graph = try TuningGraph(options, scratch: scratch)
        options.schedule = try active(options, graph: graph)
        if case .targetBatch = options.schedule { options.scheduledTarget = target }
    }

    static func workspaceSchedule(_ options: Options, jobs: [WorkspaceGraph.Job], scratch: URL) throws -> Schedule? {
        if options.command == .tune { return options.schedule }
        guard options.useProfile, options.project.pathExtension == "xcworkspace", let target = options.target else {
            return nil
        }
        let file = try storage(options, target: target).appending(path: "active.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let graph = try TuningGraph(options, scratch: scratch, workspaceJobs: jobs)
        return try active(options, graph: graph)
    }

    static func active(_ options: Options, graph: TuningGraph) throws -> Schedule {
        let store = try storage(options, target: graph.targets.last!.name)
        let file = store.appendingPathComponent("active.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return .baseline }
        do {
            let report = try JSONDecoder().decode(ActiveProfile.self, from: Data(contentsOf: file))
            guard try report.matches(graph) else {
                print("[profile] stale, using baseline")
                return .baseline
            }
            print("[profile] " + report.selected.label)
            return report.selected
        } catch {
            print("[profile] unreadable or invalid, using baseline")
            return .baseline
        }
    }

    static func run(_ options: Options) async throws {
        let files = FileManager.default
        if options.command == .review, let path = options.transfer {
            func resolve(_ path: URL) throws -> URL {
                var folder: ObjCBool = false
                guard files.fileExists(atPath: path.path, isDirectory: &folder) else {
                    throw BuildError("Report not found")
                }
                return folder.boolValue ? path.appendingPathComponent("report.json") : path
            }
            let file = try resolve(path)
            if let check = try WorkspacePreflight.readIfPresent(file) {
                if let other = options.comparison {
                    guard let newer = try WorkspacePreflight.readIfPresent(resolve(other)) else {
                        throw BuildError("Choose two preflight reports")
                    }
                    print(check.compare(to: newer))
                } else {
                    print(check.review)
                }
                return
            }
            if let report = try BuildReport.readIfPresent(file) {
                if let other = options.comparison {
                    guard let newer = try BuildReport.readIfPresent(resolve(other)) else {
                        throw BuildError("Choose two build reports")
                    }
                    print(try report.compare(to: newer))
                } else {
                    print(report.review)
                }
                return
            }
            let report = try TuningReport.read(file)
            if let other = options.comparison {
                print(try report.compare(to: TuningReport.read(resolve(other))))
            } else {
                print(report.review, terminator: "")
            }
            return
        }
        let scratch = options.stateDirectory.appendingPathComponent("inspect-" + UUID().uuidString)
        defer { try? files.removeItem(at: scratch) }
        // Explicitly naming the target keeps old reports exportable even if sources have since moved.
        var prepared: TuningGraph?
        if options.command != .export || options.target == nil {
            prepared = try TuningGraph(options, scratch: scratch)
        }
        guard let target = prepared?.targets.last?.name ?? options.target else {
            throw BuildError("Missing root target")
        }
        let store = try storage(options, target: target)
        let last = store.appendingPathComponent("latest.json")
        if options.command == .export, let destination = options.transfer {
            guard files.fileExists(atPath: last.path) else {
                throw BuildError(
                    "No tuning report found. Use the same target, configuration, SDK and SETTING=value arguments as xbb tune."
                )
            }
            let report = try TuningReport.read(last)
            try exportReview(report, review: report.review, to: destination)
            print("Exported \(destination.path)")
            return
        }
        guard let graph = prepared else { throw BuildError("No project graph") }
        if options.command == .inspect || (options.command == .profile && options.verbose) {
            for (target, summary) in zip(graph.targets, graph.summary) {
                print(
                    "T\(summary.id) \(target.name) [\(summary.sdk)] \(summary.kind) • \(summary.swiftFiles) Swift files • \(summary.resources) resources • depends on \(summary.dependencies)"
                )
                if !target.scriptNames.isEmpty {
                    print("  Requires --allow-scripts: " + target.scriptNames.joined(separator: ", "))
                }
                for (index, file) in target.sources.filter({ $0.pathExtension == "swift" }).enumerated()
                where options.verbose {
                    print("  S\(index) " + ((try? graph.relative(file)) ?? file.lastPathComponent))
                }
            }
            if let probe = try? graph.probe(options.probe) {
                print("Probe S\(probe.source) " + (try graph.relative(probe.file)) + " (T\(probe.target))")
            } else {
                print("No eligible root-only Swift probe")
            }
            print(
                "Candidates "
                    + (options.candidates ?? graph.candidates(jobs: options.jobs)).map(\.label).joined(separator: ", "))
        }
        if options.command == .profile {
            let chosen = try active(options, graph: graph)
            print("Current build schedule = \(chosen.label)")
            if files.fileExists(atPath: last.path) {
                print("Last tuning run\n" + (try TuningReport.read(last)).summary)
            }
            return
        }
        if options.command == .inspect {
            print("Active schedule = " + (try active(options, graph: graph)).label)
            return
        }
        guard graph.targets.last?.isResourceBundle != true else {
            throw BuildError("Resource bundles have no Swift tuning probe")
        }
        guard options.command == .tune,
            options.configuration == "Debug"
                || zip(graph.targets, graph.summary).allSatisfy({
                    $1.swiftFiles == 0 || $0.settings["SWIFT_OPTIMIZATION_LEVEL"] == "-Onone"
                })
        else {
            throw BuildError("Tuning requires Debug or an explicit -Onone configuration")
        }
        let input = graph.root.resolvingSymlinksInPath().pathComponents
        guard !store.resolvingSymlinksInPath().pathComponents.starts(with: input) else {
            throw BuildError("Use --state-dir outside the project for tuning")
        }
        try mkdir(store)
        try await withWorkspace(store) { _ in
            try await experiment(options, graph: graph, store: store)
        }
    }

    private static func experiment(_ options: Options, graph: TuningGraph, store: URL) async throws {
        let scratch = options.stateDirectory.appendingPathComponent("t-" + UUID().uuidString.prefix(12))
        try FileManager.default.createDirectory(
            at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let last = store.appendingPathComponent("latest.json")
        let schedules = [Schedule.baseline] + (options.candidates ?? graph.candidates(jobs: options.jobs))
        for case .parallelTargets in schedules where !graph.isWorkspace {
            throw BuildError("targets-N requires an app with workspace dependencies")
        }
        for candidate in schedules where !candidate.supports(graph.summary) {
            throw BuildError("Invalid Swift target in \(candidate.label). Run xbb inspect for this project.")
        }
        let version = try graph.runner.execute(
            graph.tools.bin.appendingPathComponent("swiftc").path, ["-version"], capture: true)
        let numbers = version.split(separator: " ").first {
            $0.first?.isNumber == true && $0.allSatisfy { $0.isNumber || $0 == "." }
        }
        var report = TuningReport(
            schema: TuningReport.schemaVersion, xbbID: try executableID(),
            inputID: try graph.inputDigest(), signature: graph.signature, sdk: options.sdk.rawValue,
            sdkVersions: graph.versions, toolchain: numbers.map(String.init) ?? "unknown", cores: options.jobs,
            architecture: options.sdk.triple("").components(separatedBy: "-")[0], targets: graph.summary,
            probeIndex: -1, probeKind: options.probeKind,
            rounds: options.rounds, candidates: schedules)
        func checkpoint() throws {
            var current = report
            try current.evaluate()
            try current.save(last)
        }
        try checkpoint()
        do {
            let probe = try graph.probe(options.probe)
            report.probeTarget = probe.target
            report.probeIndex = probe.source
            let workspace = try TrialWorkspace(
                project: options.project, directory: scratch.appendingPathComponent("input"),
                source: probe.file, requiresGit: graph.requiresGit, kind: options.probeKind)
            var trial = options
            trial.project = workspace.project
            let copy = try TuningGraph(trial, scratch: scratch.appendingPathComponent("inspect"))
            try graph.validateCopy(copy, inputID: report.inputID)
            report.state = .running
            try checkpoint()
            var verifier = TrialVerifier()
            var excluded = Set<Schedule>()
            for round in 0...options.rounds {
                let offset = round % schedules.count
                let order = Array(schedules[offset...] + schedules[..<offset])
                for schedule in order where !excluded.contains(schedule) {
                    try Task.checkCancellation()
                    trial.schedule = schedule
                    trial.output = scratch.appendingPathComponent("products-\(round)-\(schedule.label)")
                    defer { try? FileManager.default.removeItem(at: trial.output) }
                    for step in TrialStep.allCases {
                        try workspace.setEdited(step == .edit)
                        let activity = options.checkLoad ? BuildActivity.start() : nil
                        let trace = BuildTrace(copy.isWorkspace ? [] : copy.targets.map(\.name))
                        trial.trace = trace
                        let started = trace.start
                        var elapsed: Double?
                        var marker: Bool?
                        var failure: TrialFailure?
                        var origin: XBBSource?
                        do {
                            let app = try await build(trial)
                            elapsed = milliseconds(started.duration(to: .now))
                            activity?.cancel()
                            marker = try verifier.check(
                                app, graph: copy, probeTarget: probe.target, probe: workspace.probe,
                                edited: step == .edit)
                        } catch {
                            elapsed = elapsed ?? milliseconds(started.duration(to: .now))
                            activity?.cancel()
                            failure = (error as? TrialFailure) ?? .buildFailed
                            origin = XBBSource(error)
                            print("Trial error: \(error)")
                        }
                        let (events, compiles) = trace.snapshot()
                        if failure == nil && compiles.map(\.target) != graph.summary.filter(\.compiles).map(\.id) {
                            failure = .incompleteTrace
                        }
                        let sample = TrialSample(
                            round: round, schedule: schedule, step: step, wallMs: elapsed!, tools: events,
                            compilation: compiles, markerPresent: marker, failure: failure,
                            activity: await activity?.value, origin: origin)
                        report.samples.append(sample)
                        print(
                            "[tune] round \(round) \(schedule.label) \(step.rawValue) \(Int(sample.wallMs))ms \(failure?.rawValue ?? "verified")"
                        )
                        if failure != nil {
                            excluded.insert(schedule)
                            break
                        }
                    }
                    try checkpoint()
                    if excluded.contains(.baseline) { break }
                }
                if excluded.contains(.baseline) { break }
            }
            try workspace.setEdited(false)
            let actual = try TuningGraph(options, scratch: scratch.appendingPathComponent("inspect"))
            guard actual.signature == report.signature, try actual.inputDigest() == report.inputID else {
                throw TrialFailure.changedInputs
            }
        } catch {
            report.state = (error as? TrialFailure) == .changedInputs ? .changedInputs : .workspaceFailed
            report.origin = XBBSource(error)
            try checkpoint()
            throw error
        }
        report.state = .finished
        try report.evaluate()
        try report.save(store.appendingPathComponent("latest.json"))
        print(report.summary)
        guard report.results.first?.verified == true, report.results.dropFirst().contains(where: \.verified)
        else {
            throw BuildError("No verified comparison. Export the latest report for failure evidence.")
        }
        guard report.usableRounds >= 3 else {
            print("Diagnostic only. The active profile was not changed.")
            return
        }
        let active = try ActiveProfile(report)
        try JSONEncoder().encode(active).write(to: store.appendingPathComponent("active.json"), options: .atomic)
        print("Applied \(report.selected.label) to future builds. Pass --no-profile to bypass.")
    }
}
