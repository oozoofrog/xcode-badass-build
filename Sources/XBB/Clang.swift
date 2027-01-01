import Foundation

extension Compiler {
    /// Clang -MMD escapes spaces, # and $ in Make syntax. No shell interprets the depfile.
    static func dependencies(_ text: String, relativeTo base: URL) throws -> [URL] {
        try dependencyPaths(text).map { URL(fileURLWithPath: $0, relativeTo: base).standardizedFileURL }
    }

    // Keep the spelling of absolute paths for the Swift dependency proof.
    // Foundation's path standardization can turn /private/var into /var.
    static func dependencyPaths(_ text: String) throws -> [String] {
        let line = text.replacingOccurrences(of: "\\\n", with: " ")
        guard line.hasPrefix("xbb:") else { throw BuildError("Missing Clang dependency rule") }
        var result = [String]()
        var path = ""
        var escape = false
        for char in line.dropFirst(4) + " " {
            if escape {
                path.append(char)
                escape = false
            } else if char == "\\" {
                escape = true
            } else if char.isWhitespace {
                if !path.isEmpty {
                    result.append(path.replacingOccurrences(of: "$$", with: "$"))
                    path = ""
                }
            } else {
                path.append(char)
            }
        }
        guard !result.isEmpty, path.isEmpty else { throw BuildError("Invalid Clang dependency rule") }
        return result
    }

    // A staged Clang module may include files outside its public header directory.
    // Scan it under the same content-keyed map that the Swift importer will read.
    // Tuist can already supply the original map for this module through -Xcc.
    func swiftImportFlags() throws -> [String] {
        var flags = try otherSwiftFlags()
        let staged = moduleLibraries.compactMap { library in
            library.module == nil && library.moduleKey != nil
                ? library.headers?.appending(path: "module.modulemap") : nil
        }
        guard !staged.isEmpty else { return flags }
        let explicit = Set(
            flags.filter { $0.hasPrefix(ModuleMaps.prefix) }.compactMap {
                ModuleMaps.name(in: ModuleMaps.file($0, relativeTo: runner.directory))
            })
        for map in staged {
            guard let name = ModuleMaps.name(in: map), !explicit.contains(name) else { continue }
            flags += ["-Xcc", ModuleMaps.prefix + map.path]
        }
        return flags
    }

