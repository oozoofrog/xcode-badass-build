import Foundation

func build(_ request: Options) async throws -> URL {
    if request.command == .build, let file = request.transfer {
        return try await BuildReport.capture(request, file: file, body: performBuild)
    }
    return try await performBuild(request)
}

private func performBuild(_ request: Options) async throws -> URL {
    if request.project.pathExtension == "xcworkspace" {
        return try await WorkspaceGraph(request.project, overrides: request.overrides).buildWorkspace(request)
    }
    do {
        return try await buildSingle(request)
    } catch let error as ProjectError {
        let (graph, options) = try request.workspaceFallback(after: error)
        return try await graph.buildWorkspace(options)
    }
}

extension Options {
    func workspaceFallback(after error: ProjectError, graph: WorkspaceGraph? = nil) throws -> (WorkspaceGraph, Options)
    {
        // Legacy projects may embed other PBX products even without an outer workspace.
        guard !ModernProject.exists(at: project), [.iphonesimulator, .watchsimulator, .macosx].contains(sdk),
            FileManager.default.fileExists(atPath: project.appending(path: "project.pbxproj").path)
        else { throw error }
        let graph = try graph ?? WorkspaceGraph(project, overrides: overrides)
        var options = self
        if options.target == nil {
            guard let apps = graph.projects.first?.targets.filter(\.isApplication), apps.count == 1 else { throw error }
            options.target = apps[0].name
        }
        guard let name = options.target, let selected = try? graph.select(name),
            (try? graph.needsWorkspacePlan(selected, options: options)) == true
        else { throw error }
        let key = graph.nodes[selected]
        try graph.validateWorkspaceRoot(graph.projects[key.project].object(key.id), sdk: sdk)
        return (graph, options)
    }
}

func buildSingle(_ request: Options) async throws -> URL {
    try mkdir(request.output)
    let directory = request.output.resolvingSymlinksInPath()
    return try await withWorkspace(directory) { state in
        let resolved = try TuningGraph(request, scratch: state.appendingPathComponent("manifests"))
        if let trace = request.trace, trace.reporting {
            let targets = resolved.summary.map {
                BuildReport.Target($0.id, target: resolved.targets[$0.id], sdk: $0.sdk, dependencies: $0.dependencies)
            }
            trace.configure(targets, names: resolved.targets.map(\.name))
        }
        var effective = request
        if request.useProfile { effective.schedule = try Tuner.active(request, graph: resolved) }
        if case .targetBatch(let index, _) = effective.schedule {
            guard effective.schedule.supports(resolved.summary) else {
                throw BuildError("Unknown Swift target T\(index)")
            }
            effective.scheduledTarget = resolved.targets[index].name
        }
        let options = effective
        let app = resolved.targets.last!
        let product = try component(app.settings["PRODUCT_NAME"] ?? app.name)
        let suffix = try component(app.settings["WRAPPER_EXTENSION"] ?? "app")
        let output = directory.appendingPathComponent(product + "." + suffix)
        let root = state.appendingPathComponent(
            try digest([locationKey(options.project), app.name, options.configuration, resolved.tools.sdk.rawValue]))
        let graph = BuildGraph(graph: resolved, root: root, options: options)
        let libraries = try await graph.buildLibraries()
        if resolved.modern {
            return try await buildModern(
                options, graph: resolved, libraries: libraries, base: root, state: state, output: output)
        }
        let compiler = try graph.compiler(app, libraries: libraries[app.name] ?? [])
        try await compiler.assemble(product: product, output: output, state: state)
        return output
    }
}

private struct BuildGraph {
    let graph: TuningGraph
    let root: URL
    let options: Options

