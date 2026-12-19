import Foundation

/// The Swift driver decides target compatibility libraries, plugin paths and
/// debug outputs. Reuse its two-job plan only for self-contained WMO apps.
private struct SwiftJobs: Codable {
    let argumentsKey: String
    let compile: [String]
    let link: [String]

    init?(listing: String, key: String, tools: Toolchain) {
        let lines = listing.split(whereSeparator: \.isNewline)
        guard lines.count == 2,
            let first = try? words(String(lines[0])), let last = try? words(String(lines[1])),
            first.first == tools.bin.appendingPathComponent("swift-frontend").path,
            last.first == tools.bin.appendingPathComponent("clang").path
        else { return nil }
        argumentsKey = key
        compile = Array(first.dropFirst())
        link = Array(last.dropFirst())
    }

    func isValid(key: String, sources: [URL], object: URL, binary: URL, module: URL) -> Bool {
        func output(_ job: [String], _ flag: String) -> String? {
            guard let i = job.firstIndex(of: flag), i + 1 < job.count else { return nil }
            return job[i + 1]
        }
        return key == argumentsKey && compile.starts(with: ["-frontend", "-c"])
            && sources.allSatisfy { compile.contains($0.path) }
            && output(compile, "-o") == object.path && output(compile, "-emit-module-path") == module.path
            && link.contains(object.path) && output(link, "-o") == binary.path
            && !(compile + link).contains { $0.contains("/TemporaryDirectory.") || $0.hasPrefix("@/") }
    }
}

extension Compiler {
    func runWholeApp(_ args: [String], sources: [URL], binary: URL, module: URL) throws {
        let dir = binary.deletingLastPathComponent()
        let object = dir.appendingPathComponent("module.o")
        let file = dir.appendingPathComponent("swift-jobs.json")
        let driver = tools.bin.appendingPathComponent("swiftc").path
        let key = try digest(args)
        func valid(_ jobs: SwiftJobs) -> Bool {
            jobs.isValid(key: key, sources: sources, object: object, binary: binary, module: module)
        }
        let jobs: SwiftJobs
        if let previous = try? JSONDecoder().decode(SwiftJobs.self, from: Data(contentsOf: file)), valid(previous) {
            jobs = previous
            if runner.verbose { print("[reuse Swift jobs] \(target.name)") }
        } else {
            // Avoid transient file lists. An unfamiliar print format or extra
            // job stays with swiftc. Never pass driver output through a shell.
            let flags = ["-driver-filelist-threshold", "99999", "-driver-print-jobs"]
            let listing = try runner.execute(driver, args + flags, capture: true)
            guard let parsed = SwiftJobs(listing: listing, key: key, tools: tools), valid(parsed) else {
                return try runner.run(driver, args)
            }
            jobs = parsed
            try JSONEncoder().encode(jobs).write(to: file, options: .atomic)
        }
        try runner.run(tools.bin.appendingPathComponent("swift-frontend").path, jobs.compile)
        try runner.run(tools.bin.appendingPathComponent("clang").path, jobs.link)
    }
}
