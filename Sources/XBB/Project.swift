import Foundation

struct EmbeddedFramework: Hashable, Sendable {
    let source: URL
    let removeHeaders: Bool
}

/// Build file IDs belong to a single PBX target and SDK. Explicit dependencies
/// are independent of the file references used to link or copy their products.
struct WorkspaceInputs {
    var products = [String: URL]()
    var staticProducts = Set<URL>()
    var unresolvedInstallFiles = Set<String>()
    var excluded = Set<String>()
    var settings: [String: String]?
    var filter: SourceFileFilter?
}

/// A Copy Files phase can put a second, unprocessed copy of a resource in
/// another folder. Its destination is relative to the bundle's resources.
struct ResourceCopy: Hashable, Sendable {
    let source: URL
    let directory: String
    let folder: Bool

    init(_ source: URL, phase: PBXObject, target: PBXObject, settings: [String: String], folder: Bool = false) throws {
        let path = try BuildSettings.substitute(phase.string("dstPath") ?? "", values: settings)
        guard target.isBundle, try phase.string("dstSubfolderSpec") == "7",
            try (phase.string("buildActionMask") ?? "2147483647") == "2147483647",
            try (phase.string("runOnlyForDeploymentPostprocessing") ?? "0") == "0"
        else { throw ProjectError.unsupported("Copy Files membership or destination in \(target.name)") }
        try self.init(source, directory: path, target: target.name, folder: folder)
    }

    init(_ source: URL, directory path: String, target: String, folder: Bool = false) throws {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let fileTypes = ["txt", "json", "dat", "data", "bin", "js", "html", "css"]
        let reserved = ["_codesignature", "frameworks", "plugins", "watch", "headers", "modules"]
        guard folder ? source.pathExtension.isEmpty : fileTypes.contains(source.pathExtension.lowercased()),
            !path.contains("$"), !path.contains("\0"),
            !reserved.contains(path.isEmpty ? source.lastPathComponent.lowercased() : parts.first?.lowercased() ?? ""),
            path.isEmpty || parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { throw ProjectError.unsupported("Copy Files membership or destination in \(target)") }
        self.source = source
        self.folder = folder
        directory = path
    }
}

struct BuildTarget: Sendable {
    let name: String
    var settings: [String: String]
    let sources: [URL]
    var resources: [URL]
    var packageResources: LocalPackageResources?
    var packageManifest: URL?
    /// Package modules that a linked framework already contains. This image only imports them.
    var importedPackages = Set<String>()
    /// Package modules that this framework loads completely because its clients use this copy.
    var sharedPackages = Set<String>()
    var modelVersions: [URL: String] = [:]
    var codegenModels = Set<URL>()
    // A phase-only move changes generated sources even when the package bytes are unchanged.
    var modelSelections: [String] {
        resources.filter(CoreDataModel.accepts).flatMap {
            [modelVersions[$0] ?? "", codegenModels.contains($0) ? "generate" : "compile"]
        }
    }
    var copies: [ResourceCopy] = []
    var resourceInputs: [URL] { resources + copies.map(\.source) }
    let frameworks: [String]
    var sdkLibraries: [String] = []
    var linkedFrameworks: [URL] = []
    var binaryLinks: [BinarySlice] = []
    var linkage = Linkage()
    var embeddedFrameworks: [EmbeddedFramework] = []
    var embeddedProducts: [URL] = []
    var scripts: [ScriptPhase] = []
    var swiftLint: SwiftLintPlugin?
    var packageScripts = [String]()
    var modernScripts: [ModernProject.Script] = []
    var modernProducts: ModernProducts?
    var headers: [Header] = []
    var clangFlags: [String: [String]] = [:]
    var dependencies: [String]
    var packages: [LocalProduct]
    let isApp: Bool
    var isHostTool = false
    var isXcodeExtension = false

    var isResourceBundle: Bool { isApp && settings["WRAPPER_EXTENSION"] == "bundle" }
    var isFramework: Bool { isApp && settings["WRAPPER_EXTENSION"] == "framework" }
    var isStaticFramework: Bool { isFramework && settings["MACH_O_TYPE"] == "staticlib" }
    var emitsArchive: Bool { !isApp || isStaticFramework }
    var frameworkNames: [String] {
        frameworks + linkedFrameworks.map { $0.deletingPathExtension().lastPathComponent }
    }
    var reportKind: String {
        if settings["XBB_WATCH_CONTAINER"] == "YES" { return "container" }
        if isHostTool { return "tool" }
        if isResourceBundle { return "bundle" }
        if isFramework { return "framework" }
        if settings["WRAPPER_EXTENSION"] == "appex" { return "extension" }
        return isApp ? "app" : "library"
    }
    var intentDefinitions: [URL] { sources.filter { $0.pathExtension == "intentdefinition" } }
}

struct LocalProduct: Hashable, Sendable {
    // A PBX product without a package ID is resolved by exported product name
    // when manifests can be evaluated, never by project reference order.
    let candidates: [URL]
    let remotes: [RemotePackage]
    let product: String
    let package: String?
    var buildTool = false
    var checkRemoteOwners = false

    init(directory: URL, product: String) {
        self.init(candidates: [directory], product: product)
    }

    init(candidates: [URL] = [], remotes: [RemotePackage] = [], product: String, package: String? = nil) {
        self.candidates = Set(candidates.map(\.standardizedFileURL)).sorted { $0.path < $1.path }
        self.remotes = remotes
        self.product = product
        self.package = package
    }
}

enum ProjectError: LocalizedError, CustomStringConvertible {
    // Keep the v1 preflight status and attach a typed cause only when the
    // caller can change the request. Never infer it from project-owned text.
    enum Request: String, Codable {
        case destination
        case packageConsent = "package-consent"
        case scriptConsent = "script-consent"
        case packageResolution = "package-resolution"
    }

    var request: Request? {
        if case .unsupported(_, _, _, let request) = self { return request }
        return nil
    }

