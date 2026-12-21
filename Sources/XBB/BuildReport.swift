import Foundation

/// One observed build. Unlike a tuning trial this never edits sources, runs a
/// benchmark or selects a profile. The recipient needs only the JSON file.
struct BuildReport: Codable {
    enum Format: String, Codable { case v1 = "xbb.build.1" }
    struct Target: Codable, Equatable {
        let id: Int
        let workspaceID: Int?
        let sdk: String
        let kind: String
        let dependencies: [Int]
        let swiftFiles: Int
        let resources: Int
        let scripts: Int

        init(_ id: Int, workspaceID: Int? = nil, target: BuildTarget, sdk: String, dependencies: [Int]) {
            self.id = id
            self.workspaceID = workspaceID
            self.sdk = sdk
            self.kind = target.reportKind
            self.dependencies = dependencies.sorted()
            swiftFiles = target.sources.filter { $0.pathExtension == "swift" }.count
            resources = target.resources.count
            scripts = target.scripts.count
        }
    }
    struct Interval: Codable {
        let target: Int
        let startMs: Double
        let elapsedMs: Double
    }
    let format: Format
    let success: Bool
    let jobs: Int
    let parallelTargets: Int?
    let wallMs: Double
    let targets: [Target]
    let intervals: [Interval]
    let tools: [ToolEvent]
    let compilation: [CompileEvent]

    static func capture(_ request: Options, file: URL, body: (Options) async throws -> URL) async throws -> URL {
        let files = FileManager.default
        let parent = file.deletingLastPathComponent().resolvingSymlinksInPath()
        let output = request.output.resolvingSymlinksInPath()
        var directory: ObjCBool = false
        guard !files.fileExists(atPath: file.path),
            files.fileExists(atPath: parent.path, isDirectory: &directory), directory.boolValue,
            !parent.path.hasPrefix(output.path + "/")
        else { throw BuildError("Choose a new report file in an existing directory outside the product bundles") }
        let trace = BuildTrace([], reporting: true)
        var options = request
        options.trace = trace
        let product: URL
        do {
            product = try await body(options)
        } catch {
            do {
                try trace.report(success: false, jobs: request.jobs).write(file)
            } catch let reportError {
                throw BuildError("\(error)\nUnable to save failed build report: \(reportError)")
            }
            throw error
        }
        try trace.report(success: true, jobs: request.jobs).write(file)
        return product
    }

    private func write(_ file: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: file, options: .withoutOverwriting)
    }

    static func readIfPresent(_ file: URL) throws -> Self? {
        struct Header: Decodable { let format: String? }
        let data = try Data(contentsOf: file)
        let decoder = JSONDecoder()
        guard try decoder.decode(Header.self, from: data).format != nil else { return nil }
        let report = try decoder.decode(Self.self, from: data)
        let indices = report.targets.indices
        guard (1...1024).contains(report.jobs), (1...1024).contains(report.parallelTargets ?? report.jobs),
            (0...604_800_000).contains(report.wallMs),
            !report.success || !indices.isEmpty,
            report.targets.enumerated().allSatisfy({ index, target in
                target.id == index && SDK(rawValue: target.sdk) != nil
                    && TargetSummary.kinds.contains(target.kind)
                    && target.dependencies.allSatisfy { (0..<index).contains($0) }
                    && (target.workspaceID ?? 0) >= 0 && target.swiftFiles >= 0 && target.resources >= 0
                    && target.scripts >= 0
            }),
            Set(report.intervals.map(\.target)).count == report.intervals.count,
            report.intervals.allSatisfy({
                indices.contains($0.target) && $0.startMs >= 0 && $0.elapsedMs >= 0
                    && $0.startMs + $0.elapsedMs <= report.wallMs + 2
            }),
            validEvents(report.tools, report.compilation, targets: indices, wallMs: report.wallMs)
        else { throw BuildError("Invalid build report") }
        return report
    }

    private var hits: Int { compilation.filter { $0.reason == "unchanged" }.count }
    private var relinks: Int { compilation.filter { $0.reason == "relink" }.count }

    var review: String {
        var lines = [
            "Build \(success ? "succeeded" : "failed") in \(Int(wallMs)) ms, \(targets.count) targets, \(jobs) jobs",
            "Code reuse \(hits)/\(compilation.count), link-only \(relinks)",
        ]
        if let parallelTargets { lines.append("Maximum parallel targets  \(parallelTargets)") }
        if !success && targets.isEmpty { lines.append("Build stopped before the target plan was ready.") }
        let categories = Dictionary(grouping: tools, by: \.tool)
            .map { ($0, $1.count, $1.reduce(0) { $0 + $1.elapsedMs }) }
            .sorted { $0.2 > $1.2 }
        if !categories.isEmpty {
            lines.append("Cumulative tool time in ms (parallel calls overlap)")
            for (tool, count, time) in categories.prefix(8) {
                lines.append("  \(tool)  \(Int(time))  (\(count) calls)")
            }
        }
        for event in tools.filter({ $0.status != 0 }).prefix(5) {
            let label = event.target.map { "T\($0) " } ?? ""
            lines.append("\(label)\(event.tool) exited with \(event.status)")
        }
        for event in compilation {
            if let batches = event.batches, let seed = event.batchSeed {
                lines.append("T\(event.target)  \(batches) Swift batches, seed \(seed)")
            }
        }
        let reasons = Dictionary(grouping: compilation, by: \.reason)
        for reason in reasons.keys.sorted() where reason != "unchanged" {
            let events = reasons[reason] ?? []
            let examples = events.prefix(5).map { "T\($0.target)" }.joined(separator: ", ")
            lines.append("\(reason)  \(events.count)  \(examples)")
        }
        if !intervals.isEmpty {
            lines.append("Longest target jobs in ms")
            for interval in intervals.sorted(by: { $0.elapsedMs > $1.elapsedMs }).prefix(8) {
                let target = targets[interval.target]
                let node = target.workspaceID.map { "  inspect id \($0)" } ?? ""
                lines.append("  T\(target.id)  \(target.kind)  \(target.sdk)  \(Int(interval.elapsedMs))\(node)")
            }
        }
        return lines.joined(separator: "\n")
    }

    func compare(to other: Self) throws -> String {
        guard success && other.success, targets == other.targets else {
            throw BuildError("Compare successful builds with matching target graphs")
        }
        return """
            Observed builds (verify source revisions, machine and cache state separately)
            Wall ms  \(Int(wallMs)) -> \(Int(other.wallMs))
            Code reuse  \(hits) -> \(other.hits)
            Link-only  \(relinks) -> \(other.relinks)
            """
    }
}
