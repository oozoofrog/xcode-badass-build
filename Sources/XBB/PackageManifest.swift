import Foundation

/// The subset of swift-package dump-package used by the local library planner.
/// Decode unused targets too, but reject unsupported features only on a selected edge.
struct PackageManifest: Decodable {
    struct Product: Decodable {
        struct Kind: Decodable { let library: [String]? }
        let name: String
        let type: Kind
        let targets: [String]
    }

    struct Entry: Decodable {}
    struct Dependency: Decodable {
        struct Source: Decodable {
            let identity: String
            /// Nil for a package from source control.
            let path: String?
            struct Location: Decodable {
                struct Remote: Decodable {
                    let urlString: String
                    init(from decoder: Decoder) throws {
                        struct Address: Decodable { let urlString: String }
                        let value = try decoder.singleValueContainer()
                        if let string = try? value.decode(String.self) {
                            urlString = string
                        } else {
                            urlString = try value.decode(Address.self).urlString
                        }
                    }
                }
                let remote: [Remote]?
                let local: [String]?
            }
            let location: Location?
            let nameForTargetDependencyResolutionOnly: String?
            struct Trait: Decodable { let name: String }
            let traits: [Trait]?
            let requirement: Requirement?
        }
        struct Requirement: Decodable {
            struct Range: Decodable { let lowerBound, upperBound: String }
            let range: [Range]?
            let exact: [String]?

            /// The project may override a branch or commit, so only versions are binding.
            var versions: RemotePackage.Requirement? {
                if let range = range?.first { return .range(range.lowerBound, below: range.upperBound) }
                return exact?.first.map { .exact($0) }
            }
        }
        let fileSystem, sourceControl: [Source]?
        var sources: [Source] { (fileSystem ?? []) + (sourceControl ?? []) }
    }
    struct Condition: Decodable {
        let platformNames: [String]?
        let config: String?
        let traits: [String]?

        func matches(_ platform: String, debug: Bool) throws -> Bool {
            guard traits?.isEmpty != false, config == nil || config == "debug" || config == "release" else {
                throw BuildError("Unsupported Swift package build condition", result: .unsupported)
            }
            if let config, (config == "debug") != debug { return false }
            return platformNames?.isEmpty != false || platformNames?.contains(platform) == true
        }
    }

    struct Target: Decodable {
        struct Edge: Decodable {
            enum Kind: String, CodingKey { case byName, target, product }
            let kind: Kind
            let name: String
            let package: String?
            let aliases: [String: String]?
            let condition: Condition?

            init(from decoder: Decoder) throws {
                let edge = try decoder.container(keyedBy: Kind.self)
                guard let kind = edge.allKeys.first, edge.allKeys.count == 1 else {
                    throw BuildError("Invalid Swift package dependency", result: .project)
                }
                self.kind = kind
                var parts = try edge.nestedUnkeyedContainer(forKey: kind)
                name = try parts.decode(String.self)
                package = try kind == .product ? parts.decodeIfPresent(String.self) : nil
                aliases = try kind == .product ? parts.decodeIfPresent([String: String].self) : nil
                condition = try parts.decodeIfPresent(Condition.self)
                guard parts.isAtEnd else { throw BuildError("Unexpected dependency fields for \(name)") }
            }
        }
        struct Setting: Decodable {
            struct Kind: Decodable {
                struct Value<T: Decodable>: Decodable { let _0: T }
                let define, linkedFramework, linkedLibrary, swiftLanguageMode, treatAllWarnings: Value<String>?
                let enableUpcomingFeature, enableExperimentalFeature: Value<String>?
                let strictMemorySafety: Entry?
                let unsafeFlags: Value<[String]>?
            }
            let kind: Kind
            let condition: Condition?
            let tool: String
        }
        struct Resource: Decodable {
            struct Rule: Decodable {
                struct Process: Decodable { let localization: String? }
                let process: Process?
                let copy: Entry?
            }
            let rule: Rule
            let path: String
        }
        let type, name: String
        let path: String?
        let url, checksum: String?
        let publicHeadersPath: String?
        let sources: [String]?
        let exclude: [String]
        let dependencies: [Edge]
        let resources: [Resource]
        struct Usage: Decodable {
            let plugin: [String?]?
            enum CodingKeys: CodingKey { case plugin }

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                plugin = try? fields.decode([String?].self, forKey: .plugin)
            }
        }
        let pluginUsages: [Usage]?
        let settings: [Setting]
        let packageAccess: Bool?
    }
    struct Platform: Decodable { let platformName, version: String }
    struct ToolsVersion: Decodable { let _version: String }
    let name: String
    let targets: [Target]
    let products: [Product]
    let dependencies: [Dependency]
    let toolsVersion: ToolsVersion
    let platforms: [Platform]
    let swiftLanguageVersions: [String]?
    let cLanguageStandard: String?
    let defaultLocalization: String?
    let traits: [Entry]?
}