    case invalid(String, file: String = #fileID, line: Int = #line)
    case unsupported(String, file: String = #fileID, line: Int = #line, request: Request? = nil)
    case target(String, file: String = #fileID, line: Int = #line)
    case configuration(String, file: String = #fileID, line: Int = #line)

    var errorDescription: String? { description }

    var description: String {
        switch self {
        case .invalid(let detail, _, _): "Invalid Xcode project: \(detail)"
        case .unsupported(let detail, _, _, _): "Unsupported Xcode project feature: \(detail)"
        case .target(let detail, _, _): "Xcode target selection failed: \(detail)"
        case .configuration(let detail, _, _): "Xcode configuration selection failed: \(detail)"
        }
    }
}

struct Project {
    let file: URL
    let root: URL
    let project: PBXObject
    private let overrides: [String: String]
    private let objects: [String: PBXObject]
    private let parents: [String: [String]]
    let targets: [PBXObject]

    static func load(
        _ url: URL,
        target: String?,
        configuration: String,
        sdk: String,
        sdkRoot: String? = nil,
        sdkVersion: String? = nil,
        scriptRoot: URL? = nil, consent: ScriptConsent = .denied,
        overrides: [String: String] = [:]
    ) throws -> [BuildTarget] {
        try Project(url, overrides: overrides).buildTargets(
            named: target, configuration: configuration, sdk: sdk, sdkRoot: sdkRoot, sdkVersion: sdkVersion,
            scriptRoot: scriptRoot, consent: consent
        )
    }

    init(_ url: URL, overrides: [String: String] = [:]) throws {
        self.overrides = overrides
        guard url.isFileURL, url.pathExtension == "xcodeproj" else {
            throw ProjectError.invalid("Expected a file URL for an .xcodeproj directory, got \(url)")
        }

        let file = url.standardizedFileURL
        let plist: Any
        do {
            let data = try Data(contentsOf: file.appending(path: "project.pbxproj"))
            plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw ProjectError.invalid("Cannot read \(file.path)/project.pbxproj: \(error.localizedDescription)")
        }
        guard let top = plist as? [String: Any],
            let definitions = top["objects"] as? [String: [String: Any]],
            let rootID = top["rootObject"] as? String,
            let rootFields = definitions[rootID],
            rootFields["isa"] as? String == "PBXProject"
        else {
            throw ProjectError.invalid("Missing PBXProject or object table")
        }
        let objects = Dictionary(
            uniqueKeysWithValues: definitions.map { id, fields in
                (id, PBXObject(id: id, fields: fields))
            })
        let project = PBXObject(id: rootID, fields: rootFields)
        let sourceRoot = file.deletingLastPathComponent()
        let projectDirectory = try project.string("projectDirPath") ?? ""
        guard !projectDirectory.contains("$("), !projectDirectory.contains("${") else {
            throw ProjectError.unsupported("projectDirPath \(projectDirectory)")
        }
        let targets = try project.ids("targets").map { id in
            guard let target = objects[id] else { throw ProjectError.invalid("Missing target \(id)") }
            _ = try target.requiredString("name")
            return target
        }
        var parents: [String: [String]] = [:]
        for object in objects.values where object.isa == "PBXGroup" || object.isa == "PBXVariantGroup" {
            for child in try object.ids("children") {
                parents[child, default: []].append(object.id)
            }
        }
        let mainGroup = try project.requiredString("mainGroup")
        guard objects[mainGroup]?.isa == "PBXGroup" else {
            throw ProjectError.invalid("Missing main group \(mainGroup)")
        }
        self.file = file
        self.root = Self.absoluteURL(projectDirectory, relativeTo: sourceRoot)
        self.project = project
        self.objects = objects
        self.parents = parents
        self.targets = targets
    }

    struct DeclaredTarget: Encodable {
        struct Phase: Encodable {
            let kind: String
            let name: String?
            let explicitFileCount: Int
        }
        let name: String
        let productType: String
        let dependencies: [String]
        let packageProducts: [String]
        let phases: [Phase]
        var scriptNames: [String] {
            phases.filter { ["script", "PBXShellScriptBuildPhase"].contains($0.kind) }.map { $0.name ?? "Run Script" }
        }
    }

    /// Read project declarations only. No SDK probing, package evaluation or script execution.
    static func inventory(_ url: URL, target: String?) throws -> [DeclaredTarget] {
        if ModernProject.exists(at: url) { return try ModernProject(url).inventory(target: target) }
        let graph = try Project(url)
        var pending = graph.targets.filter { target == nil || $0.name == target }
        if let target, pending.count != 1 { throw ProjectError.target("Could not uniquely select \(target)") }
        var seen = Set<String>()
        var rows = [DeclaredTarget]()
        while let item = pending.popLast() {
            guard seen.insert(item.id).inserted else { continue }
            var products = Set(try item.ids("packageProductDependencies"))
            var dependencies = [PBXObject]()
            for id in try item.ids("dependencies") {
                let dependency = try graph.object(id, kind: "PBXTargetDependency")
                if let product = try dependency.string("productRef") {
                    products.insert(product)
                } else {
                    dependencies.append(try graph.object(graph.dependencyID(dependency)))
                }
            }
            pending += dependencies
            let phases = try item.ids("buildPhases").map { id in
                let phase = try graph.object(id)
                let files = try phase.ids("files")
                if phase.isa == "PBXFrameworksBuildPhase" {
                    for file in files {
                        if let product = try graph.object(file).string("productRef") { products.insert(product) }
                    }
                }
                return try DeclaredTarget.Phase(
                    kind: phase.isa, name: phase.string("name"), explicitFileCount: files.count)
            }
            let packages = try products.map { try graph.object($0).requiredString("productName") }
            rows.append(
                DeclaredTarget(
                    name: item.name, productType: item.productType,
                    dependencies: dependencies.map(\.name).sorted(), packageProducts: packages.sorted(), phases: phases)
            )
        }
        return rows.sorted { $0.name < $1.name }
    }

    func buildTargets(
        named name: String?,
        configuration: String,
        sdk: String,
        sdkRoot: String?,
        sdkVersion: String?,
        workspace: WorkspaceInputs? = nil,
        scriptRoot: URL? = nil, consent: ScriptConsent = .denied, context: PlanContext? = nil
    ) throws -> [BuildTarget] {
        let applications = targets.filter { $0.isApplication }
        let candidates = name.map { wanted in targets.filter { $0.name == wanted } } ?? applications
        guard let target = candidates.first, candidates.count == 1 else {
            let available = applications.map(\.name).sorted().joined(separator: ", ")
            let requested = name.map { "\"\($0)\"" } ?? "the application"
            throw ProjectError.target("Could not select \(requested). Application targets: \(available)")
        }
        guard
            target.isApplication
                || (workspace != nil
                    && (target.isStaticLibrary || target.isHostTool
                        || ((target.isFramework || target.isAppExtension) && sdk == "macosx")))
                || ((target.isAppExtension || target.isFramework || target.isResourceBundle)
                    && (sdk == "iphonesimulator" || sdk == "watchsimulator"))
        else {
            throw ProjectError.unsupported("Target \(target.name) has product type \(target.productType)")
        }
        context?.stage = .settings
        let projectConfig = try config(for: project, named: configuration)
        let allTargetIDs = Set(targets.map(\.id))
        var productOwners: [String: String] = [:]
        for target in targets {
            if let product = try target.string("productReference") {
                guard productOwners.updateValue(target.id, forKey: product) == nil else {
                    throw ProjectError.invalid("Multiple targets own product \(product)")
                }
            }
        }

        var active: Set<String> = []
        var complete: Set<String> = []
        var usedNames: Set<String> = []
        var result: [BuildTarget] = []
        func visit(_ id: String) throws {
            if complete.contains(id) { return }
            guard allTargetIDs.contains(id) else {
                throw ProjectError.unsupported("External target dependency \(id)")
            }
            let current = try object(id)
            context?.target = current.name
            context?.stage = .product
            guard active.insert(id).inserted else {
                throw ProjectError.invalid("Target dependency cycle at \(current.name)")
            }
            guard id == target.id || current.isStaticLibrary else {
                throw ProjectError.unsupported("Non-static target dependency \(current.name)")
            }
            guard usedNames.insert(current.name).inserted else {
                throw ProjectError.target("Multiple selected targets are named \(current.name)")
            }
            try current.rejectPlatformFilters()
            if try !current.ids("buildRules").isEmpty {
                throw ProjectError.unsupported("Custom build rules in \(current.name)")
            }

            context?.stage = .settings
            let targetConfig = try config(for: current, named: configuration)
            let planned = id == target.id ? workspace : nil
            var settings =
                try planned?.settings
                ?? buildSettings(
                    projectConfig, targetConfig, target: current, configuration: configuration,
                    sdk: sdk, sdkRoot: sdkRoot, sdkVersion: sdkVersion, scriptRoot: scriptRoot,
                    selected: id == target.id && workspace == nil
                )
            let inputs = try buildInputs(
                current, settings: settings, productOwners: productOwners,
                workspace: planned ?? WorkspaceInputs(), consent: consent, context: context)
            if current.isStaticLibrary, inputs.scripts.contains(where: \.readsSwiftHeader) {
                guard inputs.sources.contains(where: { $0.pathExtension == "swift" }),
                    let module = settings["PRODUCT_MODULE_NAME"], !module.isEmpty
                else { throw ProjectError.unsupported("Swift header without Swift sources in \(current.name)") }
                let name = try component(settings["SWIFT_OBJC_INTERFACE_HEADER_NAME"] ?? "\(module)-Swift.h")
                guard name.hasSuffix(".h"), !name.contains("$") else {
                    throw ProjectError.unsupported("Invalid generated header in \(current.name)")
                }
                settings["SWIFT_OBJC_INTERFACE_HEADER_NAME"] = name
            }
            context?.stage = .dependencies
            var explicit: [String] = []
            var products = try current.ids("packageProductDependencies") + inputs.linkedProducts
            for id in try current.ids("dependencies") {
                let dependency = try object(id, kind: "PBXTargetDependency")
                guard planned?.products[id] == nil, try dependency.applies(to: sdk) else { continue }
                if let product = try dependency.string("productRef") {
                    products.append(product)
                } else {
                    explicit.append(try dependencyID(dependency))
                }
            }
            let dependencies = unique(explicit + inputs.linkedTargets, by: { $0 })
            context?.stage = .packages
            let packages = try unique(
                unique(products, by: { $0 }).map { try localProduct($0, settings: settings) }, by: { $0 })
            context?.stage = .product
            if current.isResourceBundle {
                guard inputs.sources.isEmpty, dependencies.isEmpty, packages.isEmpty, inputs.frameworks.isEmpty,
                    inputs.sdkLibraries.isEmpty, inputs.linkedFrameworks.isEmpty, inputs.binaryLinks.isEmpty,
                    (settings["CODE_SIGN_ENTITLEMENTS"] ?? "").isEmpty
                else { throw ProjectError.unsupported("Only resource-only bundles can be built") }
            }
            if current.isStaticLibrary, settings["BUILD_LIBRARY_FOR_DISTRIBUTION"] == "YES" {
                throw ProjectError.unsupported("BUILD_LIBRARY_FOR_DISTRIBUTION for static library \(current.name)")
            }
            if current.isFramework {
                try Self.validateFramework(
                    settings: settings, hasSources: !inputs.sources.isEmpty || !inputs.codegenModels.isEmpty,
                    dependencies: dependencies, packages: packages, workspace: planned != nil)
            }
            for dependency in dependencies { try visit(dependency) }
            result.append(
                BuildTarget(
                    name: current.name,
                    settings: settings,
                    sources: unique(inputs.sources, by: \.path),
                    resources: unique(inputs.resources, by: \.path),
                    modelVersions: inputs.modelVersions, codegenModels: inputs.codegenModels,
                    copies: inputs.copies,
                    frameworks: unique(inputs.frameworks, by: { $0 }),
                    sdkLibraries: unique(inputs.sdkLibraries, by: { $0 }),
                    linkedFrameworks: unique(inputs.linkedFrameworks, by: \.path),
                    binaryLinks: unique(inputs.binaryLinks, by: \.library),
                    linkage: inputs.linkage,
                    embeddedFrameworks: inputs.embeddedFrameworks,
                    embeddedProducts: inputs.embeddedProducts,
                    scripts: inputs.scripts,
                    headers: inputs.headers,
                    clangFlags: inputs.clangFlags,
                    dependencies: try dependencies.map { try object($0).name },
                    packages: packages,
                    isApp: id == target.id && !current.isStaticLibrary, isHostTool: current.isHostTool
                ))
            active.remove(id)
            complete.insert(id)
        }
        try visit(target.id)
        return result
    }

    func config(for owner: PBXObject, named name: String) throws -> PBXObject {
        let list = try object(owner.requiredString("buildConfigurationList"), kind: "XCConfigurationList")
        let matches = try list.ids("buildConfigurations")
            .map { try object($0, kind: "XCBuildConfiguration") }
            .filter { $0.name == name }
        guard let config = matches.first, matches.count == 1 else {
            throw ProjectError.configuration(
                "Expected one \(name) configuration in \(owner.isa == "PBXProject" ? file.lastPathComponent : owner.name)"
            )
        }
        return config
    }

    func buildSettings(
        _ projectConfig: PBXObject,
        _ targetConfig: PBXObject,
        target: PBXObject,
        configuration: String,
        sdk: String,
        sdkRoot: String?,
        sdkVersion: String?,
        scriptRoot: URL? = nil, selected: Bool = false
    ) throws -> [String: String] {
        var resolver = BuildSettings(root: root, file: file, target: target, configuration: configuration, sdk: sdk)
        resolver.assign(.scalar(try project.string("developmentRegion") ?? "en"), to: "DEVELOPMENT_LANGUAGE")
        if let prefix = try project.dictionary("attributes")["CLASSPREFIX"] as? String, !prefix.isEmpty {
            resolver.assign(.scalar(prefix), to: "CLASS_PREFIX")
        }
        for config in [projectConfig, targetConfig] {
            try resolver.apply(baseSettings(for: config), sdk: sdk)
            try resolver.apply(config.dictionary("buildSettings"), sdk: sdk)
        }
        for (key, value) in overrides { resolver.assign(.scalar(value), to: key) }
        if target.isApplication || target.isAppExtension {
            let declaredSettings = try resolver.resolve()
            let declared = declaredSettings["SDKROOT"]
            // SUPPORTED_PLATFORMS is authoritative for multi-platform apps.
            // Without it, an explicit SDK selects the family, even on macOS.
            let destination = declared.flatMap { SDK.destination(for: $0) }
            let requested = SDK.destination(for: sdk)
            if (sdk == "watchsimulator" && ["iphoneos", "iphonesimulator"].contains(declared))
                || (sdk == "iphonesimulator" && ["watchos", "watchsimulator"].contains(declared))
                || ((declaredSettings["SUPPORTED_PLATFORMS"] ?? "").isEmpty && destination != nil
                    && destination != requested)
            {
                let supported = (declaredSettings["SUPPORTED_PLATFORMS"] ?? "").split(whereSeparator: \.isWhitespace)
                let alternative =
                    destination.map { supported.isEmpty || supported.contains(Substring($0.rawValue)) } ?? false
                throw ProjectError.unsupported(
                    "Incompatible SDK \(sdk) for \(target.name)",
                    request: selected && alternative && !supported.contains(Substring(sdk)) ? .destination : nil)
            }
        }
        resolver.assign(.scalar(sdkRoot ?? sdk), to: "SDKROOT")
        if let sdkVersion {
            resolver.assign(.scalar(sdkVersion), to: "SDK_VERSION")
            resolver.assign(.scalar(sdk + sdkVersion), to: "SDK_NAME")
        }
        var settings = try resolver.resolve()
        if settings["PRODUCT_MODULE_NAME"]?.isEmpty == true {
            settings["PRODUCT_MODULE_NAME"] = BuildSettings.substitute(
                "$(PRODUCT_NAME:c99extidentifier)", values: settings)
        }
        if settings["SWIFT_VERSION"]?.isEmpty == true { settings.removeValue(forKey: "SWIFT_VERSION") }
        if let scriptRoot,
            try target.ids("buildPhases").contains(where: { try object($0).isa == "PBXShellScriptBuildPhase" })
        {
            let path = scriptRoot.appending(path: try digest([file.path, target.id, configuration, sdk]))
            ScriptPhase.configure(&settings, root: path)
        }
        if target.isBundle, settings["WRAPPER_EXTENSION"] != target.wrapperExtension {
            throw ProjectError.unsupported("Custom WRAPPER_EXTENSION in \(target.name)")
        }
        if let platforms = settings["SUPPORTED_PLATFORMS"], !platforms.isEmpty,
            !platforms.split(whereSeparator: \.isWhitespace).contains(Substring(sdk))
        {
            let alternative = platforms.split(whereSeparator: \.isWhitespace).contains {
                SDK(rawValue: String($0)) != nil
            }
            throw ProjectError.unsupported(
                "SDK \(sdk) is outside \(target.name)'s SUPPORTED_PLATFORMS (\(platforms))",
                request: selected && alternative ? .destination : nil)
        }
        return settings
    }

    private func baseSettings(for config: PBXObject) throws -> [XCConfig.Setting] {
        let projectPath = file.appending(path: "project.pbxproj").path
        let reference = try config.string("baseConfigurationReference")
        let anchor = try config.string("baseConfigurationReferenceAnchor")
        let path = try config.string("baseConfigurationReferenceRelativePath")
        let id: String
        if anchor != nil || path != nil {
            guard reference == nil, let anchor, !anchor.isEmpty, let path, !path.isEmpty,
                !(path as NSString).isAbsolutePath
            else { throw ProjectError.invalid("\(projectPath): invalid anchored xcconfig reference in \(config.id)") }
            id = anchor
        } else if let reference, !reference.isEmpty {
            id = reference
        } else {
            return []
        }
        let url: URL
        do {
            let ref = try object(id, kind: anchor == nil ? "PBXFileReference" : "PBXFileSystemSynchronizedRootGroup")
            let roots = ["SRCROOT": root.path, "SOURCE_ROOT": root.path, "PROJECT_DIR": root.path]
            let base = try fileURL(ref, settings: roots)
            url = path.map { base.appending(path: $0).standardizedFileURL } ?? base
        } catch let error as ProjectError {
            switch error {
            case .unsupported(let detail, let file, let line, _):
                throw ProjectError.unsupported(
                    "\(projectPath): xcconfig reference \(id): \(detail)", file: file, line: line)
            default:
                throw ProjectError.invalid("\(projectPath): xcconfig reference \(id): \(error)")
            }
        }
        return try XCConfig.load(url)
    }

    private func localProduct(_ id: String, settings: [String: String]) throws -> LocalProduct {
        let dependency = try object(id, kind: "XCSwiftPackageProductDependency")
        try dependency.rejectPlatformFilters()
        let product = try dependency.requiredString("productName")
        guard !product.hasPrefix("plugin:") else {
            throw ProjectError.unsupported("PBX package build tool \(product)")
        }
        func directory(_ reference: PBXObject) throws -> URL {
            guard reference.isa == "XCLocalSwiftPackageReference" else {
                throw ProjectError.unsupported("\(reference.isa) for Swift package product \(product)")
            }
            return try inputURL(reference.requiredString("relativePath"), relativeTo: root, settings: settings)
        }
        if let package = try dependency.string("package") {
            let reference = try object(package)
            if reference.isa == "XCRemoteSwiftPackageReference" {
                let location = try reference.requiredString("repositoryURL")
                guard let fields = reference.fields["requirement"] as? [String: String] else {
                    throw ProjectError.invalid("Missing version requirement of \(location)")
                }
                let requirement = try RemotePackage.requirement(fields, of: location)
                return LocalProduct(
                    remotes: [RemotePackage(location: location, requirement: requirement)], product: product)
            }
            return try LocalProduct(directory: directory(reference), product: product)
        }
        let references = try project.ids("packageReferences")
        var candidates = try references.map { try object($0) }
            .filter { $0.isa == "XCLocalSwiftPackageReference" }.map(directory)
        candidates += try wrapperPackages(settings: settings)
        guard !candidates.isEmpty else {
            throw ProjectError.unsupported("No local Swift package for product \(product)")
        }
        return LocalProduct(candidates: unique(candidates, by: \.path), product: product)
    }

    private func navigatorItems(ofKind kind: String) throws -> [PBXObject] {
        var pending = [try project.requiredString("mainGroup")]
        var seen = Set<String>()
        var result = [PBXObject]()
        while let id = pending.popLast() {
            guard seen.insert(id).inserted, let ref = objects[id] else { continue }
            if ref.isa == "PBXGroup" {
                pending += try ref.ids("children").reversed()
            } else if ref.isa == kind {
                result.append(ref)
            }
        }
        return result
    }

    // Xcode can reference a local package as a wrapper in the project navigator,
    // with no XCLocalSwiftPackageReference or package ID on its products.
    private func wrapperPackages(settings: [String: String]) throws -> [URL] {
        var packages = Set<URL>()
        for ref in try navigatorItems(ofKind: "PBXFileReference") {
            guard try (ref.string("explicitFileType") ?? ref.string("lastKnownFileType")) == "wrapper" else { continue }
            let directory = try fileURL(ref, settings: settings)
            let manifest = directory.appendingPathComponent("Package.swift")
            if (try? manifest.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                packages.insert(directory)
            }
        }
        return packages.sorted { $0.path < $1.path }
    }

    private func dependencyID(_ dependency: PBXObject) throws -> String {
        let id = dependency.id
        let target = try dependency.string("target")
        if let proxyID = try dependency.string("targetProxy") {
            let proxy = try object(proxyID, kind: "PBXContainerItemProxy")
            guard try proxy.requiredString("containerPortal") == project.id else {
                throw ProjectError.unsupported("Cross-project target dependency \(id)")
            }
            let remoteID = try proxy.requiredString("remoteGlobalIDString")
            guard target == nil || target == remoteID else {
                throw ProjectError.invalid("Mismatched target and proxy in dependency \(id)")
            }
            return remoteID
        }
        guard let target else {
            throw ProjectError.invalid("Dependency \(id) has no target")
        }
        return target
    }

    private func buildInputs(
        _ target: PBXObject, settings: [String: String], productOwners: [String: String], workspace: WorkspaceInputs,
        consent: ScriptConsent, context: PlanContext?
    ) throws
        -> BuildInputs
    {
        var result = BuildInputs()
        let resolved = workspace.products
        let filter = try workspace.filter ?? SourceFileFilter(settings: settings, target: target.name)
        func excludedReference(_ ref: PBXObject) throws -> Bool {
            guard let path = try ref.string("path") else { return false }
            let tree = try ref.string("sourceTree") ?? ""
            let base = settings[tree].map { $0 + "/" } ?? ""
            return filter.excludes(base + BuildSettings.substitute(path, values: settings))
        }
        var phaseKinds: [String: String] = [:]
        let acceptsIntents =
            (target.isApplication || target.isAppExtension || target.isFramework)
            && ["iphoneos", "iphonesimulator"].contains(settings["PLATFORM_NAME"] ?? "")
        for phaseID in try target.ids("buildPhases") {
            let phase = try object(phaseID)
            context?.stage = PlanContext.Stage(phase: phase.isa)
            try phase.rejectPlatformFilters()
            // Synchronized groups can reference a phase even if its files array is empty.
            phaseKinds[phaseID] = phase.isa
            if phase.isEmptyCopyPhase { continue }
            if phase.isa == "PBXShellScriptBuildPhase" {
                if try phase.string("runOnlyForDeploymentPostprocessing") == "1" { continue }
                let name = try phase.string("name") ?? "Run Script"
                try consent.checkDeclaration("PBXShellScriptBuildPhase (\(name))", in: target.name)
                let script = try ScriptPhase(
                    phase,
                    post: phaseKinds.values.contains("PBXSourcesBuildPhase")
                        || phaseKinds.values.contains("PBXResourcesBuildPhase"))
                result.scripts.append(script)
                continue
            }
            if phase.isa == "PBXCopyFilesBuildPhase" {
                let files = try phase.ids("files").filter { id in
                    guard !workspace.excluded.contains(id) else { return false }
                    let file = try object(id, kind: "PBXBuildFile")
                    guard try file.applies(to: settings["PLATFORM_NAME"] ?? "") else { return false }
                    if resolved[id] == nil, let ref = try file.string("fileRef") {
                        return try !excludedReference(object(ref))
                    }
                    return true
                }
                if files.isEmpty { continue }
                if try phase.string("dstSubfolderSpec") == "7" {
                    for id in files {
                        let file = try object(id)
                        guard resolved[id] == nil, !file.hasContent("settings"),
                            let ref = try file.string("fileRef")
                        else { throw ProjectError.unsupported("Copy Files input in \(target.name)") }
                        let reference = try object(ref, kind: "PBXFileReference")
                        let url = try fileURL(reference, settings: settings)
                        if !filter.excludes(url.path) {
                            let type = try reference.string("explicitFileType") ?? reference.string("lastKnownFileType")
                            result.copies.append(
                                try ResourceCopy(
                                    url, phase: phase, target: target, settings: settings, folder: type == "folder"))
                        }
                    }
                    continue
                }
                let folder = try phase.string("dstSubfolderSpec")
                let path = try phase.string("dstPath") ?? ""
                let deploymentOnly =
                    try phase.string("runOnlyForDeploymentPostprocessing") == "1"
                    && phase.string("buildActionMask") == "8"
                    && ["NO", "0", "FALSE", ""].contains(settings["DEPLOYMENT_POSTPROCESSING"]?.uppercased() ?? "NO")
                var installOnly = Set<String>()
                let paths: [URL] = try files.compactMap { id in
                    if let product = resolved[id] { return product }
                    let file = try object(id)
                    guard let refID = try file.string("fileRef") else { return nil }
                    let ref = try object(refID)
                    if let slice = try binarySlice(ref, settings: settings) {
                        if !slice.dynamic { installOnly.insert(id) }
                        return slice.library
                    }
                    guard deploymentOnly, folder == "16", ref.isa == "PBXFileReference",
                        let name = try ref.string("path"), name.hasSuffix(".framework") || name.hasSuffix(".bundle")
                    else { return nil }
                    let url = try fileURL(ref, settings: settings)
                    guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { return nil }
                    if url.pathExtension == "framework" {
                        let image = url.appending(path: url.deletingPathExtension().lastPathComponent)
                        if try !BinarySlice.isDynamic(image) { installOnly.insert(id) }
                    }
                    return url
                }
                guard paths.count == files.count else {
                    throw ProjectError.unsupported("Unresolved PBXCopyFilesBuildPhase in \(target.name)")
                }
                // Tuist uses an install-only Products Directory phase to order inputs for a normal build.
                if deploymentOnly,
                    (folder == "16"
                        && zip(files, paths).allSatisfy { id, url in
                            url.pathExtension == "bundle" || installOnly.contains(id)
                                || workspace.staticProducts.contains(url)
                                || workspace.unresolvedInstallFiles.contains(id)
                        })
                        || (path.isEmpty && installOnly.count == files.count)
                {
                    continue
                }
                guard installOnly.isEmpty, workspace.staticProducts.isDisjoint(with: paths),
                    target.isApplication || target.isAppExtension,
                    try (phase.string("buildActionMask") ?? "2147483647") == "2147483647",
                    try (phase.string("runOnlyForDeploymentPostprocessing") ?? "0") == "0"
                else { throw ProjectError.unsupported("Unsupported workspace embed phase in \(target.name)") }
                for (id, source) in zip(files, paths) {
                    let file = try object(id)
                    let attrs = try file.dictionary("settings")
                    let flags = try PBXObject(id: id, fields: attrs).ids("ATTRIBUTES")
                    guard attrs.keys.allSatisfy({ $0 == "ATTRIBUTES" }),
                        Set(flags).isSubset(of: ["CodeSignOnCopy", "RemoveHeadersOnCopy"])
                    else { throw ProjectError.unsupported("Unsupported embed attributes in \(target.name)") }
                    guard !filter.excludes(source.lastPathComponent),
                        !result.embeddedFrameworks.contains(where: { $0.source == source }),
                        !result.embeddedProducts.contains(source)
                    else { throw ProjectError.unsupported("Filtered or duplicate embed in \(target.name)") }
                    switch (folder, source.pathExtension) {
                    case ("10", let type)
                    where ["framework", "dylib"].contains(type)
                        && path.isEmpty && flags.contains("CodeSignOnCopy"):
                        result.embeddedFrameworks.append(
                            EmbeddedFramework(source: source, removeHeaders: flags.contains("RemoveHeadersOnCopy")))
                    case ("13", "appex") where target.isApplication && path.isEmpty:
                        result.embeddedProducts.append(source)
                    case ("16", "app")
                    where target.isApplication && settings["PLATFORM_NAME"] == "iphonesimulator"
                        && ["$(CONTENTS_FOLDER_PATH)/Watch", "Watch"].contains(path):
                        result.embeddedProducts.append(source)
                    default: throw ProjectError.unsupported("Invalid embed destination for \(source.lastPathComponent)")
                    }
                }
                continue
            }
            if let deploymentOnly = try phase.string("runOnlyForDeploymentPostprocessing"), deploymentOnly != "0" {
                throw ProjectError.unsupported("Deployment-only build phase \(phase.isa) in \(target.name)")
            }
            if let mask = try phase.string("buildActionMask"), mask != "2147483647" {
                throw ProjectError.unsupported("Custom build action mask on \(phase.isa) in \(target.name)")
            }
            let files = try phase.ids("files")
            switch phase.isa {
            case "PBXSourcesBuildPhase", "PBXResourcesBuildPhase", "PBXFrameworksBuildPhase":
                break
            case "PBXHeadersBuildPhase" where !target.isResourceBundle || files.isEmpty: break
            default:
                let label = try phase.string("name").map { " (\($0))" } ?? ""
                throw ProjectError.unsupported("Build phase \(phase.isa)\(label) in \(target.name)")
            }
            for buildFileID in files where !workspace.excluded.contains(buildFileID) {
                let buildFile = try object(buildFileID, kind: "PBXBuildFile")
                guard try buildFile.applies(to: settings["PLATFORM_NAME"] ?? "") else { continue }
                let attributes = try buildFile.dictionary("settings")
                let perFileSettings = PBXObject(id: buildFileID, fields: attributes)
                let weak: Bool
                if phase.isa == "PBXFrameworksBuildPhase" {
                    context?.stage = .fileSettings
                    let flags = try perFileSettings.ids("ATTRIBUTES")
                    guard attributes.keys.allSatisfy({ $0 == "ATTRIBUTES" }), flags.isEmpty || flags == ["Weak"] else {
                        throw ProjectError.unsupported("Per-file build settings on \(buildFileID) in \(target.name)")
                    }
                    weak = !flags.isEmpty
                    context?.stage = .links
                } else {
                    weak = false
                }
                if let url = resolved[buildFileID] {
                    guard phase.isa == "PBXFrameworksBuildPhase" || !buildFile.hasContent("settings"),
                        !filter.excludes(url.lastPathComponent)
                    else {
                        throw ProjectError.unsupported("Filtered or customized workspace product in \(target.name)")
                    }
                    switch (phase.isa, url.pathExtension) {
                    case ("PBXFrameworksBuildPhase", "framework"):
                        result.linkage.record(
                            url.lastPathComponent, weak: weak && !workspace.staticProducts.contains(url))
                        result.linkedFrameworks.append(url)
                    case ("PBXFrameworksBuildPhase", "a"): break  // Linked from the scheduled archive artifact.
                    case ("PBXResourcesBuildPhase", "bundle"): result.resources.append(url)
                    default: throw ProjectError.unsupported("Unexpected workspace product \(url.lastPathComponent)")
                    }
                    continue
                }
                let reference = try buildFile.string("fileRef").map { try object($0) }
                var input: URL?
                if let ref = reference, ref.isa == "PBXFileReference", phase.isa != "PBXFrameworksBuildPhase" {
                    let url = try fileURL(ref, settings: settings)
                    if filter.excludes(url.path) { continue }
                    input = url
                }
                if let ref = reference, ref.isa == "XCVersionGroup",
                    phase.isa == "PBXSourcesBuildPhase" || phase.isa == "PBXResourcesBuildPhase"
                {
                    let url = try fileURL(ref, settings: settings)
                    if filter.excludes(url.path) { continue }
                    let version = try modelVersion(ref, at: url)
                    if let previous = result.modelVersions[url], previous != version {
                        throw ProjectError.invalid("Conflicting model versions for \(url.lastPathComponent)")
                    }
                    result.modelVersions[url] = version
                    input = url
                }
                if phase.isa == "PBXHeadersBuildPhase" {
                    guard let input, attributes.keys.allSatisfy({ $0 == "ATTRIBUTES" }) else {
                        throw ProjectError.unsupported("Header reference in \(target.name)")
                    }
                    result.headers.append(try Header(input, attributes: perFileSettings.ids("ATTRIBUTES")))
                    continue
                }
                context?.stage = .fileSettings
                if phase.isa == "PBXSourcesBuildPhase", let input, input.pathExtension != "swift",
                    Self.sourceExtensions.contains(input.pathExtension), attributes.count == 1,
                    let raw = try perFileSettings.string("COMPILER_FLAGS")
                {
                    result.clangFlags[input.path] = try words(BuildSettings.substitute(raw, values: settings))
                } else if !weak && attributes.keys.contains(where: { perFileSettings.hasContent($0) }) {
                    guard acceptsIntents, phase.isa == "PBXSourcesBuildPhase", attributes.count == 1,
                        attributes["ATTRIBUTES"] as? [String] == ["codegen"],
                        let ref = reference,
                        (try ref.string("path") ?? ref.name).hasSuffix(".intentdefinition")
                    else {
                        throw ProjectError.unsupported("Per-file build settings on \(buildFileID) in \(target.name)")
                    }
                }
                context?.stage = PlanContext.Stage(phase: phase.isa)
                if let product = try buildFile.string("productRef") {
                    guard phase.isa == "PBXFrameworksBuildPhase", !weak, !buildFile.hasContent("fileRef") else {
                        throw ProjectError.unsupported("Swift package build product in \(phase.isa) of \(target.name)")
                    }
                    result.linkedProducts.append(product)
                    continue
                }
                guard let ref = reference else { throw ProjectError.invalid("Missing fileRef in \(buildFileID)") }
                switch phase.isa {
                case "PBXSourcesBuildPhase":
                    if acceptsIntents, ref.isa == "PBXVariantGroup", ref.name.hasSuffix(".intentdefinition") {
                        let variants = try intentVariants(ref, settings: settings)
                        if !filter.excludes(variants.model.path) { result.sources.append(variants.model) }
                        result.resources += variants.strings.filter { !filter.excludes($0.path) }
                        continue
                    }
                    guard let url = input else {
                        throw ProjectError.unsupported("Source reference \(ref.isa) in \(target.name)")
                    }
                    if url.pathExtension == "docc" { continue }
                    if CoreDataModel.accepts(url) {
                        result.codegenModels.insert(url)
                        result.resources.append(url)
                    } else if Metal.isSource(url) || url.pathExtension == "xcassets" {
                        result.resources.append(url)
                    } else if Self.sourceExtensions.contains(url.pathExtension)
                        || (acceptsIntents && url.pathExtension == "intentdefinition")
                    {
                        result.sources.append(url)
                    } else {
                        throw ProjectError.unsupported("Source type of \(url.lastPathComponent)")
                    }
                case "PBXResourcesBuildPhase":
                    if let input {
                        result.resources.append(input)
                    } else if ref.isa == "PBXVariantGroup" {
                        for child in try ref.ids("children") {
                            let file = try fileURL(object(child, kind: "PBXFileReference"), settings: settings)
                            if !filter.excludes(file.path) { result.resources.append(file) }
                        }
                    } else {
                        throw ProjectError.unsupported("Resource reference \(ref.isa) in \(target.name)")
                    }
                default:
                    if try excludedReference(ref) { continue }
                    if let owner = productOwners[ref.id] {
                        let library = try object(owner)
                        guard library.isStaticLibrary else {
                            throw ProjectError.unsupported(
                                "Linked target \(library.name) has product type \(library.productType)")
                        }
                        // Static libraries are linked by their scheduled artifact, regardless of PBX product spelling.
                        result.linkedTargets.append(owner)
                    } else if let slice = try binarySlice(ref, settings: settings) {
                        let key = slice.framework ? slice.library.lastPathComponent : slice.binary.path
                        result.linkage.record(key, weak: weak && slice.dynamic)
                        result.binaryLinks.append(slice)
                    } else {
                        switch try SDKLink.resolve(
                            ref, sdk: settings["PLATFORM_NAME"] ?? "", sdkRoot: settings["SDKROOT"])
                        {
                        case .framework(let name):
                            result.linkage.record(name + ".framework", weak: weak)
                            result.frameworks.append(name)
                        case .library(let name):
                            result.linkage.record("-l" + name, weak: weak)
                            result.sdkLibraries.append(name)
                        case nil:
                            let path = try ref.string("path") ?? ref.name
                            throw ProjectError.unsupported("Linked artifact \(path) in \(target.name)")
                        }
                    }
                }
            }
        }

        context?.stage = .synchronizedGroups
        let owned = try target.ids("fileSystemSynchronizedGroups")
        let shared = try navigatorItems(ofKind: "PBXFileSystemSynchronizedRootGroup")
            .filter { !owned.contains($0.id) && $0.hasContent("exceptions") }
        for id in owned + shared.map(\.id) {
            let group = try object(id, kind: "PBXFileSystemSynchronizedRootGroup")
            let inferred = try synchronizedInputs(
                group, owned: owned.contains(id), target: target, phaseKinds: phaseKinds, settings: settings,
                filter: filter, acceptsIntents: acceptsIntents
            )
            result.sources.append(contentsOf: inferred.sources)
            result.resources.append(contentsOf: inferred.resources)
            result.codegenModels.formUnion(inferred.codegenModels)
            result.copies.append(contentsOf: inferred.copies)
            result.headers.append(contentsOf: inferred.headers)
            result.clangFlags.merge(inferred.clangFlags) { _, new in new }
        }
        for url in result.resources where CoreDataModel.accepts(url) && result.modelVersions[url] == nil {
            context?.stage = result.codegenModels.contains(url) ? .sources : .resources
            result.modelVersions[url] = try CoreDataModel.validate(url)
        }
        context?.stage = .sources
        if target.isAppExtension, !result.sources.contains(where: { $0.pathExtension == "swift" }) {
            throw ProjectError.unsupported("App extension \(target.name) requires Swift sources")
        }
        if result.sources.contains(where: { $0.pathExtension == "intentdefinition" }) {
            context?.stage = .intents
            let language = settings["INTENTS_CODEGEN_LANGUAGE"] ?? "Automatic"
            guard ["Automatic", "Swift"].contains(language),
                result.sources.contains(where: { $0.pathExtension == "swift" })
            else {
                throw ProjectError.unsupported(
                    "Intent definition sources require Swift code generation in \(target.name)")
            }
        }
        return result
    }

    private func intentVariants(_ group: PBXObject, settings: [String: String]) throws -> (model: URL, strings: [URL]) {
        let folder = try fileURL(group, settings: settings)
        let strings = (group.name as NSString).deletingPathExtension + ".strings"
        var locales = Set<String>()
        var model: URL?
        var translations: [URL] = []
        for id in try group.ids("children") {
            let child = try object(id, kind: "PBXFileReference")
            try child.rejectPlatformFilters()
            let file = try fileURL(child, settings: settings)
            let directory = file.deletingLastPathComponent()
            let locale = directory.deletingPathExtension().lastPathComponent
            guard directory.pathExtension == "lproj", directory.deletingLastPathComponent().path == folder.path,
                try child.string("name").map({ $0 == locale }) ?? true, locales.insert(locale).inserted,
                file.lastPathComponent == group.name || file.lastPathComponent == strings
            else { throw ProjectError.invalid("Invalid localized member \(file.path) in \(group.name)") }
            if file.lastPathComponent == group.name {
                guard model == nil else { throw ProjectError.invalid("Multiple intent definitions in \(group.name)") }
                model = file
            } else {
                translations.append(file)
            }
        }
        guard let model else { throw ProjectError.invalid("Missing intent definition in \(group.name)") }
        return (model, translations)
    }

    private func synchronizedInputs(
        _ group: PBXObject,
        owned: Bool,
        target: PBXObject,
        phaseKinds: [String: String],
        settings: [String: String],
        filter: SourceFileFilter, acceptsIntents: Bool
    ) throws -> BuildInputs {
        var exceptions: Set<String> = []
        var headerAttributes = [String: String]()
        var perFileFlags = [String: [String]]()
        var platforms = [String: [String]]()
        var memberships = [(PBXObject, Set<String>)]()
        for id in try group.ids("exceptions") {
            let exception = try object(id)
            switch exception.isa {
            case "PBXFileSystemSynchronizedBuildFileExceptionSet":
                guard try exception.requiredString("target") == target.id else { continue }
                let supported = Set([
                    "isa", "target", "membershipExceptions", "publicHeaders", "privateHeaders",
                    "additionalCompilerFlagsByRelativePath", "platformFiltersByRelativePath",
                    "attributesByRelativePath",
                ])
                if let field = exception.fields.keys.sorted().first(where: {
                    !supported.contains($0) && exception.hasContent($0)
                }) {
                    throw ProjectError.unsupported("Synchronized file exception \(field) in \(target.name)")
                }
                exceptions.formUnion(try exception.ids("membershipExceptions"))
                for (path, attributes) in try exception.dictionary("attributesByRelativePath") {
                    guard acceptsIntents, path.hasSuffix(".intentdefinition"), attributes as? [String] == ["codegen"]
                    else { throw ProjectError.unsupported("attributesByRelativePath for \(path)") }
                }
                for (key, visibility) in [("publicHeaders", "Public"), ("privateHeaders", "Private")] {
                    for path in try exception.ids(key) {
                        guard headerAttributes.updateValue(visibility, forKey: path) == nil else {
                            throw ProjectError.invalid("Conflicting header visibility for \(path)")
                        }
                    }
                }
                for (path, raw) in try exception.dictionary("additionalCompilerFlagsByRelativePath") {
                    let ext = (path as NSString).pathExtension
                    guard let flags = raw as? String, Self.sourceExtensions.contains(ext), ext != "swift" else {
                        throw ProjectError.unsupported("additionalCompilerFlagsByRelativePath for \(path)")
                    }
                    perFileFlags[path] = try words(BuildSettings.substitute(flags, values: settings))
                }
                for (path, raw) in try exception.dictionary("platformFiltersByRelativePath") {
                    guard let filters = raw as? [String] else {
                        throw ProjectError.unsupported("platformFiltersByRelativePath for \(path)")
                    }
                    platforms[path] = filters
                }
            case "PBXFileSystemSynchronizedGroupBuildPhaseMembershipExceptionSet":
                let phase = try exception.requiredString("buildPhase")
                guard phaseKinds[phase] != nil else { continue }
                if let field = exception.fields.keys.sorted().first(where: {
                    !["isa", "buildPhase", "membershipExceptions"].contains($0) && exception.hasContent($0)
                }) {
                    throw ProjectError.unsupported("Synchronized build phase membership \(field) in \(target.name)")
                }
                memberships.append((try object(phase), Set(try exception.ids("membershipExceptions"))))
            default:
                throw ProjectError.unsupported("Synchronized group exception \(exception.isa)")
            }
        }
        // Membership exceptions invert the group default. Other targets can opt
        // into individual files without scanning the rest of the owning app.
        guard owned || !exceptions.isEmpty || !memberships.isEmpty else { return BuildInputs() }
        let folder = try fileURL(group, settings: settings)
        let excluded = owned ? exceptions : []
        let explicitFolders = Set(try group.ids("explicitFolders"))
        let explicitTypes = try group.dictionary("explicitFileTypes")
        let infoPlistPath = try settings["INFOPLIST_FILE"].flatMap { path -> String? in
            guard !path.isEmpty else { return nil }
            return try inputURL(path, relativeTo: root, settings: settings).path
        }
        let entitlementsPath = try settings["CODE_SIGN_ENTITLEMENTS"].flatMap { path -> String? in
            guard !path.isEmpty else { return nil }
            return try inputURL(path, relativeTo: root, settings: settings).path
        }
        let fileManager = FileManager.default
        var result = BuildInputs()
        func scan(_ directory: URL, selected: Set<String>? = nil, phase: PBXObject? = nil) throws {
            let contents: [URL]
            if let selected {
                let resolved = directory.resolvingSymlinksInPath()
                contents = try selected.sorted().map { path in
                    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
                    guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.contains("\0") })
                    else { throw ProjectError.invalid("Invalid synchronized membership \(path)") }
                    let entry = directory.appending(path: path)
                    guard entry.resolvingSymlinksInPath().path == resolved.appending(path: path).path,
                        fileManager.fileExists(atPath: entry.path)
                    else { throw ProjectError.invalid("Unsafe or missing synchronized member \(path)") }
                    return entry
                }
            } else {
                do {
                    contents = try fileManager.contentsOfDirectory(
                        at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                        options: [.skipsHiddenFiles]
                    ).sorted { $0.lastPathComponent < $1.lastPathComponent }
                } catch {
                    throw ProjectError.invalid(
                        "Cannot read synchronized folder \(directory.path): \(error.localizedDescription)")
                }
            }
            for entry in contents {
                // Directory enumeration can canonicalize /var to /private/var. Keep
                // paths relative to the group as written in the project.
                let url =
                    selected != nil
                    ? entry
                    : directory.appending(
                        path: entry.lastPathComponent,
                        directoryHint: entry.hasDirectoryPath ? .isDirectory : .notDirectory)
                let path = String(url.path.dropFirst(folder.path.count + 1))
                if let filters = platforms[path],
                    try !PBXObject(id: path, fields: ["platformFilters": filters]).applies(
                        to: settings["PLATFORM_NAME"] ?? "")
                {
                    continue
                }
                guard phase != nil || !excluded.contains(path), url.path != infoPlistPath, url.path != entitlementsPath
                else {
                    continue
                }
                let fileExtension = url.pathExtension.lowercased()
                let type = explicitTypes[path] as? String
                if explicitTypes[path] != nil, type == nil {
                    throw ProjectError.invalid("Invalid explicit file type for \(path)")
                }
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if !owned, values.isSymbolicLink == true {
                    throw ProjectError.unsupported("Synchronized member symbolic link \(path)")
                }
                let folderReference = explicitFolders.contains(path) || type == "folder"
                let isInput =
                    folderReference || values.isDirectory != true
                    || Self.resourcePackages.contains(fileExtension)
                    || Self.unsupportedSynchronizedExtensions.contains(fileExtension)
                if isInput, filter.excludes(url.path) { continue }
                if let phase {
                    let source = Self.sourceExtensions.contains(url.pathExtension) || Metal.isSource(url)
                    switch phase.isa {
                    case "PBXCopyFilesBuildPhase" where values.isDirectory != true:
                        result.copies.append(try ResourceCopy(url, phase: phase, target: target, settings: settings))
                        continue
                    case "PBXSourcesBuildPhase"
                    where source || ["docc", "xcassets"].contains(fileExtension) || CoreDataModel.accepts(url)
                        || (acceptsIntents && fileExtension == "intentdefinition"):
                        break
                    case "PBXResourcesBuildPhase"
                    where isInput && !source
                        && !Self.nonBuildExtensions.contains(fileExtension)
                        && !Self.unsupportedSynchronizedExtensions.contains(fileExtension):
                        break
                    default:
                        throw ProjectError.unsupported(
                            "Synchronized build phase membership for \(path) in \(target.name)")
                    }
                }
                if folderReference {
                    guard values.isDirectory == true else {
                        throw ProjectError.invalid("Synchronized folder reference \(path) is not a directory")
                    }
                    result.resources.append(url)
                } else if let visibility = headerAttributes[path] {
                    result.headers.append(try Header(url, attributes: [visibility]))
                } else if fileExtension == "intentdefinition", acceptsIntents {
                    result.sources.append(url)
                } else if Self.sourceExtensions.contains(url.pathExtension) || Metal.isSource(url) {
                    if let type, !type.hasPrefix("sourcecode.") {
                        throw ProjectError.unsupported("Explicit synchronized file type \(type) for \(path)")
                    }
                    guard values.isDirectory != true else {
                        throw ProjectError.unsupported("Source file path \(path) is a directory")
                    }
                    if Metal.isSource(url) {
                        result.resources.append(url)
                    } else {
                        result.clangFlags[url.path] = perFileFlags[path]
                        result.sources.append(url)
                    }
                } else if Self.nonBuildExtensions.contains(fileExtension) {
                    continue
                } else if Self.unsupportedSynchronizedExtensions.contains(fileExtension)
                    || type?.hasPrefix("sourcecode.") == true
                {
                    throw ProjectError.unsupported("Synchronized file type of \(path) in \(target.name)")
                } else if Self.resourcePackages.contains(fileExtension) || values.isDirectory != true {
                    if CoreDataModel.accepts(url), !target.isResourceBundle, phase?.isa != "PBXResourcesBuildPhase" {
                        result.codegenModels.insert(url)
                    }
                    result.resources.append(url)
                } else {
                    guard values.isSymbolicLink != true else {
                        throw ProjectError.unsupported("Synchronized folder symbolic link \(path)")
                    }
                    try scan(url)
                }
            }
        }
        try scan(folder, selected: owned ? nil : exceptions)
        // Phase-specific entries add files independently of the target's default membership.
        for (phase, paths) in memberships {
            try scan(folder, selected: paths, phase: phase)
        }
        return result
    }

    func fileURL(_ file: PBXObject, settings: [String: String], active: Set<String> = []) throws -> URL {
        guard !active.contains(file.id) else {
            throw ProjectError.invalid("Group hierarchy cycle at \(file.id)")
        }
        let tree = try file.string("sourceTree") ?? "<group>"
        let path = try file.string("path") ?? (file.isa == "PBXFileReference" ? file.requiredString("name") : "")
        switch tree {
        case "<group>":
            let parentIDs = parents[file.id, default: []]
            guard parentIDs.count <= 1 else {
                throw ProjectError.invalid("Reference \(file.id) has more than one parent group")
            }
            let directory =
                try parentIDs.first.map {
                    try fileURL(object($0), settings: settings, active: active.union([file.id]))
                } ?? root
            return try inputURL(path, relativeTo: directory, settings: settings)
        case "SOURCE_ROOT", "SRCROOT", "PROJECT_DIR":
            return try inputURL(path, relativeTo: root, settings: settings)
        case "DERIVED_FILE_DIR", "DERIVED_FILES_DIR", "DERIVED_SOURCES_DIR", "TARGET_TEMP_DIR":
            guard let base = settings[tree], base.hasPrefix("/") else {
                throw ProjectError.unsupported("Unresolved generated source tree \(tree)")
            }
            return try inputURL(path, relativeTo: URL(fileURLWithPath: base, isDirectory: true), settings: settings)
        case "<absolute>":
            let url = try inputURL(path, relativeTo: root, settings: settings)
            guard BuildSettings.substitute(path, values: settings).hasPrefix("/") else {
                throw ProjectError.invalid("Absolute reference path is relative: \(path)")
            }
            return url
        default:
            throw ProjectError.unsupported("Source tree \(tree) for \(path)")
        }
    }

    private func inputURL(_ path: String, relativeTo root: URL, settings: [String: String]) throws -> URL {
        let expanded = BuildSettings.substitute(path, values: settings)
        guard !expanded.contains("$("), !expanded.contains("${") else {
            throw ProjectError.unsupported("Unresolved variable in path \(path)")
        }
        return Self.absoluteURL(expanded, relativeTo: root)
    }

    private static func absoluteURL(_ path: String, relativeTo root: URL) -> URL {
        if path.isEmpty { return root }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path).standardizedFileURL }
        return root.appending(path: path).standardizedFileURL
    }

