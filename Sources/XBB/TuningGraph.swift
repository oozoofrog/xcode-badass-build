import Foundation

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

    var requiresGit: Bool {
        targets.contains { $0.settings["XBB_PROVENANCE"] == "YES" || $0.settings["XBB_SWIFTLINT"] == "YES" }
    }

    init(_ options: Options, scratch: URL) throws {
        let project = options.project
        root = project.deletingLastPathComponent()
        rootPrefix = root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let runner = Runner(directory: root, verbose: options.verbose, trace: options.trace)
        self.runner = runner
        let swift = try runner.execute("/usr/bin/xcrun", ["--find", "swiftc"], capture: true)
        let bin = URL(fileURLWithPath: swift).deletingLastPathComponent()
        let tools = try Toolchain(options.sdk, bin: bin, runner: runner)
        self.tools = tools
        let modern = FileManager.default.fileExists(atPath: project.appendingPathComponent("project.xcproj").path)
        self.modern = modern
        projectFile = project.appendingPathComponent(modern ? "project.xcproj" : "project.pbxproj")
        let targets: [BuildTarget]
        if modern {
            targets = try ModernProject.load(
                project, target: options.target, configuration: options.configuration, sdk: options.sdk.rawValue)
        } else {
            let raw = try Project.load(
                project, target: options.target, configuration: options.configuration,
                sdk: options.sdk.rawValue, sdkRoot: tools.root, sdkVersion: tools.version,
                scriptRoot: options.allowScripts ? scratch.deletingLastPathComponent().appending(path: "scripts") : nil)
            let packages = LocalPackages(
                tools: tools, runner: runner, scratch: scratch, configuration: options.configuration,
                minimumOS: raw.last?.settings[options.sdk.platform.deployment] ?? tools.version)
            targets = try packages.expand(raw)
        }
        guard targets.last?.isApp == true, Set(targets.map(\.name)).count == targets.count else {
            throw BuildError("Expected unique targets and one root application")
        }
        self.targets = targets
        var platforms = [options.sdk: tools]
        let ids = Dictionary(uniqueKeysWithValues: targets.enumerated().map { ($1.name, $0) })
        var items: [TargetSummary] = []
        var keys = [
            options.sdk.rawValue, options.configuration, String(options.jobs), tools.identity,
            tools.sdk.triple(tools.version),
            String(ProcessInfo.processInfo.physicalMemory), ProcessInfo.processInfo.operatingSystemVersionString,
        ]
        for (index, target) in targets.enumerated() {
            let sdk = SDK(rawValue: target.settings["PLATFORM_NAME"] ?? "") ?? options.sdk
            if platforms[sdk] == nil { platforms[sdk] = try Toolchain(sdk, bin: bin, runner: runner) }
            let files = target.sources.filter { $0.pathExtension == "swift" }
            // Generated inputs can be absent until the trusted pre-build phases run.
            let bytes = try files.reduce(0) { size, file in
                if !target.scripts.isEmpty, !FileManager.default.fileExists(atPath: file.path) { return size }
                return try size + (file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            }
            let kind =
                target.isResourceBundle
                ? "bundle"
                : target.isFramework
                    ? "framework"
                    : (target.settings["WRAPPER_EXTENSION"] == "appex"
                        ? "extension" : (target.isApp ? "app" : "library"))
            let deps = try target.dependencies.map { name in
                guard let id = ids[name] else { throw BuildError("Missing target dependency") }
                return id
            }
            items.append(
                TargetSummary(
                    id: index, sdk: sdk.rawValue, kind: kind, dependencies: deps, swiftFiles: files.count,
                    swiftBytes: bytes, resources: target.resources.count))
            // Source contents are deliberately excluded so normal code edits keep the profile.
            keys += try [
                platforms[sdk]!.identity, target.name, kind, String(bytes <= 128 * 1024), digest(target.settings),
                target.sdkLinkDigest(),
                digest(target.sources.map(\.path)), digest(target.resources.map(\.path)), digest(deps),
            ]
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

    func probe(_ preferred: String?) throws -> (Int, URL) {
        let other = Set(targets.dropLast().flatMap(\.sources).map { $0.resolvingSymlinksInPath().path })
        let files = targets.last!.sources.filter { $0.pathExtension == "swift" }
        let choices = try files.enumerated().compactMap { i, file -> (Int, URL)? in
            guard !other.contains(file.resolvingSymlinksInPath().path) else { return nil }
            let path = try relative(file)
            if let preferred, preferred != path { return nil }
            return (i, file)
        }
        guard let choice = choices.first else {
            throw BuildError("Select a Swift file belonging exclusively to the root target with --probe RELATIVE_PATH")
        }
        return choice
    }

    func validateCopy(_ copy: TuningGraph, inputID: String) throws {
        guard summary == copy.summary, targets.map(\.name) == copy.targets.map(\.name),
            try inputDigest() == inputID, try copy.inputDigest() == inputID
        else {
            throw TrialFailure.changedInputs
        }
        for (original, isolated) in zip(targets, copy.targets) {
            let inputs = original.sources + original.resources
            let copied = isolated.sources + isolated.resources
            func normalized(_ settings: [String: String], _ base: URL) -> [String: String] {
                settings.mapValues { $0.replacingOccurrences(of: base.path, with: "<ROOT>") }
            }
            guard try inputs.map(relative) == copied.map(copy.relative),
                normalized(original.settings, root) == normalized(isolated.settings, copy.root),
                original.frameworks == isolated.frameworks, original.sdkLibraries == isolated.sdkLibraries
            else { throw TrialFailure.changedInputs }
        }
    }

    func inputDigest() throws -> String {
        var inputs = Set(targets.flatMap { $0.sources + $0.resources })
        for target in targets {
            inputs.formUnion(target.headers.map(\.source))
            inputs.formUnion(target.binaryLinks.map(\.container))
            for key in [
                "INFOPLIST_FILE", "CODE_SIGN_ENTITLEMENTS", "SWIFT_OBJC_BRIDGING_HEADER",
                "MODULEMAP_FILE", "MODULEMAP_PRIVATE_FILE",
            ] {
                if let value = target.settings[key], !value.isEmpty {
                    inputs.insert(URL(fileURLWithPath: value, relativeTo: root).standardizedFileURL)
                }
            }
        }
        inputs.insert(projectFile)
        let paths = try inputs.map { (try relative($0), $0) }.sorted { $0.0 < $1.0 }
        return try fingerprint(paths.map(\.1), relativeTo: root)
    }

    func candidates(jobs: Int) -> [Schedule] {
        let count = summary.last?.swiftFiles ?? 0
        if count > 64 {
            return [.batch(max(1, min(4, jobs / 3))), .batch(min(128, max(2, jobs * 2 / 3)))]
        }
        let small = count <= 32 && (summary.last?.swiftBytes ?? 0) < 128 * 1024
        return small ? [.incremental, .batch(1)] : [.whole, .incremental]
    }
}
