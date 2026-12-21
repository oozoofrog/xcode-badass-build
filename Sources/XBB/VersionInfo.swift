import Foundation

/// Apple Generic Versioning produces two external C symbols in each code
/// target. The string retains all components, the double uses the first two.
enum VersionInfo {
    static func source(product: String, settings: [String: String]) throws -> Data? {
        guard settings["VERSIONING_SYSTEM"] == "apple-generic" else { return nil }
        let project = settings["PROJECT_NAME"] ?? product
        let version = settings["CURRENT_PROJECT_VERSION"] ?? ""
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        let major = parts.first.flatMap { $0.isEmpty ? nil : String($0) } ?? "0"
        let minor = parts.dropFirst().first.flatMap { UInt($0) } ?? 0
        let prefix = settings["VERSION_INFO_PREFIX"] ?? ""
        let suffix = settings["VERSION_INFO_SUFFIX"] ?? ""
        let name = BuildSettings.substitute("$(PRODUCT_NAME:c99extidentifier)", values: ["PRODUCT_NAME": product])
        let symbol = prefix + name + "Version"
        let export = settings["VERSION_INFO_EXPORT_DECL"] ?? ""
        guard major.wholeMatch(of: /[0-9]+/) != nil,
            (symbol + "String" + suffix).wholeMatch(of: /[A-Za-z_][A-Za-z_0-9]*/) != nil,
            export.isEmpty || export == #"__attribute__((visibility("default")))"#,
            (settings["VERSION_INFO_STRING"] ?? "").isEmpty
        else { throw ProjectError.unsupported("Apple Generic version settings in \(product)") }
        // Project and product names are data, never C source text.
        let text = "@(#)PROGRAM:\(product)  PROJECT:\(project)-\(version)\n"
        let bytes = text.utf8.map { String($0) }.joined(separator: ",")
        return Data(
            """
            \(export) const unsigned char \(symbol)String\(suffix)[] __attribute__((used)) = {\(bytes),0};
            \(export) const double \(symbol)Number\(suffix) __attribute__((used)) = \(major).\(minor);

            """.utf8)
    }
}

extension Compiler {
    func versionSources() throws -> [URL] {
        guard let content = try VersionInfo.source(product: product, settings: settings) else { return [] }
        let file = work.appending(path: "version.c")
        if (try? Data(contentsOf: file)) != content { try content.write(to: file, options: .atomic) }
        return [file]
    }
}
