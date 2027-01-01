import Foundation

/// The declared graph spans projects. PBX object IDs are scoped to their containing project.
struct WorkspaceGraph {
    struct Key: Hashable {
        let project: Int
        let id: String
    }

    struct Edge: Encodable {
        let kind: String
        let objectID: String
        let reference: String
        let destination: Int?
        let issue: String?
    }

    struct Row: Encodable {
        let id: Int
        let project: String
        let target: String
        let productType: String
        var edges: [Edge] = []
        var features: [String: Int] = [:]
        var scripts: [String] = []
        var diagnostics: [String] = []
        var standaloneSwiftFiles: Int?

        mutating func count(_ key: String, _ n: Int = 1) {
            if n > 0 { features[key, default: 0] += n }
        }
    }

    struct Summary: Encodable {
        struct Count: Encodable {
            var targets = 0
            var occurrences = 0
        }
        let workspaceProjects: Int
        let reachableProjects: Int
        let targets: Int
        var products: [String: Int] = [:]
        var features: [String: Count] = [:]
        var standaloneFrameworkCandidates = 0
    }

    struct Report: Encodable {
        let schema = 1
        let summary: Summary
        let targets: [Row]?
    }

    let projects: [Project]
    // PBX proxies address only PBX projects. Modern targets use their declared names as local IDs.
    let modernProjects: [Int: ModernProject]
    let nodes: [Key]
    private let byPath: [String: Int]
    private var targetIDs = [Key: Int]()
    private var productIDs = [Key: Int]()
    private var byProduct = [String: [Int]]()
    private var hostProducts = [String: [Int]]()

    init(_ workspace: URL, overrides: [String: String] = [:]) throws {
        let files = workspace.pathExtension == "xcodeproj" ? [workspace] : try WorkspaceFiles.projects(in: workspace)
        guard !files.isEmpty else { throw ProjectError.invalid("Workspace has no Xcode projects") }
        var projects = [Project]()
        var modern = [ModernProject]()
        for file in files {
            if ModernProject.exists(at: file) {
                modern.append(try ModernProject(file))
            } else {
                projects.append(try Project(file, overrides: overrides))
            }
        }
        self.projects = projects
        byPath = Dictionary(uniqueKeysWithValues: projects.enumerated().map { ($1.file.path, $0) })
        modernProjects = Dictionary(uniqueKeysWithValues: modern.enumerated().map { (projects.count + $0, $1) })
        nodes =
            projects.enumerated().flatMap { i, graph in
                graph.targets.map { Key(project: i, id: $0.id) }
            }
            + modern.enumerated().flatMap { i, graph in
                graph.names.map { Key(project: projects.count + i, id: $0) }
            }
        for (index, key) in nodes.enumerated() {
            guard targetIDs.updateValue(index, forKey: key) == nil else {
                throw ProjectError.invalid("Repeated target \(key.id)")
            }
            if modernProjects[key.project] != nil { continue }
            let graph = projects[key.project]
            let target = try graph.object(key.id)
            guard let ref = try target.string("productReference") else { continue }
            guard productIDs.updateValue(index, forKey: Key(project: key.project, id: ref)) == nil else {
                throw ProjectError.invalid("Multiple owners for product \(ref)")
            }
            let file = try graph.object(ref)
            if let name = try file.string("path") ?? file.string("name") {
                byProduct[name, default: []].append(index)
                if target.isHostTool { hostProducts[name, default: []].append(index) }
            }
        }
    }

    func select(_ name: String) throws -> Int {
        let matches = try nodes.indices.filter {
            let key = nodes[$0]
            if modernProjects[key.project] != nil { return key.id == name }
            return try projects[key.project].object(key.id).name == name
        }
        guard matches.count == 1 else {
            throw ProjectError.target(
                "Found \(matches.count) targets named \(name). Select a unique target or use --project")
        }
        return matches[0]
    }

    func project(for target: String) throws -> URL {
        let index = try nodes[select(target)].project
        return modernProjects[index]?.project ?? projects[index].file
    }

    /// Resolve proxy type 1 by target ID and type 2 by product ID. Never guess from remoteInfo.
    private func remote(_ proxyID: String, from index: Int, product: Bool) throws -> Int? {
        let graph = projects[index]
        let proxy = try graph.object(proxyID, kind: "PBXContainerItemProxy")
        if let type = try proxy.string("proxyType"), type != (product ? "2" : "1") {
            throw ProjectError.invalid("Unexpected proxy type \(type) on \(proxyID)")
        }
        let portal = try proxy.requiredString("containerPortal")
        let foreign: Int
        if portal == graph.project.id {
            foreign = index
        } else {
            let ref = try graph.object(portal, kind: "PBXFileReference")
            let root = graph.root.path
            let url = try graph.fileURL(ref, settings: ["SRCROOT": root, "PROJECT_DIR": root, "SOURCE_ROOT": root])
            guard let i = byPath[url.standardizedFileURL.path] else { return nil }
            foreign = i
        }
        let key = Key(project: foreign, id: try proxy.requiredString("remoteGlobalIDString"))
        return product ? productIDs[key] : targetIDs[key]
    }