extension SDK {
    var packagePlatform: String {
        switch self {
        case .macosx: "macos"
        case .xrsimulator: "visionos"
        default: platform.os
        }
    }
}

struct PackageSettings {
    var values: [String: String]
    var frameworks = [String]()
    var libraries = [String]()

    init(
        target: PackageManifest.Target, manifest: PackageManifest, directory: URL,
        sdk: SDK, minimumOS: String, debug: Bool
    ) throws {
        let language =
            manifest.swiftLanguageVersions?.last ?? (manifest.toolsVersion._version.hasPrefix("6.") ? "6" : "5")
        let module = target.name.replacingOccurrences(of: "-", with: "_")
        guard module.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil else {
            throw BuildError("Unsupported Swift package module name \(target.name)", result: .unsupported)
        }
        values = [
            "PRODUCT_MODULE_NAME": module, "SWIFT_VERSION": language,
            "PLATFORM_NAME": sdk.rawValue, sdk.platform.deployment: minimumOS,
        ]
        if target.packageAccess != false {
            values["SWIFT_PACKAGE_NAME"] = directory.lastPathComponent.replacingOccurrences(
                of: "[^a-zA-Z0-9_]", with: "_", options: .regularExpression)
        }
        var conditions = ["SWIFT_PACKAGE"] + (debug ? ["DEBUG"] : [])
        var flags = [String]()
        for setting in target.settings {
            guard try setting.condition?.matches(sdk.packagePlatform, debug: debug) != false else { continue }
            let kind = setting.kind
            let unsupported = BuildError(
                "Unsupported \(setting.tool) package build setting on \(target.name)", result: .unsupported)
            func identifier(_ value: String) throws -> String {
                guard value.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil else { throw unsupported }
                return value
            }
            switch setting.tool {
            case "linker":
                if let framework = kind.linkedFramework?._0 {
                    frameworks.append(try identifier(framework))
                } else if let library = kind.linkedLibrary?._0,
                    library.wholeMatch(of: /[A-Za-z0-9_+][A-Za-z0-9_+.-]*/) != nil
                {
                    libraries.append(library)
                } else {
                    throw unsupported
                }
            case "swift":
                if let value = kind.define?._0 {
                    conditions.append(try identifier(value))
                } else if let version = kind.swiftLanguageMode?._0 {
                    values["SWIFT_VERSION"] = version
                } else if let mode = kind.treatAllWarnings?._0, ["error", "warning"].contains(mode) {
                    values["SWIFT_TREAT_WARNINGS_AS_ERRORS"] = mode == "error" ? "YES" : "NO"
                } else if let feature = kind.enableUpcomingFeature?._0 {
                    flags += ["-enable-upcoming-feature", try identifier(feature)]
                } else if let feature = kind.enableExperimentalFeature?._0 {
                    flags += ["-enable-experimental-feature", try identifier(feature)]
                } else if kind.strictMemorySafety != nil {
                    flags.append("-strict-memory-safety")
                } else if let arguments = kind.unsafeFlags?._0 {
                    // Only self-contained flags. Never forward arbitrary tool, plugin or response-file paths.
                    var tokens = arguments.makeIterator()
                    while let flag = tokens.next() {
                        if ["-O", "-Onone", "-Osize"].contains(flag) {
                            values["SWIFT_OPTIMIZATION_LEVEL"] = flag
                        } else if flag == "-warnings-as-errors" {
                            values["SWIFT_TREAT_WARNINGS_AS_ERRORS"] = "YES"
                        } else if flag == "-Xcc", let argument = tokens.next(), argument.hasPrefix("-D") {
                            flags += ["-Xcc", "-D" + (try identifier(String(argument.dropFirst(2))))]
                        } else {
                            throw unsupported
                        }
                    }
                } else {
                    throw unsupported
                }
            default: throw unsupported
            }
        }
        values["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] = conditions.joined(separator: " ")
        if !flags.isEmpty { values["OTHER_SWIFT_FLAGS"] = flags.joined(separator: " ") }
    }
}
