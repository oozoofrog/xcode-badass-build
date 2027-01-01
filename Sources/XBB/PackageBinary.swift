import CryptoKit
import Foundation

extension PackageManifest.Target {
    /// SwiftPM verifies the ZIP, not a directory left by an unrelated build.
    /// Use a pinned copy from its download cache. Never resolve a new version.
    func staticFramework(
        in directory: URL, scratch: URL, runner: Runner,
        artifacts: URL = .cachesDirectory.appending(path: "org.swift.swiftpm/artifacts")
    ) throws -> BinarySlice {
        let unsupported = ProjectError.unsupported("Unsupported SwiftPM binary target \(name)")
        guard type == "binary", name.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil,
            dependencies.isEmpty, resources.isEmpty, settings.isEmpty, pluginUsages?.isEmpty != false
        else { throw unsupported }
        let container: URL
        if let path, url == nil, checksum == nil {
            let base = directory.resolvingSymlinksInPath()
            container = base.appending(path: path).standardizedFileURL
            guard container.lastPathComponent == name + ".xcframework",
                container.path.hasPrefix(base.path + "/"),
                container.path == container.resolvingSymlinksInPath().path
            else { throw unsupported }
        } else if let url, path == nil, let checksum,
            checksum.wholeMatch(of: /[a-f0-9]{64}/) != nil, let source = URL(string: url),
            source.scheme == "https", source.host != nil, source.pathExtension.lowercased() == "zip"
        {
            let key = url.replacingOccurrences(of: "[^A-Za-z0-9]", with: "_", options: .regularExpression)
            let archive = artifacts.appending(path: key)
            container = try extractFramework(archive, checksum: checksum, scratch: scratch, runner: runner)
        } else {
            throw unsupported
        }
        let slice = try BinarySlice(container, sdk: .iphonesimulator)
        guard !slice.dynamic, slice.framework, slice.library.lastPathComponent == name + ".framework" else {
            throw unsupported
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: slice.library.path)
        guard
            Set(files).isSubset(of: [
                name, "Headers", "Modules", "PrivateHeaders", "Info.plist", "PrivacyInfo.xcprivacy",
            ]),
            files.contains("PrivacyInfo.xcprivacy"), files.contains("Info.plist"),
            files.contains("Modules"), files.contains("Headers")
        else { throw unsupported }
        _ = try fingerprint([slice.library])
        _ = try slice.packageMinimumOS()
        return slice
    }

    private func extractFramework(_ archive: URL, checksum: String, scratch: URL, runner: Runner) throws -> URL {
        let files = FileManager.default
        let invalid = ProjectError.unsupported(
            "Missing or invalid cached binary target \(name). Resolve packages in Xcode first.")
        guard let properties = try? archive.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
            properties.isRegularFile == true, let size = properties.fileSize, size <= 128 * 1024 * 1024,
            let data = try? Data(contentsOf: archive), data.starts(with: [0x50, 0x4b, 0x03, 0x04]),
            hex(SHA256.hash(data: data)) == checksum
        else { throw invalid }
        let unsupported = ProjectError.unsupported("Unsupported XCFramework archive contents in \(name)")
        let cache = scratch.appending(path: "binary-" + checksum)
        let container = cache.appending(path: name + ".xcframework")
        let receipt = cache.appending(path: "verified.json")
        if let record = try? JSONDecoder().decode(Record.self, from: Data(contentsOf: receipt)),
            record.input == checksum, (try? fingerprint([container])) == record.output
        {
            return container
        }
        let stage = scratch.appending(path: UUID().uuidString)
        try mkdir(stage)
        defer { try? files.removeItem(at: stage) }
        let copy = stage.appending(path: "artifact.zip")
        try data.write(to: copy, options: .withoutOverwriting)
        let entries = try runner.execute(
            "/usr/bin/tar", ["-tvf", copy.path], capture: true, environment: ["LC_ALL": "C"])
        var seen = Set<String>()
        var remaining = 512 * 1024 * 1024
        for entry in entries.split(separator: "\n") {
            let parts = entry.split(whereSeparator: \.isWhitespace)
            guard parts.count == 9, let type = parts[0].first, type == "-" || type == "d",
                let size = Int(parts[4]), size >= 0, size <= remaining,
                parts[8].hasPrefix(name + ".xcframework/"), parts[8].hasSuffix("/") == (type == "d"),
                parts[8].wholeMatch(of: /[a-zA-Z0-9_.+\/-]+/) != nil
            else { throw unsupported }
            let path = type == "d" ? parts[8].dropLast() : parts[8]
            guard
                !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: {
                    $0.isEmpty || $0 == "." || $0 == ".."
                }), seen.count < 8192, seen.insert(path.lowercased()).inserted
            else { throw unsupported }
            remaining -= size
        }
        guard !seen.isEmpty else { throw unsupported }
        try runner.run(
            "/usr/bin/tar", ["-xf", copy.path, "-C", stage.path, "--no-same-owner", "--no-same-permissions"])
        let extracted = stage.appending(path: container.lastPathComponent)
        _ = try fingerprint([extracted])
        try resetDirectory(cache)
        try files.moveItem(at: extracted, to: container)
        try Record(input: checksum, output: fingerprint([container])).writeLocal(to: receipt)
        return container
    }
}

extension BinarySlice {
    var packageResourceFiles: [URL] {
        ["Info.plist", "PrivacyInfo.xcprivacy"].map { library.appending(path: $0) }
    }

    /// Xcode links the archive into the app, then embeds only its resources
    /// alongside a signed, symbol-free framework executable.
    func packageMinimumOS() throws -> String {
        let data = try Data(contentsOf: library.appending(path: "Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        let name = library.deletingPathExtension().lastPathComponent
        guard info?["CFBundlePackageType"] as? String == "FMWK",
            info?["CFBundleExecutable"] as? String == name,
            info?["CFBundleSupportedPlatforms"] as? [String] == ["iPhoneSimulator"],
            let version = info?["MinimumOSVersion"] as? String,
            version.wholeMatch(of: /[0-9]+(\.[0-9]+){0,2}/) != nil
        else { throw ProjectError.unsupported("Simulator framework metadata for \(name)") }
        return version
    }
}

extension Compiler {
    func installPackageResources(_ slice: BinarySlice, in contents: URL) throws {
        let library = slice.library
        let name = library.deletingPathExtension().lastPathComponent
        let source = slice.packageResourceFiles
        let stage = work.appending(path: "static-resources/" + name)
        let bundle = stage.appending(path: library.lastPathComponent)
        let stamp = stage.appending(path: "stub.json")
        let platform = try tools.sdk.triple(slice.packageMinimumOS())
        let key = try digest([tools.identity, platform, name, fingerprint(source)])
        if Record.read(stamp)?.matches(key, [bundle]) != true {
            try resetDirectory(stage)
            try mkdir(bundle)
            for file in source {
                try FileManager.default.copyItem(at: file, to: bundle.appending(path: file.lastPathComponent))
            }
            let binary = bundle.appending(path: name)
            try runner.run(
                tools.bin.appending(path: "clang").path,
                [
                    "-isysroot", tools.root, "-target", platform, "-dynamiclib", "-install_name",
                    "@rpath/\(library.lastPathComponent)/\(name)", "-x", "c", "/dev/null", "-o", binary.path,
                ])
            try runner.run("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", bundle.path])
            try Record(input: key, output: fingerprint([bundle])).writeLocal(to: stamp)
        }
        let frameworks = contents.appending(path: "Frameworks")
        try mkdir(frameworks)
        try FileManager.default.copyItem(at: bundle, to: frameworks.appending(path: library.lastPathComponent))
    }
}
