import CryptoKit
import Darwin
import Foundation

public struct MarkerInfo: Sendable, Equatable {
    public let created: String?
    public let source: String?
    public let mtime: Date

    public init(created: String?, source: String?, mtime: Date) {
        self.created = created
        self.source = source
        self.mtime = mtime
    }
}

public struct ManagedDirectory: Sendable, Equatable {
    public let project: String
    public let purpose: String
    public let path: String
    public let markerPath: String
    public let marker: MarkerInfo

    public var key: String { "\(project)/\(purpose)" }

    public init(project: String, purpose: String, path: String, markerPath: String, marker: MarkerInfo) {
        self.project = project
        self.purpose = purpose
        self.path = path
        self.markerPath = markerPath
        self.marker = marker
    }
}

public enum Paths {
    /// Strict identifier check: `^[A-Za-z0-9][A-Za-z0-9._-]*$` (also rejects `.` and `..`).
    public static func validateName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != ".." else {
            throw EyebuildError.message("invalid name '\(name)' (use letters, digits, . _ -)")
        }
        let scalars = Array(name.unicodeScalars)
        guard isASCIIAlphaNum(scalars[0]) else {
            throw EyebuildError.message("invalid name '\(name)' (use letters, digits, . _ -)")
        }
        for s in scalars.dropFirst() {
            if !(isASCIIAlphaNum(s) || s == "." || s == "_" || s == "-") {
                throw EyebuildError.message("invalid name '\(name)' (use letters, digits, . _ -)")
            }
        }
    }

    private static func isASCIIAlphaNum(_ s: UnicodeScalar) -> Bool {
        (s >= "A" && s <= "Z") || (s >= "a" && s <= "z") || (s >= "0" && s <= "9")
    }

    /// Checks whether `/Volumes/InternalFast` (or another mount path) is genuinely mounted via `statfs`.
    public static func isVolumeMounted(at mountPoint: String = EyebuildConfig.defaultVolume) -> Bool {
        var st = statfs()
        guard statfs(mountPoint, &st) == 0 else { return false }
        let mntOn = withUnsafePointer(to: &st.f_mntonname) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cstr in
                String(cString: cstr)
            }
        }
        return realpathOrStandardized(mntOn) == realpathOrStandardized(mountPoint)
    }

    /// Enforces volume policy and creates `$ROOT`.
    public static func requireRoot(_ config: EyebuildConfig) throws -> String {
        if !config.explicitRoot {
            guard isVolumeMounted(at: EyebuildConfig.defaultVolume) else {
                throw EyebuildError.volumeNotMounted(EyebuildConfig.defaultVolume)
            }
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: config.rootPath) {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: config.rootPath, isDirectory: &isDir), isDir.boolValue else {
                throw EyebuildError.message("build root is not a directory: \(config.rootPath)")
            }
        } else {
            do {
                try fm.createDirectory(atPath: config.rootPath, withIntermediateDirectories: true)
            } catch {
                throw EyebuildError.message("cannot create build root: \(config.rootPath) (\(error.localizedDescription))")
            }
        }
        guard access(config.rootPath, W_OK | X_OK) == 0 else {
            throw EyebuildError.message("build root is not writable: \(config.rootPath)")
        }
        return realpathOrStandardized(config.rootPath)
    }

    /// Available disk space in GiB for the filesystem backing `path`.
    public static func freeGB(at path: String) -> Int? {
        let probe = existingAncestor(of: path)
        var st = statfs()
        guard statfs(probe, &st) == 0 else { return nil }
        let bytes = UInt64(st.f_bavail) * UInt64(st.f_bsize)
        return Int(bytes / (1024 * 1024 * 1024))
    }

    /// Resolves project name: explicit override -> git common dir parent basename -> cwd basename.
    public static func resolveProjectName(override: String?, cwd: String = FileManager.default.currentDirectoryPath) throws -> String {
        let raw: String
        if let override, !override.isEmpty {
            raw = override
        } else if let gitCommon = gitCommonDir(cwd: cwd) {
            raw = URL(fileURLWithPath: gitCommon).deletingLastPathComponent().lastPathComponent
        } else {
            raw = URL(fileURLWithPath: cwd).lastPathComponent
        }
        try validateName(raw)
        return raw
    }

    public static func gitCommonDir(cwd: String) -> String? {
        if let checkout = Checkout(cwd) { return checkout.common.path }
        return git(cwd, ["rev-parse", "--path-format=absolute", "--git-common-dir"])
    }

    public static func gitTopLevel(cwd: String) -> String? {
        Checkout(cwd)?.root.path ?? git(cwd, ["rev-parse", "--show-toplevel"])
    }

    static func gitContext(cwd: String) -> GitContext {
        if let checkout = Checkout(cwd), let context = checkout.context { return context }
        guard let head = git(cwd, ["rev-parse", "--short=10", "HEAD"]) else { return GitContext() }
        return GitContext(head: head, branch: git(cwd, ["symbolic-ref", "--short", "HEAD"]))
    }

    private static func git(_ cwd: String, _ arguments: [String]) -> String? {
        guard mayHaveRepository(cwd) else { return nil }
        guard let output = GitProbe(cwd: cwd, arguments: arguments).finish() else { return nil }
        let value = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// Only reached when the checkout fast path could not answer. A bare repository
    /// has a HEAD but no .git entry. Leave unusual layouts and errors to Git.
    private static func mayHaveRepository(_ cwd: String) -> Bool {
        guard getenv("GIT_DIR") == nil, getenv("GIT_COMMON_DIR") == nil, getenv("GIT_WORK_TREE") == nil,
            let resolved = realpath(cwd, nil)
        else { return true }
        defer { free(resolved) }
        var directory = URL(fileURLWithFileSystemRepresentation: resolved, isDirectory: true, relativeTo: nil)
        var info = stat()
        while true {
            for marker in [".git", "HEAD"] {
                if lstat(directory.appendingPathComponent(marker).path, &info) == 0 || errno != ENOENT { return true }
            }
            if directory.path == "/" { return false }
            directory.deleteLastPathComponent()
        }
    }

    private struct Checkout {
        let root: URL
        let common: URL
        let head: String

        private static func read(_ url: URL, limit: Int = 8191) -> String? {
            guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? file.close() }
            var info = stat()
            guard fstat(file.fileDescriptor, &info) == 0, info.st_size > 0, info.st_size <= limit,
                  let data = try? file.read(upToCount: Int(info.st_size)), data.count == info.st_size else { return nil }
            return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        init?(_ cwd: String) {
            guard getenv("GIT_DIR") == nil, getenv("GIT_COMMON_DIR") == nil else { return nil }
            var cursor = URL(fileURLWithPath: cwd, isDirectory: true).resolvingSymlinksInPath()
            while true {
                let dot = cursor.appendingPathComponent(".git")
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: dot.path, isDirectory: &isDir) {
                    let gitDir: URL
                    if isDir.boolValue {
                        gitDir = dot
                    } else {
                        guard let text = Self.read(dot), text.hasPrefix("gitdir: ") else { return nil }
                        gitDir = URL(fileURLWithPath: String(text.dropFirst(8)), isDirectory: true, relativeTo: cursor)
                    }
                    guard let head = Self.read(gitDir.appendingPathComponent("HEAD")) else { return nil }
                    let relative = Self.read(gitDir.appendingPathComponent("commondir")) ?? "."
                    self.common = URL(fileURLWithPath: relative, isDirectory: true, relativeTo: gitDir)
                        .standardizedFileURL.resolvingSymlinksInPath()
                    self.root = cursor
                    self.head = head
                    return
                }
                if cursor.path == "/" { return nil }
                cursor.deleteLastPathComponent()
            }
        }

        var context: GitContext? {
            var branch: String?
            var hash = head
            if head.hasPrefix("ref: refs/heads/") {
                let ref = String(head.dropFirst(5))
                guard !ref.contains("..") else { return nil }
                branch = String(ref.dropFirst("refs/heads/".count))
                if let loose = Self.read(common.appendingPathComponent(ref)) {
                    hash = loose
                } else if let packed = Self.read(common.appendingPathComponent("packed-refs"), limit: 8 * 1024 * 1024),
                          let row = packed.split(separator: "\n").first(where: { $0.hasSuffix(" " + ref) }) {
                    hash = String(row.prefix { $0 != " " })
                } else {
                    return nil
                }
            }
            guard [40, 64].contains(hash.count), hash.allSatisfy(\.isHexDigit) else { return nil }
            return GitContext(head: String(hash.prefix(10)), branch: branch)
        }
    }

    /// Rejects `xcode` (case-insensitively) when used as an ordinary purpose name to protect `xcode-pin` subtrees (P0.4).
    public static func assertPurposeDoesNotCollideWithXcodePins(purpose: String) throws {
        if purpose.lowercased() == "xcode" {
            throw EyebuildError.unsafeOperation("purpose name '\(purpose)' is reserved for `eyebuild xcode-pin` directories")
        }
    }

    /// Computes `<root>/<project>/<purpose>` after validating both names and namespace rules.
    public static func purposeDirectory(
        config: EyebuildConfig,
        projectOverride: String?,
        purpose: String,
        cwd: String = FileManager.default.currentDirectoryPath
    ) throws -> (project: String, purpose: String, path: String) {
        let project = try resolveProjectName(override: projectOverride, cwd: cwd)
        try validateName(purpose)
        try assertPurposeDoesNotCollideWithXcodePins(purpose: purpose)
        let projectPath = (config.rootPath as NSString).appendingPathComponent(project)
        let purposePath = (projectPath as NSString).appendingPathComponent(purpose)
        return (project, purpose, purposePath)
    }

    /// Returns true if the path itself is a symbolic link (via `lstat`).
    public static func isSymlink(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    /// Verifies no symlink components exist at project or purpose level and realpath stays inside `realpath(root)`.
    public static func assertStrictContainment(rootPath: String, projectPath: String, purposePath: String) throws {
        if isSymlink(projectPath) {
            throw EyebuildError.unsafeOperation("refusing to traverse symlinked project directory '\(projectPath)'")
        }
        if isSymlink(purposePath) {
            throw EyebuildError.unsafeOperation("refusing to operate on symlinked purpose directory '\(purposePath)'")
        }
        let realRoot = realpathOrStandardized(rootPath)
        let realPurpose = realpathOrStandardized(purposePath)
        let prefix = realRoot.hasSuffix("/") ? realRoot : realRoot + "/"
        guard realPurpose.hasPrefix(prefix), realPurpose != realRoot else {
            throw EyebuildError.unsafeOperation("refusing to operate outside build root: '\(purposePath)'")
        }
        // Ensure depth is exactly 2 beneath root (<project>/<purpose>)
        let relative = String(realPurpose.dropFirst(prefix.count))
        let components = relative.split(separator: "/")
        guard components.count == 2 else {
            throw EyebuildError.unsafeOperation("refusing to operate on non-purpose path '\(purposePath)'")
        }
    }

    /// Failure-atomic purpose directory creation & marker refresh (fixes P0.1 & P0.3).
    public static func ensurePurposeDirectory(
        config: EyebuildConfig,
        projectOverride: String?,
        purpose: String,
        cwd: String = FileManager.default.currentDirectoryPath
    ) throws -> (project: String, purpose: String, path: String, existed: Bool) {
        let rootReal = try requireRoot(config)
        let resolved = try purposeDirectory(config: config, projectOverride: projectOverride, purpose: purpose, cwd: cwd)
        let projectPath = (rootReal as NSString).appendingPathComponent(resolved.project)
        let purposePath = (projectPath as NSString).appendingPathComponent(resolved.purpose)

        if isSymlink(projectPath) {
            throw EyebuildError.unsafeOperation("refusing to use symlinked project directory '\(projectPath)'")
        }
        if isSymlink(purposePath) {
            throw EyebuildError.unsafeOperation("refusing to use symlinked purpose directory '\(purposePath)'")
        }

        let fm = FileManager.default
        let markerPath = (purposePath as NSString).appendingPathComponent(EyebuildConfig.markerFilename)
        var isDir: ObjCBool = false
        let alreadyExists = fm.fileExists(atPath: purposePath, isDirectory: &isDir)

        if alreadyExists {
            guard isDir.boolValue else {
                throw EyebuildError.unsafeOperation("path exists and is not a directory: '\(purposePath)'")
            }
            if isSymlink(markerPath) {
                throw EyebuildError.unsafeOperation("refusing symlinked marker '\(markerPath)'")
            }
            if !fm.fileExists(atPath: markerPath) {
                // P0.3: Do not silently adopt an existing non-empty unmarked directory!
                let entries = (try? fm.contentsOfDirectory(atPath: purposePath)) ?? []
                if !entries.isEmpty {
                    throw EyebuildError.unsafeOperation("'\(purposePath)' already exists without .eyebuild marker; refusing to adopt unmanaged directory")
                }
            }
        } else {
            do {
                try fm.createDirectory(atPath: purposePath, withIntermediateDirectories: true)
            } catch {
                throw EyebuildError.message("cannot create purpose directory '\(purposePath)': \(error.localizedDescription)")
            }
        }

        try assertStrictContainment(rootPath: rootReal, projectPath: projectPath, purposePath: purposePath)

        if !fm.fileExists(atPath: markerPath) {
            let created = iso8601UTCNow()
            let content = "created=\(created)\nsource=\(cwd)\n"
            do {
                try atomicWrite(content, to: markerPath)
            } catch {
                throw EyebuildError.message("cannot write marker '\(markerPath)': \(error.localizedDescription)")
            }
        } else {
            do {
                try touchFile(markerPath)
            } catch {
                throw EyebuildError.message("cannot update marker '\(markerPath)': \(error.localizedDescription)")
            }
        }

        // Verify directory & marker genuinely exist before returning
        guard fm.fileExists(atPath: markerPath) else {
            throw EyebuildError.message("marker verification failed for '\(purposePath)'")
        }

        // Preserve user-visible path shape (`config.rootPath/<project>/<purpose>`)
        let visiblePath = (config.rootPath as NSString)
            .appendingPathComponent(resolved.project)
            .appending("/\(resolved.purpose)")
        return (resolved.project, resolved.purpose, visiblePath, alreadyExists)
    }

    public static func touchMarker(in purposePath: String) {
        let markerPath = (purposePath as NSString).appendingPathComponent(EyebuildConfig.markerFilename)
        guard !isSymlink(markerPath), FileManager.default.fileExists(atPath: markerPath) else { return }
        try? touchFile(markerPath)
    }

    public static func readMarker(at markerPath: String) -> MarkerInfo? {
        guard !isSymlink(markerPath) else { return nil }
        var st = stat()
        guard lstat(markerPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        let mtime = Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9)
        var created: String?
        var source: String?
        if let text = try? String(contentsOfFile: markerPath, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                if line.hasPrefix("created=") {
                    created = String(line.dropFirst("created=".count))
                } else if line.hasPrefix("source=") {
                    source = String(line.dropFirst("source=".count))
                }
            }
        }
        return MarkerInfo(created: created, source: source, mtime: mtime)
    }

    /// Enumerates all managed `<root>/<project>/<purpose>` directories with valid non-symlink `.eyebuild` markers.
    public static func managedDirectories(config: EyebuildConfig, projectFilter: String? = nil) throws -> [ManagedDirectory] {
        let fm = FileManager.default
        if let projectFilter {
            try validateName(projectFilter)
        }
        guard fm.fileExists(atPath: config.rootPath) else { return [] }
        let rootReal = realpathOrStandardized(config.rootPath)

        let projectNames: [String]
        if let projectFilter {
            projectNames = [projectFilter]
        } else {
            let entries = (try? fm.contentsOfDirectory(atPath: rootReal)) ?? []
            projectNames = entries.filter { !$0.hasPrefix(".") }.sorted()
        }

        var results: [ManagedDirectory] = []
        for proj in projectNames {
            let projPath = (rootReal as NSString).appendingPathComponent(proj)
            guard !isSymlink(projPath) else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: projPath, isDirectory: &isDir), isDir.boolValue else { continue }

            let purposes = ((try? fm.contentsOfDirectory(atPath: projPath)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
            for purp in purposes {
                if purp.lowercased() == "xcode" { continue }
                let purpPath = (projPath as NSString).appendingPathComponent(purp)
                guard !isSymlink(purpPath) else { continue }
                var pIsDir: ObjCBool = false
                guard fm.fileExists(atPath: purpPath, isDirectory: &pIsDir), pIsDir.boolValue else { continue }
                let markerPath = (purpPath as NSString).appendingPathComponent(EyebuildConfig.markerFilename)
                guard let marker = readMarker(at: markerPath) else { continue }
                results.append(ManagedDirectory(project: proj, purpose: purp, path: purpPath, markerPath: markerPath, marker: marker))
            }
        }
        return results
    }

    /// Computes total allocated disk usage in bytes (matching `du -sk` 512B blocks).
    public static func directoryDiskBytes(at path: String) -> Int64 {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: path, isDirectory: true)
        var total: Int64 = 0
        if let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]),
           let alloc = values.totalFileAllocatedSize ?? values.fileAllocatedSize {
            total += Int64(alloc)
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isRegularFileKey, .isDirectoryKey],
            options: []
        ) else {
            return total
        }
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]) else {
                continue
            }
            if let alloc = values.totalFileAllocatedSize ?? values.fileAllocatedSize {
                total += Int64(alloc)
            }
        }
        return total
    }

    /// Formats byte count matching `du -sh` / PhoneHub `parseEyebuildList` regex (`4.0K`, `23M`, `1.2G`, etc.).
    public static func formatHumanSize(_ bytes: Int64) -> String {
        let b = max(0, bytes)
        let kb = Double(b) / 1024.0
        if b < 1024 {
            return "\(b)B"
        }
        let units: [(Double, String)] = [
            (1024.0 * 1024.0 * 1024.0 * 1024.0, "T"),
            (1024.0 * 1024.0 * 1024.0, "G"),
            (1024.0 * 1024.0, "M"),
            (1024.0, "K"),
        ]
        for (div, suffix) in units {
            if Double(b) >= div {
                let val = Double(b) / div
                if val < 10.0 {
                    return String(format: "%.1f%@", val, suffix)
                } else {
                    return String(format: "%.0f%@", val, suffix)
                }
            }
        }
        return String(format: "%.1fK", kb)
    }

    public static func formatListDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    public static func sha256Hex(_ text: String, prefixLength: Int = 16) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(prefixLength))
    }

    public static func sha1Hex(_ text: String, prefixLength: Int = 8) -> String {
        let digest = Insecure.SHA1.hash(data: Data(text.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(prefixLength))
    }

    public static func realpathOrStandardized(_ path: String) -> String {
        if let cstr = realpath(path, nil) {
            defer { free(cstr) }
            return String(cString: cstr)
        }
        return (path as NSString).standardizingPath
    }

    public static func atomicWrite(_ content: String, to path: String) throws {
        let dir = (path as NSString).deletingLastPathComponent
        let tmp = (dir as NSString).appendingPathComponent(".\((path as NSString).lastPathComponent).tmp.\(getpid()).\(UUID().uuidString.prefix(8))")
        try content.write(toFile: tmp, atomically: false, encoding: .utf8)
        if rename(tmp, path) != 0 {
            let err = errno
            unlink(tmp)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
    }

    public static func touchFile(_ path: String) throws {
        if utimes(path, nil) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    public static func iso8601UTCNow() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date())
    }

    private static func existingAncestor(of path: String) -> String {
        var current = (path as NSString).standardizingPath
        let fm = FileManager.default
        while !current.isEmpty && current != "/" {
            if fm.fileExists(atPath: current) {
                return current
            }
            current = (current as NSString).deletingLastPathComponent
        }
        return "/"
    }
}

