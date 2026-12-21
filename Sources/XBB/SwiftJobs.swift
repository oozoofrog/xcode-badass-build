import Foundation

/// The Swift driver decides target compatibility libraries, plugin paths and
/// debug outputs. Reuse its two-job plan only for self-contained WMO apps.
private struct SwiftJobs: Codable, Equatable {
    let argumentsKey: String
    let compile: [String]
    let link: [String]

    init(key: String, compile: [String], link: [String]) {
        argumentsKey = key
        self.compile = compile
        self.link = link
    }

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

/// A single workspace invocation can contain hundreds of identical driver
/// requests. Bind only complete arguments, never substrings in paths or flags.
/// Require two independently printed plans to agree before sharing a shape.
final class DriverTemplates: @unchecked Sendable {
    fileprivate enum Argument: Hashable {
        case fixed(String)
        case value(Int)
    }
    private struct Plan: Equatable {
        let compile: [Argument]
        let link: [Argument]
    }
    private enum Entry {
        case sample(Plan)
        case verified(Plan)
        case disabled
    }
    private let lock = NSLock()
    private var entries = [[Argument]: Entry]()

    fileprivate struct Request {
        let arguments: [Argument]
        let values: [String]
        let positions: [String: Int]

        init?(_ args: [String], compiler: Compiler, sources: [URL], binary: URL, module: URL) {
            let target = compiler.target
            guard target.isFramework, sources.count == 1, target.sources == sources,
                target.headers.isEmpty, compiler.plugins.isEmpty, compiler.moduleLibraries.isEmpty,
                compiler.binaryImports.isEmpty, (compiler.settings["OTHER_SWIFT_FLAGS"] ?? "").isEmpty,
                !args.contains("-import-objc-header"),
                !args.contains("-import-underlying-module"), args.contains("-Onone"),
                compiler.product.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil,
                compiler.product != "Swift", compiler.product != "SwiftOnoneSupport"
            else { return nil }
            let directory = binary.deletingLastPathComponent()
            let name = compiler.product
            let base = module.deletingPathExtension().path
            var fields = [
                name, sources[0].path, module.path, binary.path, "@rpath/\(name).framework/\(name)",
                directory.appending(path: "outputs.json").path, directory.appending(path: "module.o").path,
                base + ".swiftdoc", base + ".swiftsourceinfo", base + ".abi.json",
            ]
            let dependencies = directory.appending(path: "dependencies.dat").path
            if args.contains(dependencies) { fields.append(dependencies) }
            let imports = Set(compiler.importedFrameworks.map { $0.deletingLastPathComponent().path })
            let links = Set(target.linkedFrameworks.map { $0.deletingPathExtension().lastPathComponent })
            if compiler.settings["VERSIONING_SYSTEM"] == "apple-generic" {
                let clang = compiler.work.appending(path: "clang").path + "/"
                fields += args.filter { $0.hasPrefix(clang) && $0.hasSuffix(".o") }
            }
            for (flag, value) in zip(args, args.dropFirst()) {
                if flag == "-emit-objc-header-path" {
                    guard value == base + "-Swift.h" else { return nil }
                    fields.append(value)
                } else if (flag == "-F" && imports.contains(value)) || (flag == "-framework" && links.contains(value)) {
                    fields.append(value)
                }
            }
            guard Set(fields).count == fields.count else { return nil }
            let indices = Dictionary(uniqueKeysWithValues: fields.enumerated().map { ($1, $0) })
            values = fields
            positions = indices
            arguments =
                [.fixed(compiler.runner.directory.path)] + args.map { indices[$0].map(Argument.value) ?? .fixed($0) }
        }
    }

    fileprivate func match(_ request: Request, key: String) -> SwiftJobs? {
        guard case .verified(let plan) = lock.withLock({ entries[request.arguments] }) else { return nil }
        func expand(_ argument: Argument) -> String {
            switch argument {
            case .value(let i): request.values[i]
            case .fixed(let value): value
            }
        }
        return SwiftJobs(key: key, compile: plan.compile.map(expand), link: plan.link.map(expand))
    }

    fileprivate func observe(_ jobs: SwiftJobs, for request: Request) {
        func bind(_ arg: String) -> Argument { request.positions[arg].map(Argument.value) ?? .fixed(arg) }
        let plan = Plan(compile: jobs.compile.map(bind), link: jobs.link.map(bind))
        lock.withLock {
            let key = request.arguments
            switch entries[key] {
            case nil: entries[key] = .sample(plan)
            case .sample(let first), .verified(let first): entries[key] = first == plan ? .verified(first) : .disabled
            case .disabled: break
            }
        }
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
            let request = driverTemplates.flatMap { _ in
                DriverTemplates.Request(args, compiler: self, sources: sources, binary: binary, module: module)
            }
            let match = request.flatMap { driverTemplates?.match($0, key: key) }
            if let match, !runner.verbose, valid(match) {
                jobs = match
            } else {
                // Avoid transient file lists. An unfamiliar print format or extra
                // job stays with swiftc. Never pass driver output through a shell.
                let flags = ["-driver-filelist-threshold", "99999", "-driver-print-jobs"]
                let listing = try runner.execute(driver, args + flags, capture: true)
                guard let parsed = SwiftJobs(listing: listing, key: key, tools: tools), valid(parsed) else {
                    return try runner.run(driver, args)
                }
                if let request { driverTemplates?.observe(parsed, for: request) }
                if let match, runner.verbose {
                    print("[driver \(match == parsed ? "matched" : "diverged")] \(target.name)")
                }
                jobs = parsed
            }
            try JSONEncoder().encode(jobs).write(to: file, options: .atomic)
        }
        try runner.run(tools.bin.appendingPathComponent("swift-frontend").path, jobs.compile)
        try runner.run(tools.bin.appendingPathComponent("clang").path, jobs.link)
    }
}
