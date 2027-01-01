import Darwin
import Foundation

/// A remote package as an Xcode project declares it.
struct RemotePackage: Hashable, Sendable {
    enum Requirement: Hashable, Sendable {
        case exact(String)
        case branch(String)
        case revision(String)
        case range(String, below: String)
    }
    let identity: String
    let requirement: Requirement?
    /// Nil for a dependency of another package. The project may replace its URL, branch or commit.
    let repository: String?

    /// SwiftPM names a remote package after the last component of its URL.
    init(location: String, requirement: Requirement? = nil) {
        var name = location.split { $0 == "/" || $0 == ":" }.last.map(String.init) ?? ""
        if name.hasSuffix(".git") { name.removeLast(4) }
        identity = name.lowercased()
        self.requirement = requirement
        repository = Self.repository(location)
    }

    init(_ dependency: PackageManifest.Dependency.Source) {
        identity = dependency.identity.lowercased()
        requirement = dependency.requirement?.versions
        repository = nil
    }

    /// HTTPS and SSH addresses of one repository are equal.
    static func repository(_ location: String) -> String {
        if location.hasPrefix("file://") {
            return location.hasSuffix("/") ? String(location.dropLast()) : location
        }
        var name = location.lowercased()
        if let scheme = name.range(of: "://") { name.removeSubrange(..<scheme.upperBound) }
        if let user = name.firstIndex(of: "@"), !name[..<user].contains("/") { name.removeSubrange(...user) }
        while name.hasSuffix("/") { name.removeLast() }
        if name.hasSuffix(".git") { name.removeLast(4) }
        return name.replacing(":", with: "/")
    }

    /// Reads the version of project.xcproj and the requirement of project.pbxproj.
    static func requirement(_ fields: [String: String], of location: String) throws -> Requirement {
        func next(_ version: String, major: Bool) -> Requirement {
            let parts = versionComponents(version)
            return .range(version, below: major ? "\(parts[0] + 1).0.0" : "\(parts[0]).\(parts[1] + 1).0")
        }
        var fields = fields
        let kind = fields.removeValue(forKey: "kind")
        switch (kind, fields.count) {
        case (nil, 1), ("exactVersion", 1), ("branch", 1), ("revision", 1):
            if let value = fields["version"] { return .exact(value) }
            if let value = fields["branch"] { return .branch(value) }
            if let value = fields["revision"] { return .revision(value) }
            if let value = fields["up-to-next-major-version"] { return next(value, major: true) }
            if let value = fields["up-to-next-minor-version"] { return next(value, major: false) }
            if let bounds = fields["version-range"]?.split(separator: "..<"), bounds.count == 2 {
                return .range(String(bounds[0]), below: String(bounds[1]))
            }
        case (nil, 2):
            if let low = fields["version-range-min"], let high = fields["version-range-max"] {
                return .range(low, below: high)
            }
        case ("upToNextMajorVersion", 1), ("upToNextMinorVersion", 1):
            if let value = fields["minimumVersion"] { return next(value, major: kind == "upToNextMajorVersion") }
        case ("versionRange", 2):
            if let low = fields["minimumVersion"], let high = fields["maximumVersion"] {
                return .range(low, below: high)
            }
        default: break
        }
        throw ProjectError.unsupported(
            "Version requirement of remote Swift package \(RemotePackage(location: location).identity)")
    }
}

func versionComponents(_ version: String) -> [Int] {
    let release = version.prefix { $0 != "-" && $0 != "+" }
    return Array((release.split(separator: ".").compactMap { Int($0) } + [0, 0, 0]).prefix(3))
}

