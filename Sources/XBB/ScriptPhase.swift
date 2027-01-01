import Foundation

/// Planning can inspect declarations, but only explicit consent permits script I/O.
enum ScriptConsent {
    case denied, planning, allowed

    func checkDeclaration(_ phase: String, in target: String) throws {
        if self != .planning { try require(phase, in: target) }
    }

    func require(_ phase: String, in target: String) throws {
        guard self == .allowed else {
            throw ProjectError.unsupported(
                "\(phase) in \(target). Use --allow-scripts only for trusted builds.", request: .scriptConsent)
        }
    }
}

extension Options {
    var scriptConsent: ScriptConsent {
        if command == .inspect { return .planning }
        return allowScripts ? .allowed : .denied
    }
}

extension BuildTarget {
    var scriptNames: [String] {
        var names = scripts.map(\.name) + modernScripts.map(\.rawValue)
        if swiftLint != nil || packages.contains(where: \.buildTool) { names.append(SwiftLintPlugin.product) }
        return names + packageScripts
    }
}

struct ScriptPhase: Sendable {
    let id: String
    let name: String
    let post: Bool
    let shell: String
    let body: String
    let inputs: [String]
    let outputs: [String]
    let inputLists: [String]
    let outputLists: [String]
    let always: Bool

    var readsSwiftHeader: Bool {
        post
            && inputs.contains { path in
                let normalized = path.replacingOccurrences(of: "${", with: "$(").replacingOccurrences(
                    of: "}", with: ")")
                return ["DERIVED_SOURCES_DIR", "DERIVED_FILES_DIR", "DERIVED_FILE_DIR"].contains {
                    normalized == "$(\($0))/$(SWIFT_OBJC_INTERFACE_HEADER_NAME)"
                }
            }
    }

    init(_ phase: PBXObject, post: Bool) throws {
        self.id = phase.id
        self.post = post
        name = try phase.string("name") ?? "Run Script"
        shell = try phase.string("shellPath") ?? "/bin/sh"
        body = try phase.string("shellScript") ?? ""
        inputs = try phase.ids("inputPaths")
        outputs = try phase.ids("outputPaths")
        inputLists = try phase.ids("inputFileListPaths")
        outputLists = try phase.ids("outputFileListPaths")
        always = try phase.string("alwaysOutOfDate") == "1"
        guard shell.hasPrefix("/"), !phase.hasContent("files"),
            try (phase.string("buildActionMask") ?? "2147483647") == "2147483647",
            !phase.hasContent("dependencyFile")
        else { throw ProjectError.unsupported("Custom shell phase settings in \(name)") }
    }

    private static let resourceOutput = "$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)/"
    private static let sourceInput = "$(SRCROOT)/"

    /// JSON projects can declare a resource generator before compilation.
    /// Its final products are direct children of the staged resource directory.
    init(resourceGenerator phase: [String: Any], name: String) throws {
        let allowed = ["kind", "name", "shell", "script", "log-environment-variables", "input-paths", "output-paths"]
        let script = phase["script"] as? String ?? (phase["script"] as? [String])?.joined(separator: "\n")
        let error = ProjectError.unsupported("Script phase \(name) requires declared resource inputs and outputs")
        guard phase.keys.allSatisfy(allowed.contains), phase["shell"] as? String == "/bin/sh",
            let script, !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let inputs = phase["input-paths"] as? [String], !inputs.isEmpty,
            let outputs = phase["output-paths"] as? [String],
            outputs.contains(where: { $0.hasPrefix(Self.resourceOutput) }),
            Set(outputs.map { $0.lowercased() }).count == outputs.count
        else { throw error }
        for path in outputs {
            let resource = path.hasPrefix(Self.resourceOutput)
            let prefix = resource ? Self.resourceOutput : "$(DERIVED_FILE_DIR)/"
            let file = String(path.dropFirst(prefix.count))
            guard path.hasPrefix(prefix), file.wholeMatch(of: /[A-Za-z0-9_][A-Za-z0-9_. -]*/) != nil,
                !resource || ["mlmodelc", "json", "txt", "dat", "bin"].contains((file as NSString).pathExtension)
            else { throw error }
        }
        self.id = "resource-generator"
        self.name = name
        self.body = script
        self.shell = "/bin/sh"
        self.inputs = inputs
        self.outputs = outputs
        self.inputLists = []
        self.outputLists = []
        self.post = false
        self.always = false
    }

