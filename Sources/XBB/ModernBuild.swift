import Foundation

/// Embedded bundles depend on each other only when packaging. Their Swift
/// frontends, asset jobs, clip packing and the single project lint can overlap.
func buildModern(
    _ options: Options, graph: TuningGraph, libraries: [String: [Artifact]], base: URL, state: URL, output: URL
) async throws -> URL {
    let targets = graph.targets.filter(\.isApp)
    for target in targets where !target.modernScripts.isEmpty || !target.scripts.isEmpty {
        try options.scriptConsent.require(target.scriptNames.joined(separator: ", "), in: target.name)
    }
    let root = targets.last!
    let tools = graph.tools
    let runner = graph.runner
    let buildVersion = try tools.xcodeBuildVersion()
    let platforms = graph.platforms
    var compilers = [Compiler]()
    var products = [String: URL]()
    var signatures = [URL: FrameworkSignature]()
    var imports = [String: Set<URL>]()
    var moduleImports = [String: [Artifact]]()
    for var target in targets {
        var settings = target.settings
        guard let sdk = SDK(rawValue: settings["PLATFORM_NAME"] ?? ""), let platform = platforms[sdk] else {
            throw BuildError("Unknown SDK in \(target.name)")
        }
        let work = base.appendingPathComponent(try digest(target.name))
        try mkdir(work)
        let product = try component(settings["PRODUCT_NAME"] ?? target.name)
        settings["SDKROOT"] = platform.root
        settings["SDK_NAME"] = sdk.rawValue + platform.version
        settings["SDK_VERSION"] = platform.version
        settings["XCODE_PRODUCT_BUILD_VERSION"] = buildVersion
        if !target.scripts.isEmpty {
            ScriptPhase.configure(&settings, root: work.appending(path: "generation"))
        }
        if !target.isFramework && !target.isHostTool { settings["XBB_INTENTS"] = "YES" }
        settings["RH_HOST_EVIDENCE_SHA256"] = ProcessInfo.processInfo.environment["RH_HOST_EVIDENCE_SHA256"] ?? ""
        if let path = settings["CODE_SIGN_ENTITLEMENTS"], !path.isEmpty {
            if sdk != .macosx { settings["XBB_SIMULATED_ENTITLEMENTS"] = "YES" }
            settings["XBB_ENTITLEMENTS_DIGEST"] = try fingerprint([
                URL(fileURLWithPath: path, relativeTo: runner.directory)
            ])
        }
        let minimum = platform.minimumOS(settings)
        var visible = Set<URL>()
        let linked = (libraries[target.name] ?? []).filter { library in
            !target.importedPackages.contains { library.binary.lastPathComponent == "lib\($0).a" }
        }
        // A bare tool has no resource directory of its own. Its package
        // bundles live in the host's Resources folder alongside the app's.
        // Different deployment targets give a shared package distinct work
        // directories. Prefer the app's bundle for the same Swift module.
        var bundled = Set(linked.filter { $0.packageBundle != nil }.compactMap { $0.module?.lastPathComponent })
        for copy in target.modernProducts?.copies ?? [] where copy.destination == .executable {
            for library in libraries[copy.name] ?? [] {
                guard let bundle = library.packageBundle else { continue }
                if let module = library.module, !bundled.insert(module.lastPathComponent).inserted { continue }
                target.resources.append(bundle)
            }
        }
        var seen = Set(linked.map(\.binary))
        var importOnly = [Artifact]()
        for link in target.modernProducts?.links ?? [] {
            guard let url = products[link], signatures[url] != nil else {
                throw BuildError("Missing framework \(link) for \(target.name)")
            }
            target.linkedFrameworks.append(url)
            visible.insert(url)
            visible.formUnion(imports[link] ?? [])
            for library in moduleImports[link] ?? [] where seen.insert(library.binary).inserted {
                importOnly.append(library)
            }
        }
        imports[target.name] = visible
        moduleImports[target.name] = linked + importOnly
        var local = options
        local.sdk = sdk
        var compiler = Compiler(
            target: target, settings: settings, options: local, tools: platform,
            runner: runner.owned(by: target.name), work: work,
            triple: sdk.triple(minimum), libraries: linked)
        compiler.importOnlyLibraries = importOnly
        compiler.importedFrameworks = visible.sorted { $0.path < $1.path }
        compiler.frameworkSignatures = signatures
        if !target.scripts.isEmpty {
            let generated = try compiler.generateResources()
            compiler.target.resources += generated
        }
        if target.isFramework || target.isHostTool {
            let directory = work.appending(path: "products")
            try mkdir(directory)
            let path = directory.appending(path: target.isHostTool ? product : compiler.wrapper)
            if target.isHostTool {
                try await compiler.buildHost(output: path, state: state)
            } else {
                signatures[path] = try await compiler.assemble(
                    product: product, output: path, state: state, frameworkClients: 1)
            }
            products[target.name] = path
        } else {
            compilers.append(compiler)
        }
    }
    let lint = targets.contains { $0.modernScripts.contains(.lint) }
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
    var transitive = [String: [URL]]()
    /// The new app and the key of its receipt. It stays empty when the product is up to date.
    var packaged: (app: URL, key: String, receipt: URL)?
    let bundleCompilers = compilers
    try await withThrowingTaskGroup(of: Ready.self) { group in
        group.addTask { .clips(try packClips(bundleCompilers, base: base)) }
        group.addTask { .provenance(try await prepareProvenance(bundleCompilers)) }
        for compiler in bundleCompilers.reversed() {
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
                (compiler.target.modernProducts?.bundles ?? []).allSatisfy { products[$0] != nil }
                    && (!compiler.target.modernScripts.contains(.clips) || pack != nil)
                    && (!compiler.target.modernScripts.contains(.provenance) || records != nil)
            }) {
                let (compiler, built) = pending.remove(at: index)
                let name = compiler.target.name
                let dependencies = compiler.target.modernProducts?.bundles ?? []
                let children = try dependencies.map { dependency in
                    guard let url = products[dependency] else { throw BuildError("Missing \(dependency)") }
                    return url
                }
                let all = children + dependencies.flatMap { transitive[$0] ?? [] }
                let product =
                    name == root.name ? output : compiler.work.appending(path: "bundle/" + compiler.wrapper)
                let receipt = compiler.work.appending(path: "product.json")
                let extras = (compiler.target.modernScripts.contains(.clips) ? [pack] : []) + [records?[name]]
                let key = try compiler.bundleKey(built, products: products, inputs: all + extras.compactMap { $0 })
                products[name] = product
                transitive[name] = all
                if Record.read(receipt)?.matches(key, [product], links: true) == true { continue }
                let app = stage.appendingPathComponent(compiler.wrapper)
                try FileManager.default.copyItem(at: compiler.template, to: app)
                try compiler.installModernProducts(products, in: app)
                if compiler.target.modernScripts.contains(.clips), let pack {
                    try FileManager.default.copyItem(at: pack, to: app.appendingPathComponent("MateClips.pack"))
                }
                if let record = records?[name] {
                    try FileManager.default.copyItem(
                        at: record, to: app.appendingPathComponent(record.lastPathComponent))
                }
                try compiler.bundle(at: app).finish(executable: built.code.binary) {
                    try compiler.prepareIntents(in: app, built: built, children: all)
                }
                if name == root.name {
                    packaged = (app, key, receipt)
                } else {
                    try resetDirectory(product.deletingLastPathComponent())
                    try FileManager.default.moveItem(at: app, to: product)
                    try Record(input: key, output: fingerprint([product], links: true)).write(to: receipt)
                }
            }
        }
    }
    try await check
    guard let packaged else {
        print("[up to date] \(root.name)")
        return output
    }
    let owner = state.appendingPathComponent(try digest(output.path) + ".owner")
    try publish(packaged.app, as: output, owner: owner)
    try Record(input: packaged.key, output: fingerprint([output], links: true)).write(to: packaged.receipt)
    print("[packaged] \(root.name) (\(compilers.count) bundles)")
    return output
}

private func prepareProvenance(_ compilers: [Compiler]) async throws -> [String: URL] {
    try await withThrowingTaskGroup(of: (String, URL?).self) { group in
        for compiler in compilers where compiler.target.modernScripts.contains(.provenance) {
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
    _ = try runner.execute(
        runner.directory.appendingPathComponent("Scripts/run_swiftlint.sh").path, ["--reporter", "xcode"],
        capture: false, script: true)
}

private func packClips(_ compilers: [Compiler], base: URL) throws -> URL? {
    guard let compiler = compilers.first(where: { $0.target.modernScripts.contains(.clips) }) else { return nil }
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
        _ = try runner.execute(script.path, [], capture: false, environment: env, script: true)
    }
}
