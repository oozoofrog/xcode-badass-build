import Foundation

public struct ToolPaths: Sendable {
    private let layout: CacheLayout
    private let file: URL

    public init(layout: CacheLayout, developerDir: String, build: String) {
        self.layout = layout
        file = layout.native(developerDir + "\0" + build).appending(path: "toolpaths.json")
    }

    public func resolve(_ name: String, lookup: () throws -> String) rethrows -> String {
        var paths: [String: String] = [:]
        if layout.safe(file), let data = try? Data(contentsOf: file) {
            paths = (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
        }
        if let path = paths[name], FileManager.default.isExecutableFile(atPath: path) { return path }
        let result = try lookup()
        if result.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: result),
            (try? layout.prepare(file.deletingLastPathComponent())) != nil
        {
            paths[name] = result
            try? JSONEncoder().encode(paths).write(to: file, options: .atomic)
        }
        return result
    }
}
