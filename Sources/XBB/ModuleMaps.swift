import Foundation

/// Tuist module maps and XCFrameworks can refer to original checkout
/// headers, bypassing the framework's staged copies. Clang keys a PCM by its
/// map path and can miss a same-size edit with a restored timestamp. Give
/// just these maps virtual names in their original directories, keeping
/// relative includes and the shared SDK module cache intact.
struct ModuleMaps: Sendable {
    static let prefix = "-fmodule-map-file="
    private var replacements = [String: String]()
    private var originals = [String: URL]()
    private var extra = [String]()
    private var implicit = [String]()

    init() {}

    static func file(_ flag: String, relativeTo root: URL) -> URL {
        URL(fileURLWithPath: String(flag.dropFirst(prefix.count)), relativeTo: root).standardizedFileURL
    }

    static func name(in file: URL) -> String? {
        guard let body = try? String(contentsOf: file, encoding: .utf8),
            let first = body.firstMatch(of: /\bmodule\s+([a-zA-Z_][a-zA-Z_0-9]*)\s*[\{\[]/)
        else { return nil }
        return String(first.1)
    }

    init(_ flags: [String], key: String, root: URL, work: URL, binaries: BinaryModules) throws {
        guard !flags.isEmpty || !binaries.maps.isEmpty else { return }
        var entries = [[String: String]]()
        for flag in Set(flags).union(binaries.maps).sorted() {
            let file = Self.file(flag, relativeTo: root)
            let version = binaries.maps.contains(Self.prefix + file.path) ? binaries.key : key
            let virtual = file.deletingLastPathComponent().appending(
                path: ".xbb-\(version)-\(try digest(file.path)).modulemap")
            replacements[flag] = Self.prefix + virtual.path
            if binaries.maps.contains(flag) { implicit.append(Self.prefix + virtual.path) }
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
        guard !replacements.isEmpty else { return flags }
        let replaced = flags.map { replacements[$0] ?? $0 }
        guard !implicit.isEmpty || replaced != flags else { return flags }
        let overlay = extra + implicit.filter { !replaced.contains($0) }
        return (swift ? overlay.flatMap { ["-Xcc", $0] } : overlay) + replaced
    }

    func inputs(_ paths: [URL]) -> [URL] {
        paths.map { originals[$0.path] ?? $0 }
    }
}
