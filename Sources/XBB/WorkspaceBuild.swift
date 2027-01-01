import Foundation

extension Compiler {
    static func validateStandalonePBX(
        _ targets: [BuildTarget], options: Options, tools: Toolchain, runner: Runner, scratch: URL,
        context: PlanContext? = nil
    ) throws {
        for target in targets {
            context?.target = target.name
            let compiler = Compiler(
                target: target, settings: target.settings, options: options, tools: tools,
                runner: runner, work: scratch, triple: tools.sdk.triple(tools.minimumOS(target.settings)),
                libraries: [])
            try compiler.validatePBXInputs(context: context)
            context?.stage = .embed
            try compiler.validatePBXEmbeds()
        }
    }

    /// Standalone PBX plans and workspace jobs must enforce the same checks
    /// before invoking any compiler or touching a script's input file lists.
    func validatePBXInputs(context: PlanContext? = nil) throws {
        if options.command == .inspect {
            try target.validateProjectLinks(root: options.project.deletingLastPathComponent(), context: context)
        }
        if options.command == .inspect, !target.scripts.isEmpty {
            context?.stage = .script
            try validateScriptPaths()
        }
        context?.stage = .compiler
        _ = try otherSwiftFlags()
        if options.command == .inspect && !target.isResourceBundle {
            _ = try VersionInfo.source(product: product, settings: settings)
        }
    }

    func validatePBXEmbeds(required: Set<URL> = []) throws {
        guard settings["WRAPPER_EXTENSION"] == "app" else { return }
        let runtime = Set(runtimeLibraries.keys).union(target.binaryLinks.filter(\.dynamic).map(\.library))
        guard tools.sdk != .macosx || (target.embeddedFrameworks.isEmpty && runtime.isEmpty) else {
            throw ProjectError.unsupported("PBX macOS framework embedding in \(target.name)")
        }
        let embeds = Set(target.embeddedFrameworks.map(\.source))
        guard required.union(runtime).isSubset(of: embeds),
            try words(settings["LD_RUNPATH_SEARCH_PATHS"] ?? "").contains("@executable_path/Frameworks")
                || runtime.isEmpty
        else { throw ProjectError.unsupported("Missing framework embed or runpath in \(target.name)") }
    }
}

extension WorkspaceGraph {
    func supportsWorkspaceRoot(_ target: PBXObject, sdk: SDK) -> Bool {
        target.isHostTool || [.iphonesimulator, .watchsimulator].contains(sdk)
            || (target.isApplication && sdk == .macosx)
    }

    func validateWorkspaceRoot(_ target: PBXObject, sdk: SDK) throws {
        guard supportsWorkspaceRoot(target, sdk: sdk)
        else { throw BuildError("Expected a macOS application or an iOS or watchOS simulator workspace") }
    }

    func needsWorkspacePlan(_ root: Int, options: Options) throws -> Bool {
        let key = nodes[root]
        if modernProjects[key.project] != nil { return false }
        let row = try inspect(
            root, configuration: options.configuration, sdk: options.sdk.rawValue, planning: true, selected: true)
        return try !row.edges.isEmpty || projects[key.project].object(key.id).isHostTool
    }

    func buildWorkspace(_ options: Options) async throws -> URL {
        guard let name = options.target else { throw BuildError("Select a workspace target") }
        let root = try select(name)
        if try !needsWorkspacePlan(root, options: options) {
            var single = options
            single.project = try project(for: name)
            single.packageContainer = options.project
            return try await buildSingle(single)
        }
        let selected = try projects[nodes[root].project].object(nodes[root].id)
        try validateWorkspaceRoot(selected, sdk: options.sdk)
        try mkdir(options.output)
        let directory = options.output.resolvingSymlinksInPath()
        let runner = Runner(directory: directory, verbose: options.verbose, trace: options.trace)
        let swift = try runner.execute("/usr/bin/xcrun", ["--find", "swiftc"], capture: true)
        let tools = try Toolchain(
            options.sdk, bin: URL(fileURLWithPath: swift).deletingLastPathComponent(), runner: runner)
        return try await withWorkspace(directory) { state in
            let jobs = try plan(root: root, options: options, tools: tools, directory: directory, state: state)
            guard let result = jobs.last?.output else { throw BuildError("Empty workspace plan") }
            let schedule = try Tuner.workspaceSchedule(options, jobs: jobs, scratch: state)
            let limit = if case .parallelTargets(let count) = schedule { count } else { options.liveJobs }
            if let trace = options.trace, trace.reporting {
                trace.configure(
                    jobs.map {
                        BuildReport.Target(
                            $0.id, workspaceID: $0.node, target: $0.compiler.target,
                            sdk: $0.compiler.tools.sdk.rawValue,
                            dependencies: Array($0.dependencies))
                    }, parallelTargets: limit)
            }
            try await run(jobs, state: state, limit: limit, schedule: schedule)
            return result
        }
    }

