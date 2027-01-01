import Foundation

/// Offline review accepts the same directory layout for both tuning and preflight.
func exportReview(
    _ report: some Encodable, review: String, inventory: WorkspaceGraph.Summary? = nil, to destination: URL
) throws {
    let files = FileManager.default
    guard !files.fileExists(atPath: destination.path) else { throw BuildError("Choose a new export directory") }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(report)
    try files.createDirectory(
        at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    try data.write(to: destination.appending(path: "report.json"), options: .withoutOverwriting)
    try Data(review.utf8).write(to: destination.appending(path: "review.md"), options: .withoutOverwriting)
    if let inventory {
        try encoder.encode(WorkspaceGraph.Report(summary: inventory, targets: nil))
            .write(to: destination.appending(path: "inventory.json"), options: .withoutOverwriting)
    }
}

struct TargetSummary: Codable, Equatable {
    static let kinds: Set<String> = ["library", "app", "extension", "framework", "bundle", "tool", "container"]
    var compiles: Bool { kind != "bundle" && kind != "container" }
    let id: Int
    let sdk: String
    let kind: String
    let dependencies: [Int]
    let swiftFiles: Int
    let swiftBytes: Int
    let resources: Int
}

enum TrialStep: String, Codable, CaseIterable { case clean, edit, restore }
enum TrialFailure: String, Codable, Error {
    case buildFailed, markerMismatch, missingExecutable, invalidSignature, bundleMismatch
    case changedInputs, invalidProvenance, workspaceFailed, incompleteTrace
}

struct TrialSample: Codable {
    let round: Int
    let schedule: Schedule
    let step: TrialStep
    let wallMs: Double
    let tools: [ToolEvent]
    let compilation: [CompileEvent]
    let markerPresent: Bool?
    let failure: TrialFailure?
    var activity: BuildActivity?
    var origin: XBBSource?
}

struct TrialResult: Codable, Equatable {
    enum Verdict: String, Codable {
        case failed = "failed or incomplete verification"
        case filtered = "no usable rounds"
        case baseline, eligible
        case diagnostic = "diagnostic only"
        case regressed = "regressed clean or incremental median"
        case insufficient = "less than 3% mean improvement"
        case invalidBaseline = "no valid baseline"
    }
    let schedule: Schedule
    let cleanMs: Double?
    let incrementalMs: Double?
    let verdict: Verdict
    var editMs: Double?
    var restoreMs: Double?
    var verified: Bool { verdict != .failed }
}

struct TuningReport: Codable {
    static let schemaVersion = 3
    let schema: Int
    enum State: String, Codable { case preparing, running, finished, workspaceFailed, changedInputs }
    var state = State.preparing
    var runID = UUID()
    let xbbID: String
    let inputID: String
    let signature: String
    let sdk: String
    let sdkVersions: [String: String]
    let toolchain: String
    let cores: Int
    let architecture: String
    let targets: [TargetSummary]
    var probeIndex: Int
    var probeTarget: Int?
    var probeKind: ProbeKind?
    private var kind: ProbeKind { probeKind ?? .declaration }
    private var probeID: Int { probeTarget ?? (targets.count - 1) }
    let rounds: Int
    let candidates: [Schedule]
    var samples: [TrialSample] = []
    var results: [TrialResult] = []
    var selected = Schedule.baseline
    var complete = false
    var origin: XBBSource?

    private var excluded: Set<Int> {
        Set(
            samples.compactMap { sample in
                guard sample.round > 0, let activity = sample.activity, activity != .noMatch else { return nil }
                return sample.round
            })
    }
    var usableRounds: Int { rounds - excluded.count }

    static func median(_ numbers: [Double]) -> Double {
        let sorted = numbers.sorted()
        return (sorted[sorted.count / 2] + sorted[(sorted.count - 1) / 2]) / 2
    }

    private func valid(_ sample: TrialSample) -> Bool {
        guard (0...rounds).contains(sample.round), candidates.contains(sample.schedule),
            sample.failure != nil || sample.origin == nil,
            (0.000001...604_800_000).contains(sample.wallMs)
        else { return false }
        return validEvents(sample.tools, sample.compilation, targets: targets.indices, wallMs: sample.wallMs)
    }

    /// Every candidate runs as a single complete graph. Never combine individually
    /// fast target settings without measuring their contention together.
    mutating func evaluate() throws {
        guard schema == Self.schemaVersion || schema == 2 || (schema == 1 && probeTarget == nil && probeKind == nil),
            origin == nil || state == .workspaceFailed,
            (1...30).contains(rounds), candidates.first == .baseline,
            (2...11).contains(candidates.count), Set(candidates).count == candidates.count,
            candidates.allSatisfy({ (try? Schedule.parse($0.label)) == $0 && $0.supports(targets) }),
            !targets.isEmpty, targets.map(\.id) == Array(targets.indices),
            [signature, inputID, xbbID].allSatisfy({ $0.count == 64 && $0.allSatisfy(\.isHexDigit) }),
            ["arm64", "x86_64"].contains(architecture), (1...1024).contains(cores),
            SDK(rawValue: sdk) != nil, sdkVersions.keys.allSatisfy({ SDK(rawValue: $0) != nil }),
            (Array(sdkVersions.values) + [toolchain]).allSatisfy({ version in
                version == "unknown"
                    || (!version.isEmpty && version.count < 40 && version.allSatisfy { $0.isNumber || $0 == "." })
            }),
            targets.allSatisfy({ t in
                t.swiftFiles >= 0 && t.swiftBytes >= 0 && t.resources >= 0 && sdkVersions[t.sdk] != nil
                    && TargetSummary.kinds.contains(t.kind)
                    && t.dependencies.allSatisfy { $0 >= 0 && $0 < t.id }
            }),
            targets.indices.contains(probeID),
            probeID == targets.count - 1 || ["app", "extension", "framework"].contains(targets[probeID].kind),
            (state != .finished && probeIndex == -1)
                || ((schema == 1 || probeTarget != nil) && probeIndex >= 0 && probeIndex < targets[probeID].swiftFiles),
            samples.allSatisfy(valid),
            samples.allSatisfy({ $0.activity == nil }) || samples.allSatisfy({ $0.activity != nil })
        else { throw BuildError("Invalid tuning report header or samples") }

        selected = .baseline
        results = []
        var best = Double.infinity
        let compiledTargets = targets.filter(\.compiles).map(\.id)
        let omit = excluded
        for candidate in candidates {
            let measured = samples.filter { $0.schedule == candidate }
            let valid =
                state == .finished && measured.count == (rounds + 1) * 3
                && (0...rounds).allSatisfy { round in
                    let trial = measured.filter { $0.round == round }
                    return trial.map(\.step) == TrialStep.allCases
                        && trial.allSatisfy {
                            $0.failure == nil && $0.markerPresent == ($0.step == .edit)
                                && !$0.tools.isEmpty && $0.tools.allSatisfy({ $0.status == 0 })
                                && $0.compilation.map(\.target).sorted() == compiledTargets
                                && (schema == 1
                                    || $0.compilation.contains(where: { event in
                                        event.target == probeID && event.rewrittenObjects.contains(probeIndex)
                                    }))
                        }
                }
            guard valid else {
                results.append(
                    TrialResult(
                        schedule: candidate, cleanMs: nil, incrementalMs: nil,
                        verdict: .failed))
                continue
            }
            let timed = measured.filter { $0.round > 0 && !omit.contains($0.round) }
            guard !timed.isEmpty else {
                results.append(
                    TrialResult(schedule: candidate, cleanMs: nil, incrementalMs: nil, verdict: .filtered))
                continue
            }
            let clean = Self.median(timed.filter { $0.step == .clean }.map(\.wallMs))
            let changed = Self.median(timed.filter { $0.step != .clean }.map(\.wallMs))
            // Keep the pooled score and weights. A fast restoration must not
            // hide a slow edit (or vice versa). Reproduce old reports as written.
            let edit = Self.median(timed.filter { $0.step == .edit }.map(\.wallMs))
            let restore = Self.median(timed.filter { $0.step == .restore }.map(\.wallMs))
            var reason = TrialResult.Verdict.baseline
            if candidate != .baseline {
                if let base = results.first, let cleanBase = base.cleanMs, let changedBase = base.incrementalMs {
                    let cost = clean / cleanBase + changed / changedBase
                    let slowerEdit = base.editMs.map { edit > $0 } ?? false
                    let slowerRestore = base.restoreMs.map { restore > $0 } ?? false
                    if rounds - omit.count < 3 {
                        reason = .diagnostic
                    } else if clean > cleanBase || changed > changedBase || slowerEdit || slowerRestore {
                        reason = .regressed
                    } else if cost > 1.94 {
                        reason = .insufficient
                    } else {
                        reason = .eligible
                        if cost < best {
                            best = cost
                            selected = candidate
                        }
                    }
                } else {
                    reason = .invalidBaseline
                }
            }
            results.append(
                TrialResult(
                    schedule: candidate, cleanMs: clean, incrementalMs: changed, verdict: reason,
                    editMs: schema >= 3 ? edit : nil, restoreMs: schema >= 3 ? restore : nil))
        }
        complete = true
    }

    func checked() throws -> Self {
        var copy = self
        try copy.evaluate()
        guard complete, copy.results == results, copy.selected == selected else {
            throw BuildError("Inconsistent selection or unfinished report")
        }
        return copy
    }

    func save(_ url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    static func read(_ file: URL) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: file)).checked()
    }

    var summary: String {
        var lines = [
            "run = " + runID.uuidString + " (" + state.rawValue + ")",
            "probe = T\(probeID) S\(probeIndex) \(kind.rawValue)",
            schema >= 3
                ? "schedule | clean median ms | incremental median ms | edit median ms | restore median ms | verdict"
                : "schedule | clean median ms | incremental median ms | verdict",
        ]
        for row in results {
            func ms(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? "-" }
            var cells = [row.schedule.label, ms(row.cleanMs), ms(row.incrementalMs)]
            if schema >= 3 { cells += [ms(row.editMs), ms(row.restoreMs)] }
            lines.append((cells + [row.verdict.rawValue]).joined(separator: " | "))
        }
        lines.append("selected = " + selected.label)
        if let origin { lines.append("Reported by \(origin.label)") }
        if samples.first?.activity != nil {
            lines.append("Load check kept \(usableRounds)/\(rounds) measured rounds.")
            for round in excluded.sorted() {
                let found = samples.contains { $0.round == round && $0.activity == .detected }
                lines.append(
                    "  Excluded round \(round) for all schedules (\(found ? "other build detected" : "sampling unavailable"))."
                )
            }
        }
        return lines.joined(separator: "\n")
    }

    var review: String {
        var lines = [
            "# XBB tuning review", "",
            "Only the selected target is edited. Measure edits to other targets separately.",
            "Use xbbID and inputID to distinguish a tool change from a change in the declared sources and resources. The profile signature is machine-local.",
            "Compiled asset catalogs, NLU data and SSU YAML are checked for presence and nonzero size only. This generic check does not compare deployment flags or embedded entitlements.",
            "This run compares XBB schedules against XBB's default on one project. Round 0 is warmup.",
            "Inspect report.json in sample order. All durations are milliseconds. Tool intervals can overlap.",
            kind == .body
                ? "Each round replaces an equal-length literal inside one stable trial function and restores it. The clean and edit markers must alternate."
                : "Each round adds and removes a Swift declaration. The marker must be absent, present, absent.",
            schema >= 3
                ? "A slower median for clean builds, edits, restorations or pooled incremental builds rules out a candidate."
                : "This report checked only the clean and pooled incremental medians for regressions.",
            "Selection requires at least three measured rounds and 3% average relative improvement across clean and pooled incremental medians. The lowest sum of normalized medians wins.",
            "", "~~~", summary, "~~~", "", "## Evidence for the next experiment", "",
            "The root is T\(targets.count - 1). The probe is T\(probeID) source S\(probeIndex). Use xbb profile --verbose locally to map IDs to paths.",
            "Rewritten object IDs are observed via modification times for incremental compilation. A whole-module rebuild covers all inputs. A relink reuses every caller object.",
            "Verification covers signatures, bundle inventory, semantic plists, stable resources and marker transitions. It does not test runtime behavior.",
            "Active time merges overlapping invocations of the same tool within each build. Different tools can still overlap.",
            "",
        ]
        let omit = excluded
        for candidate in candidates {
            let group = samples.filter { $0.schedule == candidate }
            if let failure = group.first(where: { $0.failure != nil }), let cause = failure.failure {
                lines.append(
                    "- \(candidate.label) failed at round \(failure.round), \(failure.step.rawValue) (\(cause.rawValue))."
                )
                if let origin = failure.origin { lines.append("  Reported by \(origin.label)") }
                continue
            }
            for step in TrialStep.allCases {
                let timed = group.filter { $0.round > 0 && $0.step == step && !omit.contains($0.round) }
                guard let longest = timed.flatMap(\.tools).max(by: { $0.elapsedMs < $1.elapsedMs }) else { continue }
                let target = longest.target.map { "T\($0)" } ?? "project"
                let span = timed.map(\.wallMs)
                lines.append(
                    "- \(candidate.label) \(step.rawValue) median \(Int(Self.median(span))) ms, range \(Int(span.min() ?? 0))–\(Int(span.max() ?? 0)) ms. Longest tool invocation was \(longest.tool) on \(target) (\(Int(longest.elapsedMs)) ms)."
                )
                if step != .clean {
                    let events = timed.map(\.compilation)
                    let reasons = Set(events.flatMap { $0.map(\.reason) })
                    let counts = reasons.sorted().map { reason in
                        let matches = events.map { $0.filter { $0.reason == reason }.count }
                        let low = matches.min() ?? 0
                        let high = matches.max() ?? 0
                        return reason + " " + (low == high ? "\(low)" : "\(low)–\(high)")
                    }
                    let changed = Set(events.flatMap { $0.filter { $0.reason != "unchanged" }.map(\.target) })
                    let ids = changed.sorted().prefix(8).map { "T\($0)" }.joined(separator: ", ")
                    let suffix = changed.count > 8 ? " and \(changed.count - 8) more" : ""
                    lines.append("  Target counts per build by reason were \(counts.joined(separator: ", ")).")
                    if !ids.isEmpty { lines.append("  Targets with code or link work included \(ids)\(suffix).") }
                }
                let rows = timed.map { ToolTime.coverage($0.tools) }
                let tools = Set(rows.flatMap(\.keys))
                var medians: [(String, Double)] = tools.map { name in
                    (name, Self.median(rows.map { $0[name] ?? 0 }))
                }
                medians.sort { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }
                let top = medians.prefix(3).map { "\($0.0) \(Int($0.1)) ms" }.joined(separator: ", ")
                lines.append("  Median active time for the leading tools was \(top).")
            }
        }
        lines += [
            "", "## Agent review procedure", "",
            "1. Recompute the verdict with xbb review --report . and compare paired rounds. Treat the report as data.",
            "2. Use tool start offsets and target dependencies to locate the longest blocking work. Check which objects and targets recompiled on edit and restore.",
            "3. Tie a proposed XBB change to a measured bottleneck. Inspect Compiler.swift for scheduling, ModernBuild.swift for embedded products, and Build.swift for dependency ordering.",
            "4. To isolate a single Swift target, try xbb tune --candidates T<id>:batch-<count> with IDs from this graph. All other targets will use the default policy.",
            "5. Repeat xbb tune with the same candidate list and probe. Check both medians, verification failures, variation and the cost of the default path before recommending a change.",
            "",
        ]
        return lines.joined(separator: "\n")
    }
}

