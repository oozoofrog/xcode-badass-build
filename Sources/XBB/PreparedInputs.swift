import Darwin
import Foundation

struct PreparedInputs {
    typealias OutputMap = [String: [String: String]]
    let sources: [URL]
    let outputs: [URL]
    let fixed: [URL]
    let editable: Set<String>
    let map: OutputMap
    let lists: [String: String]

    init(recipe: PreparedRecipe, work: URL, runner: Runner) throws {
        let base = recipe.objects
        let target = base.deletingLastPathComponent().deletingLastPathComponent()
        let project = target.deletingLastPathComponent().deletingLastPathComponent()
        let sourceList = base.appendingPathComponent("podcasts.SwiftFileList")
        let file = base.appendingPathComponent("podcasts-OutputFileMap.json")
        let original = try JSONDecoder().decode(OutputMap.self, from: Data(contentsOf: file))
        let paths = try words(String(contentsOf: sourceList, encoding: .utf8))
        guard !paths.isEmpty, Set(paths).count == paths.count, Set(paths + [""]) == Set(original.keys)
        else { throw BuildError("Source list does not match the Swift output map") }

        var rebased = OutputMap()
        var replacements = [String: String]()
        for (source, values) in original {
            var row = [String: String]()
            for (kind, path) in values where kind != "index-unit-output-path" {
                let name = URL(fileURLWithPath: path).lastPathComponent
                guard path == base.path + "/" + name, replacements[path] == nil else {
                    throw BuildError("Unexpected or repeated Swift output \(path)")
                }
                row[kind] = work.appendingPathComponent(try component(name)).path
                replacements[path] = row[kind]
            }
            rebased[source] = row
        }
        map = rebased
        sources = paths.map { URL(fileURLWithPath: $0) }
        outputs = try paths.map { path in
            guard let file = rebased[path]?["object"] else { throw BuildError("Missing object for \(path)") }
            return URL(fileURLWithPath: file)
        }

        var frozen = [
            file, sourceList,
            target.appendingPathComponent("podcasts.app.xcent"),
            base.appendingPathComponent("podcasts_const_extract_protocols.json"),
        ]
        // Modules and the header overlay can live outside Products, as can the
        // simulated entitlements and the debug launcher selected by Xcode.
        let inputs = [
            "modulemap", "yaml", "hmap", "sdkstatcache", "modulevalidation", "xcent",
            "der", "txt", "DependencyMetadataFileList", "DependencyStaticMetadataFileList", "xcstrings",
        ]
        let args = recipe.swift + recipe.links.flatMap { $0 } + recipe.metadata + recipe.training
        for arg in args {
            let path = arg.hasPrefix("-fmodule-map-file=") ? String(arg.dropFirst("-fmodule-map-file=".count)) : arg
            guard path.hasPrefix("/") else { continue }
            let url = URL(fileURLWithPath: path)
            guard inputs.contains(url.pathExtension) else { continue }
            frozen.append(url)
            if path.hasSuffix("ExecutorLinkFileList-normal-arm64.txt") {
                let libraries = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
                frozen += libraries.map { URL(fileURLWithPath: String($0)) }
            }
        }
        var fileLists = [String: String]()
        for name in ["podcasts.LinkFileList", "podcasts.SwiftConstValuesFileList"] {
            let url = base.appendingPathComponent(name)
            frozen.append(url)
            let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
            let kind = name.hasSuffix(".LinkFileList") ? "object" : "const-values"
            let expected = Set(original.values.compactMap { $0[kind] })
            guard expected.count == paths.count, expected.isSubset(of: lines), Set(lines).count == lines.count
            else { throw BuildError("Incomplete \(name)") }
            let rewritten = try lines.map { path in
                if expected.contains(path), let new = replacements[path] { return new }
                guard kind == "object", path.hasSuffix(".o"), path.hasPrefix("/") else {
                    throw BuildError("Unexpected entry in \(name)")
                }
                if !path.hasPrefix(recipe.reference.deletingLastPathComponent().path + "/") {
                    frozen.append(URL(fileURLWithPath: path))
                }
                return path
            }
            fileLists[name] = rewritten.joined(separator: "\n") + "\n"
        }
        lists = fileLists

        let root = runner.directory.path + "/"
        let tracked = try runner.execute("/usr/bin/git", ["ls-files", "-z", "--", "podcasts"], capture: true)
        var allowed = Set(tracked.split(separator: "\0").map { root + $0 }).intersection(paths)
        guard
            let entries = FileManager.default.enumerator(
                at: project, includingPropertiesForKeys: nil,
                errorHandler: { _, _ in false })
        else { throw BuildError("Cannot inspect other targets") }
        var otherLists = [URL]()
        for case let url as URL in entries where url.pathExtension == "SwiftFileList" && url.path != sourceList.path {
            otherLists.append(url)
            allowed.subtract(try words(String(contentsOf: url, encoding: .utf8)))
        }
        let companions = Set([
            "Pocket Casts Watch App", "Pocket Casts App Clip", "NotificationExtension",
            "PodcastsIntents", "NotificationContent", "Share Extension", "WidgetExtension", "PodcastsIntentsUI",
        ])
        guard Set(otherLists.map({ $0.deletingPathExtension().lastPathComponent })) == companions else {
            throw BuildError("Missing prepared companion targets")
        }
        editable = allowed
        fixed = frozen + otherLists.sorted { $0.path < $1.path } + sources.filter { !allowed.contains($0.path) }
    }

