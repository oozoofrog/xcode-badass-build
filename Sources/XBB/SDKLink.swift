import Foundation

extension BuildTarget {
    func sdkLinkDigest() throws -> String {
        // Preserve existing tuning profiles for targets without SDK library stubs.
        try sdkLibraries.isEmpty ? digest(frameworks) : digest([frameworks, sdkLibraries])
    }
}

enum SDKLink: Equatable {
    case framework(String)
    case library(String)

    /// Tuist can encode device SDK paths even for a simulator build. Resolve
    /// standard system links by name in the active SDK, never in a vendor directory.
    static func resolve(_ ref: PBXObject, sdk: String) throws -> SDKLink? {
        guard ref.isa == "PBXFileReference", var path = try ref.string("path") else { return nil }
        switch try ref.string("sourceTree") {
        case "SDKROOT":
            break
        case "DEVELOPER_DIR":
            let platforms: [String]
            switch sdk {
            case "iphonesimulator": platforms = ["iPhoneOS", "iPhoneSimulator"]
            case "watchsimulator": platforms = ["WatchOS", "WatchSimulator"]
            case "appletvsimulator": platforms = ["AppleTVOS", "AppleTVSimulator"]
            case "xrsimulator": platforms = ["XROS", "XRSimulator"]
            case "macosx": platforms = ["MacOSX"]
            default: return nil
            }
            let prefixes = platforms.map { "Platforms/\($0).platform/Developer/SDKs/\($0).sdk/" }
            guard let prefix = prefixes.first(where: { path.hasPrefix($0) }) else { return nil }
            path.removeFirst(prefix.count)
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
