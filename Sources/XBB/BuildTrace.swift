import Foundation

/// A closed set of build decisions. A report never supplies executable paths or flags.
enum Schedule: Hashable, Codable {
    case baseline, whole, incremental
    case batch(Int)
    case targetBatch(target: Int, count: Int)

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
            if text.hasPrefix("batch-"), let count = Int(text.dropFirst(6)), (1...128).contains(count) {
                return .batch(count)
            }
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count == 2, parts[0].first == "T", let target = Int(parts[0].dropFirst()), target >= 0,
                parts[1].hasPrefix("batch-"), let count = Int(parts[1].dropFirst(6)), (1...128).contains(count)
            {
                return .targetBatch(target: target, count: count)
            }
            throw BuildError("Expected whole, incremental, batch-N or T<id>:batch-N (N = 1...128)")
        }
    }
    var label: String {
        switch self {
        case .baseline: "baseline"
        case .whole: "whole"
        case .incremental: "incremental"
        case .batch(let count): "batch-\(count)"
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
        "other",
        "swiftc", "swift-frontend", "clang", "clang++", "actool", "ibtool", "xcstringstool", "codesign",
        "swift-package", "libtool", "derq", "appintentsmetadataprocessor", "appintentsnltrainingprocessor",
        "metal", "metallib", "xcrun", "tapi", "run_swiftlint.sh", "embed_internal_build_provenance.sh",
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
    let reason: String
    let inputs: Int
    let rewrittenObjects: [Int]
}

/// Only tool categories and integer IDs cross the boundary into the portable report.
/// Paths, compiler arguments, settings, stdout and stderr stay on the build machine.
final class BuildTrace: @unchecked Sendable {
    let start = ContinuousClock.now
    let ids: [String: Int]
    private let lock = NSLock()
    private var tools: [ToolEvent] = []
    private var compilation: [CompileEvent] = []

    init(_ names: [String]) {
        ids = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, $0) })
    }
    func snapshot() -> ([ToolEvent], [CompileEvent]) {
        lock.withLock { (tools.sorted { $0.startMs < $1.startMs }, compilation.sorted { $0.target < $1.target }) }
    }
    func record(_ event: CompileEvent) { lock.withLock { compilation.append(event) } }

    func finished(
        _ command: String, arguments: [String], target: String?, since: ContinuousClock.Instant, status: Int32
    ) {
        var tool = URL(fileURLWithPath: command).lastPathComponent
        if tool == "xcrun", arguments.count >= 3, arguments[0] == "--sdk" { tool = arguments[2] }
        let event = ToolEvent(
            target: target.flatMap { ids[$0] }, tool: ToolEvent.known.contains(tool) ? tool : "other",
            startMs: milliseconds(start.duration(to: since)), elapsedMs: milliseconds(since.duration(to: .now)),
            status: status)
        lock.withLock { tools.append(event) }
    }
}