/// Wait only at run finish. Drain concurrently so a large dirty tree cannot fill the pipe.
final class GitProbe: @unchecked Sendable {
    private let process = Process()
    private let group = DispatchGroup()
    private let deadline = DispatchTime.now() + .milliseconds(800)
    private var output: Data?

    init(cwd: String, arguments: [String]) {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", cwd] + arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard let pipe = try? Pipe.closeOnExec() else { return }
        process.standardOutput = pipe
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return }
        DispatchQueue.global(qos: .utility).async(group: group) { [self] in
            var data = Data()
            var total = 0
            let input = pipe.fileHandleForReading
            let limit = 8 * 1024 * 1024
            while let chunk = try? input.read(upToCount: 65536), !chunk.isEmpty {
                total += chunk.count
                if total > limit {
                    if process.isRunning { process.terminate() }
                    break
                }
                if arguments.first == "status" {
                    if data.isEmpty { data.append(chunk.prefix(1)) }
                } else {
                    data.append(chunk)
                }
            }
            try? input.close()
            done.wait()
            if total <= limit && process.terminationStatus == 0 { output = data }
        }
    }

    func finish() -> Data? {
        guard group.wait(timeout: deadline) == .success else {
            if process.isRunning { process.terminate() }
            return nil
        }
        return output
    }
}
