import Foundation

enum XCConfig {
    struct Setting {
        let key: String
        let value: String
        let location: String
    }

    static func load(_ file: URL) throws -> [Setting] {
        let includePattern = #/^#include(\?)?[ \t]+"([^"]+)"$/#
        let settingPattern = #/^([A-Za-z_][A-Za-z0-9_]*(?:\[[^\]]*\])*)\s*=(.*)$/#
        var active: [URL] = []
        var settings: [Setting] = []

        func read(_ url: URL, includedAt site: String? = nil, optional: Bool = false) throws {
            let identity = url.resolvingSymlinksInPath()
            guard !active.contains(identity) else {
                let chain = (active + [identity]).map(\.path).joined(separator: " -> ")
                throw ProjectError.invalid("xcconfig include cycle: \(chain)")
            }
            let contents: String
            do {
                contents = try String(contentsOf: url, encoding: .utf8)
            } catch let error as CocoaError where optional && error.code == .fileReadNoSuchFile {
                return
            } catch {
                let prefix = site.map { "\($0): " } ?? ""
                throw ProjectError.invalid("\(prefix)Cannot read xcconfig \(url.path): \(error.localizedDescription)")
            }
            active.append(identity)
            defer { active.removeLast() }

            var lines = contents.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            if lines.last?.isEmpty == true { lines.removeLast() }
            var continuation: (line: Int, text: String)?
            for (index, raw) in lines.enumerated() {
                let uncommented = raw.range(of: "//").map { raw[..<$0.lowerBound] } ?? raw
                let part = uncommented.trimmingCharacters(in: .whitespaces)
                let line = continuation?.line ?? index + 1
                let location = "\(url.path):\(line)"
                let text = continuation.map { $0.text + " " + part } ?? part
                if part.hasSuffix("\\") {
                    continuation = (line, text.dropLast().trimmingCharacters(in: .whitespaces))
                    continue
                }
                continuation = nil
                guard !text.isEmpty else { continue }
                if let include = text.wholeMatch(of: includePattern) {
                    let path = String(include.2)
                    guard !path.hasPrefix("/"), !path.hasPrefix("~"),
                        !path.contains("$("), !path.contains("${")
                    else {
                        throw ProjectError.unsupported("\(location): xcconfig include path \(path)")
                    }
                    let child = url.deletingLastPathComponent().appending(path: path).standardizedFileURL
                    try read(child, includedAt: location, optional: include.1 != nil)
                } else if let assignment = text.wholeMatch(of: settingPattern) {
                    let rawValue = assignment.2
                    let value = (rawValue.last == ";" ? rawValue.dropLast() : rawValue)
                        .trimmingCharacters(in: .whitespaces)
                    settings.append(Setting(key: String(assignment.1), value: value, location: location))
                } else {
                    throw ProjectError.unsupported("\(location): xcconfig syntax \(text)")
                }
            }
            if let continuation {
                throw ProjectError.invalid("\(url.path):\(continuation.line): Unterminated xcconfig continuation")
            }
        }

        try read(file)
        return settings
    }
}