/// Checks out the exact commits in Xcode's Package.resolved. Xcode owns version
/// selection: a missing or outdated pin is an error here, never a new resolution.
final class RemotePackages {
    private struct Resolved: Decodable {
        struct Pin: Decodable {
            struct State: Decodable { let revision, version, branch: String? }
            let identity, kind, location: String
            let state: State
        }
        let version: Int
        let pins: [Pin]?
    }
    private let file: URL
    let enclosingPackage: URL?
    /// Xcode may replace the file at any time. One plan uses one state of it.
    private let contents: Data?
    private lazy var resolved = contents.map { data in Result { try JSONDecoder().decode(Resolved.self, from: data) } }
    // LocalPackages owns this resolver for one plan only. Always recheck the
    // requirement, even when two products share one verified checkout.
    private var verified = Set<URL>()
    private let trace: BuildTrace?
    private let directory: URL
    /// SwiftPM and Xcode share these bare clones. They usually hold the pinned commit already.
    private let clones: URL

    init(
        project: URL, directory: URL,
        clones: URL = .cachesDirectory.appending(path: "org.swift.swiftpm/repositories"),
        trace: BuildTrace? = nil, enclosingPackage: URL? = nil
    ) {
        let workspace =
            project.pathExtension == "xcworkspace" ? project : project.appending(path: "project.xcworkspace")
        let primary = workspace.appending(path: "xcshareddata/swiftpm/Package.resolved")
        var info = stat()
        // A workspace's own pins always win, even when stale or malformed.
        // Xcode can keep the lock at the package root for an app inside it.
        if project.pathExtension == "xcodeproj", let enclosingPackage,
            lstat(primary.path, &info) == -1, errno == ENOENT,
            lstat(enclosingPackage.appending(path: "Package.resolved").path, &info) == 0,
            info.st_mode & S_IFMT == S_IFREG
        {
            self.enclosingPackage = enclosingPackage
            file = enclosingPackage.appending(path: "Package.resolved")
        } else {
            self.enclosingPackage = nil
            file = primary
        }
        contents = try? Data(contentsOf: file)
        self.directory = directory
        self.clones = clones
        self.trace = trace
    }

