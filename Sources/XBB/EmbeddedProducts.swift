import Foundation

/// Both fingerprints are needed: the input is a development framework, while the
/// nested product may have had headers removed and a new signature applied.
struct EmbedReceipt: Codable, Sendable {
    let input: String
    let output: String
}

extension Compiler {
    static func embedBatchWidth(itemCount: Int, options: Options) -> Int {
        let live = max(1, options.liveJobs)
        return max(1, min(32, (itemCount + live - 1) / live))
    }

    func embedInputs() throws -> [String: String] {
        var keys = [String: String]()
        var names = Set<String>()
        for item in target.embeddedFrameworks {
            let name = try component(item.source.lastPathComponent)
            guard names.insert(name.lowercased()).inserted else {
                throw BuildError("Duplicate embedded product \(name) in \(target.name)")
            }
            keys[name] = try digest([
                tools.identity, frameworkSignatures[item.source]?.product ?? fingerprint([item.source]),
                String(item.removeHeaders),
                String(settings["CODE_SIGNING_ALLOWED"] != "NO"),
            ])
        }
        return keys
    }

    /// The previous signed app remains intact until publish. Reuse each verified
    /// embedded product independently, even if the host binary or another embed changed.
    func embedFrameworks(
        in staged: URL, previous: URL, keys: [String: String],
        receipts: [String: EmbedReceipt]
    ) async throws -> [String: EmbedReceipt]? {
        guard !target.embeddedFrameworks.isEmpty else { return nil }
        let directory = staged.appending(path: "Frameworks")
        let existing = previous.appending(path: "Frameworks")
        try mkdir(directory)
        // codesign accepts independent siblings in one command. Keep batches
        // small enough for long paths, and never re-sign a verified product.
        let items = target.embeddedFrameworks
        let width = Self.embedBatchWidth(itemCount: items.count, options: options)
        let batches = stride(from: 0, to: items.count, by: width).map {
            items[$0..<min($0 + width, items.count)]
        }
        let groups = try await options.workers.map(batches) { batch in
            var records = [String: EmbedReceipt]()
            var pending = [(url: URL, key: String)]()
            let files = FileManager.default
            for item in batch {
                let name = item.source.lastPathComponent
                guard let key = keys[name] else { throw BuildError("Missing embed key for \(name)") }
                let old = existing.appending(path: name)
                let copy = directory.appending(path: name)
                if let record = receipts[name], record.input == key,
                    (try? fingerprint([old], relativeTo: old)) == record.output
                {
                    try files.copyItem(at: old, to: copy)
                    records[name] = record
                    continue
                }
                try files.copyItem(at: item.source, to: copy)
                if item.removeHeaders && copy.pathExtension == "framework" {
                    for folder in ["Headers", "PrivateHeaders", "Modules"] {
                        let path = copy.appending(path: folder)
                        if files.fileExists(atPath: path.path) { try files.removeItem(at: path) }
                    }
                }
                pending.append((copy, key))
            }
            if !pending.isEmpty && settings["CODE_SIGNING_ALLOWED"] != "NO" {
                try runner.run(
                    "/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none"] + pending.map(\.url.path))
            }
            for (copy, key) in pending {
                records[copy.lastPathComponent] = try EmbedReceipt(
                    input: key, output: fingerprint([copy], relativeTo: copy))
            }
            return (records, batch.count - pending.count)
        }
        var records = [String: EmbedReceipt]()
        var reused = 0
        for (batch, hits) in groups {
            records.merge(batch) { first, _ in first }
            reused += hits
        }
        print("[embed] \(target.name) reused \(reused)/\(keys.count)")
        return records
    }
}
