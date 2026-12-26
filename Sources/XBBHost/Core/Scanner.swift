import Darwin
import Foundation

/// Streaming, bounded-memory scanner for compiler / test-runner output.
///
/// It observes raw bytes and never alters them: lines are decoded lossily *only* for pattern matching,
/// so binary or invalid-UTF-8 output is safe. Memory use is bounded by `maxLineBytes` plus small
/// capped tables (failures ≤ 50, 16,384 dedupe slots).
public final class BuildLogScanner: @unchecked Sendable {
    static let maxLineBytes = 32 * 1024
    static let maxFailures = 50
    static let maxSeenLines = 16_384
    static let maxSampleChars = 400

    private let mutex = NSLock()
    private var pending: [UInt8] = []
    private var discardingRestOfLine = false

    private var warnings = 0
    private var errors = 0
    private var warningCodes: [String: Int] = [:]
    private var failureOrder: [String] = []
    private var failureTable: [String: (sample: String, count: Int)] = [:]
    private var seenLines = [UInt64](repeating: 0, count: maxSeenLines)
    private var occupied = 0
    private var slowSteps: [SlowStepRecord] = []
    private var markerSample: String?
    private var errorsSinceTestStart = 0
    private var flushed = false

    public init() {}

    /// Bytes currently buffered for an unterminated line (bounded by `maxLineBytes`).
    var pendingByteCount: Int {
        mutex.lock()
        defer { mutex.unlock() }
        return pending.count
    }

    // MARK: Feeding

    public func feed(_ chunk: Data) {
        chunk.withUnsafeBytes { feed($0) }
    }

    public func feed(_ chunk: UnsafeRawBufferPointer) {
        guard !chunk.isEmpty else { return }
        mutex.lock()
        defer { mutex.unlock() }
        consume(chunk.bindMemory(to: UInt8.self))
    }

    private func consume(_ bytes: UnsafeBufferPointer<UInt8>) {
        guard let base = bytes.baseAddress else { return }
        let total = bytes.count
        var start = 0
        while start < total {
            let remaining = total - start
            if let hit = memchr(base + start, 0x0A, remaining) {
                let end = base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
                if discardingRestOfLine {
                    discardingRestOfLine = false
                } else if pending.isEmpty {
                    let segment = UnsafeBufferPointer(start: base + start, count: min(end - start, Self.maxLineBytes))
                    handleLine(segment)
                } else {
                    appendPending(UnsafeBufferPointer(start: base + start, count: end - start))
                    pending.withUnsafeBufferPointer { handleLine($0) }
                    pending.removeAll(keepingCapacity: true)
                }
                start = end + 1
            } else {
                if !discardingRestOfLine {
                    appendPending(UnsafeBufferPointer(start: base + start, count: remaining))
                    if pending.count >= Self.maxLineBytes {
                        // Absurdly long line: judge its head, drop the tail until the next newline.
                        pending.withUnsafeBufferPointer { handleLine($0) }
                        pending.removeAll(keepingCapacity: true)
                        discardingRestOfLine = true
                    }
                }
                start = total
            }
        }
    }

    private func appendPending(_ segment: UnsafeBufferPointer<UInt8>) {
        let room = Self.maxLineBytes - pending.count
        guard room > 0 else { return }
        pending.append(contentsOf: segment.prefix(room))
    }

    // MARK: Line handling

    private static let prefilterNeedles: [[UInt8]] = [
        "error:", "warning:", "FAILED", "failed", "ld: ", "recorded an issue", "Issue recorded",
        "second", "complete!", "Test Case '",
    ].map { Array($0.utf8) }

    private static func looksInteresting(_ line: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let base = line.baseAddress, !line.isEmpty else { return false }
        for needle in prefilterNeedles where needle.count <= line.count {
            let found = needle.withUnsafeBufferPointer { n in
                memmem(base, line.count, n.baseAddress, n.count) != nil
            }
            if found { return true }
        }
        return false
    }

    private static func hashLine(_ line: UnsafeBufferPointer<UInt8>) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in line {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }

    private func handleLine(_ rawLine: UnsafeBufferPointer<UInt8>) {
        var line = rawLine
        while let last = line.last, last == 0x0D || last == 0x20 || last == 0x09 {
            line = UnsafeBufferPointer(rebasing: line.dropLast())
        }
        guard Self.looksInteresting(line) else { return }
        let hash = Self.hashLine(line)
        var text = String(decoding: line, as: UTF8.self)
        if text.utf8.contains(0x1B) { text = Self.stripANSI(text) }
        classify(text.trimmingCharacters(in: .whitespaces), hash: hash)
    }

    private enum Level { case error, warning }

