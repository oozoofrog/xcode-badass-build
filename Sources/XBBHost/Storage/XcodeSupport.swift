import CryptoKit
import Darwin
import Foundation
import XBBCacheKit

public struct XcodeCheckResult: Codable, Sendable, Equatable {
    public let scheme: String
    public let sourceNote: String
    public let symroot: String
    public let objroot: String
    public let sharedPrecompsDir: String
    public let targetCount: Int
    public let problems: [String]
    public let ok: Bool

    public var exitCode: Int32 { ok ? 0 : 3 }

    public var stdout: String {
        var lines = ["scheme: \(scheme)\(sourceNote)"]
        for (key, value) in zip(XcodeSupport.keys, [symroot, objroot, sharedPrecompsDir]) {
            let notes = problems.filter { $0.hasPrefix(key + ": ") }.map { $0.dropFirst(key.count + 2) }
            lines.append("\(key) = \(value)" + (notes.isEmpty ? "" : "  <-- " + notes.joined(separator: ", ")))
        }
        lines += problems.filter { $0.hasPrefix("target ") }
        lines.append(
            ok
                ? "result: OK"
                : "result: FAIL — Xcode would write build products here. Use eyebuild, or run `eyebuild xcode-pin` for an agent-made worktree (ask the owner first for their own checkout)."
        )
        return lines.joined(separator: "\n")
    }
}

public enum XcodeSupport {
    fileprivate static let keys = ["SYMROOT", "OBJROOT", "SHARED_PRECOMPS_DIR"]
    private typealias Settings = [String: Any]

    private struct Container {
        let path: String
        let flag: String
        let folder: String
        let source: String
        let stem: String
        var workspace: String { flag == "-project" ? path + "/project.xcworkspace" : path }
        var settings: String { workspace + "/xcuserdata/\(NSUserName()).xcuserdatad/WorkspaceSettings.xcsettings" }

