import Foundation

/// Machine-readable results are opt-in. Keep the legacy status and stdout
/// (including preflight JSON and the last product path) intact by default.
enum NativeResult: String, Sendable {
    case built, ready, usage, destination, project, compiler, script, unsupported
    case packageConsent = "package-consent"
    case scriptConsent = "script-consent"
    case packageResolution = "package-resolution"
    case internalError = "internal"

    // git archive substitutes the commit. A working tree might contain edits,
    // so never infer its identity from the user's current directory.
    static let revision: String = {
        let value = String(decoding: PackageResources.Revision_txt, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return [40, 64].contains(value.count) && value.allSatisfy(\.isHexDigit) ? value : "development"
    }()

    var code: Int32 {
        switch self {
        case .built, .ready: 0
        case .usage, .destination: 64
        case .project, .compiler, .script: 65
        case .unsupported, .packageConsent, .scriptConsent, .packageResolution: 69
        case .internalError: 70
        }
    }

    var line: String {
        let result =
            switch self {
            case .built, .ready, .unsupported: rawValue
            case .packageConsent, .scriptConsent, .packageResolution: "unsupported"
            default: "failed"
            }
        return "engine=xbb commit=\(Self.revision) result=\(result) reason=\(code == 0 ? "none" : rawValue)"
    }

    func finish(diagnostics: Bool) -> Never {
        if diagnostics { FileHandle.standardError.write(Data((line + "\n").utf8)) }
        exit(diagnostics ? code : (code == 0 ? 0 : 1))
    }

    init(error: Error) {
        if let failure = error as? BuildError {
            self = failure.result
        } else {
            self.init(WorkspacePreflight.Status(error), request: (error as? ProjectError)?.request)
        }
    }

    private init(_ status: WorkspacePreflight.Status, request: ProjectError.Request? = nil) {
        switch status {
        case .planned: self = .ready
        case .blocked, .error: self = .internalError
        case .target, .configuration: self = .usage
        case .invalid: self = .project
        case .unsupported:
            switch request {
            case .destination: self = .destination
            case .packageConsent: self = .packageConsent
            case .scriptConsent: self = .scriptConsent
            case .packageResolution: self = .packageResolution
            case nil: self = .unsupported
            }
        }
    }

    init(preflight: WorkspacePreflight) {
        if let failure = preflight.setupFailure {
            self.init(failure.status, request: failure.request)
        } else if preflight.ready {
            self = .ready
        } else {
            // A blocked row merely repeats its dependency's failure. Give a
            // caller-actionable error priority over an unsupported sibling.
            let statuses = Set(preflight.checks.map(\.status))
            let root = [WorkspacePreflight.Status.target, .configuration, .invalid, .error, .unsupported]
                .first { statuses.contains($0) }
            // Only suggest a consent or resolution step when all affected rows agree.
            let failures = preflight.checks.filter { $0.status == .unsupported }
            let request: ProjectError.Request?
            if failures.contains(where: { $0.request == .destination }) {
                request = .destination
            } else if let first = failures.first?.request, failures.allSatisfy({ $0.request == first }) {
                request = first
            } else {
                request = nil
            }
            self.init(root ?? .error, request: request)
        }
    }

    static func toolFailure(_ name: String, arguments: [String], script: Bool) -> Self {
        if script { return .script }
        let tool = name == "xcrun" && arguments.first == "--sdk" && arguments.count > 2 ? arguments[2] : name
        switch tool {
        case "swiftc", "swift-frontend", "clang", "clang++", "ld", "actool", "ibtool", "xcstringstool",
            "metal", "metallib", "momc", "intentbuilderc":
            return .compiler
        case "swift-package" where arguments.contains("dump-package"):
            return .project
        default: return .internalError
        }
    }
}
