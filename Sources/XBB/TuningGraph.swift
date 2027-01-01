import Foundation

extension BuildTarget {
    // Trial output directories have random names. Treat generated inputs as
    // outputs of their declared scripts, never as editable checkout sources.
    fileprivate var scriptDirectory: String? {
        guard let path = settings["TARGET_TEMP_DIR"], !path.isEmpty,
            settings["DERIVED_FILE_DIR"] == path + "/DerivedSources"
        else { return nil }
        return path
    }

    fileprivate func stablePath(_ path: String) -> String {
        guard let scriptDirectory else { return path }
        return path.replacingOccurrences(of: scriptDirectory, with: "<TARGET_TEMP_DIR>")
    }
}

struct TuningGraph {
    let targets: [BuildTarget]
    let summary: [TargetSummary]
    let signature: String
    let versions: [String: String]
    let tools: Toolchain
    let platforms: [SDK: Toolchain]
    let runner: Runner
    let root: URL
    private let rootPrefix: String
    let modern: Bool
    let projectFile: URL
    private let manifests: Set<URL>
    private let products: Set<URL>
    private let embedded: Set<Int>
    private let overrideDigest: String?
    var isWorkspace: Bool { !products.isEmpty }

    private let consent: ScriptConsent

    var requiresGit: Bool {
        targets.contains { $0.modernScripts.contains(.provenance) || $0.modernScripts.contains(.lint) }
    }

