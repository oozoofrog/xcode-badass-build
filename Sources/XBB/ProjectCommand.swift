import Foundation

/// Edit Xcode's own project document. Never resolve a package, evaluate an
/// xcconfig, run a phase, or convert a legacy project as a side effect.
enum ProjectCommand {
    static let usage = """
        xbb project init App.xcodeproj [--target App] [--bundle-id com.example.App] [--sdk SDK] [--sources DIR]
        xbb project init App.xcodeproj --from FILE.json
        xbb project export App.xcodeproj [--to NEW_FILE.json]
        xbb project apply App.xcodeproj --from FILE.json
        """
    private typealias Object = [String: Any]
    private static var fm: FileManager { .default }

    static func run(_ arguments: [String]) throws {
        guard arguments.count >= 2, ["init", "export", "apply"].contains(arguments[0]),
            !arguments[1].hasPrefix("-")
        else { throw BuildError(usage) }
        let action = arguments[0]
        let project = URL(fileURLWithPath: arguments[1], isDirectory: true).standardizedFileURL
        let file = project.appending(path: "project.xcproj")
        let root = project.deletingLastPathComponent()
        var flags: [String: String] = [:]
        var rest = arguments.dropFirst(2).makeIterator()
        while let key = rest.next() {
            guard let value = rest.next(), !value.isEmpty, !value.hasPrefix("--"),
                flags.updateValue(value, forKey: key) == nil
            else { throw BuildError(usage) }
        }
        guard project.pathExtension == "xcodeproj", !isLink(project), !isLink(file) else {
            throw BuildError("Expected a local .xcodeproj without symbolic links")
        }
        if action == "init" {
            guard !fm.fileExists(atPath: project.path) else { throw BuildError("Already exists: \(project.path)") }
        } else {
            let legacy = project.appending(path: "project.pbxproj")
            guard !fm.fileExists(atPath: legacy.path), !isLink(legacy),
                (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            else { throw BuildError("Expected a JSON project.xcproj without project.pbxproj") }
        }
        if action == "export" {
            guard flags.keys.allSatisfy({ $0 == "--to" }) else { throw BuildError(usage) }
            let output = try json(JSONSerialization.jsonObject(with: Data(contentsOf: file), options: .json5Allowed))
            if let path = flags["--to"] {
                try output.write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
            } else {
                try FileHandle.standardOutput.write(contentsOf: output)
            }
            return
        }

        let data: Data
        var starter: URL?
        if let input = flags["--from"], flags.count == 1 {
            data =
                try input == "-"
                ? FileHandle.standardInput.readDataToEndOfFile() : Data(contentsOf: URL(fileURLWithPath: input))
        } else {
            guard action == "init", Set(flags.keys).isSubset(of: ["--sdk", "--target", "--sources", "--bundle-id"]),
                let sdk = SDK(rawValue: flags["--sdk"] ?? "macosx")
            else { throw BuildError(usage) }
            let name = flags["--target"] ?? project.deletingPathExtension().lastPathComponent
            let identifier =
                flags["--bundle-id"] ?? "com.example."
                + name.replacingOccurrences(of: " ", with: "-")
                .replacingOccurrences(of: "_", with: "-")
            guard name.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9 _-]*/#) != nil,
                name.last != " ", identifier.wholeMatch(of: #/[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+/#) != nil
            else { throw BuildError("Specify an app name and a reverse-DNS bundle identifier") }
            var path = flags["--sources"] ?? name
            while path.hasSuffix("/") { path.removeLast() }
            var folder = root
            for part in path.components(separatedBy: "/") {
                folder.append(path: try component(part))
                guard !isLink(folder), !part.hasPrefix("<"), !part.contains("$") else {
                    throw BuildError("Expected a local source directory relative to the project")
                }
            }
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: folder.path, isDirectory: &isDirectory) {
                guard isDirectory.boolValue else { throw BuildError("Not a directory: \(path)") }
            } else if flags["--sources"] == nil {
                starter = folder
            } else {
                throw BuildError("Source directory does not exist: \(path)")
            }
            data = try template(name: name, identifier: identifier, sdk: sdk, path: path)
        }

        // Validate in isolation first. An invalid replacement leaves even
        // comments and whitespace in the previous file untouched.
        let stage = root.appending(path: ".xbb-\(UUID()).xcodeproj", directoryHint: .isDirectory)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        try data.write(to: stage.appending(path: "project.xcproj"), options: .withoutOverwriting)
        let document = try ModernProject(stage)
        for target in try document.inventory(target: nil) {
            for child in target.dependencies where !document.names.contains(child) {
                throw ProjectError.invalid("Unknown dependency \(child) of \(target.name)")
            }
        }
        let runner = Runner(directory: root, verbose: false)
        _ = try runner.execute(
            "/usr/bin/xcrun", ["xcodeproj", "target", "list", "--project", stage.path], capture: true)
        if action == "apply" {
            try data.write(to: file, options: .atomic)
        } else {
            if let starter {
                try fm.createDirectory(at: starter, withIntermediateDirectories: false)
                do {
                    try Data(app.utf8).write(to: starter.appending(path: "App.swift"), options: .withoutOverwriting)
                } catch {
                    _ = rmdir(starter.path)
                    throw error
                }
            }
            do {
                try fm.moveItem(at: stage, to: project)
            } catch {
                if let starter {
                    let file = starter.appending(path: "App.swift")
                    if (try? Data(contentsOf: file)) == Data(app.utf8) { try? fm.removeItem(at: file) }
                    _ = rmdir(starter.path)
                }
                throw error
            }
        }
        print(project.path)
    }