    private func classify(_ line: String, hash: UInt64) {
        if line.hasPrefix("** "), line.hasSuffix(" **") {
            if line.contains("FAILED") && markerSample == nil { markerSample = line }
            return
        }
        if let ms = Self.parseBuildComplete(line) {
            addSlowStep(name: "swift build", durationMs: ms)
            return
        }
        if let step = Self.parseTimingSummary(line) {
            addSlowStep(name: step.name, durationMs: step.durationMs)
            return
        }

        // Swift Testing
        if (line.hasPrefix("✘") && line.contains("recorded an issue"))
            || (line.hasPrefix("◇") && line.contains("Issue recorded")) {
            if firstSight(hash) {
                errors += 1
                errorsSinceTestStart += 1
                recordFailure(line)
            }
            return
        }

        // XCTest case boundaries
        if line.hasPrefix("Test Case '") {
            if line.contains("' started") {
                errorsSinceTestStart = 0
            } else if line.contains("' failed") {
                if firstSight(hash) {
                    // The assertion's own `error:` line already counted this failure.
                    if errorsSinceTestStart == 0 { errors += 1 }
                    recordFailure(line)
                }
                errorsSinceTestStart = 0
            }
            return
        }

        guard let level = Self.diagnosticLevel(of: line) else { return }
        guard firstSight(hash) else { return }
        switch level {
        case .error:
            errors += 1
            errorsSinceTestStart += 1
            recordFailure(line)
        case .warning:
            warnings += 1
            if let code = Self.warningCode(of: line) {
                warningCodes[code, default: 0] += 1
            }
        }
    }

    /// The same diagnostic is routinely printed twice (per-arch compiles, summaries); count it once.
    private func firstSight(_ hash: UInt64) -> Bool {
        let key = hash == 0 ? UInt64.max : hash
        let mask = Self.maxSeenLines - 1
        let home = Int(truncatingIfNeeded: key) & mask
        var index = home
        // Once full, bound probes as well as space. A displaced line can then count again.
        for _ in 0..<(occupied == Self.maxSeenLines ? 16 : Self.maxSeenLines) {
            if seenLines[index] == key { return false }
            if seenLines[index] == 0 {
                seenLines[index] = key
                occupied += 1
                return true
            }
            index = (index + 1) & mask
        }
        seenLines[home] = key
        return true
    }

    private func recordFailure(_ line: String) {
        let sample = String(line.prefix(Self.maxSampleChars))
        let fingerprint = Self.normalizeFingerprint(sample: sample)
        if var existing = failureTable[fingerprint] {
            existing.count += 1
            failureTable[fingerprint] = existing
        } else if failureOrder.count < Self.maxFailures {
            failureOrder.append(fingerprint)
            failureTable[fingerprint] = (sample, 1)
        }
    }

    private func addSlowStep(name: String, durationMs: Int) {
        slowSteps.append(SlowStepRecord(name: name, durationMs: durationMs))
        if slowSteps.count > 64 {
            slowSteps.sort { $0.durationMs > $1.durationMs }
            slowSteps.removeLast(slowSteps.count - 16)
        }
    }

    // MARK: Pattern helpers

    private static func diagnosticLevel(of line: String) -> Level? {
        var best: (offset: Int, level: Level)?
        let needles: [(String, Level)] = [(": fatal error: ", .error), (": error: ", .error), (": warning: ", .warning)]
        for (needle, level) in needles {
            if let range = line.range(of: needle) {
                let offset = line.distance(from: line.startIndex, to: range.lowerBound)
                if best == nil || offset < best!.offset { best = (offset, level) }
            }
        }
        if let best { return best.level }
        if line.hasPrefix("error:") || line.hasPrefix("fatal error:") { return .error }
        if line.hasPrefix("warning:") { return .warning }
        if line.hasPrefix("ld: ") { return .error }
        return nil
    }

    /// `[-Wunused-variable]` → `-Wunused-variable`, `[#DeprecatedDeclaration]` → `#DeprecatedDeclaration`.
    private static func warningCode(of line: String) -> String? {
        guard line.hasSuffix("]"), let open = line.lastIndex(of: "[") else { return nil }
        let inner = line[line.index(after: open)..<line.index(before: line.endIndex)]
        guard inner.hasPrefix("-W") || inner.hasPrefix("#") else { return nil }
        let first = inner.split(separator: ",", maxSplits: 1).first.map(String.init) ?? String(inner)
        return first.isEmpty ? nil : first
    }

    /// `Build complete! (8.77s)` / `Build complete! (8.77초)`.
    private static func parseBuildComplete(_ line: String) -> Int? {
        guard line.hasPrefix("Build complete! (") else { return nil }
        let body = line.dropFirst("Build complete! (".count)
        let number = body.prefix { $0.isNumber || $0 == "." }
        guard let seconds = Double(number), body.dropFirst(number.count).first.map({ $0 == "s" || $0 == "초" }) == true else {
            return nil
        }
        return Int((seconds * 1000).rounded())
    }