    @discardableResult
    func validateResourceInputs(root: URL) throws -> [URL] {
        let base = root.resolvingSymlinksInPath()
        return try inputs.map { path in
            let relative = String(path.dropFirst(Self.sourceInput.count))
            let file = base.appending(path: relative)
            guard path.hasPrefix(Self.sourceInput), !relative.contains("$"), !relative.contains("\0"),
                !relative.split(separator: "/", omittingEmptySubsequences: false)
                    .contains(where: { $0.isEmpty || $0 == ".." || $0 == "." }),
                file.resolvingSymlinksInPath().path.hasPrefix(base.path + "/"),
                (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            else { throw ProjectError.unsupported("Expected a project file for script input \(path)") }
            // Keep paths relative to the same spelling of the root used by the tuning graph.
            return root.appending(path: relative)
        }
    }

    var generatedNames: [String] {
        outputs.filter { $0.hasPrefix(Self.resourceOutput) }.map { String($0.dropFirst(Self.resourceOutput.count)) }
    }

    static func configure(_ settings: inout [String: String], root: URL) {
        let derived = root.appending(path: "DerivedSources").path
        let build = root.appending(path: "Build")
        let products = build.appending(
            path: (settings["CONFIGURATION"] ?? "") + (settings["EFFECTIVE_PLATFORM_NAME"] ?? ""))
        settings["BUILD_DIR"] = build.path
        settings["OBJROOT"] = root.appending(path: "Intermediates").path
        settings["TARGET_TEMP_DIR"] = root.path
        settings["TEMP_DIR"] = root.path
        for key in ["DERIVED_FILE_DIR", "DERIVED_FILES_DIR", "DERIVED_SOURCES_DIR"] { settings[key] = derived }
        for key in ["TARGET_BUILD_DIR", "BUILT_PRODUCTS_DIR", "CONFIGURATION_BUILD_DIR"] {
            settings[key] = products.path
        }
        if settings["DWARF_DSYM_FOLDER_PATH"]?.isEmpty != false {
            settings["DWARF_DSYM_FOLDER_PATH"] = products.path
        }
        if settings["DWARF_DSYM_FILE_NAME"]?.isEmpty != false,
            let full = ["FULL_PRODUCT_NAME", "WRAPPER_NAME", "EXECUTABLE_NAME"]
                .compactMap({ settings[$0] }).first(where: { !$0.isEmpty })
        {
            settings["DWARF_DSYM_FILE_NAME"] = full + ".dSYM"
        }
        let values = settings
        settings = values.mapValues { BuildSettings.substitute($0, values: values) }
    }

    /// File lists are plain lines, including spaces. Preserve the list variables seen by the script.
    func paths(environment env: inout [String: String], directory: URL, expandLists: Bool = true) throws -> (
        inputs: [URL], outputs: [URL]
    ) {
        func url(_ text: String, _ env: [String: String]) throws -> URL {
            let path = BuildSettings.substitute(text, values: env)
            if path.contains("$(SWIFT_OBJC_INTERFACE_HEADER_NAME)")
                || path.contains("${SWIFT_OBJC_INTERFACE_HEADER_NAME}")
            {
                throw ProjectError.unsupported(
                    "Script \(name) requires SWIFT_OBJC_INTERFACE_HEADER_NAME. "
                        + "XBB does not stage a generated Swift Objective-C header in DERIVED_SOURCES_DIR.")
            }
            guard !path.isEmpty, !path.contains("$("), !path.contains("${"),
                !path.contains(/\$[A-Za-z_]/)
            else {
                throw BuildError("Unresolved script path in \(name): \(text)")
            }
            return URL(fileURLWithPath: path, relativeTo: directory).standardizedFileURL
        }
        func values(_ paths: [String], key: String, env: inout [String: String]) throws -> [URL] {
            env[key + "_COUNT"] = String(paths.count)
            return try paths.enumerated().map { i, raw in
                let file = try url(raw, env)
                env[key + "_\(i)"] = file.path
                return file
            }
        }
        func expand(_ lists: [URL], _ env: [String: String]) throws -> [URL] {
            guard expandLists else { return [] }
            return try lists.flatMap { file in
                try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isNewline).compactMap { line in
                    let entry = line.trimmingCharacters(in: .whitespaces)
                    return entry.isEmpty || entry.hasPrefix("#") ? nil : try url(entry, env)
                }
            }
        }
        let filesIn = try values(inputs, key: "SCRIPT_INPUT_FILE", env: &env)
        let filesOut = try values(outputs, key: "SCRIPT_OUTPUT_FILE", env: &env)
        let listsIn = try values(inputLists, key: "SCRIPT_INPUT_FILE_LIST", env: &env)
        let listsOut = try values(outputLists, key: "SCRIPT_OUTPUT_FILE_LIST", env: &env)
        return try (filesIn + listsIn + listsOut + expand(listsIn, env), filesOut + expand(listsOut, env))
    }
}