    func compiler(_ target: BuildTarget, libraries: [Artifact]) throws -> Compiler {
        let work = root.appendingPathComponent(try digest(target.name))
        try mkdir(work)
        let sdk = SDK(rawValue: target.settings["PLATFORM_NAME"] ?? "") ?? options.sdk
        guard let tools = graph.platforms[sdk] else { throw BuildError("Missing toolchain for \(sdk.rawValue)") }
        let runner = graph.runner
        var settings = target.settings
        if settings["WRAPPER_EXTENSION"] == "appex" {
            try prepareSimulatorSettings(&settings, runner: runner, buildVersion: tools.xcodeBuildVersion())
        }
        let minimum = tools.minimumOS(settings)
        var local = options
        local.sdk = sdk
        return Compiler(
            target: target, settings: settings, options: local, tools: tools,
            runner: runner.owned(by: target.name), work: work, triple: sdk.triple(minimum), libraries: libraries)
    }

    func buildLibraries() async throws -> [String: [Artifact]] {
        let targets = graph.targets
        let archives = targets.filter { !$0.isApp }
        guard !archives.isEmpty else { return [:] }
        var built: [String: Artifact] = [:]
        let closure = try BuildTarget.libraryClosures(targets)

        func libraries(for target: BuildTarget) -> [Artifact] {
            let deps = closure[target.name] ?? []
            return archives.filter { deps.contains($0.name) }.compactMap { built[$0.name] }
        }

        // Submit only ready targets. Each has its own work directory, and the
        // original topological ordering is retained when collecting link inputs.
        var pending = archives
        if !pending.isEmpty {
            try await withThrowingTaskGroup(of: (String, Artifact).self) { group in
                var running = 0
                while !pending.isEmpty || running > 0 {
                    while running < options.liveJobs,
                        let index = pending.firstIndex(where: { target in
                            target.dependencies.allSatisfy { built[$0] != nil }
                        })
                    {
                        let target = pending.remove(at: index)
                        guard target.resources.isEmpty || target.packageResources != nil else {
                            throw BuildError("Static library resources require a bundle target")
                        }
                        let task = try compiler(target, libraries: libraries(for: target))
                        group.addTask { (target.name, try await task.buildArchive()) }
                        running += 1
                    }
                    guard let (name, output) = try await group.next() else {
                        throw BuildError("Unsatisfied library dependency")
                    }
                    built[name] = output
                    running -= 1
                }
            }
        }
        return Dictionary(uniqueKeysWithValues: targets.filter(\.isApp).map { ($0.name, libraries(for: $0)) })
    }
}

extension BuildTarget {
    /// A nested app is a packaging dependency. Its archives are private to
    /// that executable. Check module collisions only among co-visible modules.
    static func libraryClosures(_ targets: [BuildTarget]) throws -> [String: Set<String>] {
        let archives = Dictionary(
            uniqueKeysWithValues: targets.filter { !$0.isApp }.map {
                ($0.name, $0.settings["PRODUCT_MODULE_NAME"] ?? $0.name)
            })
        var closure = [String: Set<String>]()
        for target in targets {
            var deps = Set<String>()
            for name in target.dependencies where archives[name] != nil {
                guard let transitive = closure[name] else { throw BuildError("Missing dependency \(name)") }
                deps.insert(name)
                deps.formUnion(transitive)
            }
            var modules: Set = [target.settings["PRODUCT_MODULE_NAME"] ?? target.name]
            for name in deps.sorted() {
                if let module = archives[name], !modules.insert(module).inserted {
                    throw BuildError("Duplicate module \(module) in \(target.name)")
                }
            }
            closure[target.name] = deps
        }
        return closure
    }
}

struct PreparedBundle {
    let resources: Record
    let code: Artifact
    let resourceKey: String
}

extension Compiler {
    private var packageBundles: [URL] { libraries.compactMap(\.packageBundle) }
    var product: String { settings["PRODUCT_NAME"] ?? target.name }
    var wrapper: String { product + "." + (settings["WRAPPER_EXTENSION"] ?? "app") }
    var template: URL { work.appendingPathComponent("resources").appendingPathComponent(wrapper) }
    func bundle(at url: URL) -> BundleBuilder {
        BundleBuilder(
            sdk: tools.sdk.rawValue, minimumOS: tools.minimumOS(settings),
            product: product, settings: settings,
            resources: target.resources + packageBundles, app: url,
            work: work.appendingPathComponent("resources/generated"),
            run: runner.run, copies: target.copies, modelVersions: target.modelVersions,
            codegenModels: target.codegenModels, toolIdentity: tools.identity,
            shaderWork: work.appending(path: "metal"))
    }