    init(_ options: Options, scratch: URL, workspaceJobs: [WorkspaceGraph.Job]? = nil) throws {
        consent = options.scriptConsent
        let project = options.project
        overrideDigest = try options.overrides.isEmpty ? nil : digest(options.overrides)
        root = project.deletingLastPathComponent()
        rootPrefix = root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let runner = Runner(directory: root, verbose: options.verbose, trace: options.trace)
        self.runner = runner
        let modern = ModernProject.exists(at: project)
        self.modern = modern
        let modernTargets: [BuildTarget]?
        if modern {
            guard options.overrides.isEmpty else { throw BuildError("Setting overrides require project.pbxproj") }
            modernTargets = try ModernProject.load(
                project, target: options.target, configuration: options.configuration, sdk: options.sdk.rawValue,
                consent: options.scriptConsent)
        } else {
            modernTargets = nil
        }
        let tools: Toolchain
        if let selected = workspaceJobs?.last?.compiler.tools {
            tools = selected
        } else {
            let swift = try runner.execute("/usr/bin/xcrun", ["--find", "swiftc"], capture: true)
            tools = try Toolchain(
                options.sdk, bin: URL(fileURLWithPath: swift).deletingLastPathComponent(), runner: runner)
        }
        self.tools = tools
        var workspace = project.pathExtension == "xcworkspace"
        projectFile = project.appendingPathComponent(
            workspace ? "contents.xcworkspacedata" : modern ? "project.xcproj" : "project.pbxproj")
        var plan = [WorkspaceGraph.Job]()
        let targets: [BuildTarget]
        let packages = LocalPackages(
            tools: tools, runner: runner, scratch: scratch, options: options, modernTargets: modernTargets)
        if workspace, let name = options.target {
            if let workspaceJobs {
                plan = workspaceJobs
            } else {
                let graph = try WorkspaceGraph(project, overrides: options.overrides)
                plan = try graph.plan(
                    root: graph.select(name), options: options, tools: tools, directory: scratch, state: scratch)
            }
            targets = plan.map(\.compiler.target)
        } else if let modernTargets {
            targets = try packages.expand(modernTargets)
        } else {
            do {
                let raw = try Project.load(
                    project, target: options.target, configuration: options.configuration,
                    sdk: options.sdk.rawValue, sdkRoot: tools.root, sdkVersion: tools.version,
                    scriptRoot: options.scriptConsent != .denied
                        ? scratch.deletingLastPathComponent().appending(path: "scripts") : nil,
                    consent: options.scriptConsent, overrides: options.overrides)
                try Compiler.validateStandalonePBX(
                    raw, options: options, tools: tools, runner: runner, scratch: scratch)
                targets = try packages.expand(raw)
            } catch let error as ProjectError where options.command == .inspect {
                let (graph, request) = try options.workspaceFallback(after: error)
                guard let name = request.target else { throw error }
                plan = try graph.plan(
                    root: graph.select(name), options: request, tools: tools, directory: scratch, state: scratch)
                targets = plan.map(\.compiler.target)
                workspace = true
            }
        }
        guard targets.last?.isApp == true, workspace || Set(targets.map(\.name)).count == targets.count else {
            throw BuildError("Expected unique targets and one root application")
        }
        self.targets = targets
        var platforms = [options.sdk: tools]
        manifests = Set(
            plan.filter { $0.node != nil }.map { $0.compiler.options.project.appending(path: "project.pbxproj") }
        )
        .union(targets.compactMap(\.packageManifest))
        let products = Set(plan.map(\.output))
        self.products = products
        let copies = Set(targets.flatMap { $0.embeddedFrameworks.map(\.source) + $0.embeddedProducts })
        embedded = Set(plan.filter { copies.contains($0.output) }.map(\.id))
        let ids = workspace ? [:] : Dictionary(uniqueKeysWithValues: targets.enumerated().map { ($1.name, $0) })
        var items: [TargetSummary] = []
        var keys = [
            options.sdk.rawValue, options.configuration, String(options.jobs), tools.identity,
            tools.sdk.triple(tools.version),
            String(ProcessInfo.processInfo.physicalMemory), ProcessInfo.processInfo.operatingSystemVersionString,
        ]
        for (index, target) in targets.enumerated() {
            let sdk =
                workspace
                ? plan[index].compiler.tools.sdk : SDK(rawValue: target.settings["PLATFORM_NAME"] ?? "") ?? options.sdk
            if workspace { platforms[sdk] = plan[index].compiler.tools }
            if platforms[sdk] == nil { platforms[sdk] = try Toolchain(sdk, bin: tools.bin, runner: runner) }
            let files = target.sources.filter { $0.pathExtension == "swift" }
            // Generated inputs can be absent until the trusted pre-build phases run.
            let bytes = try files.reduce(0) { size, file in
                if target.stablePath(file.path) != file.path { return size }
                return try size + (file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            }
            let kind = target.reportKind
            let deps =
                try workspace
                ? plan[index].dependencies.sorted()
                : target.dependencies.map { name in
                    guard let id = ids[name] else { throw BuildError("Missing target dependency") }
                    return id
                }
            items.append(
                TargetSummary(
                    id: index, sdk: sdk.rawValue, kind: kind, dependencies: deps, swiftFiles: files.count,
                    swiftBytes: bytes, resources: target.resourceInputs.count))
            // Source contents are deliberately excluded so normal code edits keep the profile.
            keys += try [
                platforms[sdk]!.identity, target.name, kind, String(bytes <= 128 * 1024),
                digest(target.settings.mapValues(target.stablePath)),
                target.sdkLinkDigest(),
                digest(target.sources.map { target.stablePath($0.path) }),
                digest(
                    target.resourceInputs.map {
                        products.contains($0) ? $0.lastPathComponent : target.stablePath($0.path)
                    }),
                digest(target.copies.map(\.directory)),
                digest(deps),
            ]
            if !target.modernScripts.isEmpty { keys.append(try digest(target.scriptNames)) }
            if let products = target.modernProducts, !products.dependencies.isEmpty {
                keys.append(try digest(products))
            }
            if let package = target.packageResources {
                keys += [package.name, package.language, try digest(package.layout)]
            }
            if workspace {
                keys += try [
                    digest(target.linkedFrameworks.map(\.lastPathComponent)),
                    digest(target.embeddedFrameworks.map(\.source.lastPathComponent)),
                    digest(target.scripts.map(\.body)),
                ]
            }
        }
        self.platforms = platforms
        versions = Dictionary(uniqueKeysWithValues: platforms.map { ($0.key.rawValue, $0.value.version) })
        signature = try digest(keys)
        summary = items
    }

    func relative(_ url: URL) throws -> String {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard path.hasPrefix(rootPrefix) else {
            throw BuildError("Input outside the project directory cannot be tuned: \(url.path)")
        }
        return String(path.dropFirst(rootPrefix.count))
    }

    func probe(_ preferred: String?) throws -> (target: Int, source: Int, file: URL) {
        let files = targets.map { $0.sources.filter { $0.pathExtension == "swift" } }
        var owners = [String: Int]()
        for file in files.joined() { owners[file.resolvingSymlinksInPath().path, default: 0] += 1 }
        for (id, target) in targets.enumerated() {
            // Automatic selection always edits the root. An explicit path can
            // instead exercise a dependency visible in the final signed product.
            if id != targets.count - 1 {
                guard preferred != nil, embedded.contains(id) || modern,
                    ["app", "extension", "framework"].contains(target.reportKind)
                else { continue }
            }
            for (index, file) in files[id].enumerated() {
                guard target.stablePath(file.path) == file.path,
                    owners[file.resolvingSymlinksInPath().path] == 1
                else { continue }
                let path = try relative(file)
                if let preferred, preferred != path { continue }
                return (id, index, file)
            }
        }
        throw BuildError(
            "Choose an unshared Swift file in the root or a packaged dependency with --probe RELATIVE_PATH")
    }

    func validateCopy(_ copy: TuningGraph, inputID: String) throws {
        guard summary == copy.summary, targets.map(\.name) == copy.targets.map(\.name),
            try inputDigest() == inputID, try copy.inputDigest() == inputID
        else {
            throw TrialFailure.changedInputs
        }
        for (original, isolated) in zip(targets, copy.targets) {
            func normalized(_ target: BuildTarget, _ base: URL) -> [String: String] {
                target.settings.mapValues { target.stablePath($0).replacingOccurrences(of: base.path, with: "<ROOT>") }
            }
            guard try sourceInputs(original).map(relative) == copy.sourceInputs(isolated).map(copy.relative),
                normalized(original, root) == normalized(isolated, copy.root),
                original.frameworks == isolated.frameworks, original.sdkLibraries == isolated.sdkLibraries
            else { throw TrialFailure.changedInputs }
        }
    }

    private func sourceInputs(_ target: BuildTarget) -> [URL] {
        (target.sources + target.resourceInputs).filter {
            !products.contains($0) && target.stablePath($0.path) == $0.path
        }
    }

    func inputDigest() throws -> String {
        var inputs = manifests.union(targets.flatMap(sourceInputs))
        for target in targets {
            let base = target.settings["SRCROOT"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? root
            if !target.scriptNames.isEmpty {
                try consent.require(target.scriptNames.joined(separator: ", "), in: target.name)
            }
            for phase in target.scripts {
                if target.modernProducts != nil {
                    inputs.formUnion(try phase.validateResourceInputs(root: base))
                    continue
                }
                var env = target.settings
                let files = try phase.paths(environment: &env, directory: base)
                inputs.formUnion(files.inputs.filter { target.stablePath($0.path) == $0.path })
            }
            inputs.formUnion(target.headers.map(\.source))
            inputs.formUnion(target.binaryLinks.map(\.container))
            // An isolated tuning copy must contain the same prebuilt modules.
            // relative(_:) below rejects archives outside the project root.
            if let includes = target.settings["SWIFT_INCLUDE_PATHS"], !includes.isEmpty,
                let libraries = target.settings["LIBRARY_SEARCH_PATHS"], !libraries.isEmpty
            {
                let shared = try Set(words(includes)).intersection(words(libraries))
                for path in shared where path.hasPrefix("/") {
                    inputs.insert(URL(fileURLWithPath: path, isDirectory: true))
                }
            }
            for key in ["OTHER_SWIFT_FLAGS", "OTHER_CFLAGS", "OTHER_CPLUSPLUSFLAGS"] {
                for flag in try words(target.settings[key] ?? "") where flag.hasPrefix(ModuleMaps.prefix) {
                    inputs.insert(ModuleMaps.file(flag, relativeTo: base))
                }
            }
            for flag in target.clangFlags.values.joined() where flag.hasPrefix(ModuleMaps.prefix) {
                inputs.insert(ModuleMaps.file(flag, relativeTo: base))
            }
            for key in [
                "INFOPLIST_FILE", "CODE_SIGN_ENTITLEMENTS", "SWIFT_OBJC_BRIDGING_HEADER",
                "MODULEMAP_FILE", "MODULEMAP_PRIVATE_FILE", "GCC_PREFIX_HEADER",
            ] {
                if let value = target.settings[key], !value.isEmpty {
                    inputs.insert(URL(fileURLWithPath: value, relativeTo: base).standardizedFileURL)
                }
            }
        }
        inputs.insert(projectFile)
        let paths = try inputs.map { (try relative($0), $0) }.sorted { $0.0 < $1.0 }
        let files = try fingerprint(paths.map(\.1), relativeTo: root)
        // Reports can be compared across machines, where the local profile signature is different.
        guard let overrideDigest else { return files }
        return try digest([files, overrideDigest])
    }

    func candidates(jobs: Int) -> [Schedule] {
        let count = summary.last?.swiftFiles ?? 0
        if isWorkspace, let root = summary.last {
            if summary.filter(\.compiles).count >= max(8, jobs) {
                return [
                    .parallelTargets(min(64, max(1, jobs / 2))), .parallelTargets(min(128, jobs + max(1, jobs / 2))),
                ]
            }
            return [.whole, .targetBatch(target: root.id, count: min(4, jobs))]
        }
        if count > 64 {
            let high = min(128, max(2, jobs * 2 / 3))
            return [.batch(max(1, min(4, jobs / 3))), .balanced(high)]
        }
        let small = count <= 32 && (summary.last?.swiftBytes ?? 0) < 128 * 1024
        return small ? [.incremental, .batch(1)] : [.whole, .incremental]
    }
}
