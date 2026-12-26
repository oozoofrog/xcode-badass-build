import Foundation
import XBBCacheKit
import XBBHost

func stateDirectory(for output: URL) -> URL { output.appendingPathComponent(".xbb-state") }

func locationKey(_ url: URL) -> String {
    NativeCache.current?.register(project: url)
    return url.path
}

// Route every native writer (state, actions, stat DB and tool paths) through the same root.
func nativeConfig(environment: [String: String]? = nil) -> EyebuildConfig {
    var env = environment ?? ProcessInfo.processInfo.environment
    for name in ["EYEBUILD_ROOT", "XBB_ROOT"]
    where env[name, default: ""].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        env[name] = nil
    }
    if env["EYEBUILD_ROOT"] == nil, env["XBB_ROOT"] == nil,
        env["XCTestConfigurationFilePath"] != nil
            || (environment == nil && ProcessInfo.processInfo.processName == "xctest")
    {
        env["EYEBUILD_ROOT"] = FileManager.default.temporaryDirectory.appending(path: "xbb-xctest-\(getpid())").path
    }
    return EyebuildConfig(environment: env)
}

func defaultOutput(project: URL, configuration: String, sdk: SDK, environment: [String: String]? = nil) -> URL {
    let config = nativeConfig(environment: environment)
    let folder = project.deletingLastPathComponent()
    let discriminator = Paths.sha256Hex(Paths.realpathOrStandardized(folder.path), prefixLength: 8)
    let purpose = "xbb-\(discriminator)-\(configuration)-\(sdk.rawValue)"
    if config.explicitRoot || Paths.isVolumeMounted() {
        let name =
            (try? Paths.resolveProjectName(override: nil, cwd: folder.path))
            ?? project.deletingPathExtension().lastPathComponent
        func safe(_ value: String) -> String {
            if (try? Paths.validateName(value)) != nil { return value }
            return "xbb-" + Paths.sha256Hex(value)
        }
        return URL(fileURLWithPath: config.rootPath).appending(path: safe(name)).appending(path: safe(purpose))
    }
    return folder.appendingPathComponent(".xbb/\(configuration)-\(sdk.rawValue)")
}

/// Keep a second digest only for portable actions. Local receipts, driver
/// dependencies, object files and the product ownership check stay path-keyed.
final class NativeCache: @unchecked Sendable {
    @TaskLocal static var current: NativeCache?
    let actions: ActionCache
    let stat: StatCache
    private let lock = NSLock()
    private var source: String?
    private var portable: [String: String] = [:]

    init(layout: CacheLayout, identity: String) {
        actions = ActionCache(layout: layout, identity: identity)
        stat = StatCache(layout: layout)
    }

    static func open() -> NativeCache? {
        let config = nativeConfig()
        guard config.poolsEnabled, config.explicitRoot || Paths.isVolumeMounted(),
            let version = CachePlan.xcodeBuildVersion()
        else { return nil }
        let identity = (CachePlan.selectedDeveloperDir() ?? "") + "\0" + version
        return NativeCache(layout: CacheLayout(root: config.rootPath), identity: identity)
    }

    func register(project: URL) {
        lock.withLock {
            if source == nil { source = project.deletingLastPathComponent().standardizedFileURL.path }
        }
    }

    var sourceRoot: String? { lock.withLock { source } }

    func remember(_ absolute: String, as relative: String) {
        if absolute != relative { lock.withLock { portable[absolute] = relative } }
    }

    func relative(_ key: String) -> String { lock.withLock { portable[key] ?? key } }

    func record<T>(_ value: T, for key: String) throws {
        guard let root = sourceRoot else { return }
        if let strings = value as? [String] {
            let mapped = strings.map(relative)
            if mapped != strings { remember(key, as: try rawDigest(mapped)) }
        } else if let settings = value as? [String: String] {
            let mapped = settings.mapValues { value in
                let item = relative(value)
                return item == root ? "$(SRCROOT)" : item.replacingOccurrences(of: root + "/", with: "$(SRCROOT)/")
            }
            if mapped != settings { remember(key, as: try rawDigest(mapped)) }
        }
    }
}