    func checkout(
        _ package: RemotePackage, borrowing folders: [URL] = [], hasManifest: (URL) -> Bool = { _ in false }
    ) throws -> URL {
        let name = try component(package.identity)
        let (revision, location) = try pin(package)
        // The commit is part of the path, so a new pin never reuses old sources or objects.
        let parent = directory.appending(path: revision)
        let destination = parent.appending(path: name, directoryHint: .isDirectory)
        if verified.contains(destination) { return destination }
        let files = FileManager.default
        for prior in folders {
            let saved = prior.appending(path: revision).appending(path: name, directoryHint: .isDirectory)
            if verified.contains(saved) { return saved }
            var info = stat()
            let git = Git(directory: saved, trace: trace)
            if saved.resolvingSymlinksInPath().path == saved.path,
                lstat(saved.appending(path: ".git").path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                lstat(saved.appending(path: "Package.swift").path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                lstat(saved.appending(path: ".gitmodules").path, &info) == -1, errno == ENOENT,
                let status = try? git.run([
                    "status", "--porcelain=v2", "--branch", "--untracked-files=normal", "--ignored=matching",
                ]), Self.clean(status, at: revision), hasManifest(saved)
            {
                verified.insert(saved)
                return saved
            }
            // Only our temporary checkout below may be created or replaced.
        }
        if files.fileExists(atPath: destination.path) {
            let git = Git(directory: destination, usesUserConfiguration: true, trace: trace)
            if let status = try? git.run(["status", "--porcelain=v2", "--branch", "--untracked-files=normal"]),
                Self.clean(status, at: revision)
            {
                verified.insert(destination)
                return destination
            }
            try files.removeItem(at: destination)
        }
        let staging = parent.appending(path: "." + UUID().uuidString, directoryHint: .isDirectory)
        try mkdir(staging)
        defer { try? files.removeItem(at: staging) }
        // The person's credentials may be needed for a private package.
        let git = Git(directory: staging, usesUserConfiguration: true, trace: trace)
        _ = try git.run(["init", "--quiet"])
        let local = ((try? files.contentsOfDirectory(atPath: clones.path)) ?? []).sorted()
            .filter { $0.lowercased().hasPrefix(name + "-") }.map { clones.appending(path: $0).path }
        func fetch(_ source: String) throws {
            _ = try git.run(["fetch", "--quiet", "--depth", "1", "--no-tags", "--", source, revision])
        }
        if !local.contains(where: { (try? fetch($0)) != nil }) {
            do { try fetch(location) } catch {
                throw BuildError("Cannot fetch Swift package \(name) at \(revision.prefix(12)). \(error)")
            }
        }
        _ = try git.run(["checkout", "--quiet", "--detach", revision])
        guard try git.run(["rev-parse", "HEAD"]) == revision else {
            throw BuildError("Swift package \(name) is not at its pinned commit")
        }
        guard !files.fileExists(atPath: staging.appending(path: ".gitmodules").path) else {
            throw ProjectError.unsupported("Git submodules in Swift package \(name)")
        }
        try files.moveItem(at: staging, to: destination)
        verified.insert(destination)
        return destination
    }

    static func clean(_ status: String, at revision: String) -> Bool {
        // Porcelain v2 headers start with "# ". All tracked, unmerged
        // and untracked entries have a different record prefix.
        let lines = status.split(separator: "\n")
        return lines.contains(Substring("# branch.oid " + revision)) && lines.allSatisfy { $0.hasPrefix("# ") }
    }

    func pin(_ package: RemotePackage) throws -> (revision: String, location: String) {
        let name = package.identity
        let advice = "Resolve packages in Xcode or with xcodebuild -resolvePackageDependencies first"
        guard let resolved = try resolved?.get() else {
            var info = stat()
            guard lstat(file.path, &info) == -1, errno == ENOENT else {
                throw ProjectError.unsupported("Cannot read \(file.path) for remote Swift package \(name)")
            }
            throw ProjectError.unsupported(
                "Remote Swift package \(name) without \(file.path). \(advice)", request: .packageResolution)
        }
        guard [2, 3].contains(resolved.version), let pins = resolved.pins else {
            throw ProjectError.unsupported("Package.resolved version \(resolved.version)")
        }
        guard let pin = pins.first(where: { $0.identity == name }) else {
            throw ProjectError.unsupported(
                "Remote Swift package \(name) is not in Package.resolved. \(advice)", request: .packageResolution)
        }
        guard pin.kind == "remoteSourceControl", let revision = pin.state.revision,
            revision.wholeMatch(of: /[0-9a-f]{40}|[0-9a-f]{64}/) != nil
        else { throw ProjectError.unsupported("Swift package \(name) is not pinned to a Git commit") }
        let satisfied =
            switch package.requirement {
            case nil: true
            case .exact(let version): pin.state.version == version
            case .branch(let branch): pin.state.branch == branch
            case .revision(let commit): revision == commit
            case .range(let low, let high):
                pin.state.version.map { version in
                    let value = versionComponents(version)
                    // A prerelease comes before its release.
                    guard value != versionComponents(low) || !version.contains("-") || low.contains("-") else {
                        return false
                    }
                    return !value.lexicographicallyPrecedes(versionComponents(low))
                        && value.lexicographicallyPrecedes(versionComponents(high))
                } ?? false
            }
        // Never recommend an automatic resolve for a different repository with the same identity.
        if let repository = package.repository, repository != RemotePackage.repository(pin.location) {
            throw ProjectError.unsupported(
                "Package.resolved does not satisfy the project's requirement for \(name). Check the repository URL")
        }
        guard satisfied || (package.repository == nil && pin.state.version == nil) else {
            throw ProjectError.unsupported(
                "Package.resolved does not satisfy the project's requirement for \(name). \(advice)",
                request: .packageResolution)
        }
        return (revision, pin.location)
    }
}
