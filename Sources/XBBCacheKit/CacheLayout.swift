import CryptoKit
import Darwin
import Foundation

public struct CacheLayout: Sendable {
    public let root: URL
    public let limitBytes: Int64

    public init(root: String, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.root = URL(fileURLWithPath: root, isDirectory: true)
        let gb = Int64(environment["XBB_CACHE_LIMIT_GB"] ?? "") ?? 20
        limitBytes = (0...(Int64.max >> 30)).contains(gb) ? gb << 30 : 20 << 30
    }

    public var version: URL { root.appending(path: ".cache/v1") }
    public var manifest: URL { version.appending(path: "MANIFEST.json") }
    public func cas(_ build: String) -> URL { version.appending(path: "cas/\(build)") }
    public func native(_ identity: String) -> URL {
        version.appending(path: "xbb/" + String(Self.sha(Data(identity.utf8)).prefix(16)))
    }
    func statDatabase(_ uuid: String) -> URL { version.appending(path: "stat/\(uuid).db") }

    static func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // Cache children must stay beneath the configured root even in the presence of symlinks.
    func safe(_ url: URL) -> Bool {
        // Foundation may rewrite /private/var to /var only after a path exists.
        // Compare the original spelling and reject traversal before walking up.
        var current = url
        guard current.path.hasPrefix(root.path + "/"), !current.pathComponents.contains("..") else { return false }
        while current.path != root.path {
            var s = stat()
            if lstat(current.path, &s) == 0 {
                if s.st_mode & S_IFMT == S_IFLNK { return false }
            } else if errno != ENOENT {
                return false
            }
            current.deleteLastPathComponent()
        }
        return true
    }

    func prepare(_ directory: URL) throws {
        guard safe(directory), safe(manifest) else { throw CocoaError(.fileWriteNoPermission) }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: manifest.path) {
            let values = ["schema": 1, "createdAt": Int64(Date().timeIntervalSince1970), "limitBytes": limitBytes]
            try JSONEncoder().encode(values).write(to: manifest, options: .atomic)
        }
    }
}
