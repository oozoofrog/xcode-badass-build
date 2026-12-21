import Foundation

/// A module map explicitly passed by Tuist can refer to original checkout
/// headers, bypassing the framework's staged copies. Clang keys a PCM by its
/// map path and can miss a same-size edit with a restored timestamp. Give
/// just these maps virtual names in their original directories, keeping
/// relative includes and the shared SDK module cache intact.
struct ModuleMaps: Sendable {
    static let prefix = "-fmodule-map-file="
    private var replacements = [String: String]()
    private var originals = [String: URL]()
    private var extra = [String]()

    init() {}

    static func file(_ flag: String, relativeTo root: URL) -> URL {
        URL(fileURLWithPath: String(flag.dropFirst(prefix.count)), relativeTo: root).standardizedFileURL
    }

    init(_ flags: [String], key: String, root: URL, work: URL) throws {
        guard !flags.isEmpty else { return }
        var entries = [[String: String]]()
        for flag in flags {
            let file = Self.file(flag, relativeTo: root)
            let virtual = file.deletingLastPathComponent().appending(
                path: ".xbb-\(key)-\(try digest(file.path)).modulemap")
            replacements[flag] = Self.prefix + virtual.path
            if originals.updateValue(file, forKey: virtual.path) == nil {
                entries.append(["type": "file", "name": virtual.path, "external-contents": file.path])
            }
        }
        let overlay = work.appending(path: "module-maps.json")
        let json: [String: Any] = ["version": 0, "use-external-names": false, "roots": entries]
        let data = try JSONSerialization.data(withJSONObject: json, options: .sortedKeys)
        if (try? Data(contentsOf: overlay)) != data { try data.write(to: overlay, options: .atomic) }
        extra = ["-ivfsoverlay", overlay.path]
    }

    func arguments(_ flags: [String], swift: Bool = false) -> [String] {
        guard !replacements.isEmpty, flags.contains(where: { replacements[$0] != nil }) else { return flags }
        let overlay = swift ? extra.flatMap { ["-Xcc", $0] } : extra
        return overlay + flags.map { replacements[$0] ?? $0 }
    }

    func inputs(_ paths: [URL]) -> [URL] {
        paths.map { originals[$0.path] ?? $0 }
    }
}