extension Compiler {
    var hasPostScripts: Bool { target.scripts.contains(where: \.post) }

    func buildArchive() async throws -> Artifact {
        try runScripts()
        let package = try target.packageResources.map(packageBundle)
        var artifact = try await compile(generated: package.map { [$0.accessor] } ?? [])
        artifact.packageBundle = package?.bundle
        // SwiftPM links the Clang target's objects. Preserve members whose
        // only effects are Objective-C category methods or C constructors.
        artifact.forceLoad = target.packageManifest != nil && artifact.module == nil
        if hasPostScripts {
            let dir = work.appending(path: "archive-stage")
            try resetDirectory(dir)
            let product = dir.appending(
                path: try component(settings["FULL_PRODUCT_NAME"] ?? artifact.binary.lastPathComponent))
            try FileManager.default.copyItem(at: artifact.binary, to: product)
            try runScripts(product: product)
            return try Artifact(
                binary: product, module: artifact.module,
                signature: digest([artifact.signature, fingerprint([product])]),
                moduleKey: artifact.moduleKey, frameworks: artifact.frameworks,
                sdkLibraries: artifact.sdkLibraries, usesCxx: artifact.usesCxx, headers: artifact.headers,
                binaryLinks: artifact.binaryLinks, linkage: artifact.linkage, packageBundle: artifact.packageBundle,
                forceLoad: artifact.forceLoad)
        }
        return artifact
    }

    private func scriptEnvironment(product: URL?) -> [String: String] {
        var env = settings
        if let product {
            if let base = env["CONFIGURATION_BUILD_DIR"], !base.isEmpty,
                let folder = env["DWARF_DSYM_FOLDER_PATH"], folder == base || folder.hasPrefix(base + "/")
            {
                env["DWARF_DSYM_FOLDER_PATH"] = product.deletingLastPathComponent().path + folder.dropFirst(base.count)
            }
            for key in ["TARGET_BUILD_DIR", "BUILT_PRODUCTS_DIR", "CONFIGURATION_BUILD_DIR"] {
                env[key] = product.deletingLastPathComponent().path
            }
        }
        let full = product?.lastPathComponent ?? settings["FULL_PRODUCT_NAME"] ?? wrapper
        let bundle = target.isApp && !target.isHostTool
        let usesContents = tools.sdk == .macosx && bundle && !target.isFramework
        let contents = full + (usesContents ? "/Contents" : "")
        env["ACTION"] = "build"
        env["ARCHS"] = String(triple.prefix(while: { $0 != "-" }))
        env["CURRENT_ARCH"] = env["ARCHS"]
        env["TOOLCHAIN_DIR"] = tools.bin.deletingLastPathComponent().deletingLastPathComponent().path
        env["DEVELOPER_DIR"] = (0..<4).reduce(tools.bin) { u, _ in u.deletingLastPathComponent() }.path
        env["FULL_PRODUCT_NAME"] = full
        env["WRAPPER_NAME"] = full
        env["CONTENTS_FOLDER_PATH"] = contents
        env["UNLOCALIZED_RESOURCES_FOLDER_PATH"] = contents + (usesContents ? "/Resources" : "")
        env["FRAMEWORKS_FOLDER_PATH"] = contents + "/Frameworks"
        env["PLUGINS_FOLDER_PATH"] = contents + "/PlugIns"
        env["INFOPLIST_PATH"] = contents + "/Info.plist"
        env["EXECUTABLE_PATH"] =
            bundle
            ? contents + (usesContents ? "/MacOS/" : "/") + (settings["EXECUTABLE_NAME"] ?? self.product)
            : full
        return env
    }