/// The input key arrives at matches(), after read(). Defer a shared lookup
/// until then and expose the validated, rebased record to the existing caller.
final class NativeAction: @unchecked Sendable {
    private struct Metadata: Codable {
        let fingerprint: String
        let generated: [String]
        let trainingKey: String?
    }

    private let cache: NativeCache
    private let stamp: URL
    let product: URL
    private let lock = NSLock()
    private var hit: Record?
    var restored: Record? { lock.withLock { hit } }

    init?(_ stamp: URL) {
        guard let cache = NativeCache.current else { return nil }
        let folder = stamp.deletingLastPathComponent()
        switch stamp.lastPathComponent {
        case "resources.json": product = folder.appending(path: "resources")
        case "intents.json": product = folder.appending(path: "intent-products")
        default: return nil
        }
        self.stamp = stamp
        self.cache = cache
    }

    private func key(_ input: String) -> String {
        stamp.lastPathComponent + ":" + cache.relative(input)
    }

    func save(_ record: Record) throws {
        guard try fingerprint([product]) == record.output else { return }
        let prefix = product.path + "/"
        guard record.generated.allSatisfy({ $0.path.hasPrefix(prefix) }) else { return }
        let metadata = try Metadata(
            fingerprint: fingerprint([product], relativeTo: product),
            generated: record.generated.map { String($0.path.dropFirst(prefix.count)) }, trainingKey: record.trainingKey
        )
        try cache.actions.store(key(record.input), from: product, metadata: JSONEncoder().encode(metadata))
    }

    func restore(_ input: String, files: [URL]) -> Bool {
        guard files.map(\.path) == [product.path] else { return false }
        var generated = [URL]()
        var trainingKey: String?
        let ok = cache.actions.restore(key(input), to: product) { stage, data in
            let info = try JSONDecoder().decode(Metadata.self, from: data)
            guard try fingerprint([stage], relativeTo: stage) == info.fingerprint else { return false }
            trainingKey = info.trainingKey
            for name in info.generated {
                guard !name.hasPrefix("/"), !name.contains("\0"), !name.split(separator: "/").contains(".."),
                    FileManager.default.fileExists(atPath: stage.appending(path: name).path)
                else { return false }
                generated.append(product.appending(path: name))
            }
            return true
        }
        guard ok, let output = try? fingerprint(files) else { return false }
        let record = Record(input: input, output: output, generated: generated, trainingKey: trainingKey)
        guard record.matches(input, files) else { return false }
        try? record.writeLocal(to: stamp)
        lock.withLock { hit = record }
        return true
    }
}

extension Runner {
    /// Only cache pure path queries. Invocations with an explicit environment,
    /// commands that perform work and scripts continue through the full runner.
    func execute(_ command: String, _ arguments: [String], capture: Bool) throws -> String {
        func invoke() throws -> String {
            try execute(command, arguments, capture: capture, environment: [:], script: false)
        }
        guard !verbose, trace == nil, capture, command == "/usr/bin/xcrun",
            (arguments.count == 2 && arguments.first == "--find")
                || (arguments.count == 3 && arguments.first == "--sdk" && arguments.last == "--show-sdk-path")
        else { return try invoke() }
        let config = nativeConfig()
        guard config.poolsEnabled, config.explicitRoot || Paths.isVolumeMounted(),
            let developer = CachePlan.selectedDeveloperDir(), let build = CachePlan.xcodeBuildVersion()
        else { return try invoke() }
        let paths = ToolPaths(layout: CacheLayout(root: config.rootPath), developerDir: developer, build: build)
        let env = ProcessInfo.processInfo.environment
        let key = (arguments + [env["TOOLCHAINS"] ?? "", env["SDKROOT"] ?? ""]).joined(separator: "\0")
        return try paths.resolve(key, lookup: invoke)
    }
}