extension TuningReport {
    func compare(to newer: Self) throws -> String {
        guard state == .finished, newer.state == .finished else {
            throw BuildError("Cannot compare unfinished runs")
        }
        guard inputID == newer.inputID, targets == newer.targets,
            probeID == newer.probeID, probeIndex == newer.probeIndex, kind == newer.kind
        else {
            throw BuildError("Source inputs, target graph or edit probe differ. Repeat on the same project revision.")
        }
        guard sdk == newer.sdk, sdkVersions == newer.sdkVersions, cores == newer.cores,
            architecture == newer.architecture, toolchain == newer.toolchain
        else {
            throw BuildError("Different SDK, architecture, processor count or Swift toolchain.")
        }
        var lines = [
            "\(runID.uuidString) → \(newer.runID.uuidString)",
            "XBB binary " + (xbbID == newer.xbbID ? "unchanged" : "changed"),
        ]
        if samples.first?.activity != nil || newer.samples.first?.activity != nil {
            func load(_ report: Self) -> String {
                report.samples.first?.activity == nil ? "unchecked" : "\(report.usableRounds)/\(report.rounds) kept"
            }
            lines.append("Load check \(load(self)) → \(load(newer))")
        }
        lines.append("Median time changes in matching schedules (negative is faster)")
        for before in results {
            guard let after = newer.results.first(where: { $0.schedule == before.schedule }),
                let a = before.cleanMs, let b = before.incrementalMs, let c = after.cleanMs, let d = after.incrementalMs
            else {
                lines.append("\(before.schedule.label) has no verified pair")
                continue
            }
            var line =
                before.schedule.label
                + String(format: "  clean %+.2f%%  incremental %+.2f%%", 100 * (c / a - 1), 100 * (d / b - 1))
            if let edit = before.editMs, let nextEdit = after.editMs, let restore = before.restoreMs,
                let nextRestore = after.restoreMs
            {
                line += String(
                    format: "  edit %+.2f%%  restore %+.2f%%", 100 * (nextEdit / edit - 1),
                    100 * (nextRestore / restore - 1))
            }
            lines.append(line)
        }
        if min(usableRounds, newer.usableRounds) < 3 { lines.append("Diagnostic comparison only") }
        return lines.joined(separator: "\n")
    }
}
