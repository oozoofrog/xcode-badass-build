import Foundation

extension BuildTarget {
    func sdkLinkDigest() throws -> String {
        // Preserve existing tuning profiles for targets without SDK library stubs.
        let weak = linkage.weakInputs
        if !weak.isEmpty { return try digest([frameworks, sdkLibraries, weak]) }
        return try sdkLibraries.isEmpty ? digest(frameworks) : digest([frameworks, sdkLibraries])
    }
}

/// Weak is a property of a link edge, never of the binary used for imports or embedding.
/// A required edge wins if multiple static dependencies contribute the same library.
struct Linkage: Sendable {
    private var weak = [String: Bool]()

    var weakInputs: [String] { weak.filter(\.value).keys.sorted() }

    mutating func record(_ key: String, weak optional: Bool) {
        weak[key] = optional && weak[key] != false
    }

    mutating func merge(_ other: Linkage) {
        weak.merge(other.weak) { $0 && $1 }
    }

    func framework(_ name: String) -> [String] {
        weak[name + ".framework"] == true
            ? ["-Xlinker", "-weak_framework", "-Xlinker", name] : ["-framework", name]
    }

    func library(_ name: String) -> [String] {
        weak["-l" + name] == true ? ["-Xlinker", "-weak-l" + name] : ["-l" + name]
    }

    func file(_ binary: URL, product: String? = nil) -> [String] {
        weak[product ?? binary.path] == true
            ? ["-Xlinker", "-weak_library", "-Xlinker", binary.path] : [binary.path]
    }
}

enum SDKLink: Equatable {
    case framework(String)
    case library(String)

    /// Inventory checks only the reference shape. Planning has the selected SDK and
    /// must verify that a device path can actually be linked there by name.
    static func resolve(_ ref: PBXObject, sdk: String, sdkRoot: String? = nil) throws -> SDKLink? {
        let link = try parse(ref, sdk: sdk)
        guard case .framework(let name) = link, try ref.string("sourceTree") == "DEVELOPER_DIR" else {
            return link
        }
        let root: String
        if let sdkRoot, sdkRoot.hasPrefix("/") {
            root = sdkRoot
        } else {
            root = try Runner(directory: URL(fileURLWithPath: "/"), verbose: false)
                .execute("/usr/bin/xcrun", ["--sdk", sdk, "--show-sdk-path"], capture: true)
        }
        var directory: ObjCBool = false
        let path = root + "/System/Library/Frameworks/\(name).framework"
        guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue else {
            throw ProjectError.unsupported("Missing \(name).framework in active SDK \(sdk)")
        }
        return link
    }

    static func parse(_ ref: PBXObject, sdk: String) throws -> SDKLink? {
        guard ref.isa == "PBXFileReference", var path = try ref.string("path") else { return nil }
        switch try ref.string("sourceTree") {
        case "SDKROOT":
            break
        case "DEVELOPER_DIR":
            let platforms = [
                "iphonesimulator": ["iPhoneOS", "iPhoneSimulator"], "watchsimulator": ["WatchOS", "WatchSimulator"],
                "appletvsimulator": ["AppleTVOS", "AppleTVSimulator"], "xrsimulator": ["XROS", "XRSimulator"],
                "macosx": ["MacOSX"],
            ]
            func prefix(_ name: String) -> String { "Platforms/\(name).platform/Developer/SDKs/\(name).sdk/" }
            guard let active = platforms[sdk],
                let platform = platforms.values.joined().first(where: { path.hasPrefix(prefix($0)) })
            else { return nil }
            path.removeFirst(prefix(platform).count)
            guard active.contains(platform) || path.hasPrefix("System/Library/Frameworks/") else { return nil }
        default:
            return nil
        }
        if let match = path.wholeMatch(of: #/System/Library/Frameworks/([A-Za-z_][A-Za-z0-9_]*)\.framework/#) {
            return .framework(String(match.1))
        }
        if let match = path.wholeMatch(of: #/usr/lib/lib([A-Za-z0-9_+]+(?:\.[A-Za-z0-9_+]+)*)\.tbd/#) {
            return .library(String(match.1))
        }
        return nil
    }
}
