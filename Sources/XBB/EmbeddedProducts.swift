import Foundation

/// Both fingerprints are needed: the input is a development framework, while the
/// nested product may have had headers removed and a new signature applied.
struct EmbedReceipt: Codable, Sendable {
    let input: String
    let output: String
}

extension Compiler {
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
        var records = [String: EmbedReceipt]()
        var reused = 0
        try await withThrowingTaskGroup(of: (String, EmbedReceipt, Bool).self) { group in
            var pending = target.embeddedFrameworks.makeIterator()
            var running = 0
            while true {
                while running < options.jobs, let item = pending.next() {
                    let name = item.source.lastPathComponent
                    guard let key = keys[name] else { throw BuildError("Missing embed key for \(name)") }
                    let old = existing.appending(path: name)
                    let copy = directory.appending(path: name)
                    group.addTask {
                        try Task.checkCancellation()
                        let files = FileManager.default
                        if let record = receipts[name], record.input == key,
                            (try? fingerprint([old], relativeTo: old)) == record.output
                        {
                            try files.copyItem(at: old, to: copy)
                            return (name, record, true)
                        }
                        try files.copyItem(at: item.source, to: copy)
                        if item.removeHeaders && copy.pathExtension == "framework" {
                            for folder in ["Headers", "PrivateHeaders", "Modules"] {
                                let path = copy.appending(path: folder)
                                if files.fileExists(atPath: path.path) { try files.removeItem(at: path) }
                            }
                        }
                        if settings["CODE_SIGNING_ALLOWED"] != "NO" {
                            try runner.run(
                                "/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", copy.path])
                        }
                        let receipt = try EmbedReceipt(input: key, output: fingerprint([copy], relativeTo: copy))
                        return (name, receipt, false)
                    }
                    running += 1
                }
                guard let (name, record, hit) = try await group.next() else { break }
                records[name] = record
                reused += hit ? 1 : 0
                running -= 1
            }
        }
        print("[embed] \(target.name) reused \(reused)/\(keys.count)")
        return records
    }
}