    struct Job {
        let id: Int
        let node: Int?
        let dependencies: Set<Int>
        let archives: Set<Int>
        let libraryImports: Set<Int>
        var compiler: Compiler
        let output: URL
    }

    private struct Completed {
        let id: Int
        var archive: Artifact?
        var framework: FrameworkSignature?
    }

    // Each edge releases its consumer once. No rescanning pending jobs as wide layers complete.
    private func run(_ jobs: [Job], state: URL, limit: Int, schedule: Schedule?) async throws {
        var waiting = jobs.map { $0.dependencies.count }
        var consumers = Array(repeating: [Int](), count: jobs.count)
        var links = [URL: Int]()
        for job in jobs {
            for dep in job.dependencies { consumers[dep].append(job.id) }
            for url in job.compiler.target.linkedFrameworks { links[url, default: 0] += 1 }
        }
        var ready = jobs.indices.filter { waiting[$0] == 0 }
        var cursor = 0
        var running = 0
        var archives = [Int: Artifact]()
        var signatures = [URL: FrameworkSignature]()
        let templates = DriverTemplates()
        try await withThrowingTaskGroup(of: Completed.self) { group in
            while cursor < ready.count || running > 0 {
                while running < limit, cursor < ready.count {
                    let job = jobs[ready[cursor]]
                    cursor += 1
                    var task = job.compiler
                    if schedule == nil, task.target.isFramework, job.dependencies.isEmpty, task.options.useProfile {
                        var local = task.options
                        try Tuner.applyFrameworkProfile(to: &local, scratch: task.work.appending(path: "manifests"))
                        task.workspaceSchedule = local.schedule
                    } else if case .targetBatch(let index, _) = schedule {
                        task.workspaceSchedule = job.id == index ? schedule : .baseline
                    } else {
                        task.workspaceSchedule = schedule
                    }
                    if task.target.isFramework { task.driverTemplates = templates }
                    for url in task.importedFrameworks + task.target.embeddedFrameworks.map(\.source) {
                        task.frameworkSignatures[url] = signatures[url]
                    }
                    for id in job.libraryImports.sorted() {
                        guard let artifact = archives[id] else { throw BuildError("Missing static library") }
                        if job.archives.contains(id) {
                            task.libraries.append(artifact)
                        } else {
                            task.importOnlyLibraries.append(artifact)
                        }
                    }
                    let clients = task.target.isFramework && job.id != jobs.count - 1 ? (links[job.output] ?? 0) : nil
                    group.addTask { [task] in
                        try Task.checkCancellation()
                        let started = ContinuousClock.now
                        defer {
                            if let trace = task.runner.trace, trace.reporting {
                                trace.completed(job.id, since: started)
                            }
                        }
                        try mkdir(task.work)
                        if !task.target.isApp { return try await Completed(id: job.id, archive: task.buildArchive()) }
                        try mkdir(job.output.deletingLastPathComponent())
                        if task.target.isHostTool {
                            try await task.buildHost(output: job.output, state: state)
                            return Completed(id: job.id)
                        }
                        // Frameworks kept inside .xbb-state are link inputs. The embed
                        // step strips headers and signs the final copy in its host.
                        let signature = try await task.assemble(
                            product: task.product, output: job.output, state: state, frameworkClients: clients)
                        return Completed(id: job.id, framework: signature)
                    }
                    running += 1
                }
                guard let completed = try await group.next() else { break }
                running -= 1
                let id = completed.id
                if let archive = completed.archive { archives[id] = archive }
                if let framework = completed.framework { signatures[jobs[id].output] = framework }
                for next in consumers[id] {
                    waiting[next] -= 1
                    if waiting[next] == 0 { ready.append(next) }
                }
            }
        }
        guard cursor == jobs.count else { throw BuildError("Unsatisfied workspace dependencies") }
    }

