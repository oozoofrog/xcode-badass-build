import Foundation

/// A SwiftPM module has no PBX inventory node. Share its job between consumers
/// of the same target triple and link each consumer's entire static closure.
struct WorkspacePackages {
    let resolver: LocalPackages
    private struct Key: Hashable {
        let module: String
        let triple: String
    }
    private var planned = [Key: Int]()

    init(tools: Toolchain, options: Options, base: URL) {
        let runner = Runner(
            directory: options.project.deletingLastPathComponent(), verbose: options.verbose, trace: options.trace)
        resolver = LocalPackages(
            tools: tools, runner: runner, scratch: base.appending(path: "manifests"), options: options)
    }

    mutating func expand(
        _ consumer: inout BuildTarget, tools: Toolchain, options: Options, base: URL,
        jobs: inout [WorkspaceGraph.Job]
    ) throws -> (direct: Set<Int>, archives: Set<Int>) {
        let targets = try resolver.expand([consumer])
        // PBX host jobs publish a single standalone binary. Only a bundled
        // helper has an enclosing app to install its package resources into.
        if consumer.isHostTool && targets.contains(where: { $0.packageResources != nil }) {
            throw ProjectError.unsupported("Package resources in standalone host tool \(consumer.name)")
        }
        var ids = [String: Int]()
        for target in targets.dropLast() {
            guard let manifest = target.packageManifest,
                let module = target.settings["PRODUCT_MODULE_NAME"],
                let minimum = target.settings[tools.sdk.platform.deployment]
            else { throw BuildError("Incomplete package target \(target.name)") }
            let triple = tools.sdk.triple(minimum)
            let key = Key(module: module, triple: triple)
            if let id = planned[key] {
                let previous = jobs[id].compiler.target
                guard previous.packageManifest == manifest, previous.name == target.name else {
                    throw BuildError("Ambiguous package module \(module)")
                }
                ids[target.name] = id
                continue
            }
            let dependencies = try Set(
                target.dependencies.map { name -> Int in
                    guard let id = ids[name] else { throw BuildError("Missing package module \(name)") }
                    return id
                })
            let archives = dependencies.union(dependencies.flatMap { jobs[$0].archives })
            let work = base.appending(
                path: try digest(["package", locationKey(manifest), module, triple, tools.identity]))
            var runner = resolver.runner.owned(by: target.name)
            if options.trace != nil { runner.job = jobs.count }
            var local = options
            local.target = target.name
            let compiler = Compiler(
                target: target, settings: target.settings, options: local, tools: tools, runner: runner,
                work: work, triple: triple, libraries: [])
            let id = jobs.count
            jobs.append(
                WorkspaceGraph.Job(
                    id: id, node: nil, dependencies: dependencies, archives: archives, libraryImports: archives,
                    compiler: compiler, output: work.appending(path: "objects/lib\(try component(module)).a")))
            planned[key] = id
            ids[target.name] = id
        }
        guard let expanded = targets.last else { throw BuildError("Missing package consumer") }
        consumer = expanded
        return (Set(expanded.dependencies.compactMap { ids[$0] }), Set(ids.values))
    }
}
