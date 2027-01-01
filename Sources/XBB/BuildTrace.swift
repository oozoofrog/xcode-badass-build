import Foundation

/// Only the XBB call site can leave the machine. Never parse a filename
/// or diagnostic from the project, compiler output or localized error text.
struct XBBSource: RawRepresentable, Codable, Equatable {
    let rawValue: String

    init?(rawValue: String) {
        guard rawValue.wholeMatch(of: /[A-Za-z][A-Za-z0-9_]{0,63}:[1-9][0-9]{0,6}/) != nil else { return nil }
        self.rawValue = rawValue
    }

    init?(_ error: Error) {
        let fileID: String
        let line: Int
        if let error = error as? BuildError {
            (fileID, line) = (error.file, error.line)
        } else if let error = error as? ProjectError {
            switch error {
            case .invalid(_, let file, let n), .unsupported(_, let file, let n, _),
                .configuration(_, let file, let n), .target(_, let file, let n):
                (fileID, line) = (file, n)
            }
        } else {
            return nil
        }
        guard let name = fileID.wholeMatch(of: /XBB\/([A-Za-z][A-Za-z0-9_]*)\.swift/)?.1 else { return nil }
        self.init(rawValue: "\(name):\(line)")
    }

    var label: String { "XBB " + rawValue.replacingOccurrences(of: ":", with: ".swift:") }
}

/// A closed set of build decisions. A report never supplies executable paths or flags.
enum Schedule: Hashable, Codable {
    case baseline, whole, incremental
    case batch(Int)
    case balanced(Int)
    case targetBatch(target: Int, count: Int)
    case parallelTargets(Int)

    func supports(_ graph: [TargetSummary]) -> Bool {
        guard case .targetBatch(let index, _) = self else { return true }
        return graph.indices.contains(index) && graph[index].swiftFiles > 0
    }

    func forTarget(_ name: String, selected: String?) -> Schedule {
        guard case .targetBatch = self else { return self }
        return name == selected ? self : .baseline
    }

    static func parse(_ text: String) throws -> Self {
        switch text {
        case "baseline": return .baseline
        case "incremental": return .incremental
        case "whole": return .whole
        default:
            if text.hasPrefix("targets-"), let count = Int(text.dropFirst(8)), (1...128).contains(count) {
                return .parallelTargets(count)
            }
            if text.hasPrefix("batch-"), let count = Int(text.dropFirst(6)), (1...128).contains(count) {
                return .batch(count)
            }
            if text.hasPrefix("balanced-"), let count = Int(text.dropFirst(9)), (2...128).contains(count) {
                return .balanced(count)
            }
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count == 2, parts[0].first == "T", let target = Int(parts[0].dropFirst()), target >= 0,
                parts[1].hasPrefix("batch-"), let count = Int(parts[1].dropFirst(6)), (1...128).contains(count)
            {
                return .targetBatch(target: target, count: count)
            }
            throw BuildError(
                "Expected whole, incremental, targets-N, batch-N, balanced-N or T<id>:batch-N (N = 1...128, balanced needs at least 2)"
            )
        }
    }
    var label: String {
        switch self {
        case .baseline: "baseline"
        case .whole: "whole"
        case .incremental: "incremental"
        case .parallelTargets(let count): "targets-\(count)"
        case .batch(let count): "batch-\(count)"
        case .balanced(let count): "balanced-\(count)"
        case .targetBatch(let id, let count): "T\(id):batch-\(count)"
        }
    }
}

func milliseconds(_ duration: Duration) -> Double {
    let parts = duration.components
    return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
}

struct ToolEvent: Codable {
    static let known: Set<String> = [
        "other", "script", "git", "dsymutil",
        "swiftc", "swift-frontend", "clang", "clang++", "actool", "ibtool", "xcstringstool", "codesign",
        "swift-package", "libtool", "derq", "appintentsmetadataprocessor", "appintentsnltrainingprocessor",
        "metal", "metallib", "momc", "xcrun", "tapi", "intentbuilderc", "run_swiftlint.sh",
        "embed_internal_build_provenance.sh",
        "pack_mate_clips.sh",
    ]
    let target: Int?
    let tool: String
    let startMs: Double
    let elapsedMs: Double
    let status: Int32
}

