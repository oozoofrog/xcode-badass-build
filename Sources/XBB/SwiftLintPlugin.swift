import CryptoKit
import Foundation

/// This specific plugin produces no generated inputs. Its only prebuild
/// command runs a pinned SwiftLint executable. Other plugin code and other
/// revisions need Xcode's plugin host.
struct SwiftLintPlugin: Sendable {
    static let product = "SwiftLintBuildToolPlugin"
    static let identity = "swiftlintplugins"
    static let repository = "github.com/simplydanny/swiftlintplugins"
    static let revision = "ef7d692fc6706e8f5628e26bcafaefa445c58a97"
    // SwiftLintPlugins 0.65.1 Package.swift and its universal macOS variant.
    static let archiveName =
        "https___github_com_realm_SwiftLint_releases_download_0_65_1_SwiftLintBinary_artifactbundle_zip"
    static let checksum = "c3a1d77647ca18c1b7e9be7dbc6cd4490d26422f28814b76370244ff61970869"
    static let executableChecksum = "52112ece2dfa99c2442a1367f9a365d43784714cf224c3675bf8bc2f18ebd7c8"

    let executable: URL
    let workspace: URL
    let files: [URL]

    static func validate(location: String, revision: String) throws {
        guard RemotePackage.repository(location) == repository, revision == Self.revision else {
            throw ProjectError.unsupported("Unrecognized SwiftLint plugin source or revision. Use Xcode.")
        }
    }

    static func matches(_ file: URL, checksum: String) -> Bool {
        guard
            (try? FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType)
                == .typeRegular, let data = try? Data(contentsOf: file, options: .mappedIfSafe)
        else { return false }
        return hex(SHA256.hash(data: data)) == checksum
    }

    /// Planning never extracts or executes code. Only take one named file
    /// from a verified archive. Check the executable on warm builds too.
    static func tool(
        in scratch: URL, runner: Runner, planning: Bool,
        artifacts: URL = .cachesDirectory.appending(path: "org.swift.swiftpm/artifacts")
    ) throws -> URL {
        let folder = scratch.appending(path: "swiftlint-" + revision)
        let executable = folder.appending(path: "swiftlint")
        let files = FileManager.default
        if !planning, let existing = try? files.attributesOfItem(atPath: folder.path) {
            guard existing[.type] as? FileAttributeType == .typeDirectory,
                matches(executable, checksum: executableChecksum), files.isExecutableFile(atPath: executable.path)
            else { throw ProjectError.unsupported("Invalid SwiftLint staging directory \(folder.path)") }
            return executable
        }
        let archive = artifacts.appending(path: archiveName)
        guard matches(archive, checksum: checksum) else {
            throw ProjectError.unsupported(
                "Missing or invalid SwiftLint 0.65.1 artifact. Resolve packages in Xcode first.")
        }
        guard !planning else { return executable }
        let staging = scratch.appending(path: UUID().uuidString)
        try mkdir(staging)
        defer { try? files.removeItem(at: staging) }
        try runner.run(
            "/usr/bin/unzip",
            ["-qj", archive.path, "SwiftLintBinary.artifactbundle/macos/swiftlint", "-d", staging.path])
        let binary = staging.appending(path: "swiftlint")
        guard matches(binary, checksum: executableChecksum), files.isExecutableFile(atPath: binary.path) else {
            throw ProjectError.unsupported("Invalid macOS SwiftLint executable")
        }
        try files.moveItem(at: staging, to: folder)
        return executable
    }

    init(executable: URL, root: URL, targetDirectory: URL? = nil, sources: [URL]) throws {
        self.executable = executable
        let root = root.resolvingSymlinksInPath().standardizedFileURL
        let files = sources.filter { $0.pathExtension == "swift" }.map {
            $0.resolvingSymlinksInPath().standardizedFileURL
        }
        self.files = files
        func workspace(for directory: URL) throws -> URL {
            var candidate = directory.resolvingSymlinksInPath().standardizedFileURL
            var directory = root
            while true {
                guard candidate.path == root.path || candidate.path.hasPrefix(root.path + "/") else {
                    throw ProjectError.unsupported("SwiftLint sources outside the project or package")
                }
                if FileManager.default.fileExists(atPath: candidate.appending(path: ".swiftlint.yml").path) {
                    directory = candidate
                }
                if candidate.path == root.path { return directory }
                candidate.deleteLastPathComponent()
            }
        }
        if let targetDirectory {
            self.workspace = try workspace(for: targetDirectory)
        } else {
            let directories = Set(files.map { $0.deletingLastPathComponent() })
            let chosen =
                try directories.map { try workspace(for: $0) }.min { $0.pathComponents.count < $1.pathComponents.count }
                ?? root
            guard files.allSatisfy({ $0.path.hasPrefix(chosen.path + "/") }) else {
                throw ProjectError.unsupported("SwiftLint sources require different working directories")
            }
            self.workspace = chosen
        }
    }

    func run(in work: URL, runner: Runner, consent: ScriptConsent) throws {
        guard !files.isEmpty else { return }
        try consent.require(Self.product, in: runner.owner ?? "target")
        var args = ["lint", "--quiet", "--force-exclude"]
        if ProcessInfo.processInfo.environment["CI_XCODE_CLOUD"] == "TRUE" {
            args.append("--no-cache")
        } else {
            let cache = work.appending(path: "SwiftLint/Cache")
            try mkdir(cache)
            args += ["--cache-path", cache.path]
        }
        print("[script] \(runner.owner ?? "target") \(Self.product)")
        let invocation = Runner(
            directory: workspace, verbose: runner.verbose, trace: runner.trace, owner: runner.owner, job: runner.job)
        _ = try invocation.execute(
            executable.path, args + files.map(\.path), capture: false,
            environment: ["BUILD_WORKSPACE_DIRECTORY": workspace.path], script: true)
    }
}
