import Foundation

/// The shader library of one target. It stays outside the bundle, so a build that changes no shader keeps it.
struct Metal {
    let sources: [URL]
    let sdk: String
    let minimumOS: String
    let settings: [String: String]
    /// The digest of the tools that build the target.
    let identity: String
    /// Where a relative header path starts.
    let root: URL
    let work: URL

    var library: URL { work.appending(path: "default.metallib") }

    static func isSource(_ url: URL) -> Bool {
        !url.hasDirectoryPath && url.pathExtension.lowercased() == "metal"
    }

    /// The digest of the options, the shaders and every header they read, including those of the Metal toolchain.
    /// It fails before the first build, and when one of those files is gone.
    func signature() throws -> String {
        try digest([identity, digest(options()), digest(sources.map(\.path)), fingerprint(dependencies())])
    }

    private func dependencies() throws -> [URL] {
        try sources.indices.flatMap { index in
            try Compiler.dependencies(
                String(contentsOf: work.appending(path: "\(index).d"), encoding: .utf8), relativeTo: root)
        }
    }

    private func options() throws -> [String] {
        guard let platform = SDK(rawValue: sdk) else { throw BuildError("Metal does not support SDK \(sdk)") }
        let environment = platform == .macosx ? "" : "-simulator"
        let triple = "air64-apple-\(platform.platform.os)\(minimumOS)\(environment)"
        var flags = ["-target", triple]
        if let root = settings["SDKROOT"], root.hasPrefix("/") { flags += ["-isysroot", root] }
        for path in try words(settings["MTL_HEADER_SEARCH_PATHS"] ?? "") {
            guard !path.contains("**") else {
                throw BuildError("Recursive MTL_HEADER_SEARCH_PATHS is unsupported", result: .unsupported)
            }
            flags += ["-I", path]
        }
        flags += try words(settings["MTL_PREPROCESSOR_DEFINITIONS"] ?? "").map { "-D" + $0 }
        switch settings["MTL_ENABLE_DEBUG_INFO"] {
        case "YES": flags.append("-gline-tables-only")
        case "INCLUDE_SOURCE": flags += ["-gline-tables-only", "-frecord-sources"]
        default: break
        }
        switch settings["MTL_FAST_MATH"] {
        case "YES": flags.append("-ffast-math")
        case "NO": flags.append("-fno-fast-math")
        default: break
        }
        if settings["MTL_TREAT_WARNINGS_AS_ERRORS"] == "YES" { flags.append("-Werror") }
        if settings["MTL_IGNORE_WARNINGS"] == "YES" { flags.append("-w") }
        if settings["MTL_OPTIMIZATION_LEVEL"] == "s" { flags.append("-Os") }

        if let revision = settings["MTL_LANGUAGE_REVISION"], !revision.isEmpty, revision != "UseDeploymentTarget" {
            let version = revision == "iOSMetal10" ? "10" : String(revision.dropFirst("Metal".count))
            guard revision.hasPrefix("Metal") || revision == "iOSMetal10",
                version.count == 2, version.allSatisfy(\.isASCII), version.allSatisfy(\.isNumber)
            else {
                throw BuildError("Unsupported MTL_LANGUAGE_REVISION \(revision)", result: .unsupported)
            }
            let dialect = version.first == "1" || version.first == "2" ? (platform == .macosx ? "macos-" : "ios-") : ""
            flags.append("-std=\(dialect)metal\(version.prefix(1)).\(version.suffix(1))")
        }
        flags += try words(settings["MTL_COMPILER_FLAGS"] ?? "")
        return flags
    }

    func build(run: (String, [String]) throws -> Void) throws {
        let stamp = work.appending(path: "library.json")
        if let current = try? signature(), Record.read(stamp)?.matches(current, [library]) == true { return }
        let flags = try options()
        try resetDirectory(work)
        let started = Date()
        var objects: [String] = []
        for (index, source) in sources.enumerated() {
            let object = work.appending(path: "\(index).air").path
            try run(
                "/usr/bin/xcrun",
                ["--sdk", sdk, "metal"] + flags
                    + ["-MD", "-MF", work.appending(path: "\(index).d").path, "-MT", "xbb"]
                    + ["-c", "-x", "metal", source.path, "-o", object])
            objects.append(object)
        }
        try run("/usr/bin/xcrun", ["--sdk", sdk, "metallib"] + objects + ["-o", library.path])
        let finished = Date()
        for input in try dependencies() {
            let changed = try input.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            guard changed.map({ $0 < started || $0 > finished }) == true else {
                throw BuildError("\(input.lastPathComponent) changed while building shaders")
            }
        }
        try Record(input: signature(), output: fingerprint([library])).write(to: stamp)
    }
}