        init(_ raw: String) throws {
            let url = URL(fileURLWithPath: raw)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw EyebuildError.message("'\(raw)' does not exist")
            }
            switch url.pathExtension {
            case "xcodeproj": flag = "-project"
            case "xcworkspace": flag = "-workspace"
            default: throw EyebuildError.message("'\(raw)' is not a .xcodeproj or .xcworkspace")
            }
            folder = Paths.realpathOrStandardized(url.deletingLastPathComponent().path)
            path = folder + "/" + url.lastPathComponent
            source = Paths.gitTopLevel(cwd: folder) ?? folder
            stem = url.deletingPathExtension().lastPathComponent
        }
    }

    static func plist(_ path: String) -> [String: Any]? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? Settings
    }

    private struct Output {
        let status: Int32
        let data: Data
        let errors: String
        var combined: String { errors + "\n" + String(decoding: data, as: UTF8.self) }
        var detail: String {
            let lines = combined.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            let line =
                lines.first { $0.contains("error:") } ?? errors.split(whereSeparator: \.isNewline).last.map(String.init)
                ?? lines.last
            return line.map { ": " + $0 } ?? ""
        }
    }

    // One reader, joined via DispatchGroup before accessing data.
    private final class ErrorOutput: @unchecked Sendable { var data = Data() }

    private static func xcode(_ args: [String]) throws -> Output {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["xcodebuild"] + args
        var env = ProcessInfo.processInfo.environment
        if env["TMPDIR", default: ""].isEmpty { env["TMPDIR"] = "/tmp" }
        proc.environment = env
        let out = Pipe()
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        try proc.run()
        let errors = ErrorOutput()
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) {
            let data = err.fileHandleForReading.readDataToEndOfFile()
            errors.data = data
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        group.wait()
        return Output(status: proc.terminationStatus, data: data, errors: String(decoding: errors.data, as: UTF8.self))
    }

    private static func pickScheme(_ c: Container) throws -> String {
        let result = try xcode(["-list", "-json", c.flag, c.path])
        guard result.status == 0, let object = try? JSONSerialization.jsonObject(with: result.data) as? Settings else {
            throw EyebuildError.message(
                "failed to list schemes in \(c.path)" + (result.status == 0 ? "" : result.detail))
        }
        let info = (object["project"] ?? object["workspace"]) as? Settings
        guard let schemes = info?["schemes"] as? [String], let first = schemes.first else {
            throw EyebuildError.message("no scheme found in \(c.path); pass one")
        }
        func norm(_ s: String) -> String { s.lowercased().filter { !"-_.".contains($0) } }
        if schemes.contains(c.stem) { return c.stem }
        for suffix in ["", "package"] {
            if let chosen = schemes.first(where: { norm($0) == norm(c.stem) + suffix }) { return chosen }
        }
        return schemes.first { !$0.hasSuffix("Tests") } ?? first
    }

    private static func fallback(_ c: Container) -> Settings {
        let user = plist(c.settings) ?? [:]
        let shared = plist(c.workspace + "/xcshareddata/WorkspaceSettings.xcsettings") ?? [:]
        let prefs = UserDefaults.standard.persistentDomain(forName: "com.apple.dt.Xcode") ?? [:]
        let d = user["DerivedDataLocationStyle"] == nil ? shared : user
        let b = user["BuildLocationStyle"] == nil ? shared : user
        func join(_ base: String, _ path: String) -> String {
            let expanded = (path as NSString).expandingTildeInPath
            return expanded.hasPrefix("/") || base.isEmpty ? expanded : base + "/" + expanded
        }
        let derived: String
        switch d["DerivedDataLocationStyle"] as? String {
        case "AbsolutePath": derived = join("", d["DerivedDataCustomLocation"] as? String ?? "")
        case "WorkspaceRelativePath":
            derived = join(c.folder, d["DerivedDataCustomLocation"] as? String ?? "DerivedData")
        default:
            let custom = prefs["IDECustomDerivedDataLocation"] as? String ?? ""
            derived = join(c.folder, custom.isEmpty ? "~/Library/Developer/Xcode/DerivedData" : custom)
        }
        let local = b["BuildLocationStyle"] as? String == "CustomLocation"
        let custom = local || prefs["IDEBuildLocationStyle"] as? String == "Custom"
        let values = local ? b : prefs
        let prefix = local ? "CustomBuild" : "IDECustomBuild"
        let base: String
        if !custom {
            base = join(derived, c.stem)
        } else {
            switch values[prefix + "LocationType"] as? String {
            case "Absolute": base = ""
            case "RelativeToWorkspace": base = c.folder
            default: base = derived
            }
        }
        func resolve(_ key: String, _ standard: String) -> String {
            join(base, custom ? (values[prefix + key] as? String ?? standard) : standard)
        }
        let obj = resolve("IntermediatesPath", "Build/Intermediates.noindex")
        return [
            "SYMROOT": resolve("ProductsPath", "Build/Products"), "OBJROOT": obj,
            "SHARED_PRECOMPS_DIR": obj + "/PrecompiledHeaders",
        ]
    }

    private static func cacheKey(_ c: Container, scheme: String?, config: EyebuildConfig) -> String? {
        guard let build = CachePlan.xcodeBuildVersion() else { return nil }
        let prefs = UserDefaults.standard.persistentDomain(forName: "com.apple.dt.Xcode") ?? [:]
        let locations = prefs.filter {
            $0.key.contains("BuildLocation") || $0.key.contains("DerivedData")
                || $0.key.hasPrefix("IDECustomBuild")
        }
        guard let data = try? JSONSerialization.data(withJSONObject: locations, options: .sortedKeys) else {
            return nil
        }
        var values = [
            c.path, c.source, scheme ?? "", build, CachePlan.selectedDeveloperDir() ?? "",
            config.rootPath, String(config.explicitRoot), data.base64EncodedString(),
        ]
        let files = [
            c.path + "/project.pbxproj", c.workspace + "/contents.xcworkspacedata",
            c.settings, c.workspace + "/xcshareddata/WorkspaceSettings.xcsettings",
            c.workspace + "/WorkspaceSettings.xcsettings",
        ]
        for path in files {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                values.append(Data(SHA256.hash(data: data)).base64EncodedString())
            } else if FileManager.default.fileExists(atPath: path) {
                return nil
            } else {
                values.append("-")
            }
        }
        return Paths.sha256Hex(values.joined(separator: "\0"), prefixLength: 64)
    }

    public static func check(
        config: EyebuildConfig, container: String, scheme: String?,
        noCache: Bool = false
    ) throws -> XcodeCheckResult {
        let c = try Container(container)
        guard !noCache, config.explicitRoot || Paths.isVolumeMounted(),
            !Paths.isSymlink(config.stateDir), let key = cacheKey(c, scheme: scheme, config: config)
        else {
            return try probe(config, c, scheme)
        }
        let path = config.stateDir + "/xcode-check-" + key + ".json"
        if !Paths.isSymlink(path), let data = FileManager.default.contents(atPath: path),
            let hit = try? JSONDecoder().decode(XcodeCheckResult.self, from: data)
        {
            return hit
        }
        let result = try probe(config, c, scheme)
        if cacheKey(c, scheme: scheme, config: config) == key {
            try? FileManager.default.createDirectory(atPath: config.stateDir, withIntermediateDirectories: true)
            try? JSONEncoder().encode(result).write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        return result
    }

    private static func probe(_ config: EyebuildConfig, _ c: Container, _ scheme: String?) throws -> XcodeCheckResult {
        let chosen = try scheme.flatMap { $0.isEmpty ? nil : $0 } ?? pickScheme(c)
        var valid = false
        var detail = ""
        for action in [[], ["test"]] {
            let result = try xcode(["-showBuildSettings", "-json", c.flag, c.path, "-scheme", chosen] + action)
            if result.status != 0 && result.combined.contains("does not contain a scheme named") {
                throw EyebuildError.message("scheme '\(chosen)' not found in \(c.path)")
            }
            guard result.status == 0, let targets = try? JSONSerialization.jsonObject(with: result.data) as? [Settings]
            else {
                detail = result.detail
                continue
            }
            valid = true
            let settings = targets.map { $0["buildSettings"] as? Settings ?? [:] }
            if settings.contains(where: { !$0.isEmpty }) {
                return inspect(config: config, scheme: chosen, source: c.source, settings: settings)
            }
        }
        guard valid else {
            throw EyebuildError.message("xcodebuild -showBuildSettings failed for \(c.path) (\(chosen))" + detail)
        }
        return inspect(config: config, scheme: chosen, source: c.source, settings: [fallback(c)], inferred: true)
    }

    // Resolve symlinks in existing ancestors even before Xcode creates its products.
    private static func canonical(_ path: String) -> String {
        var url = URL(fileURLWithPath: path)
        var suffix = [String]()
        while url.path != "/" && !FileManager.default.fileExists(atPath: url.path) {
            suffix.append(url.lastPathComponent)
            url.deleteLastPathComponent()
        }
        url = url.resolvingSymlinksInPath()
        for part in suffix.reversed() { url.appendPathComponent(part) }
        return (url.path as NSString).standardizingPath
    }

    static func inspect(
        config: EyebuildConfig, scheme: String, source: String,
        settings: [[String: Any]], inferred: Bool = false
    ) -> XcodeCheckResult {
        let root = config.explicitRoot ? canonical(config.rootPath) : EyebuildConfig.defaultVolume
        let src = canonical(source)
        var first = [String]()
        var problems = [String]()
        for (index, target) in settings.enumerated() {
            for key in keys {
                let raw = (target[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let value = raw.isEmpty ? "<empty>" : canonical(raw)
                if index == 0 { first.append(value) }
                var reasons = [String]()
                if raw.isEmpty {
                    reasons.append("missing build setting")
                } else {
                    if !value.hasPrefix(root == "/" ? "/" : root + "/") { reasons.append("not on " + root) }
                    if value == src || value.hasPrefix(src == "/" ? "/" : src + "/") {
                        reasons.append("inside the source tree")
                    }
                }
                if !reasons.isEmpty {
                    let label = index == 0 ? key + ": " : "target \(index + 1) \(key) = \(value)  <-- "
                    problems.append(label + reasons.joined(separator: ", "))
                }
            }
        }
        if first.isEmpty {
            first = Array(repeating: "<empty>", count: 3)
            problems.append("target missing")
        }
        return XcodeCheckResult(
            scheme: scheme, sourceNote: inferred ? " (workspace settings; SwiftPM scheme)" : "",
            symroot: first[0], objroot: first[1], sharedPrecompsDir: first[2],
            targetCount: inferred ? 0 : settings.count, problems: problems, ok: problems.isEmpty)
    }

    public static func pin(config: EyebuildConfig, container: String) throws -> (
        settingsPath: String, buildBase: String, gitIgnored: Bool
    ) {
        let c = try Container(container)
        _ = try Paths.requireRoot(config)
        let project = try Paths.resolveProjectName(override: nil, cwd: c.source)
        let stem = (c.source as NSString).lastPathComponent.replacingOccurrences(
            of: "[^A-Za-z0-9._-]", with: "-", options: .regularExpression)
        let base = config.rootPath + "/\(project)/xcode/\(stem)-" + Paths.sha1Hex(c.path)
        let fm = FileManager.default
        let dir = (c.settings as NSString).deletingLastPathComponent
        let marker = base + "/.eyebuild-xcode"
        for path in [
            config.rootPath + "/" + project, config.rootPath + "/" + project + "/xcode", base, marker,
            c.path, c.workspace, c.workspace + "/xcuserdata", dir, c.settings,
        ] {
            if Paths.isSymlink(path) || path.contains(where: \.isNewline) {
                throw EyebuildError.unsafeOperation("unsafe Xcode pin path '\(path)'")
            }
        }
        if fm.fileExists(atPath: base) {
            if fm.fileExists(atPath: marker) {
                guard Paths.readMarker(at: marker) != nil,
                    let contents = try? String(contentsOfFile: marker, encoding: .utf8),
                    contents.split(separator: "\n").contains("workspace=\(c.path)")
                else {
                    throw EyebuildError.unsafeOperation("pin belongs to another workspace: " + base)
                }
            } else if try !fm.contentsOfDirectory(atPath: base).isEmpty {
                throw EyebuildError.unsafeOperation("refusing to adopt unmarked pin directory: " + base)
            }
        }
        var values: Settings = [:]
        if fm.fileExists(atPath: c.settings) {
            guard let existing = plist(c.settings) else {
                throw EyebuildError.message("invalid settings plist: " + c.settings)
            }
            values = existing
        }
        values["BuildLocationStyle"] = "CustomLocation"
        values["CustomBuildLocationType"] = "Absolute"
        values["CustomBuildProductsPath"] = base + "/Build/Products"
        values["CustomBuildIntermediatesPath"] = base + "/Build/Intermediates.noindex"
        values["DerivedDataLocationStyle"] = "AbsolutePath"
        values["DerivedDataCustomLocation"] = base + "/DerivedData"
        let data = try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
        try fm.createDirectory(atPath: base, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try Paths.atomicWrite(String(decoding: data, as: UTF8.self), to: c.settings)
        try Paths.atomicWrite("workspace=\(c.path)\nsource=\(c.source)\npinned=\(Paths.iso8601UTCNow())\n", to: marker)
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["-C", c.source, "check-ignore", "-q", c.settings]
        git.standardError = FileHandle.nullDevice
        if (try? git.run()) == nil { return (c.settings, base, false) }
        git.waitUntilExit()
        return (c.settings, base, git.terminationStatus == 0)
    }
}
