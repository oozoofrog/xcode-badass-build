import Foundation

extension WorkspaceGraph {
    /// Build only a closed set of Swift frameworks, resource bundles and an optional host.
    /// Resolve and validate the complete plan before invoking the first compiler.
    func buildWorkspace(_ options: Options) async throws -> URL {
        guard let name = options.target else { throw BuildError("Select a workspace target") }
        let root = try select(name)
        let row = try inspect(root, configuration: options.configuration, sdk: options.sdk.rawValue, planning: true)
        if row.edges.isEmpty {
            var single = options
            single.project = projects[nodes[root].project].file
            return try await build(single)
        }
        guard options.sdk == .iphonesimulator else {
            throw BuildError("Workspace dependencies require the iOS Simulator")
        }
        try mkdir(options.output)
        let directory = options.output.resolvingSymlinksInPath()
        let runner = Runner(directory: directory, verbose: options.verbose)
        let swift = try runner.execute("/usr/bin/xcrun", ["--find", "swiftc"], capture: true)
        let tools = try Toolchain(
            options.sdk, bin: URL(fileURLWithPath: swift).deletingLastPathComponent(), runner: runner)
        return try await withWorkspace(directory) { state in
            var pending = try plan(root: root, options: options, tools: tools, directory: directory, state: state)
            guard let result = pending.last?.output else { throw BuildError("Empty workspace plan") }
            try await withThrowingTaskGroup(of: Int.self) { group in
                var complete = Set<Int>()
                var running = 0
                while !pending.isEmpty || running > 0 {
                    while running < options.jobs,
                        let i = pending.firstIndex(where: { $0.dependencies.isSubset(of: complete) })
                    {
                        let job = pending.remove(at: i)
                        group.addTask {
                            try mkdir(job.compiler.work)
                            try mkdir(job.output.deletingLastPathComponent())
                            try await job.compiler.assemble(
                                product: job.compiler.product, output: job.output, state: state)
                            return job.id
                        }
                        running += 1
                    }
                    guard let id = try await group.next() else {
                        throw BuildError("Unsatisfied workspace dependencies")
                    }
                    running -= 1
                    complete.insert(id)
                }
            }
            return result
        }
    }

    private struct Job {
        let id: Int
        let dependencies: Set<Int>
        let compiler: Compiler
        let output: URL
    }

    private func plan(root: Int, options: Options, tools: Toolchain, directory: URL, state: URL) throws -> [Job] {
        let base = state.appending(path: try digest([options.project.path, options.configuration, tools.identity]))
        var jobs = [Job]()
        var planned = [Int: Job]()
        var active = Set<Int>()
        var names = Set<String>()
        func visit(_ id: Int) throws -> Job {
            if let job = planned[id] { return job }
            let key = nodes[id]
            let project = projects[key.project]
            let target = try project.object(key.id)
            guard active.insert(id).inserted else { throw ProjectError.invalid("Dependency cycle at \(target.name)") }
            defer { active.remove(id) }
            guard target.isFramework || target.isResourceBundle || (id == root && target.isApplication) else {
                throw ProjectError.unsupported("Workspace product \(target.productType) in \(target.name)")
            }
            let row = try inspect(id, configuration: options.configuration, sdk: tools.sdk.rawValue, planning: true)
            var resolved = [String: URL]()
            var dependencies = Set<Int>()
            for edge in row.edges {
                guard let next = edge.destination else {
                    throw ProjectError.target(
                        "\(edge.issue ?? "Unknown") dependency \(edge.reference) in \(target.name)")
                }
                let child = try visit(next)
                guard edge.kind == "explicit" || edge.reference == child.output.lastPathComponent else {
                    throw ProjectError.invalid("Product name mismatch at \(edge.reference)")
                }
                resolved[edge.objectID] = child.output
                dependencies.insert(next)
            }
            let targets = try project.buildTargets(
                named: target.name, configuration: options.configuration,
                sdk: tools.sdk.rawValue, sdkRoot: tools.root, sdkVersion: tools.version, workspaceProducts: resolved)
            guard targets.count == 1, let item = targets.first, item.packages.isEmpty,
                item.isResourceBundle
                    || (!item.sources.isEmpty && item.sources.allSatisfy({ $0.pathExtension == "swift" }))
            else { throw ProjectError.unsupported("Expected Swift-only code or resources in \(target.name)") }
            let settings = item.settings
            let work = base.appending(path: try digest([project.file.path, target.id]))
            let minimum = settings[tools.sdk.platform.deployment] ?? tools.version
            let runner = Runner(
                directory: project.root, verbose: options.verbose, trace: options.trace, owner: target.name)
            var local = options
            local.project = project.file
            local.target = item.name
            if item.isFramework && dependencies.isEmpty {
                try Tuner.applyFrameworkProfile(to: &local, scratch: work.appending(path: "manifests"))
            }
            var compiler = Compiler(
                target: item, settings: settings, options: local, tools: tools,
                runner: runner, work: work, triple: tools.sdk.triple(minimum), libraries: [])
            var imports = Set(item.linkedFrameworks)
            for dep in dependencies {
                if let child = planned[dep], item.linkedFrameworks.contains(child.output) {
                    imports.formUnion(child.compiler.importedFrameworks)
                }
            }
            compiler.importedFrameworks = imports.sorted { $0.path < $1.path }
            if target.isApplication {
                guard imports.isSubset(of: Set(item.embeddedFrameworks.map(\.source))),
                    try words(settings["LD_RUNPATH_SEARCH_PATHS"] ?? "").contains("@executable_path/Frameworks")
                        || imports.isEmpty
                else { throw ProjectError.unsupported("Missing framework embed or runpath in \(target.name)") }
            }
            _ = try component(compiler.product)
            guard names.insert(compiler.wrapper.lowercased()).inserted else {
                throw ProjectError.target("Duplicate workspace product \(compiler.wrapper)")
            }
            let folder = id == root ? directory : work.appending(path: "products/\(try digest(compiler.wrapper))")
            let job = Job(
                id: id, dependencies: dependencies, compiler: compiler,
                output: folder.appending(path: compiler.wrapper))
            jobs.append(job)
            planned[id] = job
            return job
        }
        _ = try visit(root)
        return jobs
    }
}
