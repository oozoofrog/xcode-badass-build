import Foundation

/// Embedded bundles depend on each other only when packaging. Their Swift
/// frontends, asset jobs, clip packing and the single project lint can overlap.
func buildModern(_ options: Options, graph: TuningGraph, state: URL, output: URL) async throws -> URL {
    let targets = graph.targets
    let root = targets.last!
    let tools = graph.tools
    let runner = graph.runner
    let xcode = (0..<5).reduce(tools.bin) { url, _ in url.deletingLastPathComponent() }
    let version =
        try PropertyListSerialization.propertyList(
            from: Data(contentsOf: xcode.appendingPathComponent("version.plist")), format: nil) as? [String: Any]
    guard let buildVersion = version?["ProductBuildVersion"] as? String else {
        throw BuildError("No Xcode build version")
    }
    let base = state.appendingPathComponent(
        try digest([options.project.path, root.name, options.configuration, tools.sdk.rawValue]))
    let platforms = graph.platforms
    let compilers = try targets.map { target -> Compiler in
        var settings = target.settings
        guard let sdk = SDK(rawValue: settings["PLATFORM_NAME"] ?? "") else {
            throw BuildError("Unknown SDK in \(target.name)")
        }
        let platform = platforms[sdk]!
        let work = base.appendingPathComponent(try digest(target.name))
        try mkdir(work)
        _ = try component(settings["PRODUCT_NAME"] ?? target.name)
        settings["SDKROOT"] = platform.root
        settings["SDK_NAME"] = sdk.rawValue + platform.version
        settings["SDK_VERSION"] = platform.version
        settings["XCODE_PRODUCT_BUILD_VERSION"] = buildVersion
        settings["XBB_INTENTS"] = "YES"
        settings["RH_HOST_EVIDENCE_SHA256"] = ProcessInfo.processInfo.environment["RH_HOST_EVIDENCE_SHA256"] ?? ""
        if let path = settings["CODE_SIGN_ENTITLEMENTS"] {
            settings["XBB_SIMULATED_ENTITLEMENTS"] = "YES"
            settings["XBB_ENTITLEMENTS_DIGEST"] = try fingerprint([
                URL(fileURLWithPath: path, relativeTo: runner.directory)
            ])
        }
        if let path = settings["SWIFT_OBJC_BRIDGING_HEADER"] {
            let header = URL(fileURLWithPath: path, relativeTo: runner.directory)
            // The simple system-only bridge can be invalidated without a PCH dependency scan.
            let includes = try String(contentsOf: header, encoding: .utf8).split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("#") }
            if includes == ["#import <Foundation/Foundation.h>"] {
                settings["XBB_BRIDGE_DIGEST"] = try fingerprint([header])
            }
        }
        let minimum = settings[sdk.platform.deployment] ?? platform.version
        return Compiler(
            target: target, settings: settings, options: options, tools: platform,
            runner: runner.owned(by: target.name), work: work,
            triple: sdk.triple(minimum), libraries: [])
    }
    let lint = targets.contains { $0.settings["XBB_SWIFTLINT"] == "YES" }
    async let check: Void = runLint(ifNeeded: lint, runner: runner)
    let stage = base.appendingPathComponent("stage")
    try resetDirectory(stage)
    defer { try? FileManager.default.removeItem(at: stage) }
    guard Set(compilers.map(\.wrapper)).count == compilers.count else {
        throw BuildError("Duplicate product in embedded targets")
    }
    enum Ready {
        case bundle(Compiler, PreparedBundle)
        case clips(URL?)
        case provenance([String: URL])
    }
    var products = [String: URL]()
    var transitive = [String: [URL]]()
    try await withThrowingTaskGroup(of: Ready.self) { group in
        group.addTask { .clips(try packClips(compilers, base: base)) }
        group.addTask { .provenance(try await prepareProvenance(compilers)) }
        for compiler in compilers.reversed() {
            group.addTask { .bundle(compiler, try await compiler.prepareBundle()) }
        }
        var pack: URL?
        var records: [String: URL]?
        var pending: [(Compiler, PreparedBundle)] = []
        for try await event in group {
            switch event {
            case .bundle(let compiler, let prepared): pending.append((compiler, prepared))
            case .clips(let file): pack = file
            case .provenance(let result): records = result
            }
            // A widget can finish metadata and signing while its host is compiling.
            while let index = pending.firstIndex(where: { compiler, _ in
                compiler.target.dependencies.allSatisfy { products[$0] != nil }
                    && (compiler.settings["XBB_MATE_CLIPS"] != "YES" || pack != nil)
                    && (compiler.settings["XBB_PROVENANCE"] != "YES" || records != nil)
            }) {
                let (compiler, built) = pending.remove(at: index)
                let name = compiler.target.name
                let dependencies = compiler.target.dependencies
                let children = try dependencies.map { dependency in
                    guard let url = products[dependency] else { throw BuildError("Missing \(dependency)") }
                    return url
                }
                let all = children + dependencies.flatMap { transitive[$0] ?? [] }
                let app = stage.appendingPathComponent(compiler.wrapper)
                try FileManager.default.copyItem(at: compiler.template, to: app)
                for child in children {
                    let folder = app.appendingPathComponent(child.pathExtension == "app" ? "Watch" : "PlugIns")
                    try mkdir(folder)
                    try FileManager.default.copyItem(
                        at: child, to: folder.appendingPathComponent(child.lastPathComponent))
                }
                if compiler.settings["XBB_MATE_CLIPS"] == "YES", let pack {
                    try FileManager.default.copyItem(at: pack, to: app.appendingPathComponent("MateClips.pack"))
                }
                if let record = records?[name] {
                    try FileManager.default.copyItem(
                        at: record, to: app.appendingPathComponent(record.lastPathComponent))
                }
                try compiler.bundle(at: app).finish(executable: built.code.binary) {
                    try compiler.prepareIntents(in: app, built: built, children: all)
                }
                products[name] = app
                transitive[name] = all
            }
        }
    }
    guard let staged = products[root.name] else { throw BuildError("Missing packaged app") }
    try await check
    let owner = state.appendingPathComponent(try digest(output.path) + ".owner")
    try publish(staged, as: output, owner: owner)
    print("[packaged] \(root.name) (\(products.count) bundles)")
    return output
}