    // Each model owns a separate directory. Only the serial merge into
    // the bundle and generated sources may decide whether names collide.
    func prepareIntents(_ inputs: [URL]) async throws -> [IntentOutput] {
        guard !inputs.isEmpty else { return [] }
        guard Set(inputs).count == inputs.count else {
            throw BuildError("Duplicate intent definitions in \(target.name)", result: .project)
        }
        let root = work.appending(path: "intents")
        let config = try digest([tools.identity, tools.sdk.rawValue, digest(settings)])
        return try await options.workers.map(inputs) { input in
            let directory = root.appending(path: try digest(input.path))
            let output = IntentOutput(input: input, directory: directory)
            let stamp = directory.appendingPathExtension("json")
            let original = try fingerprint([input])
            let key = try digest([config, original])
            if Record.read(stamp)?.matches(key, [directory]) == true {
                if runner.verbose { print("[reuse intent] \(input.lastPathComponent)") }
                return output
            }
            try resetDirectory(directory)
            try bundle(at: template).buildIntent(output)
            guard try fingerprint([input]) == original else {
                throw BuildError("Changed intent definition \(input.lastPathComponent)")
            }
            try Record(input: key, output: fingerprint([directory])).write(to: stamp)
            return output
        }
    }

    func prepareBundle() async throws -> PreparedBundle {
        let minimum = tools.minimumOS(settings)
        let resources = work.appendingPathComponent("resources")
        let stamp = work.appendingPathComponent("resources.json")
        let models = target.intentDefinitions
        let definitions = models + target.resources.filter(CoreDataModel.accepts)
        let modelKey = try fingerprint(definitions)
        let files = target.resourceInputs + packageBundles
        let project = (options.project.deletingLastPathComponent(), target.projectCatalogs)
        var linked = false
        let initial = try fingerprint(files, project: project, onProjectLink: { linked = true })
        func validateLinks() throws {
            if linked, try fingerprint(files, project: project) != initial {
                throw BuildError("Linked resources changed while building \(target.name)")
            }
        }
        let inputs = try digest(
            [
                tools.identity, digest(settings), minimum, initial,
                digest(target.copies.map(\.directory)), modelKey,
            ] + target.modelSelections)
        let metal = bundle(at: template).metal
        // The headers of a shader are known only after it was compiled once.
        func resourceKey() throws -> String {
            guard let metal else { return inputs }
            return try digest([inputs, metal.signature()])
        }
        let key: String
        let prepared: Record
        let code: Artifact
        if let current = try? resourceKey(), let record = Record.read(stamp), record.matches(current, [resources]) {
            code = try await self.compile(generated: record.generated)
            try validateLinks()
            prepared = record
            key = current
        } else {
            print("[resources] \(target.resourceInputs.count + models.count) inputs")
            try resetDirectory(resources)
            var builder = bundle(at: template)
            builder.intents = try await prepareIntents(models)
            let generated = try builder.prepareSymbols()
            async let compilation = self.compile(generated: generated)
            try builder.prepareResources()
            code = try await compilation
            try validateLinks()
            // Code generation and resource compilation both read the source definition.
            guard try fingerprint(definitions) == modelKey else {
                throw BuildError("Model definitions changed while building \(target.name)")
            }
            key = try resourceKey()
            prepared = try Record(input: key, output: fingerprint([resources]), generated: generated)
            try prepared.write(to: stamp)
        }
        return PreparedBundle(resources: prepared, code: code, resourceKey: key)
    }

