import Darwin
import Foundation

/// A running driver cannot lower its -j when another target arrives. Account for
/// those jobs until it exits, and suspend new drivers when the budget is full.
final class ActiveSwiftCompilations: @unchecked Sendable {
    static let shared = ActiveSwiftCompilations()
    private let lock = NSLock()
    private var activeCount = 0
    private var reserved = 0
    private var pending: [(options: Options, maxJobs: Int, start: CheckedContinuation<Int, Never>)] = []

    func begin(options: Options, maxJobs: Int) async -> Int {
        await withCheckedContinuation { start in
            lock.withLock {
                activeCount += 1
                pending.append((options, maxJobs, start))
                admitPending()
            }
        }
    }

    func finish(jobs: Int) {
        lock.withLock {
            activeCount -= 1
            reserved -= jobs
            admitPending()
        }
    }

    // Called with the lock held. Include queued targets in the next split.
    private func admitPending() {
        while let (options, maxJobs, start) = pending.first {
            let available = options.liveJobs - reserved
            guard available > 0 else { return }
            let share = options.driverJobs(activeSwiftTargets: activeCount)
            let jobs = min(available, share, maxJobs)
            reserved += jobs
            pending.removeFirst()
            start.resume(returning: jobs)
        }
    }
}

struct Artifact {
    let binary: URL
    let module: URL?
    let signature: String
    let moduleKey: String?
    let frameworks: [String]
    var sdkLibraries: [String] = []
    let usesCxx: Bool
    var headers: URL?
    var binaryLinks: [BinarySlice] = []
    var linkage = Linkage()
    var packageBundle: URL?
    var forceLoad = false
}

struct Compiler {
    // OTHER_LDFLAGS is a Clang command line. Swift accepts -Xlinker itself,
    // but -Wl, lists and instrumentation options belong to the Clang driver.
    static func linkerFlags(_ flags: [String], swift: Bool) -> (arguments: [String], selfContained: Bool) {
        var arguments = [String]()
        var selfContained = true
        var tokens = flags.makeIterator()
        while let flag = tokens.next() {
            if flag == "-Xlinker" || flag == "-Xclang-linker" {
                arguments.append(flag)
                guard let value = tokens.next() else { return (arguments, false) }
                arguments.append(value)
                if flag != "-Xlinker" || !["-interposable", "-ObjC"].contains(value) { selfContained = false }
            } else if flag == "-ObjC" {
                if swift { arguments.append("-Xlinker") }
                arguments.append(flag)
            } else if flag.hasPrefix("-Wl,") {
                // Preserve comma lists as a single Clang argument, including paths with spaces.
                if swift { arguments.append("-Xclang-linker") }
                arguments.append(flag)
                if flag != "-Wl,-export_dynamic" { selfContained = false }
            } else if flag == "-fprofile-instr-generate" {
                if swift { arguments.append("-Xclang-linker") }
                arguments.append(flag)
            } else {
                arguments.append(flag)
                selfContained = false
            }
        }
        return (arguments, selfContained)
    }

    // Keep the original link flags. A recorded SDK link is reusable only
    // while no earlier candidate in ld's search has appeared.
    static func linkedSDKStub(_ link: SDKLink, _ data: Data, output: URL, sdk: String) -> Bool {
        let root = URL(fileURLWithPath: sdk).resolvingSymlinksInPath()
        let directory: String
        let stub: String
        let matches: (String) -> Bool
        switch link {
        case .library("c++"):
            directory = "/usr/lib/"
            stub = sdk + directory + "libc++.tbd"
            matches = { $0.split(separator: "/").last?.hasPrefix("libc++.") == true }
        case .library: return false
        case .framework(let name):
            guard name.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil else { return false }
            let bundle = name + ".framework"
            directory = "/System/Library/Frameworks/" + bundle + "/"
            stub = sdk + directory + name + ".tbd"
            matches = { path in
                path.split(separator: "/").contains { $0.caseInsensitiveCompare(bundle) == .orderedSame }
            }
        }
        let real = URL(fileURLWithPath: stub).resolvingSymlinksInPath()
        guard real.path.hasPrefix(root.path + directory),
            (try? real.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
            let inputs = linkerInputs(
                data, output: output,
                allowMissing: { path in
                    guard matches(path) else { return true }
                    var info = stat()
                    return lstat(path, &info) == -1 && errno == ENOENT
                })
        else { return false }
        return inputs.filter(matches) == [stub]
    }

    static func selfContainedBridge(_ text: String) -> Bool {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("//") }
        if lines.isEmpty || lines == ["#import <Foundation/Foundation.h>"] { return true }
        guard lines.count == 3, lines[0].hasPrefix("#ifndef ") else { return false }
        let name = lines[0].dropFirst("#ifndef ".count)
        guard name.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil, lines[1] == "#define " + name else { return false }
        return lines[2] == "#endif" || lines[2] == "#endif /* \(name) */"
    }

