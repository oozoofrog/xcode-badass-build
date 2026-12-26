import Foundation

public enum InsightCommands {
    public static func run(_ parsed: ParsedCLI, _ context: HostContext) -> Int32? {
        do {
            switch parsed.command {
            case .last(let purpose, let mode, let logLines, let json):
                let project = try Paths.resolveProjectName(override: parsed.projectOverride, cwd: context.cwd)
                let reader = InsightLedgerReader.open(config: context.config)
                let run = reader?.recentRuns(project: project, purpose: purpose, limit: 1).first
                let failures = run.flatMap { reader?.failuresForRun(id: $0.id) } ?? []
                writeStdout(AgenticViews.formatLast(run: run, failures: failures, mode: mode, logLines: logLines, json: json) + "\n")
                return 0

            case .history(let all, let limit, let json):
                let scope: String? = all ? nil : try? Paths.resolveProjectName(override: parsed.projectOverride, cwd: context.cwd)
                let reader = InsightLedgerReader.open(config: context.config)
                let runs = reader?.recentRuns(project: scope, purpose: nil, limit: limit) ?? []
                writeStdout(AgenticViews.formatHistory(runs: runs, json: json) + "\n")
                return 0

            case .insights(let all, let days, let json):
                let scope: String? = all ? nil : try? Paths.resolveProjectName(override: parsed.projectOverride, cwd: context.cwd)
                let reader = InsightLedgerReader.open(config: context.config)
                let dirs = (try? Paths.managedDirectories(config: context.config, projectFilter: scope)) ?? []
                let sizes = AgenticViews.resolveDirectorySizes(dirs: dirs, cachedSizes: reader?.cachedPurposeSizes(projectFilter: scope) ?? [:])
                let items = AgenticViews.computeInsights(
                    config: context.config,
                    reader: reader,
                    projectFilter: scope,
                    days: days,
                    managedDirs: dirs,
                    dirSizes: sizes
                )
                writeStdout(AgenticViews.formatInsights(items, json: json) + "\n")
                return 0

            default:
                return nil
            }
        } catch let err as EyebuildError {
            writeStderr(err.stderrLine + "\n")
            return err.exitCode
        } catch {
            writeStderr("eyebuild: \(error.localizedDescription)\n")
            return 1
        }
    }

    private static func writeStdout(_ text: String) {
        if let data = text.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
        }
    }

    private static func writeStderr(_ text: String) {
        if let data = text.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}