private func prepareProvenance(_ compilers: [Compiler]) async throws -> [String: URL] {
    try await withThrowingTaskGroup(of: (String, URL?).self) { group in
        for compiler in compilers where compiler.settings["XBB_PROVENANCE"] == "YES" {
            group.addTask {
                let path = compiler.work.appendingPathComponent("provenance")
                try resetDirectory(path)
                try compiler.runScript("embed_internal_build_provenance.sh", in: path)
                let record = path.appendingPathComponent("InternalBuildProvenance.plist")
                return (compiler.target.name, FileManager.default.fileExists(atPath: record.path) ? record : nil)
            }
        }
        var records: [String: URL] = [:]
        for try await (name, record) in group { records[name] = record }
        return records
    }
}

private func runLint(ifNeeded: Bool, runner: Runner) throws {
    guard ifNeeded else { return }
    try runner.run(runner.directory.appendingPathComponent("Scripts/run_swiftlint.sh").path, ["--reporter", "xcode"])
}

private func packClips(_ compilers: [Compiler], base: URL) throws -> URL? {
    guard let compiler = compilers.first(where: { $0.settings["XBB_MATE_CLIPS"] == "YES" }) else { return nil }
    let root = compiler.runner.directory
    let source = root.appendingPathComponent("RunnersHeartBeat Watch App/Resources")
    let script = root.appendingPathComponent("Scripts/pack_mate_clips.sh")
    let input = try fingerprint([script, source])
    let folder = base.appendingPathComponent("packed")
    let file = folder.appendingPathComponent("MateClips.pack")
    let stamp = base.appendingPathComponent("clips.json")
    if Record.read(stamp)?.matches(input, [file]) != true {
        try resetDirectory(folder)
        try compiler.runScript(script.lastPathComponent, in: folder)
        try Record(input: input, output: fingerprint([file])).write(to: stamp)
    }
    return file
}

extension Compiler {
    fileprivate func runScript(_ name: String, in bundle: URL) throws {
        var env = settings
        env["TARGET_BUILD_DIR"] = bundle.deletingLastPathComponent().path
        env["UNLOCALIZED_RESOURCES_FOLDER_PATH"] = bundle.lastPathComponent
        env["TMPDIR"] = work.path
        let script = runner.directory.appendingPathComponent("Scripts/" + name)
        _ = try runner.execute(script.path, [], capture: false, environment: env)
    }
}
