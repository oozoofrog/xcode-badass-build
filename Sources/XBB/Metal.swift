import Foundation

struct Metal {
    static func isSource(_ url: URL) -> Bool {
        !url.hasDirectoryPath && url.pathExtension.lowercased() == "metal"
    }

    static func compile(
        _ sources: [URL],
        sdk: String,
        minimumOS: String,
        settings: [String: String],
        destination: URL,
        run: (String, [String]) throws -> Void
    ) throws {
        guard !sources.isEmpty else { return }
        guard let platform = SDK(rawValue: sdk) else { throw BuildError("Metal does not support SDK \(sdk)") }
        let environment = platform == .macosx ? "" : "-simulator"
        let triple = "air64-apple-\(platform.platform.os)\(minimumOS)\(environment)"
        let invocation = ["--sdk", sdk]
        let flags = try compilerFlags(settings, platform: platform)

        let files = FileManager.default
        let scratch = destination.deletingLastPathComponent().appendingPathComponent(".metal-\(UUID())")
        try files.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: scratch) }

        var objects: [String] = []
        for (index, source) in sources.enumerated() {
            let object = scratch.appendingPathComponent("\(index).air")
            try run(
                "/usr/bin/xcrun",
                invocation + ["metal", "-target", triple] + flags
                    + ["-c", "-x", "metal", source.path, "-o", object.path])
            objects.append(object.path)
        }
        let library = scratch.appendingPathComponent(destination.lastPathComponent)
        try run("/usr/bin/xcrun", invocation + ["metallib"] + objects + ["-o", library.path])
        try files.moveItem(at: library, to: destination)
    }

    private static func compilerFlags(_ settings: [String: String], platform: SDK) throws -> [String] {
        var flags: [String] = []
        if let root = settings["SDKROOT"], root.hasPrefix("/") { flags += ["-isysroot", root] }
        for path in try words(settings["MTL_HEADER_SEARCH_PATHS"] ?? "") {
            guard !path.contains("**") else { throw BuildError("Recursive MTL_HEADER_SEARCH_PATHS is unsupported") }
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
                throw BuildError("Unsupported MTL_LANGUAGE_REVISION \(revision)")
            }
            let dialect = version.first == "1" || version.first == "2" ? (platform == .macosx ? "macos-" : "ios-") : ""
            flags.append("-std=\(dialect)metal\(version.prefix(1)).\(version.suffix(1))")
        }
        flags += try words(settings["MTL_COMPILER_FLAGS"] ?? "")
        return flags
    }
}