public enum AgenticViews {
    static func line(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    private static func time(_ ms: Int?) -> String { ms.map { "\($0)ms" } ?? "-" }
    private static func exit(_ r: RunRecord) -> String { r.exitCode.map(String.init) ?? "running" }
    private static func name(_ r: RunRecord) -> String { r.project + "/" + (r.purpose ?? "-") }

    private struct Last: Encodable {
        let run: RunRecord
        let failures: [FailureRecord]
        let log: String?
    }

    public static func formatLast(
        run: RunRecord?,
        failures: [FailureRecord],
        mode: LastViewMode,
        logLines: Int,
        json: Bool
    ) -> String {
        guard let r = run else { return json ? "null" : "no recorded runs" }
        let log = mode == .log ? RingLogReader.tail(r.logPath, count: logLines) : nil
        let errors = Dictionary(grouping: failures, by: \.fingerprint).compactMap { _, group -> FailureRecord? in
            guard let f = group.first else { return nil }
            return FailureRecord(
                runId: r.id,
                fingerprint: f.fingerprint,
                sample: f.sample,
                count: group.reduce(0) { $0 + $1.count }
            )
        }.sorted { $0.count == $1.count ? $0.fingerprint < $1.fingerprint : $0.count > $1.count }
        if json { return CompactJSON.encode(Last(run: r, failures: errors, log: log)) }
        if let log { return log }
        let codes = r.topWarningCodes.prefix(5).map { "\($0.code)=\($0.count)" }.joined(separator: " ")
        if mode == .warnings { return line("warnings: \(r.warnings)" + (codes.isEmpty ? "" : " " + codes)) }
        if mode == .errors {
            return errors.isEmpty ? "no recorded errors" : errors.map {
                line("\($0.count)× [\($0.fingerprint)] \($0.sample)")
            }.joined(separator: "\n")
        }
        let git = "\(r.gitBranch ?? "-")@\(r.gitHead ?? "-")"
        var lines = [
            "run #\(r.id) \(name(r)) \(r.kind.rawValue) exit=\(exit(r)) \(time(r.durationMs)) (wait \(time(r.lockWaitMs)), \(r.warm ? "warm" : "cold")) git=\(git) warn=\(r.warnings) err=\(r.errors)"
        ]
        lines += errors.prefix(5).map { "\($0.count)× \($0.sample.prefix(240))" }
        if !codes.isEmpty { lines.append("warnings: " + codes) }
        if let path = r.logPath { lines.append("log: " + path) }
        return lines.map(line).joined(separator: "\n")
    }

    public static func formatHistory(runs: [RunRecord], json: Bool) -> String {
        if json { return CompactJSON.encode(runs) }
        if runs.isEmpty { return "no recorded runs" }
        return runs.map { r in
            let date = Paths.formatListDate(Date(timeIntervalSince1970: r.startedAt))
            return line([
                date, name(r), r.kind.rawValue, time(r.durationMs), time(r.lockWaitMs), exit(r),
                r.warm ? "warm" : "cold", "\(r.warnings)/\(r.errors)", r.fingerprintSet ?? "-"
            ].joined(separator: "  "))
        }.joined(separator: "\n")
    }

    private static func top(_ totals: [String: Int], unit: String = "") -> String {
        totals.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .prefix(3).map { "\($0.key)=\($0.value)\(unit)" }.joined(separator: ", ")
    }

    static func resolveDirectorySizes(
        dirs: [ManagedDirectory],
        cachedSizes: [String: Int64],
        walk: (String) -> Int64 = Paths.directoryDiskBytes(at:)
    ) -> [String: Int64] {
        var sizes = [String: Int64]()
        for dir in dirs {
            if let cached = cachedSizes[dir.key], cached > 0 {
                sizes[dir.key] = cached
            } else {
                sizes[dir.key] = walk(dir.path)
            }
        }
        return sizes
    }

    public static func computeInsights(
        config: EyebuildConfig,
        ledger: Ledger?,
        projectFilter: String?,
        days: Int,
        managedDirs: [ManagedDirectory],
        dirSizes: [String: Int64],
        now: Double = Date().timeIntervalSince1970
    ) -> [InsightItem] {
        let reader = ledger == nil ? nil : InsightLedgerReader.open(config: config)
        return computeInsights(
            config: config,
            reader: reader,
            projectFilter: projectFilter,
            days: days,
            managedDirs: managedDirs,
            dirSizes: dirSizes,
            now: now
        )
    }

    static func computeInsights(
        config: EyebuildConfig,
        reader: InsightLedgerReader?,
        projectFilter: String?,
        days: Int,
        managedDirs: [ManagedDirectory],
        dirSizes: [String: Int64],
        now: Double = Date().timeIntervalSince1970
    ) -> [InsightItem] {
        let since = now - Double(max(days, 0)) * 86400
        let cutoff = now - 3 * 86400
        let statsByProject = reader?.projectStats(projectFilter: projectFilter, since: since, now: now) ?? [:]
        let dirsByProject = Dictionary(
            grouping: managedDirs.filter { projectFilter == nil || $0.project == projectFilter },
            by: \.project
        )

        var thrashByProject = [String: [InsightLedgerReader.ThrashHit]]()
        if let reader {
            for hit in reader.thrashHits(projectFilter: projectFilter, since: since, now: now) {
                thrashByProject[hit.project, default: []].append(hit)
            }
        }

        var regressionsByProject = [String: [InsightLedgerReader.RegressionCandidate]]()
        if let reader {
            for candidate in reader.regressionCandidates(projectFilter: projectFilter, since: since, cutoff: cutoff, now: now) {
                regressionsByProject[candidate.project, default: []].append(candidate)
            }
        }

        let warningsAndSteps = reader?.warningsAndSteps(projectFilter: projectFilter, since: since, now: now) ?? [:]
        var items = [InsightItem]()

        for project in Set(statsByProject.keys).union(dirsByProject.keys).sorted() {
            let stats = statsByProject[project]
            let buildCount = stats?.buildCount ?? 0
            let coldCount = stats?.coldCount ?? 0
            let warmCount = stats?.warmCount ?? 0
            let runCount = stats?.runCount ?? 0
            let waitTotal = stats?.lockWaitTotal ?? 0
            let purposes = dirsByProject[project] ?? []
            // Keep suggested commands scoped to the reported project, including --all reports.
            let scope = (try? Paths.validateName(project)) != nil ? " -p " + project : ""

            func add(_ category: String, _ severity: Severity, _ summary: String, _ evidence: String, _ action: String) {
                items.append(InsightItem(
                    category: category,
                    severity: severity,
                    project: project,
                    summary: summary,
                    evidence: evidence,
                    action: action
                ))
            }

            if let hits = thrashByProject[project] {
                for hit in hits {
                    add(
                        "thrash",
                        .fail,
                        "Repeated build failure",
                        "\(hit.count)× in \(hit.spanMinutes)m, fp=\(hit.fp)",
                        "eyebuild last" + (hit.purpose.map { " " + $0 } ?? "") + " --errors" + scope
                    )
                }
            }

            let rate = Double(coldCount) / Double(max(1, buildCount))
            let coldMs = (reader != nil && coldCount > 0)
                ? reader?.medianDuration(project: project, since: since, now: now, warm: false, count: coldCount)
                : nil
            let warmMs = (reader != nil && warmCount > 0)
                ? reader?.medianDuration(project: project, since: since, now: now, warm: true, count: warmCount)
                : nil
            let slowCold = rate > 0.6 && warmMs != nil && Double(coldMs ?? 0) > 1.3 * Double(warmMs ?? 0)
            if purposes.count >= 4 || slowCold {
                let sizes = purposes.compactMap { dirSizes[$0.path] ?? dirSizes[$0.key] }
                let size = (sizes.count < purposes.count ? "≥" : "") + String(format: "%.2fGB", Double(sizes.reduce(0, +)) / 1_073_741_824)
                var advice = "eyebuild list"
                if purposes.count > 1, !scope.isEmpty,
                   let oldest = purposes.min(by: { $0.marker.mtime < $1.marker.mtime }),
                   (try? Paths.validateName(oldest.purpose)) != nil {
                    advice = "eyebuild rm " + oldest.purpose
                }
                add(
                    "cold_cache",
                    .warn,
                    "Cold-cache fragmentation",
                    "\(purposes.count) purposes, \(size), \(Int(rate * 100))% cold, median cold/warm \(time(coldMs))/\(time(warmMs))",
                    "Reuse 1–2 stable purposes. Review before cleanup. " + advice + scope
                )
            }

            let p95 = (reader != nil && runCount > 0)
                ? (reader?.lockWaitP95(project: project, since: since, now: now, runCount: runCount) ?? 0)
                : 0
            if waitTotal > 30_000 || p95 > 15_000 {
                let byAgent = reader?.lockWaitByAgent(project: project, since: since, now: now) ?? [:]
                add(
                    "lock_contention",
                    .warn,
                    "Build lock contention",
                    "total \(waitTotal)ms, p95 \(p95)ms, " + top(byAgent, unit: "ms"),
                    "Use read-only queries or batch commands with eyebuild lock batch" + scope + " -- ./build.sh"
                )
            }

            if let reader, let candidates = regressionsByProject[project] {
                for candidate in candidates {
                    if let before = reader.medianDuration(
                        project: project,
                        since: since,
                        now: now,
                        signature: candidate.signature,
                        beforeCutoff: cutoff,
                        count: candidate.baselineCount
                    ),
                    let after = reader.medianDuration(
                        project: project,
                        since: since,
                        now: now,
                        signature: candidate.signature,
                        atOrAfterCutoff: cutoff,
                        count: candidate.currentCount
                    ),
                    Double(after) > Double(before) * 1.3 {
                        add(
                            "duration_regression",
                            .warn,
                            "Slower builds for \(candidate.signature)",
                            "median \(before)ms → \(after)ms (n=\(candidate.baselineCount)/\(candidate.currentCount))",
                            "eyebuild history -n 20" + scope
                        )
                    }
                }
            }

            if let totals = warningsAndSteps[project] {
                let recurring = totals.codes.filter { totals.frequency[$0.key, default: 0] > 1 }
                if !recurring.isEmpty {
                    add("warnings", .info, "Recurring warnings", top(recurring), "eyebuild last --warnings" + scope)
                }
                if !totals.steps.isEmpty {
                    add("slow_steps", .info, "Slow build phases", top(totals.steps, unit: "ms"), "eyebuild last --log 100" + scope)
                }
            }
        }

        if let reader {
            items.append(contentsOf: reader.contentionFindings(now: now))
        }

        let rank: [Severity: Int] = [.fail: 0, .warn: 1, .info: 2, .ok: 3]
        return items.sorted {
            (rank[$0.severity, default: 3], $0.project ?? "", $0.category, $0.evidence) <
            (rank[$1.severity, default: 3], $1.project ?? "", $1.category, $1.evidence)
        }
    }

    public static func formatInsights(_ items: [InsightItem], json: Bool) -> String {
        if json { return CompactJSON.encode(items) }
        if items.isEmpty { return "no actionable findings" }
        return items.prefix(15).map {
            line("[\($0.severity.rawValue)] \($0.project ?? "-") \($0.summary) — \($0.evidence) → \($0.action)")
        }.joined(separator: "\n")
    }
}
