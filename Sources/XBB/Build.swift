import Foundation

func build(_ request: Options) async throws -> URL {
    if request.project.pathExtension == "xcworkspace" {
        return try await WorkspaceGraph(request.project).buildWorkspace(request)
    }
    do {
        return try await buildSingle(request)
    } catch let error as ProjectError {
        // Legacy projects may embed other PBX products even without an outer workspace.
        guard [.iphonesimulator, .watchsimulator].contains(request.sdk),
            FileManager.default.fileExists(atPath: request.project.appending(path: "project.pbxproj").path)
        else { throw error }
        let graph = try WorkspaceGraph(request.project)
        var options = request
        if options.target == nil {
            let apps = graph.projects[0].targets.filter(\.isApplication)
            guard apps.count == 1 else { throw error }
            options.target = apps[0].name
        }
        return try await graph.buildWorkspace(options)
    }
}

func buildSingle(_ request: Options) async throws -> URL {
    try mkdir(request.output)
    let directory = request.output.resolvingSymlinksInPath()
    return try await withWorkspace(directory) { state in
        let resolved = try TuningGraph(request, scratch: state.appendingPathComponent("manifests"))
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
        if resolved.modern {
            return try await buildModern(options, graph: resolved, state: state, output: output)
        }
        let root = state.appendingPathComponent(
            try digest([options.project.path, app.name, options.configuration, resolved.tools.sdk.rawValue]))
        let graph = BuildGraph(
            targets: resolved.targets, root: root, tools: resolved.tools, runner: resolved.runner, options: options)
        let compiler = try await graph.buildLibraries()
        try await compiler.assemble(product: product, output: output, state: state)
        return output
    }
}

private struct BuildGraph {
    let targets: [BuildTarget]
    let root: URL
    let tools: Toolchain
    let runner: Runner
    let options: Options

