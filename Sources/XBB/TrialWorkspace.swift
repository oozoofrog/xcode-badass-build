import Foundation

enum ProbeKind: String, Codable { case declaration, body }

/// A body trial uses the same declaration and equal-length literals in both
/// revisions. Verify the old literal disappears as well as the new one arriving.
struct TrialProbe: Sendable {
    let kind: ProbeKind
    private let suffix = String(UUID().uuidString.filter { $0 != "-" }.prefix(14)).lowercased()
    var marker: String { "xbbProbe" + suffix }
    var control: String { "xbbClean" + suffix }
    var function: String { kind == .body ? "xbbTrial" + suffix : marker }

    func source(_ original: Data, edited: Bool) -> Data {
        let newline = original.last == 10 ? "\n" : "\n\n"
        let declaration: String
        switch kind {
        case .declaration:
            guard edited else { return original }
            declaration = "public func \(function)() -> Int32 { 1 }"
        case .body:
            declaration = """
                public func \(function)() -> Swift.UnsafePointer<Swift.UInt8> {
                    let value: Swift.StaticString = "\(edited ? marker : control)"
                    return value.utf8Start
                }
                """
        }
        return original + Data("\(newline)@_cdecl(\"\(function)\")\n\(declaration)\n".utf8)
    }

    func verify(_ image: Data, edited: Bool) throws -> Bool {
        let present = image.range(of: Data(marker.utf8)) != nil
        guard present == edited, kind == .declaration || (image.range(of: Data(control.utf8)) != nil) == !edited
        else { throw TrialFailure.markerMismatch }
        return present
    }
}

struct TrialWorkspace: Sendable {
    let project: URL
    let probe: TrialProbe
    private let revisions: Revisions

    private enum Revisions: Sendable {
        case files(URL, original: Data, clean: Data, edited: Data)
        case git(TrialGit, clean: String, edited: String)
    }

    private static let excluded = [".git", ".build", ".xbb", ".xbb-state", "deriveddata"]

