import Foundation

/// Each row is an inventory node paired with its actual build SDK. No
/// compiler, package manifest, user script or build product is needed.
struct WorkspacePreflight: Codable {
    enum Format: String, Codable { case v1 = "xbb.preflight.1" }
    enum Status: String, Codable {
        case planned, blocked, unsupported, invalid, configuration, target, error

        init(_ error: Error) {
            switch error as? ProjectError {
            case .invalid: self = .invalid
            case .configuration: self = .configuration
            case .target: self = .target
            case .unsupported: self = .unsupported
            case nil: self = .error
            }
        }
    }
    struct Check: Codable {
        let id: Int
        let sdk: SDK
        let status: Status
        let scripts: Int
        let name: String?
        let detail: String?
    }
    let format: Format
    let checks: [Check]
    var ready: Bool { !checks.isEmpty && checks.allSatisfy { $0.status == .planned } }

    var review: String {
        let groups = Dictionary(grouping: checks, by: \.status)
        let planned = groups[.planned]?.count ?? 0
        let scripts = checks.filter { $0.scripts > 0 }.count
        var lines = ["Preflight planned \(planned)/\(checks.count) target and SDK pairs. No products were built."]
        if scripts > 0 { lines.append("\(scripts) planned targets require trusted scripts during the build.") }
        for check in checks where check.status != .planned {
            lines.append("inspect id \(check.id)  \(check.sdk.rawValue)  \(check.status.rawValue)")
        }
        return lines.joined(separator: "\n")
    }
}

extension WorkspaceGraph {
    func preflight(_ options: Options) throws -> WorkspacePreflight {
        guard options.preflight, let name = options.target else { throw BuildError("Choose a preflight target") }
        let root = try select(name)
        let parent = options.project.deletingLastPathComponent()
        let runner = Runner(directory: parent, verbose: false)
        let swift = try runner.execute("/usr/bin/xcrun", ["--find", "swiftc"], capture: true)
        let tools = try Toolchain(
            options.sdk, bin: URL(fileURLWithPath: swift).deletingLastPathComponent(), runner: runner)
        let selected = try projects[nodes[root].project].object(nodes[root].id)
        guard selected.isHostTool || [.iphonesimulator, .watchsimulator].contains(options.sdk) else {
            throw BuildError("Workspace preflight requires the iOS or watchOS simulator")
        }
        var checks = [WorkspacePreflight.Check]()
        _ = try plan(
            root: root, options: options, tools: tools, directory: options.output,
            state: options.output.appending(path: ".xbb-state")
        ) { id, sdk, job, error in
            let key = nodes[id]
            let local = options.summaryOnly ? nil : try? projects[key.project].object(key.id).name
            let status = error.map(WorkspacePreflight.Status.init) ?? (job == nil ? .blocked : .planned)
            checks.append(
                .init(
                    id: id, sdk: sdk, status: status, scripts: job?.compiler.target.scripts.count ?? 0,
                    name: local, detail: options.summaryOnly ? nil : error.map { String(describing: $0) }))
        }
        return WorkspacePreflight(format: .v1, checks: checks)
    }
}