    @discardableResult
    func assemble(product: String, output: URL, state: URL, frameworkClients: Int? = nil) async throws
        -> FrameworkSignature?
    {
        try validateBinaryLinks()
        try runScripts()
        if target.isResourceBundle {
            try assembleResourceBundle(output: output, state: state)
            return nil
        }
        let receipt = work.appendingPathComponent("product.json")
        let previous = Record.read(receipt)
        let embeds = try embedInputs()
        let stage = work.appendingPathComponent("stage")
        let files = FileManager.default
        var staging = false
        defer { if staging { try? files.removeItem(at: stage) } }
        let built: PreparedBundle
        let preparedCopies: [String: EmbedReceipt]?
        // Changed framework inputs already require a new bundle. Stage their
        // signed copies while the host compiles, away from the live product.
        if options.liveJobs > 1 && embeds.contains(where: { previous?.embeds?[$0.key]?.input != $0.value }) {
            try resetDirectory(stage)
            staging = true
            async let compilation = prepareBundle()
            preparedCopies = try await embedFrameworks(
                in: stage, previous: output, keys: embeds, receipts: previous?.embeds ?? [:])
            built = try await compilation
        } else {
            preparedCopies = nil
            built = try await prepareBundle()
        }
        let metadata = ["INFOPLIST_FILE", "CODE_SIGN_ENTITLEMENTS"].compactMap { key -> URL? in
            guard let value = settings[key], !value.isEmpty else { return nil }
            return URL(fileURLWithPath: value, relativeTo: runner.directory).standardizedFileURL
        }
        let standalone = frameworkClients == nil
        let shared = (frameworkClients ?? 0) > 1
        let package = try digest([
            built.code.signature, built.resourceKey, built.resources.output,
            fingerprint(metadata + target.embeddedProducts), digest(embeds), String(standalone), String(shared),
        ])
        if !hasPostScripts, let previous, previous.matches(package, [output]),
            standalone || previous.framework?.product == previous.output
        {
            print("[up to date] \(product)")
            return previous.framework
        }
        if !staging {
            try resetDirectory(stage)
            staging = true
        }
        let staged = stage.appendingPathComponent(output.lastPathComponent)
        try files.copyItem(at: template, to: staged)
        let copies: [String: EmbedReceipt]?
        if let preparedCopies {
            let source = stage.appending(path: "Frameworks")
            let destination = staged.appending(path: "Frameworks")
            if files.fileExists(atPath: destination.path) {
                for name in preparedCopies.keys {
                    try files.moveItem(at: source.appending(path: name), to: destination.appending(path: name))
                }
            } else {
                try files.moveItem(at: source, to: destination)
            }
            copies = preparedCopies
        } else {
            copies = try await embedFrameworks(
                in: staged, previous: output, keys: embeds, receipts: previous?.embeds ?? [:])
        }
        try bundle(at: staged).finish(
            executable: built.code.binary, signProduct: standalone && !target.isStaticFramework
        ) {
            for child in target.embeddedProducts {
                let contents = tools.sdk == .macosx ? staged.appending(path: "Contents") : staged
                let folder = contents.appending(path: child.pathExtension == "app" ? "Watch" : "PlugIns")
                try mkdir(folder)
                try FileManager.default.copyItem(at: child, to: folder.appending(path: child.lastPathComponent))
            }
            if target.isFramework {
                try installFrameworkModule(built.code.module, in: staged, replacing: output, standalone: standalone)
            }
            if settings["XBB_INTENTS"] == "YES" {
                try prepareIntents(in: staged, built: built, children: target.embeddedProducts)
            }
            try runScripts(product: staged)
            if target.isFramework, target.modernProducts == nil, tools.sdk == .macosx, !target.isStaticFramework {
                try files.linkItem(
                    at: staged.appending(path: product), to: staged.appending(path: Self.hostLibraryName(product)))
            }
        }
        let owner = state.appendingPathComponent(try digest(output.path) + ".owner")
        try publish(staged, as: output, owner: owner)
        var record = try Record(input: package, output: fingerprint([output]), embeds: copies)
        if !standalone {
            record.framework = try frameworkSignature(at: output, signature: record.output, shared: shared)
        }
        try record.write(to: receipt)
        print("[packaged] \(product)")
        return record.framework
    }
}