    // A package identity affects access control and is covered by the settings
    // digest. Like a conditional define, it introduces no new files to track.
    static func selfContainedSwiftFlags(_ flags: [String]) -> Bool {
        var tokens = flags.makeIterator()
        var hasPackage = false
        while let flag = tokens.next() {
            let name: String?
            if flag == "-package-name", !hasPackage {
                hasPackage = true
                name = tokens.next()
            } else if flag.hasPrefix("-D") {
                name = flag == "-D" ? tokens.next() : String(flag.dropFirst(2))
            } else {
                return false
            }
            guard let name, name.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil else { return false }
        }
        return true
    }

    var target: BuildTarget
    let settings: [String: String]
    let options: Options
    let tools: Toolchain
    let runner: Runner
    let work: URL
    let triple: String
    var libraries: [Artifact]
    var importOnlyLibraries = [Artifact]()
    var moduleLibraries: [Artifact] { libraries + importOnlyLibraries }
    var importedFrameworks: [URL] = []
    // Product to runtime image. A changed dylib can affect macro expansions even with an identical executable.
    var runtimeLibraries = [URL: URL]()
    var linkedStaticFrameworks = [BuildTarget]()
    var frameworkSignatures = [URL: FrameworkSignature]()
    var driverTemplates: DriverTemplates?
    var workspaceSchedule: Schedule?
    var inheritedBinaries: [BinarySlice] = []
    var plugins = [String: URL]()
    var scriptProducts = Set<URL>()
    var packageImages: [(loaders: Set<String>, name: String, modules: Set<String>)] = []
    var pluginLibraries = Set<URL>()
    var pluginSupport: URL?

    private var schedule: Schedule {
        workspaceSchedule ?? options.schedule.forTarget(target.name, selected: options.scheduledTarget)
    }

    func list(_ key: String) throws -> [String] {
        try words(settings[key] ?? "")
    }

    private func searchPaths(_ key: String, _ flag: String) throws -> [String] {
        try list(key).flatMap { path -> [String] in
            guard !path.contains("**") else {
                throw BuildError("Recursive \(key) is unsupported", result: .unsupported)
            }
            return [flag, path]
        }
    }

    private var optimization: String {
        settings["SWIFT_OPTIMIZATION_LEVEL"] ?? (options.configuration == "Debug" ? "-Onone" : "-O")
    }

    var distributesModule: Bool { target.isFramework && settings["BUILD_LIBRARY_FOR_DISTRIBUTION"] == "YES" }

    private func swiftFlags(maps: ModuleMaps, extra: [String]) throws -> [String] {
        let version = settings["SWIFT_VERSION"] ?? "5"
        let language = version.hasSuffix(".0") ? String(version.dropLast(2)) : version
        var args = ["-swift-version", language, optimization, "-enable-bare-slash-regex"]
        if distributesModule { args.append("-enable-library-evolution") }
        if settings["GCC_GENERATE_DEBUGGING_SYMBOLS"] != "NO" {
            // Keep DWARF in persistent objects. Passing -g to the driver would also run dsymutil.
            args += ["-Xfrontend", "-g"]
        }
        if let package = settings["SWIFT_PACKAGE_NAME"], !package.isEmpty { args += ["-package-name", package] }
        if settings["ENABLE_TESTABILITY"] == "YES" { args.append("-enable-testing") }
        if settings["SWIFT_TREAT_WARNINGS_AS_ERRORS"] == "YES" { args.append("-warnings-as-errors") }
        if settings["SWIFT_DEFAULT_ACTOR_ISOLATION"] == "MainActor" { args += ["-default-isolation", "MainActor"] }
        if let checking = settings["SWIFT_STRICT_CONCURRENCY"] { args.append("-strict-concurrency=\(checking)") }
        let approachable = settings["SWIFT_APPROACHABLE_CONCURRENCY"] == "YES"
        let features = [
            ("DISABLE_OUTWARD_ACTOR_ISOLATION", "DisableOutwardActorInference", approachable && language == "5"),
            ("INFER_SENDABLE_FROM_CAPTURES", "InferSendableFromCaptures", approachable && language == "5"),
            (
                "GLOBAL_ACTOR_ISOLATED_TYPES_USABILITY", "GlobalActorIsolatedTypesUsability",
                approachable && language == "5"
            ),
            ("INFER_ISOLATED_CONFORMANCES", "InferIsolatedConformances", approachable),
            ("NONISOLATED_NONSENDING_BY_DEFAULT", "NonisolatedNonsendingByDefault", approachable),
            ("MEMBER_IMPORT_VISIBILITY", "MemberImportVisibility", false),
        ]
        for (key, feature, defaultEnabled) in features {
            let enabled = settings["SWIFT_UPCOMING_FEATURE_" + key].map { $0 == "YES" } ?? defaultEnabled
            if enabled { args += ["-enable-upcoming-feature", feature] }
        }
        for flag in try list("SWIFT_ACTIVE_COMPILATION_CONDITIONS") { args += ["-D", flag] }
        if let header = settings["SWIFT_OBJC_BRIDGING_HEADER"], !header.isEmpty {
            args += ["-import-objc-header", header]
        }
        for flag in try clangIncludes() { args += ["-Xcc", flag] }
        args += try searchPaths("SWIFT_INCLUDE_PATHS", "-I")
        args += maps.arguments(extra, swift: true) + pluginFlags()
        return args
    }