    private static func isLink(_ url: URL) -> Bool {
        (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    private static func json(_ value: Any) throws -> Data {
        guard JSONSerialization.isValidJSONObject(value) else { throw BuildError("Not representable as JSON") }
        return try JSONSerialization.data(
            withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) + Data([10])
    }

    private static func template(name: String, identifier: String, sdk: SDK, path: String) throws -> Data {
        let (family, minimum, devices) =
            switch sdk {
            case .macosx: ("macosx", "14.0", "")
            case .iphonesimulator: ("iphoneos", "17.0", "1,2")
            case .watchsimulator: ("watchos", "10.0", "4")
            case .appletvsimulator: ("appletvos", "17.0", "3")
            case .xrsimulator: ("xros", "1.0", "7")
            }
        func id() -> String { String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24)) }
        var settings = [
            "ALWAYS_SEARCH_USER_PATHS": "NO",
            "GENERATE_INFOPLIST_FILE": "YES", "PRODUCT_NAME": "$(TARGET_NAME)",
            "PRODUCT_BUNDLE_IDENTIFIER": identifier, "MARKETING_VERSION": "1.0", "CURRENT_PROJECT_VERSION": "1",
            "SDKROOT": family, sdk.platform.deployment: minimum, "SWIFT_VERSION": "5.0",
            "SWIFT_OPTIMIZATION_LEVEL[config=Debug]": "-Onone",
        ]
        if !devices.isEmpty { settings["TARGETED_DEVICE_FAMILY"] = devices }
        let product: Object = [
            "path": "<PRODUCTS>/\(name).app", "type": "wrapper.application", "index": false, "id": id(),
        ]
        let files: [Object] = [
            ["kind": "folder", "path": path, "target-membership": [name]],
            ["kind": "group", "name": "Products", "children": [product]],
        ]
        let target: Object = [
            "name": name, "id": id(), "product": "Products/\(name).app", "product-type": "application",
            "build-phases": ["compile-sources", "frameworks", "resources"], "build-settings": settings,
        ]
        return try json(
            [
                "default-configuration": "Release", "configurations": ["Debug", "Release"],
                "localizations": ["development": "en", "supported": ["Base"]] as Object,
                "files": files, "targets": [target],
            ] as Object)
    }

    private static let app = """
        import SwiftUI

        @main
        struct StarterApp: App {
            var body: some Scene {
                WindowGroup { Text("Hello, world!") }
            }
        }

        """
}
