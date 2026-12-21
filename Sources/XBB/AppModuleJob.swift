import Foundation

/// For a standalone Debug app the linker references the Swift AST by path.
/// Emit that AST alongside the initial object jobs. On an edit, ask Swift for
/// partial modules to determine whether re-emitting the whole AST is necessary.
struct AppModuleJob {
    let module: URL
    let sources: [URL]
    let directory: URL

    private func file(_ index: Int, _ ext: String) -> URL {
        directory.appending(path: "\(index).partial.\(ext)")
    }

    func prepare(outputs: inout [String: [String: String]]) throws {
        try mkdir(directory)
        for (i, url) in sources.enumerated() {
            for ext in ["swiftmodule", "swiftdoc", "swiftsourceinfo"] {
                outputs[url.path, default: [:]][ext] = file(i, ext).path
            }
        }
    }

    private struct Snapshot {
        let declarations: String
        let locations: [Data]
    }

    private func snapshot() throws -> Snapshot {
        try Snapshot(
            declarations: fingerprint(sources.indices.flatMap { [file($0, "swiftmodule"), file($0, "swiftdoc")] }),
            locations: sources.indices.map { try Data(contentsOf: file($0, "swiftsourceinfo")) })
    }

    func run(driver: String, runner: Runner, compile: [String], emit: [String], reuse: Bool) async throws {
        let args =
            emit + [
                "-emit-module", "-emit-module-path", module.path, "-whole-module-optimization",
                "-Xfrontend", "-experimental-skip-non-inlinable-function-bodies-without-types",
            ]
        guard reuse, let old = try? snapshot() else {
            async let emission: Void = runner.run(driver, args)
            try runner.run(driver, compile)
            try await emission
            return
        }
        try runner.run(driver, compile)
        let locations = module.deletingPathExtension().appendingPathExtension("swiftsourceinfo")
        if let new = try? snapshot(), old.declarations == new.declarations,
            let previous = try? Data(contentsOf: locations),
            let updated = SwiftSourceInfo.refreshing(
                previous, sources: sources, before: old.locations, after: new.locations)
        {
            if previous != updated { try updated.write(to: locations, options: .atomic) }
            if runner.verbose { print("[reuse Swift module] \(module.lastPathComponent)") }
        } else {
            try runner.run(driver, args)
        }
    }
}