    /// `CompileSwiftSources (12 tasks) | 4.213 seconds`
    private static func parseTimingSummary(_ line: String) -> (name: String, durationMs: Int)? {
        guard let bar = line.lastIndex(of: "|"), line.contains("second") else { return nil }
        let right = line[line.index(after: bar)...].trimmingCharacters(in: .whitespaces)
        let left = line[..<bar].trimmingCharacters(in: .whitespaces)
        let number = right.prefix { $0.isNumber || $0 == "." }
        guard let seconds = Double(number), right.dropFirst(number.count).trimmingCharacters(in: .whitespaces).hasPrefix("second"),
              let open = left.lastIndex(of: "("), left.hasSuffix("tasks)") || left.hasSuffix("task)") else { return nil }
        let name = left[..<open].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        return (name, Int((seconds * 1000).rounded()))
    }

    private static func stripANSI(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        var iterator = text.unicodeScalars.makeIterator()
        while let scalar = iterator.next() {
            guard scalar == "\u{1B}" else { result.append(scalar); continue }
            guard let next = iterator.next() else { break }
            guard next == "[" else { continue }
            while let param = iterator.next() {
                if (0x40...0x7E).contains(param.value) { break }
            }
        }
        return String(result)
    }

    // MARK: Finalize

    public func finalize() -> ScanSummary {
        mutex.lock()
        defer { mutex.unlock() }
        if !flushed {
            flushed = true
            if !pending.isEmpty, !discardingRestOfLine {
                pending.withUnsafeBufferPointer { handleLine($0) }
            }
            pending.removeAll()
            discardingRestOfLine = false
        }

        var failureList = failureOrder.enumerated().map { index, fingerprint -> (Int, FailureRecord) in
            let entry = failureTable[fingerprint]!
            return (index, FailureRecord(fingerprint: fingerprint, sample: entry.sample, count: entry.count))
        }
        var errorCount = errors
        if failureList.isEmpty, let marker = markerSample {
            // The build failed without any recognizable diagnostic; keep a fingerprint so it can still be tracked.
            let fingerprint = Self.normalizeFingerprint(sample: marker)
            failureList.append((0, FailureRecord(fingerprint: fingerprint, sample: marker, count: 1)))
            errorCount = max(errorCount, 1)
        }
        failureList.sort { $0.1.count != $1.1.count ? $0.1.count > $1.1.count : $0.0 < $1.0 }
        let failures = failureList.map(\.1)

        let topCodes = warningCodes
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(5)
            .map { WarningCodeCount(code: $0.key, count: $0.value) }

        var fingerprintSet: String?
        if !failures.isEmpty {
            let joined = Set(failures.map(\.fingerprint)).sorted().joined(separator: ",")
            fingerprintSet = Paths.sha1Hex(joined, prefixLength: 12)
        }

        let slow = slowSteps
            .sorted { $0.durationMs != $1.durationMs ? $0.durationMs > $1.durationMs : $0.name < $1.name }
            .prefix(5)

        return ScanSummary(
            warnings: warnings,
            errors: errorCount,
            topWarningCodes: Array(topCodes),
            failures: failures,
            fingerprintSet: fingerprintSet,
            slowSteps: Array(slow)
        )
    }

    // MARK: Fingerprints

