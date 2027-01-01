import Foundation

/// Phase labels are user-editable. The destination and the producer's product
/// type decide where to put each file and whether it is a link input.
enum ModernCopyPhase {
    case frameworks, plugIns, watch, executables
    case resources(String)
    case install

    init(_ phase: [String: Any], name: String) throws {
        if let scope = phase["scope"] {
            guard scope as? String == "install" else { throw ProjectError.unsupported("Copy scope in \(name)") }
            self = .install
            return
        }
        guard let base = phase["bundle-base-path"] as? String, let path = (phase["relative-path"] ?? "") as? String
        else { throw ProjectError.invalid("Malformed copy phase \(name)") }
        switch (base, path) {
        case ("frameworks-directory", ""): self = .frameworks
        case ("plugins-directory", ""): self = .plugIns
        case ("executables-directory", ""): self = .executables
        case ("build-products-directory", "$(CONTENTS_FOLDER_PATH)/Watch"): self = .watch
        case ("resources-directory", _): self = .resources(path)
        default: throw ProjectError.unsupported("Copy phase \(name) to \(base)/\(path)")
        }
    }
}

struct ModernMembership {
    let phase: String
    let sign: Bool
    let removeHeaders: Bool

    init?(_ item: Any, target: String) throws {
        let attributes = item as? [String: Any] ?? [:]
        guard let value = item as? String ?? attributes["build-phase"] as? String else {
            throw ProjectError.invalid("Malformed membership in \(target)")
        }
        let parts = value.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.first.map(String.init) == target else { return nil }
        phase = parts.count == 2 ? String(parts[1]) : ""
        let signing = attributes["code-sign-on-copy"] as? NSNumber
        guard Set(attributes.keys).isSubset(of: ["build-phase", "header-preservation", "code-sign-on-copy"]),
            attributes["code-sign-on-copy"] == nil || signing.map(CFGetTypeID) == CFBooleanGetTypeID(),
            parts.count == 1 || !phase.isEmpty,
            attributes["header-preservation"] == nil
                || attributes["header-preservation"] as? String == "remove-on-copy",
            phase.hasPrefix("copy/") || attributes.keys.allSatisfy({ $0 == "build-phase" })
        else { throw ProjectError.unsupported("Build-file attributes for \(value)") }
        sign = signing?.boolValue ?? false
        removeHeaders = attributes["header-preservation"] != nil
    }
}

struct ModernProducts: Sendable, Encodable {
    enum Destination: String, Encodable { case framework, watch, plugIn, executable }
    struct Copy: Sendable, Encodable {
        let name: String
        let destination: Destination
        let sign: Bool
        let removeHeaders: Bool
    }

    var links = [String]()
    var copies = [Copy]()
    var dependencies: [String] { links + copies.map(\.name).filter { !links.contains($0) } }
    var bundles: [String] { copies.filter { [.watch, .plugIn].contains($0.destination) }.map(\.name) }

    func validate(
        host: String, type: String, settings: [String: String], children: [BuildTarget], scripts: [ModernProject.Script]
    ) throws {
        let mac = settings["PLATFORM_NAME"] == "macosx"
        if type == "tool" || type == "framework" {
            guard type != "tool" || mac, scripts.isEmpty, copies.isEmpty, settings["MACH_O_TYPE"] != "staticlib"
            else { throw ProjectError.unsupported("Unsupported embedded \(type) in \(host)") }
        }
        let byName = Dictionary(uniqueKeysWithValues: children.map { ($0.name, $0) })
        for name in dependencies {
            guard let product = byName[name] else { throw ProjectError.target("Missing product \(name)") }
            let destination = copies.first { $0.name == name }?.destination
            if destination == .watch {
                guard settings["PLATFORM_NAME"] == "iphonesimulator",
                    product.settings["PLATFORM_NAME"] == "watchsimulator"
                else { throw ProjectError.unsupported("Watch app SDK mismatch in \(host)") }
            } else if settings["PLATFORM_NAME"] != product.settings["PLATFORM_NAME"] {
                throw ProjectError.unsupported("SDK mismatch for \(name) in \(host)")
            }
            if destination == .executable && !mac {
                throw ProjectError.unsupported("Executable copy requires macOS in \(host)")
            }
        }
        if type == "application" || type == "tool" {
            let expected = mac ? "@executable_path/../Frameworks" : "@executable_path/Frameworks"
            guard try links.isEmpty || words(settings["LD_RUNPATH_SEARCH_PATHS"] ?? "").contains(expected) else {
                throw ProjectError.unsupported("Missing framework runpath \(expected) in \(host)")
            }
        }
        if settings["CODE_SIGNING_ALLOWED"] != "NO",
            copies.contains(where: { $0.destination == .framework && !$0.sign })
        {
            throw ProjectError.unsupported("Embedded framework requires code-sign-on-copy in \(host)")
        }
        guard type == "application" else { return }
        var required = Set(links)
        var pending = dependencies
        var seen = Set<String>()
        while let name = pending.popLast() {
            guard seen.insert(name).inserted, let child = byName[name], let products = child.modernProducts,
                child.isHostTool || child.isFramework || child.settings["WRAPPER_EXTENSION"] == "appex"
            else { continue }
            let embedded = Set(products.copies.filter { $0.destination == .framework }.map(\.name))
            required.formUnion(products.links.filter { !embedded.contains($0) })
            pending += products.links
        }
        let embedded = Set(copies.filter { $0.destination == .framework }.map(\.name))
        guard required.isSubset(of: embedded) else {
            throw ProjectError.unsupported(
                "Missing framework embed in \(host): \(required.subtracting(embedded).sorted())")
        }
    }