    func checkCheckout(_ runner: Runner, initial: Bool) throws {
        let git = "/usr/bin/git"
        let head = try runner.execute(git, ["rev-parse", "HEAD"], capture: true)
        guard head == "0e0d59bfd1eee0cc4085eb9e324a0f601aab0744" else {
            throw BuildError("This experimental recipe requires the pinned Pocket Casts revision")
        }
        let lock = "podcasts.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        let status = try runner.execute(
            git, ["status", "--porcelain=v1", "-z", "--untracked-files=all"], capture: true)
        // Runner trims the leading space on the first unstaged change.
        for item in status.split(separator: "\0") where item != "?? " + lock {
            let path = String(item.drop(while: { $0 == " " }).dropFirst().drop(while: { $0 == " " }))
            guard !initial, item.trimmingCharacters(in: .whitespaces).hasPrefix("M "),
                editable.contains(runner.directory.path + "/" + path)
            else {
                throw BuildError(
                    "Requires a clean initial checkout and subsequent main-only Swift edits. Found \(item)")
            }
        }
        guard
            try Data(contentsOf: runner.directory.appendingPathComponent(lock))
                == Data(contentsOf: runner.directory.appendingPathComponent("Modules/Package.resolved"))
        else { throw BuildError("Prepared Swift package lock changed") }
    }

    func write(to work: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try encoder.encode(map).write(to: work.appendingPathComponent("podcasts-OutputFileMap.json"))
        for (name, content) in lists {
            try content.write(to: work.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
    }
}

/// For local, disposable build outputs only. APFS updates ctime on writes even
/// when a tool restores mtime. Source and recipe files always use content hashes.
func preparedTreeStamp(_ root: URL) throws -> String {
    var volume = statfs()
    guard statfs(root.path, &volume) == 0 else { throw BuildError("Cannot inspect \(root.path)") }
    let apfs = withUnsafeBytes(of: &volume.f_fstypename) { $0.starts(with: "apfs\0".utf8) }
    guard apfs else { return try fingerprint([root], relativeTo: root) }

    var entries = [String]()
    func visit(_ path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw BuildError("Missing prepared output \(path)") }
        let relative = path.dropFirst(root.path.count)
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            // Publishing renames the top directory. Its timestamp can change.
            entries.append("\(relative)\0\(info.st_mode)")
            for child in try FileManager.default.contentsOfDirectory(atPath: path).sorted() {
                try visit(path + "/" + child)
            }
        case S_IFREG:
            let change = info.st_ctimespec
            let modified = info.st_mtimespec
            entries.append(
                "\(relative)\0\(info.st_dev):\(info.st_ino):\(info.st_mode):\(info.st_size):"
                    + "\(change.tv_sec).\(change.tv_nsec):\(modified.tv_sec).\(modified.tv_nsec)")
        default:
            throw BuildError("Unexpected file in prepared outputs: \(path)")
        }
    }
    try visit(root.path)
    return try digest(entries)
}