    func object(_ id: String, kind: String? = nil) throws -> PBXObject {
        guard let object = objects[id], let isa = object.fields["isa"] as? String else {
            throw ProjectError.invalid("Missing or malformed object \(id)")
        }
        if let kind, isa != kind {
            throw ProjectError.invalid("Expected \(kind) for \(id), found \(isa)")
        }
        return object
    }

    private func unique<Element, Key: Hashable>(_ elements: [Element], by key: (Element) -> Key) -> [Element] {
        var seen: Set<Key> = []
        return elements.filter { seen.insert(key($0)).inserted }
    }

    private static let sourceExtensions: Set<String> = ["swift", "m", "mm", "c", "cc", "cpp", "cxx", "s", "S"]
    private static let nonBuildExtensions: Set<String> = [
        "h", "hh", "hpp", "hxx", "pch", "xcconfig", "entitlements", "modulemap", "docc",
    ]
    private static let resourcePackages: Set<String> = [
        "xcassets", "icon", "bundle", "mlmodelc", "xcdatamodel", "xcdatamodeld",
    ]
    private static let unsupportedSynchronizedExtensions: Set<String> = [
        "a", "dylib", "tbd", "framework", "xcframework", "intentdefinition", "xcmappingmodel",
        "mlmodel", "mlpackage", "atlas", "scnassets", "xcdoc", "xcodeproj",
    ]
}