    private static let pathRegex = try! NSRegularExpression(pattern: #"[^\s'"]*/([^\s/:'"]+)"#)
    private static let uuidRegex = try! NSRegularExpression(
        pattern: #"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#
    )
    private static let hexRegex = try! NSRegularExpression(pattern: #"0[xX][0-9A-Fa-f]+"#)
    private static let lineColRegex = try! NSRegularExpression(pattern: #":\d+(?::\d+)?(?=[:\s)\]]|$)"#)
    private static let durationRegex = try! NSRegularExpression(pattern: #"\(?\d+(?:\.\d+)?\s*(?:seconds?|ms)\)?"#)
    private static let digitsRegex = try! NSRegularExpression(pattern: #"\d{4,}"#)
    private static let spacesRegex = try! NSRegularExpression(pattern: #"\s+"#)

    /// Reduces a failure line to its stable essence (basename, no line/col, no addresses, UUIDs, timings
    /// or temp-directory digits) and returns a 12-char SHA-1 hex digest.
    public static func normalizeFingerprint(sample: String) -> String {
        var text = sample
        func apply(_ regex: NSRegularExpression, _ template: String) {
            let range = NSRange(text.startIndex..., in: text)
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
        }
        apply(pathRegex, "$1")
        apply(uuidRegex, "<uuid>")
        apply(hexRegex, "<hex>")
        apply(durationRegex, "")
        apply(lineColRegex, "")
        apply(digitsRegex, "<n>")
        apply(spacesRegex, " ")
        return Paths.sha1Hex(text.trimmingCharacters(in: .whitespaces), prefixLength: 12)
    }

    // MARK: Build signature

    private static let swiftSignatureOptions: [String: String] = [
        "--product": "product", "--target": "target", "-c": "configuration", "--configuration": "configuration",
        "--triple": "triple", "--arch": "arch", "--sdk": "sdk", "--destination": "destination",
    ]
    private static let swiftIgnoredValueOptions: Set<String> = [
        "--scratch-path", "--build-path", "--package-path", "--cache-path", "--config-path", "--security-path",
        "--multiroot-data-file", "--jobs", "-j", "--toolchain", "-Xswiftc", "-Xcc", "-Xlinker", "-Xcxx",
        "--filter", "--skip", "--xunit-output",
    ]
    private static let xcodebuildSignatureOptions: [String: String] = [
        "-scheme": "scheme", "-target": "target", "-configuration": "configuration", "-sdk": "sdk",
        "-destination": "destination", "-testPlan": "testPlan", "-arch": "arch",
    ]
    private static let xcodebuildContainerOptions: Set<String> = ["-project", "-workspace"]
    private static let xcodebuildIgnoredValueOptions: Set<String> = [
        "-derivedDataPath", "-resultBundlePath", "-resultStreamPath", "-archivePath", "-exportPath",
        "-exportOptionsPlist", "-xcconfig", "-toolchain", "-clonedSourcePackagesDirPath", "-jobs",
        "-only-testing", "-skip-testing", "-destination-timeout", "-testProductsPath", "-xctestrun",
        "-packagePath", "-maximum-concurrent-test-device-destinations", "-parallel-testing-worker-count",
        "-test-iterations", "-parallel-testing-enabled", "-maximum-parallel-testing-workers",
    ]

    /// 12-char SHA-1 that groups "the same build": tool, subcommand/action, and the identity-defining
    /// options (scheme/product/target/configuration/destination). Ephemeral paths never participate.
    public static func buildSignature(kind: RunKind, args: [String]) -> String {
        var parts: [String] = ["kind=\(kind.rawValue)"]
        switch kind {
        case .swift:
            var positional: [String] = []
            var options: [String] = []
            var index = 0
            while index < args.count {
                let arg = args[index]
                if arg == "--" { break }
                if let eq = arg.firstIndex(of: "="), arg.hasPrefix("--") {
                    let key = String(arg[..<eq])
                    if let name = swiftSignatureOptions[key] { options.append("\(name)=\(arg[arg.index(after: eq)...])") }
                } else if let name = swiftSignatureOptions[arg] {
                    if index + 1 < args.count { options.append("\(name)=\(args[index + 1])") }
                    index += 1
                } else if swiftIgnoredValueOptions.contains(arg) {
                    index += 1
                } else if !arg.hasPrefix("-") {
                    positional.append(arg)
                }
                index += 1
            }
            if let sub = positional.first {
                parts.append("sub=\(sub)")
                if (sub == "run" || sub == "package"), positional.count > 1 { parts.append("arg=\(positional[1])") }
            }
            parts.append(contentsOf: options.sorted())
        case .xcodebuild, .session:
            var actions = Set<String>()
            var options: [String] = []
            var index = 0
            while index < args.count {
                let arg = args[index]
                if let name = xcodebuildSignatureOptions[arg] {
                    if index + 1 < args.count { options.append("\(name)=\(args[index + 1])") }
                    index += 1
                } else if xcodebuildContainerOptions.contains(arg) {
                    if index + 1 < args.count {
                        options.append("container=\((args[index + 1] as NSString).lastPathComponent)")
                    }
                    index += 1
                } else if xcodebuildIgnoredValueOptions.contains(arg) {
                    index += 1
                } else if !arg.hasPrefix("-"), !arg.contains("=") {
                    actions.insert(arg)
                }
                index += 1
            }
            parts.append("actions=\(actions.sorted().joined(separator: "+"))")
            parts.append(contentsOf: options.sorted())
        case .run, .lock, .query:
            if let tool = args.first {
                parts.append("tool=\((tool as NSString).lastPathComponent)")
                if let sub = args.dropFirst().first(where: { !$0.hasPrefix("-") }) { parts.append("sub=\(sub)") }
            }
        }
        return Paths.sha1Hex(parts.joined(separator: "|"), prefixLength: 12)
    }
}