    /// Validate declarations without reading file lists that a prior phase may create.
    func validateScriptPaths() throws {
        let settings = scriptEnvironment(product: nil)
        var produced = Set<String>()
        for phase in target.scripts {
            var env = settings
            let files = try phase.paths(environment: &env, directory: runner.directory, expandLists: false)
            if phase.readsSwiftHeader {
                guard target.sources.contains(where: { $0.pathExtension == "swift" }),
                    settings["DERIVED_SOURCES_DIR"] != nil, try swiftHeader(in: work) != nil
                else {
                    throw ProjectError.unsupported("Unavailable SWIFT_OBJC_INTERFACE_HEADER_NAME in \(target.name)")
                }
            }
            if phase.post, let path = env["BUILT_PRODUCTS_DIR"] {
                if let symbols = try scriptSymbols(files.inputs, environment: env) {
                    produced.insert(symbols.path)
                }
                _ = try scriptDependencies(
                    files.inputs, in: URL(fileURLWithPath: path, isDirectory: true), produced: produced)
                produced.formUnion(files.outputs.map { $0.standardizedFileURL.path })
            }
        }
    }

    // A post-link script may consume this product's own dSYM. It is
    // generated in the private stage only when declared as an input.
    private func scriptSymbols(_ inputs: [URL], environment: [String: String]) throws -> URL? {
        guard let directory = environment["DWARF_DSYM_FOLDER_PATH"],
            let name = environment["DWARF_DSYM_FILE_NAME"], let products = environment["BUILT_PRODUCTS_DIR"]
        else { return nil }
        let folder = URL(fileURLWithPath: directory).appending(path: name).standardizedFileURL
        guard inputs.contains(where: { $0.path == folder.path || $0.path.hasPrefix(folder.path + "/") }) else {
            return nil
        }
        guard name.hasSuffix(".dSYM"), !name.contains("/"), !name.contains("\0") else { return nil }
        // A plain DWARF build exposes the paths, but does not supply a dSYM.
        guard emitsScriptSymbols else { return folder }
        guard target.isApp, !target.isHostTool, !target.isStaticFramework,
            folder.path.hasPrefix(URL(fileURLWithPath: products).standardizedFileURL.path + "/")
        else { throw ProjectError.unsupported("Script dSYM input \(name) in \(target.name)") }
        return folder
    }

    private var emitsScriptSymbols: Bool {
        settings["DEBUG_INFORMATION_FORMAT"] == "dwarf-with-dsym" && settings["GCC_GENERATE_DEBUGGING_SYMBOLS"] != "NO"
    }

    // Only explicit dependencies may supply an input next to the staged
    // product. Never expose the full build directory to a copy phase.
    private func scriptDependencies(_ inputs: [URL], in directory: URL, produced: Set<String>) throws -> [URL] {
        let parent = directory.standardizedFileURL.path
        var result = [URL]()
        for file in inputs where file.deletingLastPathComponent().standardizedFileURL.path == parent {
            if produced.contains(file.standardizedFileURL.path) { continue }
            let name = file.lastPathComponent
            if name == (settings["FULL_PRODUCT_NAME"] ?? wrapper) { continue }
            let producers = scriptProducts.filter { $0.lastPathComponent == name }
            guard producers.count == 1, let producer = producers.first else {
                throw ProjectError.unsupported("Expected one declared script input product \(name) in \(target.name)")
            }
            result.append(producer)
        }
        return result
    }

    func generateResources() throws -> [URL] {
        let environment = scriptEnvironment(product: nil)
        let root = work.appending(path: "generation").standardizedFileURL
        guard let build = environment["TARGET_BUILD_DIR"],
            let subpath = environment["UNLOCALIZED_RESOURCES_FOLDER_PATH"],
            environment["TARGET_TEMP_DIR"] == root.path,
            environment["DERIVED_FILE_DIR"] == root.appending(path: "DerivedSources").path,
            URL(fileURLWithPath: build).standardizedFileURL.deletingLastPathComponent().path
                == root.appending(path: "Build").path,
            subpath == wrapper || subpath == wrapper + "/Contents/Resources"
        else { throw ProjectError.unsupported("Resource directory for script in \(target.name)") }
        let directory = URL(fileURLWithPath: build).appending(path: subpath)
        let resources = target.scripts.flatMap(\.generatedNames).map { directory.appending(path: $0) }
        try runScripts()
        // Validation is part of the script result. A rejected generation must
        // not leave a stamp that can skip the next invocation.
        var accepted = false
        defer {
            if !accepted { try? FileManager.default.removeItem(at: root) }
        }
        // Only declared resources will be packaged. Refuse untracked side
        // effects in the staged products, including on a cache hit.
        func check(_ folder: URL, names: Set<String>) throws {
            let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            if let extra = files.first(where: { !names.contains($0) }) {
                throw BuildError("Undeclared script output \(extra) in \(target.name)", result: .script)
            }
        }
        var parent = URL(fileURLWithPath: build)
        for name in subpath.components(separatedBy: "/") {
            try check(parent, names: [name])
            parent.append(path: name)
        }
        try check(directory, names: Set(resources.map(\.lastPathComponent)))
        for resource in resources {
            let properties = try? resource.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            guard
                resource.pathExtension == "mlmodelc"
                    ? properties?.isDirectory == true : properties?.isRegularFile == true
            else { throw BuildError("Missing generated resource \(resource.lastPathComponent)", result: .script) }
        }
        accepted = true
        return resources
    }