struct SourceFileFilter {
    private struct Pattern {
        let glob: String
        let depth: Int
    }

    private let excluded: [Pattern]
    private let included: [Pattern]

    init(settings: [String: String], target: String) throws {
        func patterns(_ key: String) throws -> [Pattern] {
            guard let list = try? words(settings[key] ?? "") else {
                throw ProjectError.invalid("Malformed \(key) in \(target)")
            }
            return try list.map { glob in
                guard !glob.contains("$"), !glob.contains("\0"), !glob.contains("\\"),
                    glob.wholeMatch(of: /(?:[^\[\]]|\[[!^]?[^!^\[\]\/][^\[\]\/]*\])+/) != nil
                else {
                    throw ProjectError.unsupported("Unresolved or unsupported \(key) pattern in \(target): \(glob)")
                }
                return Pattern(glob: glob, depth: glob.hasPrefix("/") ? 0 : glob.split(separator: "/").count)
            }
        }
        excluded = try patterns("EXCLUDED_SOURCE_FILE_NAMES")
        included = try patterns("INCLUDED_SOURCE_FILE_NAMES")
    }

    func excludes(_ path: String) -> Bool {
        guard !excluded.isEmpty else { return false }
        let components = path.split(separator: "/")
        func matches(_ pattern: Pattern) -> Bool {
            // Xcode matches a relative glob against the last N path components.
            guard pattern.depth <= components.count else { return false }
            let start = components.suffix(pattern.depth).first?.startIndex ?? path.startIndex
            return fnmatch(pattern.glob, String(path[start...]), FNM_PATHNAME) == 0
        }
        return excluded.contains(where: matches) && !included.contains(where: matches)
    }
}

