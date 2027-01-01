import Foundation

extension Compiler {
    func assembleResourceBundle(output: URL, state: URL) throws {
        guard [.iphonesimulator, .watchsimulator].contains(tools.sdk), target.sources.isEmpty,
            target.frameworks.isEmpty,
            target.sdkLibraries.isEmpty, libraries.isEmpty, (settings["CODE_SIGN_ENTITLEMENTS"] ?? "").isEmpty
        else {
            throw BuildError("Expected a simulator resource bundle without code, links or entitlements")
        }
        let builder = bundle(at: template)
        let inputs = target.resourceInputs + [builder.sourcePlist].compactMap { $0 }
        let project = (options.project.deletingLastPathComponent(), target.projectCatalogs)
        let stamp = try fingerprint(inputs, project: project)
        func key() throws -> String {
            try digest(
                [
                    tools.identity, digest(settings), stamp, digest(target.copies.map(\.directory)),
                    builder.metal?.signature() ?? "",
                ] + target.modelSelections)
        }
        let receipt = work.appendingPathComponent("product.json")
        if !hasPostScripts, let current = try? key(), Record.read(receipt)?.matches(current, [output]) == true {
            print("[up to date] \(product)")
            return
        }

        let stage = template.deletingLastPathComponent()
        try resetDirectory(stage)
        defer { try? FileManager.default.removeItem(at: stage) }
        try builder.prepareResources()
        try builder.finish(executable: nil) { try runScripts(product: template) }
        guard try fingerprint(inputs, project: project) == stamp else {
            throw BuildError("Resources changed while building \(product)")
        }
        let owner = state.appendingPathComponent(try digest(output.path) + ".owner")
        try publish(template, as: output, owner: owner)
        try Record(input: key(), output: fingerprint([output])).write(to: receipt)
        print("[packaged] \(product)")
    }
}