    func runScripts(product: URL? = nil) throws {
        var staged = Set<URL>()
        var produced = Set<String>()
        var stagedHeader = false
        for phase in target.scripts where phase.post == (product != nil) {
            try options.scriptConsent.require(phase.name, in: target.name)
            guard options.command == .build || options.command == .tune,
                let temp = settings["TARGET_TEMP_DIR"], let derived = settings["DERIVED_FILE_DIR"]
            else { throw BuildError("Use --allow-scripts only for trusted builds") }
            var env = scriptEnvironment(product: product)
            let dir = URL(fileURLWithPath: temp)
            try mkdir(URL(fileURLWithPath: derived))
            if let path = env["TARGET_BUILD_DIR"] { try mkdir(URL(fileURLWithPath: path)) }
            let files = try phase.paths(environment: &env, directory: runner.directory)
            if phase.readsSwiftHeader && !stagedHeader {
                guard let path = env["DERIVED_SOURCES_DIR"],
                    let header = try swiftHeader(in: work.appending(path: "objects"))
                else {
                    throw ProjectError.unsupported("Unavailable SWIFT_OBJC_INTERFACE_HEADER_NAME in \(target.name)")
                }
                let folder = URL(fileURLWithPath: path, isDirectory: true)
                try mkdir(folder)
                try Data(contentsOf: header).write(
                    to: folder.appending(path: header.lastPathComponent), options: .atomic)
                stagedHeader = true
            }
            if let folder = product?.deletingLastPathComponent() {
                if let symbols = try scriptSymbols(files.inputs, environment: env),
                    produced.insert(symbols.path).inserted, emitsScriptSymbols, let path = env["EXECUTABLE_PATH"]
                {
                    let executable = folder.appending(path: path)
                    try mkdir(symbols.deletingLastPathComponent())
                    try runner.run(
                        tools.bin.appending(path: "dsymutil").path,
                        ["--num-threads", "1", executable.path, "-o", symbols.path])
                }
                for input in try scriptDependencies(files.inputs, in: folder, produced: produced)
                where staged.insert(input).inserted {
                    let destination = folder.appending(path: input.lastPathComponent)
                    try FileManager.default.copyItem(at: input, to: destination)
                }
                produced.formUnion(files.outputs.map { $0.standardizedFileURL.path })
            }
            let key = try digest(phase.id)
            let script = dir.appending(path: key + ".sh")
            let stamp = dir.appending(path: key + ".json")
            // Undeclared scripts, including a normal SwiftLint phase, must run on every build.
            let cacheable = !phase.post && !phase.always && !files.inputs.isEmpty && !files.outputs.isEmpty
            let input = cacheable ? try? fingerprint(files.inputs) : nil
            let token = try digest([tools.identity, phase.shell, phase.body, digest(env), input ?? ""])
            if input != nil, Record.read(stamp)?.matches(token, files.outputs) == true {
                print("[reuse script] \(target.name) \(phase.name)")
                continue
            }
            if FileManager.default.fileExists(atPath: stamp.path) { try FileManager.default.removeItem(at: stamp) }
            if target.modernProducts != nil {
                // A previous run must not satisfy an output omitted by this one.
                try resetDirectory(dir.appending(path: "DerivedSources"))
                try resetDirectory(dir.appending(path: "Build"))
                for output in files.outputs { try mkdir(output.deletingLastPathComponent()) }
            }
            try Data(phase.body.utf8).write(to: script, options: .atomic)
            print("[script] \(target.name) \(phase.name)")
            do {
                _ = try runner.execute(phase.shell, [script.path], capture: false, environment: env, script: true)
            } catch {
                throw BuildError("Script \(phase.name) in \(target.name) failed: \(error)", result: .script)
            }
            if let input, (try? fingerprint(files.inputs)) == input, let output = try? fingerprint(files.outputs) {
                try Record(input: token, output: output).write(to: stamp)
            } else if target.modernProducts != nil {
                throw BuildError("Missing output or changed input for script \(phase.name)", result: .script)
            }
        }
    }
}