    func buildLibraries() async throws -> Compiler {
        var built: [String: Artifact] = [:]
        var closure: [String: Set<String>] = [:]
        var modules = Set<String>()
        for target in targets {
            let module = target.settings["PRODUCT_MODULE_NAME"] ?? target.name
            guard modules.insert(module).inserted else { throw BuildError("Duplicate module \(module)") }
            var deps = Set(target.dependencies)
            for name in target.dependencies {
                guard let transitive = closure[name] else { throw BuildError("Missing dependency \(name)") }
                deps.formUnion(transitive)
            }
            closure[target.name] = deps
        }

        func compiler(_ target: BuildTarget) throws -> Compiler {
            let work = root.appendingPathComponent(try digest(target.name))
            try mkdir(work)
            let deps = closure[target.name] ?? []
            let libraries = targets.filter { deps.contains($0.name) }.compactMap { built[$0.name] }
            var settings = target.settings
            if settings["WRAPPER_EXTENSION"] == "appex" {
                try prepareSimulatorSettings(&settings, runner: runner, buildVersion: tools.xcodeBuildVersion())
            }
            let minimum = settings[tools.sdk.platform.deployment] ?? tools.version
            return Compiler(
                target: target, settings: settings, options: options, tools: tools,
                runner: runner.owned(by: target.name),
                work: work, triple: tools.sdk.triple(minimum), libraries: libraries)
        }

        // Submit only ready targets. Each has its own work directory, and the
        // original topological ordering is retained when collecting link inputs.
        var pending = Array(targets.dropLast())
        if !pending.isEmpty {
            try await withThrowingTaskGroup(of: (String, Artifact).self) { group in
                var running = 0
                while !pending.isEmpty || running > 0 {
                    while running < options.jobs,
                        let index = pending.firstIndex(where: { target in
                            target.dependencies.allSatisfy { built[$0] != nil }
                        })
                    {
                        let target = pending.remove(at: index)
                        guard target.resources.isEmpty else {
                            throw BuildError("Static library resources require a bundle target")
                        }
                        let task = try compiler(target)
                        group.addTask { (target.name, try task.buildArchive()) }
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
        guard let app = targets.last, app.isApp else { throw BuildError("No app in target graph") }
        return try compiler(app)
    }
}

struct PreparedBundle {
    let resources: Record
    let code: Artifact
    let resourceKey: String
}

extension Compiler {
    var product: String { settings["PRODUCT_NAME"] ?? target.name }
    var wrapper: String { product + "." + (settings["WRAPPER_EXTENSION"] ?? "app") }
    var template: URL { work.appendingPathComponent("resources").appendingPathComponent(wrapper) }
    func bundle(at url: URL) -> BundleBuilder {
        BundleBuilder(
            sdk: tools.sdk.rawValue, minimumOS: settings[tools.sdk.platform.deployment] ?? tools.version,
            product: product, settings: settings,
            resources: target.resources, app: url, work: work.appendingPathComponent("resources/generated"),
            run: runner.run, intentDefinitions: target.intentDefinitions)
    }

    func prepareBundle() async throws -> PreparedBundle {
        let minimum = settings[tools.sdk.platform.deployment] ?? tools.version
        let resources = work.appendingPathComponent("resources")
        let stamp = work.appendingPathComponent("resources.json")
        let models = target.intentDefinitions
        let modelKey = try fingerprint(models)
        let key = try digest([tools.identity, digest(settings), minimum, fingerprint(target.resources), modelKey])
        let prepared: Record
        let code: Artifact
        let hasMetal = target.resources.contains(where: Metal.isSource)
        if !hasMetal, let record = Record.read(stamp), record.matches(key, [resources]) {
            code = try self.compile(generated: record.generated)
            prepared = record
        } else {
            print("[resources] \(target.resources.count + models.count) inputs")
            try resetDirectory(resources)
            let builder = bundle(at: template)
            let generated = try builder.prepareSymbols()
            async let compilation = self.compile(generated: generated)
            try builder.prepareResources()
            code = try await compilation
            // Code generation and resource compilation both read the source definition.
            guard try fingerprint(models) == modelKey else {
                throw BuildError("Intent definitions changed while building \(target.name)")
            }
            prepared = try Record(input: key, output: fingerprint([resources]), generated: generated)
            try prepared.write(to: stamp)
        }
        return PreparedBundle(resources: prepared, code: code, resourceKey: key)
    }

    func assemble(product: String, output: URL, state: URL) async throws {
        try validateBinaryLinks()
        try runScripts()
        if target.isResourceBundle {
            try assembleResourceBundle(output: output, state: state)
            return
        }
        let built = try await prepareBundle()
        let metadata = ["INFOPLIST_FILE", "CODE_SIGN_ENTITLEMENTS"].compactMap { key -> URL? in
            guard let value = settings[key], !value.isEmpty else { return nil }
            return URL(fileURLWithPath: value, relativeTo: runner.directory).standardizedFileURL
        }
        let package = try digest([
            built.code.signature, built.resourceKey, built.resources.output,
            fingerprint(metadata + target.embeddedFrameworks.map(\.source) + target.embeddedProducts),
            digest(target.embeddedFrameworks.map(\.removeHeaders)),
        ])
        let receipt = work.appendingPathComponent("product.json")
        if !hasPostScripts, Record.read(receipt)?.matches(package, [output]) == true {
            print("[up to date] \(product)")
            return
        }
        let stage = work.appendingPathComponent("stage")
        try resetDirectory(stage)
        defer { try? FileManager.default.removeItem(at: stage) }
        let staged = stage.appendingPathComponent(output.lastPathComponent)
        try FileManager.default.copyItem(at: template, to: staged)
        try bundle(at: staged).finish(executable: built.code.binary) {
            for child in target.embeddedProducts {
                let folder = staged.appending(path: child.pathExtension == "app" ? "Watch" : "PlugIns")
                try mkdir(folder)
                try FileManager.default.copyItem(at: child, to: folder.appending(path: child.lastPathComponent))
            }
            for framework in target.embeddedFrameworks {
                let directory = staged.appending(path: "Frameworks")
                try mkdir(directory)
                let copy = directory.appending(path: framework.source.lastPathComponent)
                try FileManager.default.copyItem(at: framework.source, to: copy)
                if framework.removeHeaders {
                    for folder in ["Headers", "PrivateHeaders", "Modules"] {
                        let path = copy.appending(path: folder)
                        if FileManager.default.fileExists(atPath: path.path) {
                            try FileManager.default.removeItem(at: path)
                        }
                    }
                }
                if settings["CODE_SIGNING_ALLOWED"] != "NO" {
                    try runner.run("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", copy.path])
                }
            }
            if target.isFramework {
                try installFrameworkModule(built.code.module, in: staged)
            }
            if settings["XBB_INTENTS"] == "YES" {
                try prepareIntents(in: staged, built: built, children: target.embeddedProducts)
            }
            try runScripts(product: staged)
        }
        let owner = state.appendingPathComponent(try digest(output.path) + ".owner")
        try publish(staged, as: output, owner: owner)
        try Record(input: package, output: fingerprint([output])).write(to: receipt)
        print("[packaged] \(product)")
    }
}