struct CompileEvent: Codable {
    let target: Int
    let mode: String
    let batches: Int?
    var batchSeed: Int?
    let reason: String
    let inputs: Int
    let rewrittenObjects: [Int]
}

func validEvents(_ tools: [ToolEvent], _ compilation: [CompileEvent], targets: Range<Int>, wallMs: Double) -> Bool {
    for tool in tools {
        guard ToolEvent.known.contains(tool.tool), tool.target.map({ targets.contains($0) }) ?? true,
            (0...wallMs + 2).contains(tool.startMs), (0...wallMs + 2).contains(tool.elapsedMs),
            tool.startMs + tool.elapsedMs <= wallMs + 2
        else { return false }
    }
    for compile in compilation {
        guard targets.contains(compile.target), compile.inputs >= 0,
            ["whole", "incremental", "clang"].contains(compile.mode),
            ["fresh", "unchanged", "relink", "external-inputs", "invalid-output", "source-edit", "plan-change"]
                .contains(compile.reason),
            compile.reason != "relink" || (compile.rewrittenObjects.isEmpty && compile.mode != "clang"),
            compile.reason != "unchanged" || compile.rewrittenObjects.isEmpty,
            Set(compile.rewrittenObjects).count == compile.rewrittenObjects.count,
            compile.rewrittenObjects.allSatisfy({ $0 >= 0 && $0 < compile.inputs }),
            compile.batches.map({ (1...128).contains($0) }) ?? true,
            compile.batchSeed.map({
                (1...128).contains($0) && (compile.batches ?? 0) > 1 && compile.mode == "incremental"
            }) ?? true
        else { return false }
    }
    return true
}

/// Only tool categories and integer IDs cross the boundary into the portable report.
/// Paths, compiler arguments, settings, stdout and stderr stay on the build machine.
final class BuildTrace: @unchecked Sendable {
    let start = ContinuousClock.now
    private var ids: [String: Int]
    private let lock = NSLock()
    private var tools: [ToolEvent] = []
    private var compilation: [CompileEvent] = []
    private var plan: [BuildReport.Target] = []
    private var parallelTargets: Int?
    private var intervals: [BuildReport.Interval] = []
    let reporting: Bool

    init(_ names: [String], reporting: Bool = false) {
        self.reporting = reporting
        ids = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, $0) })
    }
    func configure(_ targets: [BuildReport.Target], names: [String] = [], parallelTargets: Int? = nil) {
        lock.withLock {
            plan = targets
            self.parallelTargets = parallelTargets
            ids = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, $0) })
        }
    }
    func id(for name: String) -> Int? { lock.withLock { ids[name] } }

    func completed(_ job: Int, since: ContinuousClock.Instant) {
        let interval = BuildReport.Interval(
            target: job, startMs: milliseconds(start.duration(to: since)),
            elapsedMs: milliseconds(since.duration(to: .now)))
        lock.withLock { intervals.append(interval) }
    }
    func report(jobs: Int, error: Error? = nil) -> BuildReport {
        let elapsed = milliseconds(start.duration(to: .now))
        let (tools, compilation) = snapshot()
        let xbbID = try? executableID()
        return lock.withLock {
            BuildReport(
                format: .v1, success: error == nil, jobs: jobs, parallelTargets: parallelTargets, wallMs: elapsed,
                targets: plan,
                intervals: intervals.sorted { $0.target < $1.target }, tools: tools, compilation: compilation,
                xbbID: xbbID, origin: error.flatMap(XBBSource.init))
        }
    }
    func snapshot() -> ([ToolEvent], [CompileEvent]) {
        lock.withLock { (tools.sorted { $0.startMs < $1.startMs }, compilation.sorted { $0.target < $1.target }) }
    }
    func record(_ event: CompileEvent) { lock.withLock { compilation.append(event) } }

    func finished(
        _ command: String, arguments: [String], target: Int?, since: ContinuousClock.Instant, status: Int32
    ) {
        var tool = URL(fileURLWithPath: command).lastPathComponent
        if tool == "xcrun", arguments.count >= 3, arguments[0] == "--sdk" { tool = arguments[2] }
        let event = ToolEvent(
            target: target, tool: ToolEvent.known.contains(tool) ? tool : "other",
            startMs: milliseconds(start.duration(to: since)), elapsedMs: milliseconds(since.duration(to: .now)),
            status: status)
        lock.withLock { tools.append(event) }
    }
}