private struct BuildInputs {
    var sources: [URL] = []
    var resources: [URL] = []
    var modelVersions: [URL: String] = [:]
    var codegenModels = Set<URL>()
    var copies: [ResourceCopy] = []
    var frameworks: [String] = []
    var sdkLibraries: [String] = []
    var linkedFrameworks: [URL] = []
    var binaryLinks: [BinarySlice] = []
    var linkage = Linkage()
    var embeddedFrameworks: [EmbeddedFramework] = []
    var embeddedProducts: [URL] = []
    var scripts: [ScriptPhase] = []
    var headers: [Header] = []
    var clangFlags: [String: [String]] = [:]
    var linkedTargets: [String] = []
    var linkedProducts: [String] = []
}

struct PBXObject {
    let id: String
    let fields: [String: Any]

    var isa: String { (fields["isa"] as? String) ?? "(missing isa)" }
    var isEmptyCopyPhase: Bool {
        isa == "PBXCopyFilesBuildPhase" && (fields["files"] == nil || (fields["files"] as? [String])?.isEmpty == true)
    }
    var name: String { (fields["name"] as? String) ?? id }
    var productType: String { (fields["productType"] as? String) ?? "(none)" }
    var isHostTool: Bool {
        isa == "PBXNativeTarget"
            && ["com.apple.product-type.tool", "com.apple.product-type.tool.host-build"].contains(productType)
    }
    var isWatchContainer: Bool { productType == "com.apple.product-type.application.watchapp2" }
    var isWatchExtension: Bool { productType == "com.apple.product-type.watchkit2-extension" }
    var isApplication: Bool {
        isa == "PBXNativeTarget" && (productType == "com.apple.product-type.application" || isWatchContainer)
    }
    var isAppExtension: Bool {
        isa == "PBXNativeTarget" && (productType == "com.apple.product-type.app-extension" || isWatchExtension)
    }
    var isFramework: Bool { isa == "PBXNativeTarget" && productType == "com.apple.product-type.framework" }
    var isResourceBundle: Bool { isa == "PBXNativeTarget" && productType == "com.apple.product-type.bundle" }
    var isBundle: Bool { isApplication || isAppExtension || isFramework || isResourceBundle }
    var wrapperExtension: String {
        if isResourceBundle { return "bundle" }
        if isFramework { return "framework" }
        return isAppExtension ? "appex" : (isApplication ? "app" : "")
    }
    var isStaticLibrary: Bool { isa == "PBXNativeTarget" && productType == "com.apple.product-type.library.static" }

