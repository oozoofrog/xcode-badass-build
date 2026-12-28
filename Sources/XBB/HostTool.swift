import Foundation

/// Remove only the executable references XBB owns. The driver and its -Xfrontend
/// spelling may both occur in a generated project, including in transitive clients.
struct PluginFlags {
    struct Reference {
        let product: String
        let modules: [String]
    }
    var remaining = [String]()
    var references = [Reference]()

    init(_ flags: [String]) throws {
        var i = 0
        while i < flags.count {
            let flag = flags[i]
            i += 1
            let option = "-load-plugin-executable"
            guard flag == option || flag.hasPrefix(option + "=") else {
                remaining.append(flag)
                continue
            }
            if remaining.last == "-Xfrontend" { remaining.removeLast() }
            let raw: String
            if flag != option {
                raw = String(flag.dropFirst(option.count + 1))
            } else {
                if i < flags.count && flags[i] == "-Xfrontend" { i += 1 }
                guard i < flags.count else { throw BuildError("Missing macro executable") }
                raw = flags[i]
                i += 1
            }
            let parts = raw.components(separatedBy: "#")
            guard parts.count == 2, !parts[0].isEmpty else { throw BuildError("Malformed macro executable") }
            let modules = parts[1].components(separatedBy: ",")
            guard modules.allSatisfy({ $0.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil }) else {
                throw BuildError("Malformed macro module name")
            }
            references.append(Reference(product: (parts[0] as NSString).lastPathComponent, modules: modules))
        }
    }
}

extension Compiler {
    var syntaxHost: URL { tools.bin.deletingLastPathComponent().appending(path: "lib/swift/host") }

    private func importsHostModule(_ name: String) -> Bool {
        moduleLibraries.contains { $0.module?.lastPathComponent == name + ".swiftmodule" }
            || importedFrameworks.contains { $0.lastPathComponent == name + ".framework" }
            || binaryImports.contains { $0.library.lastPathComponent == name + ".framework" }
    }

    // Loading two SwiftSyntax implementations gives the macro protocols different identities.
    var usesToolchainSyntax: Bool {
        target.isHostTool && target.modernProducts == nil && !importsHostModule("SwiftSyntax")
    }

    var hostRunpaths: [String] {
        Set(runtimeLibraries.keys.map { $0.deletingLastPathComponent().path }).sorted()
    }

    func otherSwiftFlags() throws -> [String] {
        let flags = try list("OTHER_SWIFT_FLAGS")
        if plugins.isEmpty { return flags }
        let parsed = try PluginFlags(flags)
        for ref in parsed.references {
            for module in ref.modules where plugins[module]?.lastPathComponent != ref.product {
                throw ProjectError.target("Unresolved macro \(module) in \(target.name)")
            }
        }
        return parsed.remaining
    }

    func pluginFlags() -> [String] {
        plugins.sorted { $0.key < $1.key }.flatMap { module, url in
            ["-load-plugin-executable", url.path + "#" + module]
        }
    }

    func buildHost(output: URL, state: URL) async throws {
        guard tools.sdk == .macosx, target.resources.isEmpty, !target.sources.isEmpty else {
            throw BuildError("Expected a macOS host executable without bundle resources")
        }
        try runScripts()
        var tool = self
        tool.pluginSupport = try preparePluginSupport()
        let result = try await tool.compile(generated: [])
        let receipt = work.appending(path: "product.json")
        if !hasPostScripts, Record.read(receipt)?.matches(result.signature, [output]) == true { return }
        let stage = work.appending(path: "host-stage")
        try resetDirectory(stage)
        defer { try? FileManager.default.removeItem(at: stage) }
        let file = stage.appending(path: output.lastPathComponent)
        try FileManager.default.copyItem(at: result.binary, to: file)
        try runScripts(product: file)
        let owner = state.appending(path: try digest(output.path) + ".owner")
        try publish(file, as: output, owner: owner)
        try Record(input: result.signature, output: fingerprint([output])).write(to: receipt)
        print("[host] \(product)")
    }

    /// Prefer a project-supplied SwiftCompilerPlugin. Apple's host SwiftSyntax
    /// libraries can otherwise provide the expansion engine without fetching SwiftPM packages.
    private func preparePluginSupport() throws -> URL? {
        guard usesToolchainSyntax, !importsHostModule("SwiftCompilerPlugin"),
            !(try list("SWIFT_INCLUDE_PATHS")).contains(where: {
                FileManager.default.fileExists(
                    atPath: URL(fileURLWithPath: $0, relativeTo: runner.directory)
                        .appending(path: "SwiftCompilerPlugin.swiftmodule").path)
            }),
            try target.sources.contains(where: { file in
                try file.pathExtension == "swift"
                    && String(contentsOf: file, encoding: .utf8).contains("import SwiftCompilerPlugin")
            })
        else { return nil }
        let folder = work.appending(path: "plugin-support")
        let file = folder.appending(path: "CompilerPlugin.swift")
        let object = folder.appending(path: "CompilerPlugin.o")
        let receipt = work.appending(path: "plugin-support.json")
        let key = try digest([tools.identity, syntaxHost.path, triple])
        if Record.read(receipt)?.matches(key, [folder]) != true {
            try resetDirectory(folder)
            try Data(PackageResources.CompilerPlugin_swift_txt).write(to: file)
            let args = [
                "-parse-as-library", "-swift-version", "5", "-module-name", "SwiftCompilerPlugin",
                "-sdk", tools.root, "-target", triple, "-I", syntaxHost.path,
                "-emit-module", "-emit-module-path", folder.appending(path: "SwiftCompilerPlugin.swiftmodule").path,
                "-emit-object", file.path, "-o", object.path,
            ]
            try runner.run(tools.bin.appending(path: "swiftc").path, args)
            try Record(input: key, output: fingerprint([folder])).write(to: receipt)
        }
        return object
    }
}