    func clangIncludes() throws -> [String] {
        var result = try searchPaths("HEADER_SEARCH_PATHS", "-I")
        result += try list("GCC_PREPROCESSOR_DEFINITIONS").map { "-D" + $0 }
        return try result + headerFlags()
    }

    func compile(generated: [URL]) async throws -> Artifact {
        // The build tool is a prebuild check. It must also run on a code
        // cache hit and before the product can be published.
        try target.swiftLint?.run(in: work, runner: runner, consent: options.scriptConsent)
        let sources = target.sources.filter { $0.pathExtension != "intentdefinition" } + generated
        if settings["XBB_WATCH_CONTAINER"] == "YES" {
            guard tools.sdk == .watchsimulator, sources.isEmpty, !target.embeddedProducts.isEmpty else {
                throw BuildError("Expected a WatchKit container with an extension and no code", result: .unsupported)
            }
            let stub = URL(fileURLWithPath: tools.root).appending(path: "Library/Application Support/WatchKit/WK")
                .resolvingSymlinksInPath()
            return try Artifact(
                binary: stub, module: nil, signature: fingerprint([stub]), moduleKey: nil,
                frameworks: [], usesCxx: false)
        }
        let swift = sources.filter { $0.pathExtension == "swift" }
        guard !sources.isEmpty else { throw BuildError("No sources for \(target.name)", result: .project) }
        let other = try sources.filter { $0.pathExtension != "swift" } + versionSources()
        guard Set(swift.map(\.lastPathComponent)).count == swift.count else {
            throw BuildError("Duplicate Swift filename in \(target.name)", result: .project)
        }
        let product = settings["PRODUCT_NAME"] ?? target.name
        let name = try component(
            settings["PRODUCT_MODULE_NAME"]
                ?? product.replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_"))
        let dir = work.appendingPathComponent("objects")
        let archive = target.emitsArchive
        let binary = dir.appendingPathComponent(archive ? "lib\(name).a" : "executable")
        let module = swift.isEmpty ? nil : dir.appendingPathComponent("\(name).swiftmodule")
        func isCxx(_ file: URL) -> Bool { ["mm", "cpp", "cc", "cxx"].contains(file.pathExtension) }
        let usesCxx =
            other.contains(where: isCxx) || libraries.contains(where: \.usesCxx)
            || linkedStaticFrameworks.contains { $0.sources.contains(where: isCxx) }
        let state = work.appendingPathComponent("compile.json")
        let shape = work.appendingPathComponent("plan")
        let headerKey = try prepareHeaders()
        func sourceKeys() throws -> [String] {
            let project =
                target.packageManifest == nil ? (options.project.deletingLastPathComponent(), target.sources) : nil
            return try (swift + other).map { try fingerprint([$0], project: project) }
        }
        let inputs = try sourceKeys()
        let previous = Record.read(state)
        // Header search, plugins and external linker inputs can introduce undeclared dependencies.
        let external = ["HEADER_SEARCH_PATHS", "SWIFT_INCLUDE_PATHS", "LIBRARY_SEARCH_PATHS"]
        let usesSwiftDriver =
            !swift.isEmpty || libraries.contains { $0.module != nil }
            || linkedStaticFrameworks.contains { $0.sources.contains { $0.pathExtension == "swift" } }
        var flags = archive ? [] : try list("OTHER_LDFLAGS")
        // swiftc supplies its own runtime directory. Only this exact standalone Tuist default is redundant.
        if flags == ["-L$(DT_TOOLCHAIN_DIR)/usr/lib/swift/\(tools.sdk.rawValue)"] {
            flags = []
        }
        let linker = Self.linkerFlags(flags, swift: usesSwiftDriver)
        let binaries = binaryImports
        let modules = try BinaryModules(binaries)
        let frameworkLinks = binaryLinks.filter(\.framework).map(\.library)
        let allFrameworks = importedFrameworks + binaries.filter(\.framework).map(\.library)
        let search = try unmanagedFrameworkPaths()
        var frameworkPaths = try Self.frameworkSearchPaths(allFrameworks, in: work) + search
        // Xcode loads its source editor extensions with its own XcodeKit.
        // Neither this framework nor the entry archive belongs in the app.
        var extensionFlags: [String] = []
        var extensionInputs: [URL] = []
        if target.isXcodeExtension {
            let inputs = try Toolchain.xcodeExtensionInputs(bin: tools.bin)
            frameworkPaths += ["-F", inputs.framework.deletingLastPathComponent().path]
            extensionFlags = ["-L", inputs.archive.deletingLastPathComponent().path, "-lXcodeExtension"]
            extensionInputs = [inputs.framework, inputs.archive]
        }
        let extraSwift = try swift.isEmpty ? [] : swiftImportFlags()
        func importPlan() throws -> (key: String?, maps: ModuleMaps) {
            try clangImports(
                frameworks: frameworkPaths, swiftFlags: swift.isEmpty ? nil : extraSwift, clang: other,
                binaries: modules)
        }
        let (bridgeKey, maps) = try importPlan()
        let sdkCxx =
            flags == ["-lc++"] && tools.sdk == .iphonesimulator && options.configuration == "Debug"
            && target.reportKind == "app" && !swift.isEmpty && !target.isXcodeExtension
            && Self.selfContainedSwiftFlags(extraSwift) && plugins.isEmpty
            && Toolchain.searchEnvironment.allSatisfy { (ProcessInfo.processInfo.environment[$0] ?? "").isEmpty }
        let cacheable =
            (linker.selfContained || sdkCxx) && bridgeKey != nil && search.isEmpty
            && !external.contains { !(settings[$0] ?? "").isEmpty }
        let whole = try wholeModule(swift)
        // A standalone Swift archive can be checked on a no-change build,
        // but it must never make incremental compilation or relinking eligible.
        func swiftArchive() -> SwiftArchive? {
            guard !cacheable, !whole, !archive, !swift.isEmpty, other.isEmpty, bridgeKey == "", search.isEmpty,
                options.configuration == "Debug", options.command == .build, target.reportKind == "app",
                settings["XBB_INTENTS"] == "YES", plugins.isEmpty, !target.isXcodeExtension, target.headers.isEmpty,
                allFrameworks.isEmpty, binaries.isEmpty, Self.selfContainedSwiftFlags(extraSwift),
                moduleLibraries.allSatisfy({ $0.module != nil && $0.headers == nil })
            else { return nil }
            return try? SwiftArchive(settings: settings, flags: flags, sdkRoot: tools.root)
        }
        let library = swiftArchive()
        let trackModule =
            !whole && cacheable && optimization == "-Onone" && (options.mode == .auto || options.mode == .balanced)
            && target.reportKind == "app" && swift.count > 64 && other.isEmpty && moduleLibraries.isEmpty
            && allFrameworks.isEmpty && binaries.isEmpty && plugins.isEmpty && target.headers.isEmpty
            && Self.selfContainedSwiftFlags(extraSwift)
        let batchCount: Int? =
            switch schedule {
            case _ where whole: nil
            case .targetBatch(_, let count), .batch(let count), .balanced(let count): min(count, options.planJobs)
            case _ where options.mode == .balanced: min(5, options.planJobs)
            case _ where settings["XBB_INTENTS"] == "YES":
                settings["WRAPPER_EXTENSION"] == "appex" ? 1 : min(5, options.planJobs)
            default: nil
            }
        let balance: Bool =
            switch schedule {
            case _ where (batchCount ?? 0) < 2: false
            case .balanced: true
            case .baseline, .parallelTargets: options.mode == .balanced || (trackModule && batchCount != nil)
            default: false
            }
        var seed = balance ? previous?.batchSeed.flatMap { (1...128).contains($0) ? $0 : nil } : nil
        func trace(_ reason: String, _ rewritten: [Int] = []) {
            guard let trace = runner.trace, let id = runner.traceID ?? trace.id(for: target.name) else { return }
            trace.record(
                CompileEvent(
                    target: id, mode: swift.isEmpty ? "clang" : (whole ? "whole" : "incremental"),
                    batches: batchCount, batchSeed: seed, reason: reason, inputs: swift.count,
                    rewrittenObjects: rewritten))
        }
        // Swift compiles against modules and headers. Archive contents are
        // consumed by the final link, including through transitive imports.
        let imports = moduleLibraries.compactMap(\.moduleKey)
        // cacheable requires a verified dependency scan for any bridging header.
        let separateLink = !swift.isEmpty && cacheable && imports.count == moduleLibraries.count
        let dependencies = dir.appending(path: "dependencies.dat")
        func artifact(_ signature: String) throws -> Artifact {
            if !packageImages.isEmpty {
                // Unknown linker formats must fail closed, including on reuse.
                let loaded = (try? Data(contentsOf: dependencies)).flatMap { Self.loadedFrameworks($0, output: binary) }
                try LocalPackages.requireSingleCopies(
                    packageImages.compactMap { image in
                        if !image.loaders.isEmpty, let loaded, image.loaders.isDisjoint(with: loaded) { return nil }
                        return (image.name, image.modules)
                    })
            }
            let headers = try moduleHeaders()
            var moduleKey: String?
            if !target.isApp && cacheable {
                if let module, separateLink {
                    moduleKey = try fingerprint([module])
                } else if module == nil, let headers,
                    ModuleMaps.name(in: headers.appending(path: "module.modulemap")) != nil
                {
                    // A Clang-only library publishes its interface through the staged headers and module maps.
                    moduleKey = headerKey
                }
            }
            var output = try headerKey.isEmpty ? signature : digest([signature, headerKey])
            if let library { output = try digest([output, library.key]) }
            return Artifact(
                binary: binary, module: module, signature: output, moduleKey: moduleKey,
                frameworks: target.frameworkNames, sdkLibraries: target.sdkLibraries, usesCxx: usesCxx,
                headers: headers, binaryLinks: binaryLinks, linkage: target.linkage)
        }
        var link = frameworkPaths + extensionFlags
        if !archive {
            if target.isHostTool {
                if usesToolchainSyntax {
                    link += ["-L", syntaxHost.path, "-Xlinker", "-rpath", "-Xlinker", syntaxHost.path]
                }
                for path in hostRunpaths { link += ["-Xlinker", "-rpath", "-Xlinker", path] }
                if let pluginSupport { link.append(pluginSupport.path) }
            }
            let linkTargets = [target] + linkedStaticFrameworks
            var linkage = target.linkage
            for dependency in linkedStaticFrameworks { linkage.merge(dependency.linkage) }
            for library in libraries { linkage.merge(library.linkage) }
            for library in libraries.reversed() {
                let path = library.binary.path
                let shared = target.sharedPackages.contains { path.hasSuffix("/lib\($0).a") }
                link += (shared || library.forceLoad) ? ["-Xlinker", "-force_load", "-Xlinker", path] : [path]
            }
            link += binaryLinks.filter { !$0.framework }.flatMap { linkage.file($0.binary) }
            let local = frameworkLinks.map { $0.deletingPathExtension().lastPathComponent }
            let frameworks = Set(linkTargets.flatMap(\.frameworkNames) + libraries.flatMap(\.frameworks) + local)
            link += frameworks.sorted().flatMap(linkage.framework)
            var sdkLibraries = Set(linkTargets.flatMap(\.sdkLibraries) + libraries.flatMap(\.sdkLibraries))
            if usesCxx {
                sdkLibraries.insert("c++")
                linkage.record("-lc++", weak: false)
            }
            link += sdkLibraries.sorted().flatMap(linkage.library)
            link += try searchPaths("LIBRARY_SEARCH_PATHS", "-L")
            link += linker.arguments
            if target.isFramework {
                if swift.isEmpty { link.append(usesSwiftDriver ? "-emit-library" : "-dynamiclib") }
                link += frameworkLinkFlags
            }
            for path in try list("LD_RUNPATH_SEARCH_PATHS") { link += ["-Xlinker", "-rpath", "-Xlinker", path] }
        }
        // Swift consumers import the serialized module, including inlinable bodies.
        // A change confined to the dynamic image only invalidates the link.
        let builtFrameworks = try importedFrameworks.map { url in
            guard let value = frameworkSignatures[url] else {
                throw BuildError("Missing workspace framework \(url.path)")
            }
            return value
        }
        // BinaryModules already covers headers and module maps. A versioned
        // framework's unselected versions and symlinks are not link inputs.
        let otherInputs = separateLink ? [] : binaries.map(\.binary)
        let interface = try digest([
            headerKey, modules.key, fingerprint(moduleLibraries.compactMap(\.headers) + otherInputs),
            digest(builtFrameworks.map(\.module)), separateLink ? "" : digest(builtFrameworks.map(\.link)),
        ])
        let driverFlags = ["-sdk", tools.root, "-target", triple, "-module-name", name]
        func compilationFlags() throws -> [String] {
            var args = try driverFlags + swiftFlags(maps: maps, extra: extraSwift)
            if bridgeKey != "" || !importedFrameworks.isEmpty || !target.headers.isEmpty || !binaries.isEmpty {
                args += ["-Xcc", "-fmodules-validate-input-files-content"]
            }
            if let root = try moduleHeaders(), target.isFramework,
                FileManager.default.fileExists(atPath: root.appending(path: "Modules/module.modulemap").path)
            {
                args.append("-import-underlying-module")
            }
            for library in moduleLibraries {
                if let imported = library.module { args += ["-I", imported.deletingLastPathComponent().path] }
            }
            if usesToolchainSyntax {
                if let pluginSupport { args += ["-I", pluginSupport.deletingLastPathComponent().path] }
                args += ["-I", syntaxHost.path]
            }
            if !target.isApp || target.isFramework || !swift.contains(where: { $0.lastPathComponent == "main.swift" }) {
                args.append("-parse-as-library")
            }
            if target.isFramework, settings["APPLICATION_EXTENSION_API_ONLY"] == "YES" {
                args.append("-application-extension")
            }
            return args
        }
        let pluginInputs =
            pluginLibraries.union(plugins.values).sorted { $0.path < $1.path }
            + [pluginSupport].compactMap { $0 }
        func pluginFingerprint() throws -> String {
            try fingerprint(pluginInputs) + (extensionInputs.isEmpty ? "" : fingerprint(extensionInputs, links: true))
        }
        let pluginKey = try pluginFingerprint()
        var clangSearch = frameworkPaths
        if !swift.isEmpty, other.contains(where: { ["m", "mm"].contains($0.pathExtension) }) {
            let key = try digest([
                interface, bridgeKey ?? "", digest(Array(inputs.prefix(swift.count))),
                digest(moduleLibraries.map(\.signature)), pluginKey, digest(pluginFlags()),
            ])
            clangSearch += try prepareSwiftHeader(
                name: name, sources: swift, flags: compilationFlags() + frameworkPaths,
                key: cacheable ? key : nil)
        }
        let clangObjects = try await compileClang(other, frameworks: clangSearch, interface: interface, maps: maps)
        let canRelink =
            separateLink && !archive
            && (!libraries.isEmpty || !importedFrameworks.isEmpty || !clangObjects.isEmpty || !binaries.isEmpty)
        let indirectFrameworks =
            canRelink
            ? Set(importedFrameworks).subtracting(target.linkedFrameworks).subtracting(runtimeLibraries.keys) : []
        let linksIntents = !archive && !swift.isEmpty && settings["XBB_INTENTS"] == "YES"
        if linksIntents || !indirectFrameworks.isEmpty || !packageImages.isEmpty || sdkCxx {
            link += ["-Xlinker", "-dependency_info", "-Xlinker", dependencies.path]
        }
        let linkInputs =
            try canRelink ? fingerprint(libraries.map(\.binary) + clangObjects + binaries.map(\.binary)) : ""
        // Read the last successful link before deciding on reuse, then record
        // the new link's actual inputs. Source edits can change autolinking.
        func linkKey() throws -> String? {
            guard canRelink else { return nil }
            var signatures = builtFrameworks.map(\.link)
            if !indirectFrameworks.isEmpty, let data = try? Data(contentsOf: dependencies),
                let loaded = Self.loadedFrameworks(data, output: binary)
            {
                signatures = zip(importedFrameworks, signatures).compactMap { url, signature in
                    indirectFrameworks.contains(url) && !loaded.contains(url.lastPathComponent.lowercased())
                        ? nil : signature
                }
            }
            return try digest([digest(link), digest(signatures), linkInputs])
        }
        let plan = try digest([
            pluginKey, digest(pluginFlags()),
            tools.identity, triple, bridgeKey ?? "", digest(settings), digest(sources.map(\.path)),
            String(options.planJobs),
            String(batchCount ?? 0), String(balance),
            target.sdkLinkDigest(), interface, canRelink ? "" : fingerprint(clangObjects),
            digest(separateLink ? imports : moduleLibraries.map(\.signature)),
            canRelink ? "" : digest(link),
            String(whole), String(!archive), String(trackModule),
        ])
        let compilePlan = try library.map { try digest([plan, $0.key]) } ?? plan
        let key = try digest([compilePlan] + inputs.prefix(canRelink ? swift.count : inputs.count))
        let paths = [dir]
        // With a single explicit SDK framework, reuse only a complete, unchanged
        // whole-module result. Keep the driver graph and relinking disabled.
        let sdkFramework =
            flags.count == 2 && flags[0] == "-framework" && linksIntents && whole && other.isEmpty
            && options.command == .build && options.configuration == "Debug" && tools.sdk == .iphonesimulator
            && (target.reportKind == "app" || target.reportKind == "extension") && !target.isXcodeExtension
            && bridgeKey == "" && frameworkPaths.isEmpty && binaries.isEmpty && binaryLinks.isEmpty
            && linkedStaticFrameworks.isEmpty && plugins.isEmpty && target.headers.isEmpty
            && moduleLibraries.allSatisfy({ $0.module != nil && $0.headers == nil })
            && Self.selfContainedSwiftFlags(extraSwift) && !external.contains { !(settings[$0] ?? "").isEmpty }
            && Toolchain.searchEnvironment.allSatisfy { (ProcessInfo.processInfo.environment[$0] ?? "").isEmpty }
        func verifiedSDKLink() -> Bool {
            guard sdkCxx || sdkFramework else { return true }
            guard let data = try? Data(contentsOf: dependencies) else { return false }
            let link: SDKLink = sdkCxx ? .library("c++") : .framework(flags[1])
            return Self.linkedSDKStub(link, data, output: binary, sdk: tools.root)
        }
        let healthy =
            (cacheable || library != nil || sdkFramework) && previous != nil
            && (try? fingerprint(paths)) == previous?.output && verifiedSDKLink()
        let sameCompilation = healthy && previous?.input == key
        if sameCompilation, let previous, previous.linkKey == (try linkKey()) {
            if let library, library != swiftArchive() {
                throw BuildError("Swift archive changed during reuse. Retry the build.")
            }
            trace("unchanged")
            print("[reuse code] \(target.name)")
            return try artifact(previous.output)
        }

        // A failed or interrupted driver invocation may have changed some objects.
        // Reuse the driver's graph only after a completed build with the same plan.
        let reuseGraph = cacheable && healthy && (try? String(contentsOf: shape, encoding: .utf8)) == plan
        let relink = sameCompilation && reuseGraph && canRelink
        let reason: String
        if !cacheable {
            reason = "external-inputs"
        } else if previous == nil {
            reason = "fresh"
        } else if !healthy {
            reason = "invalid-output"
        } else {
            reason = reuseGraph ? "source-edit" : "plan-change"
        }
        if !reuseGraph { try resetDirectory(dir) }
        let receipts = work.appending(path: "archive-inputs")
        if library != nil { try resetDirectory(receipts) }
        defer { if library != nil { try? FileManager.default.removeItem(at: receipts) } }
        func objectStamps() -> [Date?] {
            guard runner.trace != nil, !whole else { return [] }
            return swift.indices.map { index in
                let url = dir.appendingPathComponent("swift-\(index).o")
                return try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }
        }
        let before = objectStamps()
        if FileManager.default.fileExists(atPath: shape.path) { try FileManager.default.removeItem(at: shape) }
        if reuseGraph, !indirectFrameworks.isEmpty || !packageImages.isEmpty || sdkCxx,
            FileManager.default.fileExists(atPath: dependencies.path)
        {
            try FileManager.default.removeItem(at: dependencies)
        }
        let objects = try driverInputs(
            clangObjects, list: dir.appending(path: "clang-objects.rsp"), archive: swift.isEmpty && archive)
        // Use the same Swift runtime, AST and SDK settings for initial and subsequent links.
        var imageFlags =
            module.map {
                [
                    target.isFramework ? "-emit-library" : "-emit-executable",
                    "-Xlinker", "-add_ast_path", "-Xlinker", $0.path,
                    "-Xclang-linker", "-isysroot", "-Xclang-linker", tools.root,
                ]
            } ?? []
        if module != nil, !archive {
            if settings["WRAPPER_EXTENSION"] == "appex" {
                let watch = settings["XBB_WATCH_EXTENSION"] == "YES"
                imageFlags += [
                    "-application-extension", "-Xlinker", "-e", "-Xlinker",
                    target.isXcodeExtension ? "_XCExtensionMain" : (watch ? "_WKExtensionMain" : "_NSExtensionMain"),
                ]
                if watch { imageFlags += ["-framework", "WatchKit"] }
            }
            if linksIntents { imageFlags += try metadataLinkFlags(dir: dir) }
        }
        if relink {
            let names = whole ? ["module.o"] : swift.indices.map { "swift-\($0).o" }
            let files = names.map { dir.appendingPathComponent($0) }
            let inputs = try driverInputs(files, list: dir.appendingPathComponent("objects.rsp"))
            let args = driverFlags + [optimization] + imageFlags + ["-o", binary.path] + inputs + objects + link
            print("[relink] \(target.name)")
            try runner.run(tools.bin.appendingPathComponent("swiftc").path, args)
        } else if let module {
            print("[swift \(whole ? "whole" : "incremental")] \(target.name) (\(swift.count) files)")
            let flags = try compilationFlags()
            let partials = dir.appending(path: "partials")
            let driverModule = trackModule ? partials.appending(path: module.lastPathComponent) : module
            var args = flags + ["-emit-module", "-emit-module-path", driverModule.path]
            if distributesModule {
                let base = driverModule.deletingPathExtension().path
                args += [
                    "-emit-module-interface-path", base + ".swiftinterface",
                    "-emit-private-module-interface-path", base + ".private.swiftinterface",
                ]
            }
            if let header = try swiftHeader(in: dir) {
                args += ["-emit-objc-header", "-emit-objc-header-path", header.path]
            }
            args += archive ? ["-emit-library", "-static"] : imageFlags
            var outputs = [String: [String: String]]()
            if whole {
                args += ["-whole-module-optimization", "-no-emit-module-separately-wmo"]
                outputs[""] = ["object": dir.appendingPathComponent("module.o").path]
            } else {
                args += ["-incremental", "-enable-batch-mode", "-enable-incremental-file-hashing"]
                if let batchCount {
                    args += ["-driver-batch-count", String(batchCount)]
                    // Keep the seed for the lifetime of this incremental graph.
                    // A literal edit must not change the scheduling flags.
                    if balance && !reuseGraph {
                        let sizes = try swift.map { try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 }
                        seed = BatchLayout.seed(sizes: sizes, count: batchCount)
                    }
                    if let seed { args += ["-driver-batch-seed", String(seed)] }
                }
                if options.verbose { args.append("-driver-show-incremental") }
                outputs[""] = ["swift-dependencies": dir.appendingPathComponent("master.swiftdeps").path]
                for (index, file) in swift.enumerated() {
                    let base = dir.appendingPathComponent("swift-\(index)")
                    outputs[file.path] = ["object": base.path + ".o", "swift-dependencies": base.path + ".swiftdeps"]
                    // A content change with a restored timestamp can fool mtime-based schedulers.
                    if reuseGraph, previous?.sourceKeys[safe: index] != inputs[index] {
                        let object = base.appendingPathExtension("o")
                        if FileManager.default.fileExists(atPath: object.path) {
                            try FileManager.default.removeItem(at: object)
                        }
                    }
                }
            }
            if settings["XBB_INTENTS"] == "YES" {
                args += try metadataFlags(dir: dir, sources: swift, outputs: &outputs, whole: whole)
            }
            if library != nil {
                args.append("-emit-dependencies")
                outputs["", default: [:]]["emit-module-dependencies"] = receipts.appending(path: "module.d").path
                for (i, file) in swift.enumerated() {
                    outputs[file.path, default: [:]]["dependencies"] = receipts.appending(path: "swift-\(i).d").path
                }
            }
            let job = trackModule ? AppModuleJob(module: module, sources: swift, directory: partials) : nil
            if let job {
                try job.prepare(outputs: &outputs)
                args.append("-no-emit-module-separately")
            }
            let map = dir.appendingPathComponent("outputs.json")
            try JSONEncoder().encode(outputs).write(to: map, options: .atomic)
            args += ["-output-file-map", map.path, "-o", binary.path]
            let sourceArgs = try driverInputs(swift, list: dir.appendingPathComponent("sources.rsp"))
            args += sourceArgs
            args += objects + link
            let active = ActiveSwiftCompilations.shared
            let maxJobs = whole ? 1 : max(1, min(swift.count, batchCount ?? swift.count))
            let jobs = await active.begin(options: options, maxJobs: maxJobs)
            defer { active.finish(jobs: jobs) }
            try Task.checkCancellation()
            if !whole { args.insert("-j\(jobs)", at: 0) }
            if let job {
                try await job.run(
                    driver: tools.bin.appending(path: "swiftc").path, runner: runner, compile: args,
                    emit: flags + sourceArgs, reuse: reuseGraph)
            } else if whole && cacheable && !archive && !distributesModule && swift.count <= 128
                && !args.contains(where: { $0.hasPrefix("@/") })
            {
                try runWholeApp(args, sources: swift, binary: binary, module: module)
            } else if archive && plugins.isEmpty && bridgeKey != nil {
                // The driver drops -Xlinker flags for libtool. Suppress member dates only for
                // this invocation, after clangImports has recognized the extra Swift flags.
                _ = try runner.execute(
                    tools.bin.appendingPathComponent("swiftc").path, args, capture: false,
                    environment: ["ZERO_AR_DATE": "1"])
            } else {
                try runner.run(tools.bin.appendingPathComponent("swiftc").path, args)
            }
        } else if !archive {
            let driver = usesSwiftDriver ? "swiftc" : "clang"
            let sdkFlag = driver == "clang" ? "-isysroot" : "-sdk"
            let args = [sdkFlag, tools.root, "-target", triple, "-o", binary.path] + objects + link
            try runner.run(tools.bin.appendingPathComponent(driver).path, args)
        } else {
            try runner.run(
                tools.bin.appendingPathComponent("libtool").path, ["-static", "-D", "-o", binary.path] + objects)
        }
        if relink {
            trace("relink")
        } else if runner.trace != nil {
            let after = objectStamps()
            trace(reason, whole ? Array(swift.indices) : before.indices.filter { before[$0] != after[$0] })
        }
        let signature = try fingerprint(paths)
        guard try sourceKeys() == inputs,
            try importPlan().key == bridgeKey, try pluginFingerprint() == pluginKey,
            try BinaryModules(binaries).key == modules.key
        else {
            throw BuildError("Sources changed during compilation. Retry the build.")
        }
        if let library, let module {
            let safe = try? library.verified(
                sources: swift, libraries: moduleLibraries, tools: tools, module: module, executable: binary,
                receipts: receipts)
            guard library == swiftArchive() else {
                throw BuildError("Swift archive changed during compilation. Retry the build.")
            }
            if safe != true {
                try? FileManager.default.removeItem(at: state)
                return try artifact(signature)
            }
        }
        try Record(input: key, output: signature, sourceKeys: inputs, batchSeed: seed, linkKey: linkKey()).write(
            to: state)
        try Data(plan.utf8).write(to: shape, options: .atomic)
        return try artifact(signature)
    }

    func driverInputs(_ files: [URL], list: URL, archive: Bool = false) throws -> [String] {
        let paths = files.map(\.path)
        guard paths.reduce(0, { $0 + $1.utf8.count }) > 96 * 1024 else { return paths }
        if archive {
            guard paths.allSatisfy({ !$0.contains(where: \.isNewline) }) else {
                throw BuildError("Invalid newline in archive input")
            }
            try Data((paths.joined(separator: "\n") + "\n").utf8).write(to: list, options: .atomic)
            return ["-filelist", list.path]
        }
        let contents = paths.map {
            "\"" + $0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }.joined(separator: "\n")
        try Data(contents.utf8).write(to: list, options: .atomic)
        return ["@" + list.path]
    }

    private func wholeModule(_ swift: [URL]) throws -> Bool {
        switch schedule {
        case .targetBatch, .incremental: return false
        case .whole: return true
        case .batch where settings["WRAPPER_EXTENSION"] != "appex": return false
        default: break
        }
        switch options.mode {
        case .whole: return true
        case .incremental: return false
        case .auto, .balanced:
            // A single source has no per-file work to preserve. At -Onone emit
            // its object and module in one frontend invocation.
            if swift.count == 1 && optimization == "-Onone" { return true }
            if settings["SWIFT_COMPILATION_MODE"] == "wholemodule"
                || settings["SWIFT_WHOLE_MODULE_OPTIMIZATION"] == "YES"
            {
                return true
            }
            if settings["SWIFT_COMPILATION_MODE"] == "singlefile" || swift.count > 128 { return false }
            if settings["WRAPPER_EXTENSION"] == "appex" && swift.count <= 64 { return true }
            let bytes = try swift.reduce(0) { try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
            return bytes <= 128 * 1024
        }
    }
}

extension Array {
    fileprivate subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