    func string(_ key: String) throws -> String? {
        guard let value = fields[key] else { return nil }
        if let value = value as? String { return value }
        if let value = value as? NSNumber { return value.stringValue }
        throw ProjectError.invalid("Expected a string for \(key) in \(id)")
    }

    func requiredString(_ key: String) throws -> String {
        guard let value = try string(key), !value.isEmpty else {
            throw ProjectError.invalid("Missing \(key) in \(id)")
        }
        return value
    }

    func ids(_ key: String) throws -> [String] {
        guard let value = fields[key] else { return [] }
        guard let ids = value as? [String] else {
            throw ProjectError.invalid("Expected a list for \(key) in \(id)")
        }
        return ids
    }

    func dictionary(_ key: String) throws -> [String: Any] {
        guard let value = fields[key] else { return [:] }
        guard let dictionary = value as? [String: Any] else {
            throw ProjectError.invalid("Expected a dictionary for \(key) in \(id)")
        }
        return dictionary
    }

    func hasContent(_ key: String) -> Bool {
        guard let field = fields[key] else { return false }
        if let value = field as? String { return !value.isEmpty }
        if let value = field as? [Any] { return !value.isEmpty }
        if let value = field as? [String: Any] { return !value.isEmpty }
        return true
    }

    // PBX platform filters use platform families, not SDK names or deployment versions.
    func applies(to sdk: String) throws -> Bool {
        guard hasContent("platformFilter") || hasContent("platformFilters") else { return true }
        let single = try string("platformFilter")
        let list = try ids("platformFilters")
        let filters = single.map { [$0] } ?? list
        let families = [
            "macosx": "macos", "iphonesimulator": "ios", "watchsimulator": "watchos",
            "appletvsimulator": "tvos", "xrsimulator": "xros",
        ]
        guard single == nil || list.isEmpty, let family = families[sdk],
            filters.allSatisfy({ families.values.contains($0) || $0 == "maccatalyst" })
        else { throw ProjectError.unsupported("Platform filter on \(isa) \(id)") }
        return filters.contains(family)
    }

