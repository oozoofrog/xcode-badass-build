import Foundation

extension Project {
    static func validateFramework(
        settings: [String: String], sources: [URL], dependencies: [String], packages: [LocalProduct]
    ) throws {
        guard dependencies.isEmpty, packages.isEmpty else {
            throw ProjectError.unsupported("Framework builds require a standalone target")
        }
        guard !sources.isEmpty, sources.allSatisfy({ $0.pathExtension == "swift" }) else {
            throw ProjectError.unsupported("Framework builds require Swift-only sources")
        }
        guard let product = settings["PRODUCT_NAME"], !product.isEmpty,
            settings["PRODUCT_MODULE_NAME"] == product, settings["EXECUTABLE_NAME"] == product
        else {
            throw ProjectError.unsupported("Framework module, executable and product must have the same name")
        }
        let expected = [
            "MACH_O_TYPE": "mh_dylib", "PRODUCT_BUNDLE_PACKAGE_TYPE": "FMWK",
            "DYLIB_INSTALL_NAME_BASE": "@rpath", "LD_DYLIB_INSTALL_NAME": "@rpath/\(product).framework/\(product)",
            "SWIFT_OBJC_BRIDGING_HEADER": "", "MODULEMAP_FILE": "", "CODE_SIGN_ENTITLEMENTS": "",
            "BUILD_LIBRARY_FOR_DISTRIBUTION": "NO", "SWIFT_INSTALL_OBJC_HEADER": "NO",
        ]
        for key in expected.keys.sorted() where settings[key] != nil && settings[key] != expected[key] {
            throw ProjectError.unsupported("Framework setting \(key) in \(product)")
        }
    }
}

extension Compiler {
    var frameworkLinkFlags: [String] {
        var flags = ["-Xlinker", "-install_name", "-Xlinker", "@rpath/\(wrapper)/\(product)"]
        for (setting, flag) in [
            ("DYLIB_CURRENT_VERSION", "-current_version"), ("DYLIB_COMPATIBILITY_VERSION", "-compatibility_version"),
        ] {
            if let value = settings[setting], !value.isEmpty {
                flags += ["-Xlinker", flag, "-Xlinker", value]
            }
        }
        return flags
    }

    /// Swift framework clients look up the unversioned target triple inside the module directory.
    func installFrameworkModule(_ module: URL?, in bundle: URL) throws {
        guard let module else { throw BuildError("Missing Swift module for \(product)") }
        let folder = bundle.appending(path: "Modules/\(module.lastPathComponent)")
        try mkdir(folder)
        let base = folder.appending(path: tools.sdk.triple(""))
        try FileManager.default.copyItem(at: module, to: base.appendingPathExtension("swiftmodule"))
        let doc = module.deletingPathExtension().appendingPathExtension("swiftdoc")
        if FileManager.default.fileExists(atPath: doc.path) {
            try FileManager.default.copyItem(at: doc, to: base.appendingPathExtension("swiftdoc"))
        }
    }
}
