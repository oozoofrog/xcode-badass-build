import Darwin
import Foundation
import XBBHost

/// Only Swift source files and files inside project asset catalogs may share
/// inputs this way. Copy phases, SwiftPM inputs and build outputs stay strict.
func projectLink(_ input: URL, top: URL, root: URL) throws -> (file: URL, paths: [String]) {
    let unsupported = ProjectError.unsupported("Unsupported or unresolved project link \(input.path)")
    guard (input == top && input.pathExtension == "swift") || (top.pathExtension == "xcassets" && input != top)
    else { throw unsupported }
    let fm = FileManager.default
    let project = root.resolvingSymlinksInPath()
    let checkout =
        Paths.gitTopLevel(cwd: project.path).map {
            URL(fileURLWithPath: $0, isDirectory: true).resolvingSymlinksInPath()
        } ?? project
    let logical = input.deletingLastPathComponent().standardizedFileURL
    // A project opened via an alias of the checkout can reference a
    // sibling directory. Translate that alias only after verifying it.
    // Never resolve a linked parent inside the checkout as part of this.
    var prefix = root.standardizedFileURL
    var base = project
    if logical.path != prefix.path, !logical.path.hasPrefix(prefix.path + "/"),
        project.path.hasPrefix(checkout.path + "/")
    {
        for _ in checkout.pathComponents.count..<project.pathComponents.count {
            prefix.deleteLastPathComponent()
        }
        if prefix.resolvingSymlinksInPath().path == checkout.path {
            base = checkout
        } else {
            prefix = root.standardizedFileURL
        }
    }
    let parent =
        logical.path == prefix.path
        ? base
        : logical.path.hasPrefix(prefix.path + "/")
            ? base.appending(path: String(logical.path.dropFirst(prefix.path.count + 1)))
            : logical
    guard project.path == checkout.path || project.path.hasPrefix(checkout.path + "/"),
        parent.path == checkout.path || parent.path.hasPrefix(checkout.path + "/"),
        !parent.pathComponents.contains(where: { $0.lowercased() == ".git" })
    else { throw unsupported }
    var ancestor = parent
    while ancestor.path != checkout.path {
        var info = stat()
        guard ancestor.path.hasPrefix(checkout.path + "/"), lstat(ancestor.path, &info) == 0,
            info.st_mode & S_IFMT == S_IFDIR
        else { throw unsupported }
        ancestor.deleteLastPathComponent()
    }
    var file = parent.appending(component: input.lastPathComponent)
    var paths = [String]()
    var seen = Set<String>()
    while true {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { throw unsupported }
        if info.st_mode & S_IFMT == S_IFREG {
            guard !paths.isEmpty, file.pathExtension == input.pathExtension,
                input.resolvingSymlinksInPath().path == file.path
            else { throw unsupported }
            return (file, paths)
        }
        guard info.st_mode & S_IFMT == S_IFLNK, seen.insert(file.path).inserted, paths.count < 32,
            let path = try? fm.destinationOfSymbolicLink(atPath: file.path),
            !path.isEmpty, !path.hasPrefix("/"), !path.hasSuffix("/")
        else { throw unsupported }
        paths.append(path)
        file.deleteLastPathComponent()
        let parts = path.split(separator: "/")
        for (index, part) in parts.enumerated() {
            if part == "." { continue }
            if part == ".." {
                guard file.path != checkout.path else { throw unsupported }
                file.deleteLastPathComponent()
            } else {
                guard part.lowercased() != ".git" else { throw unsupported }
                file.append(component: String(part))
                if index != parts.count - 1 {
                    // Reject directory links even when a later ".." would mask them.
                    guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw unsupported }
                }
            }
        }
    }
}

extension BuildTarget {
    var projectCatalogs: [URL] { resources.filter { $0.pathExtension == "xcassets" } }

    func validateProjectLinks(root: URL, context: PlanContext?) throws {
        func inspect(_ url: URL, top: URL?) throws {
            var info = stat()
            // Preflight does not require files that a declared script may generate.
            guard lstat(url.path, &info) == 0 else {
                if url == top, url.pathExtension == "xcassets", !scripts.contains(where: { !$0.post }) {
                    throw ProjectError.invalid("Missing asset catalog \(url.path)")
                }
                return
            }
            switch info.st_mode & S_IFMT {
            case S_IFLNK:
                guard let top else { throw ProjectError.unsupported("Unsupported project link \(url.path)") }
                _ = try projectLink(url, top: top, root: root)
            case S_IFDIR:
                for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                    try inspect(child, top: top)
                }
            default: break
            }
        }
        context?.stage = .sources
        for url in sources {
            try inspect(url, top: url.pathExtension == "swift" ? url : nil)
        }
        context?.stage = .resources
        for url in resources {
            try inspect(url, top: url.pathExtension == "xcassets" ? url : nil)
        }
        context?.stage = .copy
        for copy in copies { try inspect(copy.source, top: nil) }
    }
}