    func clangImports(frameworks: [String], swiftFlags: [String]?, clang: [URL], binaries: BinaryModules) throws -> (
        key: String?, maps: ModuleMaps
    ) {
        let cFlags =
            try clang.isEmpty
            ? []
            : list("OTHER_CFLAGS") + list("OTHER_CPLUSPLUSFLAGS")
                + clang.flatMap { target.clangFlags[$0.path] ?? [] }
        let maps = Set(((swiftFlags ?? []) + cFlags).filter { $0.hasPrefix(ModuleMaps.prefix) }).sorted()
        let receipt = work.appending(path: "module-inputs.json")
        // Probe the last complete dependency set under its current content key.
        // A missing input or a first scan must not consult a stale user PCM.
        var previous: String?
        if !maps.isEmpty, let data = try? Data(contentsOf: receipt),
            let files = try? JSONDecoder().decode([String].self, from: data), !files.isEmpty,
            files.allSatisfy({ file in
                (try? URL(fileURLWithPath: file).resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            })
        {
            previous = try? fingerprint(files.map { URL(fileURLWithPath: $0) })
        }
        func overlay(_ key: String?) throws -> ModuleMaps {
            guard !maps.isEmpty || !binaries.maps.isEmpty else { return ModuleMaps() }
            return try ModuleMaps(
                maps, key: key ?? UUID().uuidString, root: runner.directory, work: work,
                binaries: binaries)
        }
        let scan = try overlay(previous)
        // PackageSettings only emits self-contained flags (including -Xcc -D...).
        // These Swift-only targets have no user header search paths or bridge.
        if target.packageManifest != nil, maps.isEmpty, clang.isEmpty,
            (settings["SWIFT_OBJC_BRIDGING_HEADER"] ?? "").isEmpty
        {
            return ("", scan)
        }
        let missing: (String?, ModuleMaps) = (nil, scan)
        var flags = (swiftFlags ?? []).makeIterator()
        var defines = [String]()
        var imports = [String]()
        while let flag = flags.next() {
            guard flag == "-Xcc" else {
                defines.append(flag)
                continue
            }
            guard let map = flags.next(), map.hasPrefix(ModuleMaps.prefix) else { return missing }
        }
        for map in maps {
            let url = ModuleMaps.file(map, relativeTo: runner.directory)
            guard let name = ModuleMaps.name(in: url) else { return missing }
            imports.append("@import \(name);")
        }
        guard Self.selfContainedSwiftFlags(defines) else { return missing }
        let path = swiftFlags == nil ? "" : settings["SWIFT_OBJC_BRIDGING_HEADER"] ?? ""
        guard !path.isEmpty || !maps.isEmpty else { return ("", scan) }
        let header = URL(fileURLWithPath: path, relativeTo: runner.directory)
        if maps.isEmpty, let text = try? String(contentsOf: header, encoding: .utf8), Self.selfContainedBridge(text) {
            return try (digest(text), scan)
        }
        // Ask Clang for the full set of includes, including conditional headers and
        // Tuist module maps supplied to Swift through -Xcc outside PBXHeadersBuildPhase.
        var args = [
            "-target", triple, "-isysroot", tools.root, "-MM", "-MT", "xbb", "-x", "objective-c",
            "-fmodules", "-fmodules-validate-input-files-content",
        ]
        args += try clangIncludes() + frameworks + scan.arguments(maps)
        let file = work.appending(path: "imports.m")
        if imports.isEmpty {
            args.append(header.path)
        } else {
            let data = Data(imports.joined(separator: "\n").utf8)
            if (try? Data(contentsOf: file)) != data { try data.write(to: file, options: .atomic) }
            if !path.isEmpty { args += ["-include", header.path] }
            args.append(file.path)
        }
        let output = try? runner.execute(tools.bin.appending(path: "clang").path, args, capture: true)
        guard let output, let raw = try? Self.dependencies(output, relativeTo: runner.directory) else { return missing }
        // The synthetic @import file is target-local. Only the map and its actual
        // inputs should affect the PCM identity shared by its consumers.
        let paths = scan.inputs(raw).filter { imports.isEmpty || $0.path != file.path }
        guard let key = try? fingerprint(paths) else { return missing }
        guard !maps.isEmpty, previous != key else { return (key, scan) }
        try JSONEncoder().encode(paths.map(\.path)).write(to: receipt, options: .atomic)
        return try (key, overlay(key))
    }

    func compileClang(_ sources: [URL], frameworks: [String], interface: String, maps: ModuleMaps) async throws -> [URL]
    {
        guard !sources.isEmpty else { return [] }
        let directory = work.appending(path: "clang")
        try mkdir(directory)
        let prefix = settings["GCC_PREFIX_HEADER"] ?? ""
        let base = try clangIncludes() + frameworks + (prefix.isEmpty ? [] : ["-include", prefix])
        // Plain C includes are tracked by -MMD. Preserve the header layout so
        // adding an earlier match still invalidates an old dependency list.
        let textual =
            settings["CLANG_ENABLE_MODULES"] != "YES" && !target.headers.isEmpty
            && importedFrameworks.isEmpty && moduleLibraries.isEmpty && binaryImports.isEmpty
        let imports = try textual ? digest(target.headers.map { [$0.source.path, $0.visibility.rawValue] }) : interface
        @Sendable func compile(_ source: URL) throws -> URL {
            let file = directory.appending(path: try digest(source.path))
            let object = file.appendingPathExtension("o")
            let stamp = file.appendingPathExtension("json")
            let depfile = file.appendingPathExtension("d")
            let ext = source.pathExtension
            let cxx = ["mm", "cpp", "cc", "cxx"].contains(ext)
            let driver = tools.bin.appending(path: cxx ? "clang++" : "clang")
            var args = ["-target", triple, "-isysroot", tools.root, "-c", source.path, "-o", object.path]
            if settings["GCC_GENERATE_DEBUGGING_SYMBOLS"] != "NO" { args.append("-g") }
            if let opt = settings["GCC_OPTIMIZATION_LEVEL"] { args.append("-O" + opt) }
            if settings["CLANG_ENABLE_MODULES"] == "YES" {
                args += ["-fmodules", "-fmodules-validate-input-files-content"]
            }
            if target.packageManifest != nil, let name = settings["PRODUCT_MODULE_NAME"] {
                args += ["-fmodule-name=" + name, "-fpascal-strings"]
            }
            if ["m", "mm"].contains(ext), settings["CLANG_ENABLE_OBJC_ARC"] == "YES" { args.append("-fobjc-arc") }
            if settings["APPLICATION_EXTENSION_API_ONLY"] == "YES" { args.append("-fapplication-extension") }
            if let standard = settings[cxx ? "CLANG_CXX_LANGUAGE_STANDARD" : "GCC_C_LANGUAGE_STANDARD"],
                !["s", "S"].contains(ext), standard != "compiler-default"
            {
                args.append("-std=" + standard)
            }
            let extra =
                try list(cxx && settings["OTHER_CPLUSPLUSFLAGS"] != nil ? "OTHER_CPLUSPLUSFLAGS" : "OTHER_CFLAGS")
                + (target.clangFlags[source.path] ?? [])
            args += base + maps.arguments(extra)
            let track =
                ext != "s"
                && extra.allSatisfy {
                    $0.hasPrefix("-D") || $0.hasPrefix("-W") || $0 == "-fno-objc-arc" || $0 == "-fobjc-arc"
                        || $0.hasPrefix(ModuleMaps.prefix)
                }
            if track { args += ["-MMD", "-MF", depfile.path, "-MT", "xbb"] }
            let key = try digest([tools.identity, driver.path, digest(args), imports])
            func signature() throws -> String {
                let paths = try Self.dependencies(
                    String(contentsOf: depfile, encoding: .utf8), relativeTo: runner.directory)
                guard paths.contains(where: { $0.path == source.path }) else {
                    throw BuildError("Missing Clang source dependency")
                }
                return try digest([key, fingerprint(maps.inputs(paths))])
            }
            if track, let record = Record.read(stamp), let current = try? signature(),
                record.matches(current, [object, depfile])
            {
                if runner.verbose { print("[reuse clang] \(source.lastPathComponent)") }
                return object
            }
            if FileManager.default.fileExists(atPath: stamp.path) { try FileManager.default.removeItem(at: stamp) }
            print("[clang] \(target.name) \(source.lastPathComponent)")
            try runner.run(driver.path, args)
            if track, let current = try? signature() {
                try Record(input: current, output: fingerprint([object, depfile])).write(to: stamp)
            }
            return object
        }
        return try await options.workers.map(sources, compile)
    }
}