    init(project original: URL, directory: URL, source: URL, requiresGit: Bool, kind: ProbeKind = .declaration) throws {
        guard original.isFileURL, directory.isFileURL, source.isFileURL, source.pathExtension.lowercased() == "swift"
        else {
            throw BuildError("Trial workspace paths must be local and the edit must target a Swift source file.")
        }
        let files = FileManager.default
        let inputRoot = original.standardizedFileURL.deletingLastPathComponent()
        let projectRoot = inputRoot.resolvingSymlinksInPath()
        let inputSource = source.standardizedFileURL
        guard
            let sourcePath = Self.relativePath(inputSource, under: inputRoot)
                ?? Self.relativePath(inputSource, under: projectRoot)
        else {
            throw BuildError("Trial source \(source.path) is outside \(projectRoot.path).")
        }
        try Self.requireFile(sourcePath, in: projectRoot, type: .typeRegular)
        try Self.requireFile([original.lastPathComponent], in: projectRoot, type: .typeDirectory)

        let cloneRoot: URL
        let originalGit = TrialGit(directory: projectRoot)
        var head: String?
        var useSparseCheckout = false
        if requiresGit {
            try originalGit.requireClean()
            let revision = try originalGit.run(["rev-parse", "--verify", "HEAD^{commit}"])
            head = revision
            cloneRoot = URL(fileURLWithPath: try originalGit.run(["rev-parse", "--show-toplevel"]))
                .resolvingSymlinksInPath()
            let entries = try originalGit.run(["ls-tree", "-r", "-z", "--full-tree", revision])
            for entry in entries.split(separator: "\0") {
                let columns = entry.split(separator: "\t", maxSplits: 1)
                guard columns.count == 2 else { throw BuildError("Invalid Git tree entry in \(cloneRoot.path).") }
                guard !columns[0].hasPrefix("120000 "), !columns[0].hasPrefix("160000 ") else {
                    throw BuildError("Trial checkout cannot contain a symbolic link or submodule at \(columns[1]).")
                }
                useSparseCheckout =
                    useSparseCheckout
                    || columns[1].split(separator: "/").dropLast().contains { Self.excluded.contains($0.lowercased()) }
            }
        } else {
            cloneRoot = projectRoot
        }
        guard let projectPrefix = Self.relativePath(projectRoot, under: cloneRoot) else {
            throw BuildError("Trial project \(original.path) is outside \(cloneRoot.path).")
        }
        let parent = directory.standardizedFileURL.deletingLastPathComponent().resolvingSymlinksInPath()
        let scratch = parent.appendingPathComponent(directory.standardizedFileURL.lastPathComponent, isDirectory: true)
        let scratchComponents = scratch.pathComponents.map { $0.lowercased() }
        guard !scratchComponents.starts(with: cloneRoot.pathComponents.map { $0.lowercased() }) else {
            throw BuildError("Trial scratch directory must be outside \(cloneRoot.path).")
        }
        if let type = try Self.fileType(scratch) {
            guard type == .typeDirectory, try files.contentsOfDirectory(atPath: scratch.path).isEmpty else {
                throw BuildError("Trial scratch directory must be empty at \(scratch.path).")
            }
        } else {
            try files.createDirectory(
                at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        let checkout = scratch.appendingPathComponent("checkout", isDirectory: true)
        try files.createDirectory(at: checkout, withIntermediateDirectories: false)
        var ready = false
        defer { if !ready { try? files.removeItem(at: checkout) } }
        let copiedProjectRoot = Self.appending(projectPrefix, to: checkout)
        let copiedSource = Self.appending(sourcePath, to: copiedProjectRoot)
        project = copiedProjectRoot.appendingPathComponent(original.lastPathComponent)
        probe = TrialProbe(kind: kind)

        if let head {
            _ = try TrialGit(directory: scratch).run([
                "clone", "--shared", "--local", "--no-checkout", "--quiet", "--", cloneRoot.path, checkout.path,
            ])
            let git = TrialGit(directory: checkout)
            try Self.requireIsolatedCheckout(git)
            if useSparseCheckout {
                let patterns = ["/*"] + [".build", ".xbb", ".xbb-state", "DerivedData"].map { "!**/\($0)/" }
                _ = try git.run(["sparse-checkout", "set", "--no-cone"] + patterns)
            }
            try git.checkout(head)
            try Self.copyTools(from: projectRoot, to: copiedProjectRoot, checkout: checkout)
            try Self.requireFile(projectPrefix + sourcePath, in: checkout, type: .typeRegular)
            try Self.requireFile(projectPrefix + [original.lastPathComponent], in: checkout, type: .typeDirectory)
            let initial = try Data(contentsOf: copiedSource)
            let gitSource = (projectPrefix + sourcePath).joined(separator: "/")
            func commit(_ data: Data) throws -> String {
                try data.write(to: copiedSource, options: .atomic)
                _ = try git.run(["add", "--", gitSource])
                _ = try git.run([
                    "-c", "user.name=XBB", "-c", "user.email=xbb@localhost", "commit",
                    "--no-gpg-sign", "--quiet", "-m", "XBB disposable incremental trial",
                ])
                return try git.run(["rev-parse", "--verify", "HEAD"])
            }
            let clean = try kind == .body ? commit(probe.source(initial, edited: false)) : head
            let edited = try commit(probe.source(initial, edited: true))
            // The untouched tree is compared with the caller before any trial.
            try git.checkout(head)
            try git.requireClean()
            revisions = .git(git, clean: clean, edited: edited)
        } else {
            try Self.copyTree(from: projectRoot, into: checkout)
            let initial = try Data(contentsOf: copiedSource)
            revisions = .files(
                copiedSource, original: initial, clean: probe.source(initial, edited: false),
                edited: probe.source(initial, edited: true))
        }
        ready = true
    }

    func setEdited(_ edited: Bool) throws {
        switch revisions {
        case .files(let source, let original, let clean, let probe):
            guard source.path == source.resolvingSymlinksInPath().path, try Self.fileType(source) == .typeRegular else {
                throw BuildError("Trial source is no longer a regular file at \(source.path).")
            }
            let current = try Data(contentsOf: source)
            guard current == original || current == clean || current == probe else {
                throw BuildError("Trial source changed outside XBB at \(source.path).")
            }
            let next = edited ? probe : clean
            if next != current { try next.write(to: source, options: .atomic) }
        case .git(let git, let clean, let probe):
            try Self.requireIsolatedCheckout(git)
            try git.requireClean()
            try git.checkout(edited ? probe : clean)
        }
    }

    private static func relativePath(_ url: URL, under root: URL) -> [String]? {
        guard url.pathComponents.starts(with: root.pathComponents) else { return nil }
        return Array(url.pathComponents.dropFirst(root.pathComponents.count))
    }

    private static func appending(_ path: [String], to root: URL) -> URL {
        path.reduce(root) { $0.appendingPathComponent($1) }
    }

    private static func fileType(_ url: URL) throws -> FileAttributeType? {
        do {
            return try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private static func requireFile(_ path: [String], in root: URL, type: FileAttributeType) throws {
        var current = root
        for (index, component) in path.enumerated() {
            current = current.appendingPathComponent(component)
            let expected = index == path.count - 1 ? type : .typeDirectory
            guard !excluded.contains(component.lowercased()), try fileType(current) == expected else {
                throw BuildError("Unsafe or missing trial path \(current.path).")
            }
        }
        guard !path.isEmpty else { throw BuildError("Expected a path inside \(root.path).") }
    }

    private static func copyTree(from source: URL, into target: URL) throws {
        let files = FileManager.default
        for child in try files.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
            let name = child.lastPathComponent
            if excluded.contains(name.lowercased()) { continue }
            let destination = target.appendingPathComponent(name)
            switch try fileType(child) {
            case .typeRegular:
                try files.copyItem(at: child, to: destination)
            case .typeDirectory:
                guard try fileType(destination) == nil else {
                    throw BuildError("Duplicate trial destination \(destination.path).")
                }
                try files.createDirectory(at: destination, withIntermediateDirectories: false)
                try copyTree(from: child, into: destination)
            default:
                throw BuildError("Trial input must be a regular file or directory at \(child.path).")
            }
        }
    }

    private static func requireIsolatedCheckout(_ git: TrialGit) throws {
        let root = git.directory
        guard root.path == root.resolvingSymlinksInPath().path,
            try fileType(root.appendingPathComponent(".git")) == .typeDirectory,
            try URL(fileURLWithPath: git.run(["rev-parse", "--show-toplevel"])).resolvingSymlinksInPath().path
                == root.path
        else {
            throw BuildError("Trial Git checkout is no longer isolated at \(root.path).")
        }
    }

    private static func copyTools(from source: URL, to projectRoot: URL, checkout: URL) throws {
        let tools = source.appendingPathComponent(".tools")
        guard let type = try fileType(tools) else { return }
        guard type == .typeDirectory else { throw BuildError("Unsafe trial tools location \(tools.path).") }
        let swiftlint = tools.appendingPathComponent("swiftlint")
        guard let swiftlintType = try fileType(swiftlint) else { return }
        guard swiftlintType == .typeDirectory else {
            throw BuildError("Unsafe trial tools location \(swiftlint.path).")
        }
        let destination = projectRoot.appendingPathComponent(".tools/swiftlint")
        guard try fileType(destination) == nil else { return }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try copyTree(from: swiftlint, into: destination)
        let exclude = checkout.appendingPathComponent(".git/info/exclude")
        var data = (try? Data(contentsOf: exclude)) ?? Data()
        data.append(Data("\n.tools/swiftlint/\n".utf8))
        try data.write(to: exclude, options: .atomic)
    }
}

private struct TrialGit: Sendable {
    let directory: URL

    func checkout(_ revision: String) throws {
        _ = try run(["checkout", "--quiet", "--detach", revision])
    }

    func requireClean() throws {
        let status = try run(["status", "--porcelain=v1", "--untracked-files=normal"])
        guard status.isEmpty else { throw BuildError("Trial requires a clean Git worktree at \(directory.path).") }
    }

    func run(_ arguments: [String]) throws -> String {
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        command.currentDirectoryURL = directory
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        command.environment = environment
        command.arguments = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false"] + arguments
        let output = Pipe()
        command.standardOutput = output
        command.standardError = output
        try command.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        command.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard command.terminationStatus == 0 else {
            throw BuildError("Git trial command failed in \(directory.path). \(text)")
        }
        return text
    }
}
