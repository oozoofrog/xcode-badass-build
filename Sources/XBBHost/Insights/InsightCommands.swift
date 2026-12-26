import Foundation

public enum InsightCommands {
    private static let textFindingsLimit = 15

    public static func run(_ parsed: ParsedCLI, _ context: HostContext) -> Int32? {
        do {
            switch parsed.command {
            case .last(let purpose, let mode, let logLines, let json):
                let project = try Paths.resolveProjectName(override: parsed.projectOverride, cwd: context.cwd)
                let reader = InsightLedgerReader.open(config: context.config)
                let (run, failures) = reader?.lastRunWithFailures(project: project, purpose: purpose) ?? (nil, [])
                writeStdout(AgenticViews.formatLast(
                    run: run,
                    failures: failures,
                    mode: mode,
                    logLines: logLines,
                    json: json,
                    allowedRoot: context.config.rootPath
                ) + "\n")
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
                let now = Date().timeIntervalSince1970
                let since = now - Double(max(days, 0)) * 86400
                let cutoff = now - 3 * 86400
                let maxFindings: Int? = json ? nil : textFindingsLimit
                // Pin historical statistics and cached size rows in a single read snapshot,
                // ending the transaction before filesystem walks or live PID probes.
                let snapshot = reader?.readHistoricalSnapshot(
                    projectFilter: scope,
                    since: since,
                    cutoff: cutoff,
                    now: now,
                    includeCachedSizes: true,
                    maxFindings: maxFindings
                )
                let dirs = (try? Paths.managedDirectories(config: context.config, projectFilter: scope)) ?? []
                let sizes = AgenticViews.resolveDirectorySizes(dirs: dirs, cachedSizes: snapshot?.cachedSizes ?? [:])
                let items = AgenticViews.computeInsights(
                    snapshot: snapshot,
                    projectFilter: scope,
                    managedDirs: dirs,
                    dirSizes: sizes,
                    maxFindings: maxFindings,
                    now: now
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
        json: Bool,
        allowedRoot: String? = nil
    ) -> String {
        guard let r = run else { return json ? "null" : "no recorded runs" }
        let log: String?
        if mode == .log {
            if let allowedRoot, r.id > 0 {
                log = RingLogReader.tail(r.logPath, count: logLines, allowedRoot: allowedRoot, expectedRunId: r.id)
            } else {
                log = "log unavailable"
            }
        } else {
            log = nil
        }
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

    private static func formatTopEntries(_ entries: [InsightLedgerReader.TopEntry], unit: String = "") -> String {
        entries.prefix(3).map { "\($0.name)=\($0.total)\(unit)" }.joined(separator: ", ")
    }

    private static func insightRank(_ severity: Severity) -> Int {
        switch severity {
        case .fail: return 0
        case .warn: return 1
        case .info: return 2
        case .ok: return 3
        }
    }

    private static func precedes(_ lhs: InsightItem, _ rhs: InsightItem) -> Bool {
        (insightRank(lhs.severity), lhs.project ?? "", lhs.category, lhs.evidence) <
        (insightRank(rhs.severity), rhs.project ?? "", rhs.category, rhs.evidence)
    }

    static func resolveDirectorySizes(
        dirs: [ManagedDirectory],
        cachedSizes: [String: InsightLedgerReader.CachedPurposeSize],
        walk: (String) -> Int64 = Paths.directoryDiskBytes(at:)
    ) -> [String: Int64] {
        var sizes = [String: Int64]()
        for dir in dirs {
            let canonicalDir = Paths.realpathOrStandardized(dir.path)
            let markerMtime = dir.marker.mtime.timeIntervalSince1970
            if let cached = cachedSizes[dir.key],
               cached.sizeBytes > 0,
               let sizeAt = cached.sizeAt,
               sizeAt >= markerMtime,
               Paths.realpathOrStandardized(cached.path) == canonicalDir {
                sizes[dir.key] = cached.sizeBytes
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
        let reader: InsightLedgerReader?
        if let ledger {
            let path = InsightLedgerReader.databasePath(of: ledger) ?? config.sqlitePath
            reader = InsightLedgerReader.open(path: path, debug: config.debug)
        } else {
            reader = nil
        }
        return computeInsights(
            reader: reader,
            projectFilter: projectFilter,
            days: days,
            managedDirs: managedDirs,
            dirSizes: dirSizes,
            maxFindings: nil,
            now: now
        )
    }

    static func computeInsights(
        reader: InsightLedgerReader?,
        projectFilter: String?,
        days: Int,
        managedDirs: [ManagedDirectory],
        dirSizes: [String: Int64],
        maxFindings: Int? = nil,
        now: Double = Date().timeIntervalSince1970,
        onAfterCountsBeforeMedians: (() -> Void)? = nil
    ) -> [InsightItem] {
        let since = now - Double(max(days, 0)) * 86400
        let cutoff = now - 3 * 86400
        let snapshot = reader?.readHistoricalSnapshot(
            projectFilter: projectFilter,
            since: since,
            cutoff: cutoff,
            now: now,
            includeCachedSizes: false,
            maxFindings: maxFindings,
            onAfterCountsBeforeMedians: onAfterCountsBeforeMedians
        )
        return computeInsights(
            snapshot: snapshot,
            projectFilter: projectFilter,
            managedDirs: managedDirs,
            dirSizes: dirSizes,
            maxFindings: maxFindings,
            now: now
        )
    }

    static func computeInsights(
        snapshot: InsightLedgerReader.HistoricalSnapshot?,
        projectFilter: String?,
        managedDirs: [ManagedDirectory],
        dirSizes: [String: Int64],
        maxFindings: Int? = nil,
        now: Double = Date().timeIntervalSince1970
    ) -> [InsightItem] {
        let statsByProject = snapshot?.projectStats ?? [:]
        let dirsByProject = Dictionary(
            grouping: managedDirs.filter { projectFilter == nil || $0.project == projectFilter },
            by: \.project
        )

        var items = [InsightItem]()
        func appendFinding(_ item: InsightItem) {
            InsightLedgerReader.insertBounded(item, into: &items, limit: maxFindings, precedes: precedes)
        }

        for project in Set(statsByProject.keys).union(dirsByProject.keys).sorted() {
            let stats = statsByProject[project]
            let buildCount = stats?.buildCount ?? 0
            let coldCount = stats?.coldCount ?? 0
            let waitTotal = stats?.lockWaitTotal ?? 0
            let purposes = dirsByProject[project] ?? []
            // Keep suggested commands scoped to the reported project, including --all reports.
            let scope = (try? Paths.validateName(project)) != nil ? " -p " + project : ""

            func add(_ category: String, _ severity: Severity, _ summary: String, _ evidence: String, _ action: String) {
                appendFinding(InsightItem(
                    category: category,
                    severity: severity,
                    project: project,
                    summary: summary,
                    evidence: evidence,
                    action: action
                ))
            }

            if let hits = snapshot?.thrashByProject[project] {
                for hit in hits {
                    add(
                        "thrash",
                        .fail,
                        "Repeated build failure",
                        hit.evidence,
                        "eyebuild last" + (hit.purpose.map { " " + $0 } ?? "") + " --errors" + scope
                    )
                }
            }

            let rate = Double(coldCount) / Double(max(1, buildCount))
            let coldMs = snapshot?.coldMedians[project]
            let warmMs = snapshot?.warmMedians[project]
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

            let p95 = snapshot?.lockWaitP95[project] ?? 0
            if waitTotal > 30_000 || p95 > 15_000 {
                let topAgents = snapshot?.topLockWaitAgents[project] ?? []
                add(
                    "lock_contention",
                    .warn,
                    "Build lock contention",
                    "total \(waitTotal)ms, p95 \(p95)ms, " + formatTopEntries(topAgents, unit: "ms"),
                    "Use read-only queries or batch commands with eyebuild lock batch" + scope + " -- ./build.sh"
                )
            }

            if let regressions = snapshot?.regressionsByProject[project] {
                for reg in regressions {
                    add(
                        "duration_regression",
                        .warn,
                        "Slower builds for \(reg.signature)",
                        reg.evidence,
                        "eyebuild history -n 20" + scope
                    )
                }
            }

            if let warnings = snapshot?.topWarningsByProject[project], !warnings.isEmpty {
                add(
                    "warnings",
                    .info,
                    "Recurring warnings",
                    formatTopEntries(warnings),
                    "eyebuild last --warnings" + scope
                )
            }

            if let steps = snapshot?.topStepsByProject[project], !steps.isEmpty {
                add(
                    "slow_steps",
                    .info,
                    "Slow build phases",
                    formatTopEntries(steps, unit: "ms"),
                    "eyebuild last --log 100" + scope
                )
            }
        }

        if let snapshot {
            for item in InsightLedgerReader.contentionFindings(
                waiters: snapshot.liveWaiterCandidates,
                leases: snapshot.liveLeaseCandidates,
                now: now
            ) {
                appendFinding(item)
            }
        }

        if maxFindings != nil {
            return items
        }
        return items.sorted(by: precedes)
    }

    public static func formatInsights(_ items: [InsightItem], json: Bool) -> String {
        if json { return CompactJSON.encode(items) }
        if items.isEmpty { return "no actionable findings" }
        return items.prefix(15).map {
            line("[\($0.severity.rawValue)] \($0.project ?? "-") \($0.summary) — \($0.evidence) → \($0.action)")
        }.joined(separator: "\n")
    }
}
