import Foundation

/// One scope of a modern project: project or target. Keep file assignments in
/// source order, then apply inline settings, including configuration overrides.
struct ModernConfiguration {
    let names: Set<String>
    private let base: [XCConfig.Setting]
    private let plain: [String: Any]
    private let overrides: [String: Any]

    init(
        _ scope: [String: Any], selecting configuration: String, root: URL,
        files: [[String: Any]], projectNames: Set<String>? = nil
    ) throws {
        let key = projectNames == nil ? "configurations" : "specialized-configurations"
        let entries = scope[key] ?? [Any]()
        guard let list = entries as? [Any], projectNames != nil || !list.isEmpty else {
            throw ProjectError.configuration("Expected a nonempty project.xcproj configurations list")
        }
        var names = Set<String>()
        var selectedFile: String?
        for (index, entry) in list.enumerated() {
            let object = entry as? [String: Any]
            guard let name = entry as? String ?? object?["name"] as? String,
                !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw ProjectError.configuration("Invalid name in \(key)[\(index)]") }
            guard names.insert(name).inserted else {
                throw ProjectError.configuration("Duplicate \(name) in \(key)")
            }
            if let projectNames, !projectNames.contains(name) {
                throw ProjectError.configuration("Unknown \(name) in \(key)")
            }
            if let object {
                guard let path = object["file"] as? String,
                    !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    !(path as NSString).isAbsolutePath, !path.hasPrefix("~"),
                    !path.contains("$("), !path.contains("${")
                else { throw ProjectError.configuration("Invalid file for \(name) in \(key)") }
                guard Set(object.keys).isSubset(of: ["name", "file"]) else {
                    throw ProjectError.configuration("Unsupported fields for \(name) in \(key)")
                }
                if name == configuration { selectedFile = path }
            }
        }
        guard projectNames != nil || names.contains(configuration) else {
            throw ProjectError.configuration("Requested \(configuration). Available: \(names.sorted())")
        }
        self.names = names

        let condition = "[config=\(configuration)]"
        if let selectedFile {
            let path = try Self.resolve(selectedFile, in: files)
            let url = root.appending(path: path).standardizedFileURL
            base = try XCConfig.load(url).compactMap { setting in
                guard setting.key.contains("[config=") else { return setting }
                guard setting.key.contains(condition) else { return nil }
                return XCConfig.Setting(
                    key: setting.key.replacingOccurrences(of: condition, with: ""),
                    value: setting.value, location: setting.location)
            }
        } else {
            base = []
        }

        var plain: [String: Any] = [:]
        var overrides: [String: Any] = [:]
        for (key, value) in scope["build-settings"] as? [String: Any] ?? [:] {
            if key.contains("[config=") {
                if key.contains(condition) { overrides[key.replacingOccurrences(of: condition, with: "")] = value }
            } else {
                plain[key] = value
            }
        }
        self.plain = plain
        self.overrides = overrides
    }

    func apply(to resolver: inout BuildSettings, sdk: String) throws {
        try resolver.apply(base, sdk: sdk)
        try resolver.apply(plain, sdk: sdk)
        try resolver.apply(overrides, sdk: sdk)
    }

    // A configuration reference uses navigator names. A named group may
    // point at "." or a different directory on disk.
    private static func resolve(_ reference: String, in files: [[String: Any]]) throws -> String {
        var matches: Set<String> = []
        func visit(_ files: [[String: Any]], prefix: String, directory: String) {
            for file in files {
                let path = file["path"] as? String ?? ""
                let name = file["name"] as? String ?? path
                let logical = prefix + name
                let physical = path.hasPrefix("<") ? path : directory + path
                if file["kind"] as? String == "group" {
                    visit(
                        file["children"] as? [[String: Any]] ?? [],
                        prefix: logical.isEmpty ? "" : logical + "/",
                        directory: physical.isEmpty ? "" : physical + "/")
                } else if logical == reference {
                    matches.insert(physical)
                }
            }
        }
        visit(files, prefix: "", directory: "")
        guard matches.count <= 1 else { throw ProjectError.configuration("Ambiguous file \(reference)") }
        let path = matches.first ?? reference
        if path.hasPrefix("<PROJECT>/") { return String(path.dropFirst(10)) }
        guard !path.hasPrefix("<"), !(path as NSString).isAbsolutePath else {
            throw ProjectError.configuration("Unsupported file location \(path)")
        }
        return path
    }
}
