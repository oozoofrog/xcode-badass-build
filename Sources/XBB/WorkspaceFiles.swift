import Foundation

enum WorkspaceFiles {
    static func projects(in workspace: URL) throws -> [URL] {
        guard workspace.isFileURL, workspace.pathExtension == "xcworkspace" else {
            throw ProjectError.invalid("Expected an .xcworkspace directory")
        }
        let file = workspace.appending(path: "contents.xcworkspacedata")
        let document: XMLDocument
        do {
            let data = try Data(contentsOf: file)
            guard !data.contains(0), data.range(of: Data("<!DOCTYPE".utf8)) == nil else {
                throw ProjectError.invalid("Expected workspace XML without a DTD")
            }
            document = try XMLDocument(data: data, options: .nodeLoadExternalEntitiesNever)
        } catch {
            throw ProjectError.invalid("Cannot read \(file.path): \(error.localizedDescription)")
        }
        guard let root = document.rootElement(), root.name == "Workspace" else {
            throw ProjectError.invalid("Missing Workspace element in \(file.path)")
        }

        let container = workspace.standardizedFileURL.deletingLastPathComponent()
        var paths = Set<String>()
        var references = [URL]()
        func visit(_ parent: XMLElement, group: URL) throws {
            for case let element as XMLElement in parent.children ?? [] {
                let location = element.attribute(forName: "location")?.stringValue
                switch element.name {
                case "Group":
                    let base = try resolve(location ?? "group:", group: group, container: container)
                    try visit(element, group: base)
                case "FileRef":
                    guard let location, !(element.children ?? []).contains(where: { $0 is XMLElement }) else {
                        throw ProjectError.invalid("Malformed FileRef in \(file.path)")
                    }
                    let url = try resolve(location, group: group, container: container)
                    if url.pathExtension == "xcodeproj" {
                        paths.insert(url.standardizedFileURL.path)
                    } else {
                        references.append(url)
                    }
                default:
                    throw ProjectError.unsupported("Workspace element \(element.name ?? "") in \(file.path)")
                }
            }
        }
        try visit(root, group: container)
        if paths.isEmpty,
            references.contains(where: {
                FileManager.default.fileExists(atPath: $0.appending(path: "Package.swift").path)
            })
        {
            throw ProjectError.unsupported(
                "SwiftPM package workspace. Use swift build or swift test in the package directory.")
        }
        return paths.sorted().map { URL(filePath: $0, directoryHint: .isDirectory) }
    }

    private static func resolve(_ location: String, group: URL, container: URL) throws -> URL {
        guard let separator = location.firstIndex(of: ":") else {
            throw ProjectError.invalid("Missing workspace location prefix in \(location)")
        }
        let path = String(location[location.index(after: separator)...])
        switch location[..<separator] {
        case "group" where !path.hasPrefix("/"):
            return group.appending(path: path, directoryHint: .isDirectory)
        case "container" where !path.hasPrefix("/"):
            return container.appending(path: path, directoryHint: .isDirectory)
        case "absolute" where path.hasPrefix("/"):
            return URL(filePath: path, directoryHint: .isDirectory)
        case "self" where path.isEmpty && container.pathExtension == "xcodeproj":
            return container
        default:
            throw ProjectError.unsupported("Workspace location \(location)")
        }
    }
}