    func rejectPlatformFilters() throws {
        if hasContent("platformFilter") || hasContent("platformFilters") {
            throw ProjectError.unsupported("Platform filters on \(isa) \(id)")
        }
    }
}

struct BuildSettings {
    enum Value {
        case scalar(String)
        case words([String])

        init(_ raw: Any, key: String) throws {
            if let string = raw as? String {
                self = .scalar(string)
            } else if let words = raw as? [String] {
                self = .words(words)
            } else if let number = raw as? NSNumber {
                self = .scalar(number.stringValue)
            } else {
                throw ProjectError.invalid("Invalid build setting value for \(key)")
            }
        }
    }

    private indirect enum Assignment {
        case value(Value, inherited: Assignment?)
    }

    private var assignments: [String: Assignment] = [:]
    private static let maxExpansionDepth = 64

    init(root: URL, file: URL, target: PBXObject, configuration: String, sdk: String) {
        let defaults = [
            "PROJECT_DIR": root.path,
            "PROJECT_FILE_PATH": file.path,
            "PROJECT_NAME": file.deletingPathExtension().lastPathComponent,
            "SRCROOT": root.path,
            "SOURCE_ROOT": root.path,
            "TARGET_NAME": target.name,
            "CONFIGURATION": configuration,
            "HOST_PLATFORM": "macosx",
            "PLATFORM_NAME": sdk,
            "EFFECTIVE_PLATFORM_NAME": sdk == "macosx" ? "" : "-" + sdk,
            "SDKROOT": sdk,
            "PRODUCT_NAME": "$(TARGET_NAME)",
            "PRODUCT_MODULE_NAME": "$(PRODUCT_NAME:c99extidentifier)",
            "EXECUTABLE_NAME": target.isBundle || target.isHostTool ? "$(PRODUCT_NAME)" : "lib$(PRODUCT_NAME).a",
            "FULL_PRODUCT_NAME": target.isBundle ? "$(PRODUCT_NAME).$(WRAPPER_EXTENSION)" : "$(EXECUTABLE_NAME)",
            "WRAPPER_EXTENSION": target.wrapperExtension,
        ]
        for (key, value) in defaults {
            assign(.scalar(value), to: key)
        }
        if target.isApplication { assign(.scalar("APPL"), to: "PRODUCT_BUNDLE_PACKAGE_TYPE") }
        if target.isResourceBundle {
            assign(.scalar("BNDL"), to: "PRODUCT_BUNDLE_PACKAGE_TYPE")
            assign(.scalar(""), to: "EXECUTABLE_NAME")
        }
        if target.isFramework {
            assign(.scalar("FMWK"), to: "PRODUCT_BUNDLE_PACKAGE_TYPE")
            assign(.scalar("mh_dylib"), to: "MACH_O_TYPE")
            assign(.scalar("@rpath"), to: "DYLIB_INSTALL_NAME_BASE")
            assign(.scalar("$(FULL_PRODUCT_NAME)/$(EXECUTABLE_NAME)"), to: "EXECUTABLE_PATH")
        }
        if target.isWatchContainer { assign(.scalar("YES"), to: "XBB_WATCH_CONTAINER") }
        if target.isAppExtension {
            if target.isWatchExtension { assign(.scalar("YES"), to: "XBB_WATCH_EXTENSION") }
            assign(.scalar("XPC!"), to: "PRODUCT_BUNDLE_PACKAGE_TYPE")
            assign(.scalar("YES"), to: "APPLICATION_EXTENSION_API_ONLY")
        }
    }