    func inspect(
        _ index: Int, configuration: String, sdk: String, planning: Bool = false, context: PlanContext? = nil,
        settings: [String: String]? = nil, selected: Bool = false
    ) throws -> Row {
        let key = nodes[index]
        if let modern = modernProjects[key.project] {
            let target = try modern.declaration(key.id)
            var row = Row(id: index, project: modern.project.path, target: key.id, productType: target.productType)
            row.scripts = target.scriptNames
            row.count("script", row.scripts.count)
            row.count("packageProduct", target.packageProducts.count)
            for name in target.dependencies {
                let destination = targetIDs[Key(project: key.project, id: name)]
                row.edges.append(
                    .init(
                        kind: "explicit", objectID: name, reference: name, destination: destination,
                        issue: destination == nil ? "unresolved" : nil))
                if destination == nil { row.count("unresolvedDependency") }
            }
            return row
        }
        let graph = projects[key.project]
        let target = try graph.object(key.id)
        var sdk = target.isHostTool ? "macosx" : sdk
        if !planning, target.isApplication || target.isAppExtension {
            // A workspace-wide inventory includes companions for other platforms.
            // Build planning still validates the platform chosen by the parent.
            let declared = [target, graph.project].lazy.compactMap { owner in
                try? graph.config(for: owner, named: configuration).dictionary("buildSettings")["SDKROOT"] as? String
            }.first
            if target.isWatchContainer || target.isWatchExtension || ["watchos", "watchsimulator"].contains(declared) {
                sdk = "watchsimulator"
            } else if ["iphoneos", "iphonesimulator"].contains(declared) {
                sdk = "iphonesimulator"
            }
        }
        var row = Row(id: index, project: graph.file.path, target: target.name, productType: target.productType)
        func record(_ kind: String, _ objectID: String, _ reference: String, _ matches: [Int]) {
            let destination = matches.count == 1 ? matches[0] : nil
            let issue = matches.count > 1 ? "ambiguous" : (matches.isEmpty ? "unresolved" : nil)
            row.edges.append(
                Edge(kind: kind, objectID: objectID, reference: reference, destination: destination, issue: issue))
            if let issue { row.count(issue + "Dependency") }
            if let destination, nodes[destination].project != key.project { row.count("crossProject." + kind) }
        }
        func platform(_ object: PBXObject) {
            if object.hasContent("platformFilter") || object.hasContent("platformFilters") {
                row.count("platformFilter")
            }
        }
        func include(_ object: PBXObject) throws -> Bool {
            guard planning else { return true }
            do {
                return try object.applies(to: sdk)
            } catch {
                // Only preflight can continue. Do not guess the destination
                // of this edge or produce a build job for its owner.
                guard let context else { throw error }
                context.dependencyError = context.dependencyError ?? error
                return false
            }
        }
        platform(target)
        row.count("customBuildRule", try target.ids("buildRules").count)
        row.count("synchronizedGroup", try target.ids("fileSystemSynchronizedGroups").count)
        var packages = Set(try target.ids("packageProductDependencies"))
        for id in try target.ids("dependencies") {
            let dep = try graph.object(id, kind: "PBXTargetDependency")
            guard try include(dep) else { continue }
            platform(dep)
            if let package = try dep.string("productRef") {
                packages.insert(package)
                continue
            }
            let local = try dep.string("target").flatMap { targetIDs[Key(project: key.project, id: $0)] }
            let destination: Int?
            if let proxy = try dep.string("targetProxy") {
                destination = try remote(proxy, from: key.project, product: false)
                if let local, local != destination { throw ProjectError.invalid("Conflicting target proxy \(id)") }
            } else {
                destination = local
            }
            record("explicit", id, id, [destination].compactMap { $0 })
        }
        for phaseID in try target.ids("buildPhases") {
            let phase = try graph.object(phaseID)
            let files = try phase.ids("files")
            platform(phase)
            if (try phase.string("runOnlyForDeploymentPostprocessing") ?? "0") != "0" { row.count("deploymentOnly") }
            if (try phase.string("buildActionMask") ?? "2147483647") != "2147483647" { row.count("customActionMask") }
            let kind: String
            switch phase.isa {
            case "PBXShellScriptBuildPhase":
                row.count("script")
                let label = try phase.string("name") ?? "Run Script"
                row.scripts.append(label)
                if label.localizedCaseInsensitiveContains("SwiftLint") { row.count("swiftLintPhase") }
                continue
            case "PBXHeadersBuildPhase":
                row.count("header", files.count)
                continue
            case "PBXCopyFilesBuildPhase":
                row.count(phase.isEmptyCopyPhase ? "emptyCopyPhase" : "copyPhase")
                kind = "copy"
            case "PBXFrameworksBuildPhase": kind = "link"
            case "PBXResourcesBuildPhase": kind = "resource"
            case "PBXSourcesBuildPhase": kind = "source"
            default:
                row.count("otherPhase")
                continue
            }
            for file in files {
                let buildFile = try graph.object(file, kind: "PBXBuildFile")
                guard try include(buildFile) else { continue }
                platform(buildFile)
                if buildFile.hasContent("settings") { row.count("fileSettings." + kind) }
                if let package = try buildFile.string("productRef") {
                    packages.insert(package)
                    continue
                }
                guard let id = try buildFile.string("fileRef") else {
                    row.count("missingFileRef")
                    continue
                }
                let ref = try graph.object(id)
                let path = try ref.string("path") ?? ref.name
                let ext = (path as NSString).pathExtension
                if kind == "source", ["docc", "intentdefinition", "xcassets"].contains(ext) {
                    row.count("source." + ext)
                }
                if kind == "link" {
                    if ext == "tbd" || ext == "xcframework" { row.count("link." + ext) }
                    if try ref.string("sourceTree") == "DEVELOPER_DIR" { row.count("developerDirectoryLink") }
                }
                if let local = productIDs[Key(project: key.project, id: id)] {
                    record(kind, file, path, [local])
                } else if let remoteRef = try ref.string("remoteRef"), ref.isa == "PBXReferenceProxy" {
                    let match = try remote(remoteRef, from: key.project, product: true)
                    record(kind, file, path, [match].compactMap { $0 })
                } else if try ref.string("sourceTree") == "BUILT_PRODUCTS_DIR" {
                    record(kind, file, path, byProduct[path] ?? [])
                } else if kind == "link", ext != "xcframework", try SDKLink.parse(ref, sdk: sdk) == nil {
                    row.count("unsupportedLink")
                }
            }
        }
        row.count("packageProduct", packages.count)
        if planning && (hostProducts.isEmpty || (settings == nil && context?.settingsError != nil)) { return row }
        do {
            let settings =
                try settings
                ?? graph.buildSettings(
                    graph.config(for: graph.project, named: configuration),
                    graph.config(for: target, named: configuration),
                    target: target, configuration: configuration, sdk: sdk, sdkRoot: nil,
                    sdkVersion: nil, selected: selected)
            let flags = try PluginFlags(words(settings["OTHER_SWIFT_FLAGS"] ?? ""))
            for ref in flags.references {
                row.count("macroReference")
                if let matches = hostProducts[ref.product] {
                    record("plugin", target.id, ref.product, matches)
                }
            }
            for setting in ["EXCLUDED_SOURCE_FILE_NAMES", "INCLUDED_SOURCE_FILE_NAMES"]
            where !(settings[setting] ?? "").isEmpty {
                row.count(setting)
            }
        } catch {
            if planning {
                guard let context else { throw error }
                context.settingsError = context.settingsError ?? error
                return row
            }
            row.count("settingsError")
            row.diagnostics.append(String(describing: error))
        }
        if planning { return row }
        // Reuse the exact native loader. Do not execute manifests, scripts or toolchain processes.
        if target.isBundle {
            do {
                let plan = try graph.buildTargets(
                    named: target.name, configuration: configuration, sdk: sdk,
                    sdkRoot: nil, sdkVersion: nil)
                if let root = plan.last, root.isFramework, row.edges.isEmpty, packages.isEmpty,
                    root.sources.allSatisfy({ $0.pathExtension == "swift" })
                {
                    row.standaloneSwiftFiles = root.sources.count
                }
            } catch {
                row.count("standalonePlanRejected")
                let message = String(describing: error)
                if !row.diagnostics.contains(message) { row.diagnostics.append(message) }
            }
        } else if !target.isStaticLibrary && !target.isHostTool {
            row.count("unsupportedProduct")
        }
        return row
    }