    struct Destination: Hashable, Codable {
        let target: Int
        let sdk: SDK
    }

    /// Resolve the complete plan before invoking the first compiler. A dependency may
    /// produce distinct modules for a phone app, its watch companion and a host tool.
    func plan(
        root: Int, options: Options, tools: Toolchain, directory: URL, state: URL,
        observe: ((Destination, Job?, Error?, PlanContext) -> Void)? = nil
    ) throws -> [Job] {
        let base = state.appending(
            path: try digest([locationKey(options.project), options.configuration, tools.identity]))
        guard modernProjects[nodes[root].project] == nil else {
            throw ProjectError.unsupported("Modern projects require the project planner")
        }
        let scriptRoot = options.scriptConsent != .denied ? base.appending(path: "scripts") : nil
        var jobs = [Job]()
        var packageBase = base
        lazy var packages = WorkspacePackages(tools: tools, options: options, base: packageBase)
        var planned = [Destination: Int]()
        var active = Set<Destination>()
        var rejected = [Destination: Set<Destination>]()
        var staticFrameworks = [Destination: Bool]()
        var names = Set<String>()
        var platforms = [tools.sdk: tools]
        let buildVersion = try tools.xcodeBuildVersion()
        func visit(_ id: Int, for sdk: SDK, parent: PlanContext? = nil) throws -> Job? {
            let key = nodes[id]
            let project = projects[key.project]
            let target = try project.object(key.id)
            let sdk: SDK =
                target.isHostTool
                ? .macosx : ((id != root && target.isApplication) || target.isWatchExtension ? .watchsimulator : sdk)
            let destination = Destination(target: id, sdk: sdk)
            if let index = planned[destination] { return jobs[index] }
            if let causes = rejected[destination] {
                parent?.blockers.formUnion(causes)
                return nil
            }
            guard active.insert(destination).inserted else {
                throw ProjectError.invalid("Dependency cycle at \(target.name)")
            }
            defer { active.remove(destination) }
            let context = observe == nil ? nil : PlanContext()
            do {
                let job = try prepare(id, sdk: sdk, project: project, target: target, context: context)
                if let job {
                    planned[destination] = job.id
                } else if let context {
                    rejected[destination] = context.blockers
                    parent?.blockers.formUnion(context.blockers)
                }
                if let context { observe?(destination, job, nil, context) }
                return job
            } catch {
                guard let observe, let context else { throw error }
                rejected[destination] = [destination]
                parent?.blockers.insert(destination)
                observe(destination, nil, error, context)
                return nil
            }
        }
        func prepare(_ id: Int, sdk: SDK, project: Project, target: PBXObject, context: PlanContext?) throws -> Job? {
            guard target.isBundle || target.isHostTool || (id != root && target.isStaticLibrary) else {
                throw ProjectError.unsupported("Workspace product \(target.productType) in \(target.name)")
            }
            var runner = Runner(
                directory: project.root, verbose: options.verbose, trace: options.trace, owner: target.name)
            context?.stage = .sdk
            if platforms[sdk] == nil { platforms[sdk] = try Toolchain(sdk, bin: tools.bin, runner: runner) }
            guard let platform = platforms[sdk] else { throw BuildError("Missing SDK") }
            context?.stage = .settings
            var inputs = WorkspaceInputs()
            do {
                let settings = try project.buildSettings(
                    project.config(for: project.project, named: options.configuration),
                    project.config(for: target, named: options.configuration),
                    target: target, configuration: options.configuration, sdk: sdk.rawValue,
                    sdkRoot: platform.root, sdkVersion: platform.version, scriptRoot: scriptRoot, selected: id == root)
                inputs.settings = settings
                if context != nil, target.isFramework {
                    staticFrameworks[Destination(target: id, sdk: sdk)] = settings["MACH_O_TYPE"] == "staticlib"
                }
                inputs.filter = try SourceFileFilter(settings: settings, target: target.name)
            } catch {
                guard let context else { throw error }
                context.settingsError = error
            }
            context?.stage = .dependencies
            let row = try inspect(
                id, configuration: options.configuration, sdk: sdk.rawValue, planning: true, context: context,
                settings: inputs.settings)
            // Preflight also visits roots that buildSingle handles. Match its
            // manifest directory before resolving packages for the graph.
            if options.preflight, id == root, row.edges.isEmpty, !target.isHostTool {
                packageBase = state
            }
            context?.scriptNames = row.scripts
            var dependencies = Set<Int>()
            var archives = Set<Int>()
            var libraryImports = Set<Int>()
            var imports = Set<URL>()
            var runtime = [URL: URL]()
            var linkedFrameworks = Set<Int>()
            var binaryImports = Set<BinarySlice>()
            var required = Set<URL>()
            var plugins = [String: URL]()
            var scriptProducts = Set<URL>()
            var pluginLibraries = Set<URL>()
            func register(_ module: String, _ url: URL) throws {
                if let old = plugins[module], old != url { throw BuildError("Conflicting macro \(module)") }
                plugins[module] = url
            }
            var blocked = false
            var dependencyError = context?.dependencyError
            for edge in row.edges {
                if edge.kind != "explicit", edge.kind != "plugin", inputs.filter?.excludes(edge.reference) == true {
                    inputs.excluded.insert(edge.objectID)
                    continue
                }
                guard let next = edge.destination else {
                    let error = ProjectError.target(
                        "\(edge.issue ?? "Unknown") dependency \(edge.reference) in \(target.name)")
                    guard observe != nil else { throw error }
                    dependencyError = dependencyError ?? error
                    continue
                }
                guard let child = try visit(next, for: sdk, parent: context) else {
                    // Preflight still checks this target's own settings and
                    // phases. No job can be emitted with an unresolved input.
                    blocked = true
                    if edge.kind != "plugin" {
                        let placeholder = directory.appendingPathComponent(edge.reference)
                        inputs.products[edge.objectID] = placeholder
                        // Don't diagnose an otherwise valid install phase twice when a producer failed.
                        let linkage = staticFrameworks[Destination(target: next, sdk: sdk)]
                        if placeholder.pathExtension == "a" || linkage == true {
                            inputs.staticProducts.insert(placeholder)
                        } else if placeholder.pathExtension == "framework", linkage == nil {
                            inputs.unresolvedInstallFiles.insert(edge.objectID)
                        }
                    }
                    continue
                }
                if edge.kind != "explicit" && edge.reference != child.output.lastPathComponent {
                    // Xcode can leave the original target name in a local
                    // product reference after PRODUCT_NAME has been changed.
                    // Only an exact reference to the owning extension is safe.
                    guard edge.kind == "copy", child.output.pathExtension == "appex",
                        edge.reference.hasSuffix(".appex"), nodes[next].project == nodes[id].project,
                        let ref = try project.object(edge.objectID).string("fileRef"),
                        try project.object(nodes[next].id).string("productReference") == ref
                    else { throw ProjectError.invalid("Product name mismatch at \(edge.reference)") }
                }
                dependencies.insert(child.id)
                if edge.kind != "plugin" { inputs.products[edge.objectID] = child.output }
                if child.compiler.target.isHostTool {
                    guard edge.kind == "explicit" || edge.kind == "plugin" else {
                        throw BuildError("Host tools cannot be linked or embedded in \(target.name)")
                    }
                    let host = try projects[nodes[next].project].object(nodes[next].id)
                    if edge.kind == "plugin" || host.productType.hasSuffix(".host-build") {
                        try register(
                            child.compiler.settings["PRODUCT_MODULE_NAME"] ?? child.compiler.product, child.output)
                        pluginLibraries.formUnion(child.compiler.runtimeLibraries.values)
                    } else if edge.kind == "explicit" {
                        scriptProducts.insert(child.output)
                    }
                    continue
                }
                let product = child.compiler.target
                if product.emitsArchive { inputs.staticProducts.insert(child.output) }
                // Install-only inputs expose headers and modules. Only link edges
                // propagate archive linkage and runtime dependencies.
                // A Swift import can autolink a copied dynamic framework. Make
                // its modules visible without forcing a link for unused copies.
                let orderedLibrary = edge.kind == "explicit" && !product.isApp
                if edge.kind == "link" || orderedLibrary
                    || (edge.kind == "copy" && (product.emitsArchive || product.isFramework))
                {
                    for (module, url) in child.compiler.plugins { try register(module, url) }
                    pluginLibraries.formUnion(child.compiler.pluginLibraries)
                    if product.isFramework {
                        imports.insert(child.output)
                    } else if !product.isApp {
                        libraryImports.insert(child.id)
                    }
                    libraryImports.formUnion(child.libraryImports)
                    imports.formUnion(child.compiler.importedFrameworks)
                    binaryImports.formUnion(child.compiler.binaryImports)
                }
                if edge.kind == "link" {
                    if product.emitsArchive {
                        archives.insert(child.id)
                        archives.formUnion(child.archives)
                    } else if product.isFramework {
                        let name = child.compiler.product
                        linkedFrameworks.insert(child.id)
                        runtime[child.output] = child.output.appending(
                            path: sdk == .macosx ? Compiler.hostLibraryName(name) : name)
                    }
                    runtime.merge(child.compiler.runtimeLibraries) { first, _ in first }
                }
                if edge.kind == "copy", child.output.pathExtension == "appex" {
                    guard child.compiler.tools.sdk == sdk else {
                        throw ProjectError.invalid("Extension and host SDK mismatch in \(target.name)")
                    }
                    let own = child.compiler.target.embeddedFrameworks.map(\.source)
                    required.formUnion(Set(child.compiler.runtimeLibraries.keys).subtracting(own))
                }
            }
            if let dependencyError { throw dependencyError }
            context?.stage = .settings
            if let error = context?.settingsError { throw error }
            let targets = try project.buildTargets(
                named: target.name, configuration: options.configuration,
                sdk: sdk.rawValue, sdkRoot: platform.root, sdkVersion: platform.version, workspace: inputs,
                scriptRoot: scriptRoot, consent: options.scriptConsent, context: context)
            context?.stage = .product
            guard targets.count == 1, var item = targets.first,
                item.isResourceBundle || target.isWatchContainer || !item.sources.isEmpty || !item.codegenModels.isEmpty
            else { throw ProjectError.unsupported("Expected workspace code or resources in \(target.name)") }
            if target.isStaticLibrary, !item.resources.isEmpty {
                throw BuildError("Static library resources require a bundle target")
            }
            var settings = item.settings
            context?.stage = .settings
            if sdk == .macosx {
                let minimum = settings["MACOSX_DEPLOYMENT_TARGET"] ?? ""
                if minimum.isEmpty || (target.isHostTool && (Int(minimum.split(separator: ".").first ?? "") ?? 0) < 14)
                {
                    settings["MACOSX_DEPLOYMENT_TARGET"] = "14.0"
                }
            }
            item.settings = settings
            if sdk != .macosx
                && (target.isAppExtension
                    || (target.isApplication && !target.isWatchContainer
                        && item.sources.contains(where: { $0.pathExtension == "swift" })
                        && (!item.embeddedProducts.isEmpty || !(settings["CODE_SIGN_ENTITLEMENTS"] ?? "").isEmpty)))
            {
                try prepareSimulatorSettings(&settings, runner: runner, buildVersion: buildVersion)
            }
            let work = base.appending(
                path: try digest([locationKey(project.file), target.id, platform.identity, sdk.rawValue]))
            let minimum = platform.minimumOS(settings)
            var local = options
            local.project = project.file
            local.target = item.name
            local.sdk = sdk
            if !item.packages.isEmpty {
                context?.stage = .packages
                let links = try packages.expand(&item, tools: platform, options: local, base: base, jobs: &jobs)
                dependencies.formUnion(links.direct)
                archives.formUnion(links.archives)
                libraryImports.formUnion(links.archives)
            }
            func packageModules(in archives: Set<Int>) -> [String: Int] {
                var result = [String: Int]()
                for id in archives where jobs[id].node == nil {
                    result[jobs[id].compiler.settings["PRODUCT_MODULE_NAME"] ?? jobs[id].compiler.target.name] = id
                }
                return result
            }
            let own = packageModules(in: archives)
            for id in linkedFrameworks {
                for (module, provided) in packageModules(in: jobs[id].archives) {
                    guard let copy = own[module],
                        jobs[copy].compiler.target.packageManifest == jobs[provided].compiler.target.packageManifest
                    else { continue }
                    archives.remove(copy)
                    jobs[id].compiler.target.sharedPackages.insert(module)
                }
            }
            let images =
                [(target.name, Set(packageModules(in: archives).keys))]
                + jobs.filter { runtime[$0.output] != nil }.map {
                    ($0.compiler.target.name, Set(packageModules(in: $0.archives).keys))
                }
            try LocalPackages.requireSingleCopies(images)
            if options.trace != nil { runner.job = jobs.count }
            var compiler = Compiler(
                target: item, settings: settings, options: local, tools: platform,
                runner: runner, work: work, triple: sdk.triple(minimum), libraries: [])
            compiler.importedFrameworks = imports.sorted { $0.path < $1.path }
            // A copied image need not load. Only an actual autolink can
            // introduce a second copy of one of its package modules.
            let embedded = Set(item.embeddedFrameworks.map(\.source)).subtracting(runtime.keys)
            if !embedded.isEmpty {
                // The app's dependency_info only lists direct autolinks. A
                // loaded framework also brings its own runtime closure into
                // the process. Count a shared transitive image only once.
                var loaders = [URL: Set<String>]()
                for job in jobs where embedded.contains(job.output) && !job.compiler.target.emitsArchive {
                    let name = job.output.lastPathComponent.lowercased()
                    for image in [job.output] + job.compiler.runtimeLibraries.keys where runtime[image] == nil {
                        loaders[image, default: []].insert(name)
                    }
                }
                var seen = Set(images.flatMap(\.1))
                var conflict = false
                for job in jobs {
                    guard let sources = loaders[job.output] else { continue }
                    let modules = Set(packageModules(in: job.archives).keys)
                    if modules.isEmpty { continue }
                    if !seen.isDisjoint(with: modules) { conflict = true }
                    seen.formUnion(modules)
                    compiler.packageImages.append((sources, job.compiler.target.name, modules))
                }
                if conflict {
                    compiler.packageImages += images.map { ([], $0.0, $0.1) }
                } else {
                    compiler.packageImages.removeAll()
                }
            }
            for slice in item.binaryLinks where slice.dynamic { runtime[slice.library] = slice.binary }
            compiler.runtimeLibraries = runtime
            compiler.linkedStaticFrameworks = archives.sorted().map { jobs[$0].compiler.target }.filter(
                \.isStaticFramework)
            compiler.inheritedBinaries = Array(binaryImports)
            compiler.plugins = plugins
            compiler.scriptProducts = scriptProducts
            for id in archives {
                let dependency = jobs[id].compiler
                if let resources = dependency.target.packageResources {
                    compiler.scriptProducts.insert(resources.bundle(in: dependency.work))
                }
            }
            compiler.pluginLibraries = pluginLibraries
            try compiler.validatePBXInputs(context: context)
            if blocked { return nil }
            context?.stage = .embed
            try compiler.validatePBXEmbeds(required: required)
            context?.stage = .output
            _ = try component(compiler.product)
            let wrapper =
                target.isHostTool
                ? compiler.product : (target.isStaticLibrary ? "lib\(compiler.product).a" : compiler.wrapper)
            guard names.insert(sdk.rawValue + "/" + wrapper.lowercased()).inserted else {
                throw ProjectError.target("Duplicate workspace product \(wrapper)")
            }
            let folder = id == root ? directory : work.appending(path: "products/\(try digest(wrapper))")
            let job = Job(
                id: jobs.count, node: id, dependencies: dependencies, archives: archives,
                libraryImports: libraryImports, compiler: compiler,
                output: folder.appending(path: wrapper))
            jobs.append(job)
            return job
        }
        _ = try visit(root, for: options.sdk)
        return jobs
    }
}