    mutating func assign(_ value: Value, to key: String) {
        assignments[key] = .value(value, inherited: assignments[key])
    }

    mutating func apply(_ settings: [XCConfig.Setting], sdk: String) throws {
        for setting in settings {
            let selector = try Self.selector(setting.key, location: setting.location)
            if selector.sdk.map({ Self.matches(sdk, glob: $0) }) ?? true {
                assign(.scalar(setting.value), to: selector.key)
            }
        }
    }

    mutating func apply(_ raw: [String: Any], sdk: String) throws {
        var matching: [String: [(pattern: String, value: Value)]] = [:]
        for (key, rawValue) in raw {
            let value = try Value(rawValue, key: key)
            let selector = try Self.selector(key)
            if let pattern = selector.sdk {
                if Self.matches(sdk, glob: pattern) {
                    matching[selector.key, default: []].append((pattern, value))
                }
            } else {
                assign(value, to: selector.key)
            }
        }
        for (key, matches) in matching {
            // Apply broad SDK settings before narrower settings so inherited is available.
            let sorted = matches.sorted { Self.specificity($0.pattern) < Self.specificity($1.pattern) }
            var previous: Int?
            for candidate in sorted {
                let specificity = Self.specificity(candidate.pattern)
                guard specificity != previous else {
                    throw ProjectError.unsupported("Ambiguous SDK conditions for \(key) on \(sdk)")
                }
                assign(candidate.value, to: key)
                previous = specificity
            }
        }
    }

    private static func selector(_ key: String, location: String = "") throws -> (key: String, sdk: String?) {
        guard let start = key.firstIndex(of: "[") else { return (key, nil) }
        let condition = key[start...]
        let prefix = location.isEmpty ? "" : "\(location): "
        guard condition.hasPrefix("[sdk="), condition.last == "]",
            !condition.dropFirst().dropLast().contains("["),
            !condition.dropFirst().dropLast().contains("]")
        else {
            throw ProjectError.unsupported("\(prefix)Build setting condition \(key)")
        }
        let pattern = String(condition.dropFirst(5).dropLast())
        guard !pattern.contains(","), !pattern.contains("=") else {
            throw ProjectError.unsupported("\(prefix)Build setting condition \(key)")
        }
        guard !pattern.isEmpty else {
            throw ProjectError.invalid("\(prefix)Empty SDK condition in \(key)")
        }
        return (String(key[..<start]), pattern)
    }

    func resolve() throws -> [String: String] {
        var resolved: [String: String] = [:]
        var active: Set<String> = []
        var depth = 0

        func render(_ assignment: Assignment?) throws -> String {
            guard case .value(let value, let previous) = assignment else { return "" }
            guard depth < Self.maxExpansionDepth else {
                throw ProjectError.invalid("Build setting expansion is too deep")
            }
            depth += 1
            defer { depth -= 1 }
            var inherited: String?
            func expand(_ expression: String) throws -> String {
                try Self.replaceVariables(in: expression) { token in
                    if token == "inherited" {
                        if inherited == nil { inherited = try render(previous) }
                        return inherited
                    }
                    return try resolveKey(token)
                }
            }
            switch value {
            case .scalar(let string):
                return try expand(string).trimmingCharacters(in: .whitespacesAndNewlines)
            case .words(let words):
                return try words.compactMap { word in
                    let expanded = try expand(word)
                    if word == "$(inherited)" || word == "${inherited}" {
                        return expanded.isEmpty ? nil : expanded
                    }
                    return Self.quoteWord(expanded)
                }.joined(separator: " ")
            }
        }

        func resolveKey(_ key: String) throws -> String? {
            if let value = resolved[key] { return value }
            guard let assignment = assignments[key] else { return nil }
            guard active.insert(key).inserted else {
                throw ProjectError.invalid("Build setting variable cycle at \(key)")
            }
            defer { active.remove(key) }
            let value = try render(assignment)
            resolved[key] = value
            return value
        }

        for key in assignments.keys.sorted() {
            _ = try resolveKey(key)
        }
        return resolved
    }

    static func substitute(_ expression: String, values: [String: String]) -> String {
        replaceVariables(in: expression) { values[$0] }
    }

    static func matches(_ value: String, glob: String) -> Bool {
        let pattern = NSRegularExpression.escapedPattern(for: glob)
            .replacingOccurrences(of: "\\*", with: ".*")
            .replacingOccurrences(of: "\\?", with: ".")
        return value.range(of: "^" + pattern + "$", options: .regularExpression) != nil
    }

    private static func specificity(_ pattern: String) -> Int {
        pattern.filter { $0 != "*" && $0 != "?" }.count * 2 + (pattern.contains("*") || pattern.contains("?") ? 0 : 1)
    }

    private static func quoteWord(_ word: String) -> String {
        guard !word.isEmpty, !word.contains(where: { $0.isWhitespace || $0 == "'" || $0 == "\"" || $0 == "\\" }) else {
            return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        return word
    }

    private static func replaceVariables(in expression: String, lookup: (String) throws -> String?) rethrows -> String {
        guard expression.contains("$") else { return expression }
        struct Reference {
            let prefix: String
            let start: String.Index
            let close: Character
            var parts: [String] = []
            var inDefault = false
            var skip = false
            var invalid = false
        }

        var input = expression[...]
        var stack = [Reference]()
        // Keep excessive expansions unresolved rather than truncating a path.
        var remainingBytes = 1 << 20
        var result = ""
        while let c = input.first {
            let start = input.startIndex
            input.removeFirst()
            let parts: [String]
            let reference: String.Index
            let invalid: Bool
            if c == stack.last?.close, let outer = stack.popLast() {
                parts = outer.parts + [result]
                result = outer.prefix
                reference = outer.start
                invalid = outer.invalid
            } else if c == "$", let next = input.first, next == "(" || next == "{" {
                guard stack.count < maxExpansionDepth else { return expression }
                let skip = stack.last?.skip == true
                stack.append(Reference(prefix: result, start: start, close: next == "(" ? ")" : "}", skip: skip))
                result = ""
                input.removeFirst()
                continue
            } else if c == "$", let key = input.prefixMatch(of: /[A-Za-z_][A-Za-z_0-9]*/) {
                parts = [String(key.output)]
                reference = start
                invalid = false
                input = input[key.range.upperBound...]
            } else if c == ":", let i = stack.indices.last {
                let fallback = input.hasPrefix("default=")
                // Only literal modifier boundaries end a fallback. Keep URL schemes, ports and inserted values intact.
                if stack[i].inDefault, !fallback,
                    input.prefixMatch(of: /[A-Za-z_][A-Za-z_0-9]*[:})]/) == nil
                {
                    result.append(c)
                    continue
                }
                stack[i].parts.append(result)
                result = ""
                stack[i].inDefault = fallback
                if fallback, !stack[i].skip, !stack[i].invalid,
                    let primary = try expand(stack[i].parts, selector: false, lookup: lookup), !primary.isEmpty
                {
                    // Scan the unused default for balanced delimiters without looking up its references.
                    stack[i].skip = true
                }
                continue
            } else {
                result.append(c)
                continue
            }
            if stack.last?.skip == true { continue }
            let selector = stack.last?.inDefault == false
            if !invalid, let value = try expand(parts, selector: selector, lookup: lookup) {
                remainingBytes -= value.utf8.count
                guard remainingBytes >= 0 else { return expression }
                result += value
            } else if let i = stack.indices.last {
                stack[i].invalid = true
            } else {
                result += expression[reference..<input.startIndex]
            }
        }
        if let outer = stack.first { return outer.prefix + expression[outer.start...] }
        return result
    }

    private static func expand(
        _ parts: [String], selector: Bool, lookup: (String) throws -> String?
    ) rethrows -> String? {
        func unresolved(_ text: String) -> Bool {
            text.contains("$") && text.contains(/\$[({A-Za-z_]/)
        }
        guard let key = parts.first, !key.isEmpty, !parts.contains(where: unresolved) else { return nil }
        let resolved = try lookup(key)
        // An identifier modifier must not convert a missing reference into a usable filename.
        if parts.count > 1, let resolved, unresolved(resolved) { return nil }
        // Missing selectors behave like empty strings, but an unresolved path must survive validation.
        guard
            resolved != nil || (selector && key.wholeMatch(of: /[A-Za-z_][A-Za-z_0-9]*/) != nil)
                || parts.dropFirst().contains(where: { $0.hasPrefix("default=") })
        else { return nil }
        var value = resolved ?? ""
        for modifier in parts.dropFirst() {
            switch modifier {
            case let fallback where fallback.hasPrefix("default="):
                if value.isEmpty { value = String(fallback.dropFirst("default=".count)) }
            case "lower": value = value.lowercased()
            case "upper": value = value.uppercased()
            case "identifier", "c99extidentifier":
                value = value.replacingOccurrences(of: "[^A-Za-z0-9_]", with: "_", options: .regularExpression)
                if value.first?.isNumber == true { value = "_" + value }
            case "rfc1034identifier":
                value = value.replacingOccurrences(of: "[^A-Za-z0-9-]", with: "-", options: .regularExpression)
            default: return nil
            }
        }
        return value
    }
}