    func report(target: String?, configuration: String, sdk: String, summaryOnly: Bool) throws -> Report {
        var pending = try target.map { [try select($0)] } ?? Array(nodes.indices)
        var visited = Set<Int>()
        var rows = [Row]()
        while let i = pending.popLast() {
            guard visited.insert(i).inserted else { continue }
            let row = try inspect(i, configuration: configuration, sdk: sdk)
            pending += row.edges.compactMap(\.destination)
            rows.append(row)
        }
        var summary = Summary(
            workspaceProjects: projects.count + modernProjects.count,
            reachableProjects: Set(visited.map { nodes[$0].project }).count, targets: rows.count)
        for row in rows {
            // Only fixed categories and counts are included in the shareable summary.
            let types = [
                "framework", "application", "app-extension", "application.watchapp2", "watchkit2-extension",
                "bundle", "tool", "tool.host-build", "library.static",
            ]
            let type =
                types.first { "com.apple.product-type." + $0 == row.productType || $0 == row.productType } ?? "other"
            summary.products[type, default: 0] += 1
            if row.standaloneSwiftFiles != nil { summary.standaloneFrameworkCandidates += 1 }
            for (feature, n) in row.features {
                summary.features[feature, default: .init()].targets += 1
                summary.features[feature, default: .init()].occurrences += n
            }
        }
        return Report(summary: summary, targets: summaryOnly ? nil : rows.sorted { $0.id < $1.id })
    }
}