    mutating func add(
        _ name: String, type: String?, membership: ModernMembership, copy: ModernCopyPhase?, host: String
    ) throws {
        if membership.phase == "frameworks", type == "framework" {
            guard !links.contains(name) else { throw ProjectError.invalid("Duplicate framework link \(name)") }
            links.append(name)
            return
        }
        let destination: Destination
        switch (type, copy) {
        case ("framework", .frameworks): destination = .framework
        case ("application", .watch): destination = .watch
        case ("app-extension", .plugIns), ("xcode-extension", .plugIns): destination = .plugIn
        case ("tool", .executables) where !membership.removeHeaders: destination = .executable
        case (_, .install): return
        default: throw ProjectError.unsupported("Product \(name) in \(host)/\(membership.phase)")
        }
        guard !copies.contains(where: { $0.name == name }) else {
            throw ProjectError.invalid("Duplicate copy of \(name) in \(host)")
        }
        copies.append(
            Copy(name: name, destination: destination, sign: membership.sign, removeHeaders: membership.removeHeaders))
    }
}

extension Compiler {
    /// Everything that decides the bytes of a packaged bundle. The settings are part of the resource key.
    func bundleKey(_ built: PreparedBundle, products: [String: URL], inputs: [URL]) throws -> String {
        let copies = target.modernProducts?.copies ?? []
        let plist = [bundle(at: template).sourcePlist].compactMap { $0 }
        // The linked executable already covers the archive. Only these
        // metadata files are copied into the resource framework.
        let metadata = binaryLinks.flatMap(\.packageResourceFiles)
        return try digest([
            built.code.signature, built.resourceKey, built.resources.output, String(describing: copies),
            fingerprint(copies.compactMap { products[$0.name] } + inputs + plist + metadata, links: true),
        ])
    }

    func installModernProducts(_ products: [String: URL], in app: URL) throws {
        let mac = tools.sdk == .macosx
        let contents = mac ? app.appending(path: "Contents") : app
        let builder = bundle(at: app)
        for slice in binaryLinks {
            try installPackageResources(slice, in: contents)
        }
        for copy in target.modernProducts?.copies ?? [] {
            guard let source = products[copy.name] else { throw BuildError("Missing embedded product \(copy.name)") }
            let folder: String
            switch copy.destination {
            case .framework: folder = "Frameworks"
            case .watch: folder = "Watch"
            case .plugIn: folder = "PlugIns"
            case .executable: folder = "MacOS"
            }
            let destination = contents.appending(path: folder).appending(path: source.lastPathComponent)
            if copy.destination == .framework {
                try installFramework(source, at: destination, mac: mac, removeHeaders: copy.removeHeaders)
            } else {
                try builder.copyResource(source, to: destination)
            }
            if copy.sign && settings["CODE_SIGNING_ALLOWED"] != "NO" {
                switch copy.destination {
                case .plugIn, .watch:
                    // These bundles already carry the child's entitlements and
                    // runtime options. Copying the sealed bundle changes no bytes.
                    try runner.run("/usr/bin/codesign", ["--verify", "--strict", destination.path])
                case .framework, .executable:
                    try runner.run(
                        "/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", destination.path])
                }
            }
        }
    }

    /// The compiler consumes a flat framework in its private work directory.
    /// A framework embedded in a Mac app needs a versioned layout and install name.
    private func installFramework(_ source: URL, at destination: URL, mac: Bool, removeHeaders: Bool) throws {
        let files = FileManager.default
        guard !files.fileExists(atPath: destination.path) else {
            throw BuildError("Duplicate framework destination \(destination.path)")
        }
        let product = source.deletingPathExtension().lastPathComponent
        let version = mac ? destination.appending(path: "Versions/A") : destination
        try mkdir(version)
        let headers = ["Headers", "PrivateHeaders", "Modules"]
        for entry in try files.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
            let name = entry.lastPathComponent
            if removeHeaders && headers.contains(name) { continue }
            let folder =
                mac && name != product && !headers.contains(name)
                ? version.appending(path: "Resources") : version
            try mkdir(folder)
            try files.copyItem(at: entry, to: folder.appending(path: name))
        }
        if mac {
            try files.createSymbolicLink(
                atPath: destination.appending(path: "Versions/Current").path, withDestinationPath: "A")
            for name in try files.contentsOfDirectory(atPath: version.path) {
                try files.createSymbolicLink(
                    atPath: destination.appending(path: name).path, withDestinationPath: "Versions/Current/" + name)
            }
        }
    }
}
