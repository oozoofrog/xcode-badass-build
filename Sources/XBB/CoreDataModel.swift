import Foundation

enum CoreDataModel {
    static func accepts(_ url: URL) -> Bool {
        ["xcdatamodel", "xcdatamodeld"].contains(url.pathExtension)
    }

    // All reference kinds converge here, including synchronized and resource-only models.
    static func validate(_ url: URL, selected: String? = nil) throws -> String? {
        let invalid = ProjectError.invalid("Invalid Core Data model \(url.lastPathComponent)")
        func require(_ item: URL, type: FileAttributeType) throws {
            guard (try? FileManager.default.attributesOfItem(atPath: item.path)[.type] as? FileAttributeType) == type
            else { throw invalid }
        }
        func checkModel(_ package: URL) throws {
            try require(package, type: .typeDirectory)
            try require(package.appending(path: "contents"), type: .typeRegular)
        }
        guard url.pathExtension == "xcdatamodeld" else {
            try checkModel(url)
            return nil
        }
        try require(url, type: .typeDirectory)
        let entries = try FileManager.default.contentsOfDirectory(atPath: url.path)
        let versions = entries.filter { $0.hasSuffix(".xcdatamodel") }
        for name in versions { try checkModel(url.appending(path: name)) }
        if entries.contains(".xccurrentversion") {
            try require(url.appending(path: ".xccurrentversion"), type: .typeRegular)
        }
        let marker = try currentVersion(at: url)
        guard let version = selected ?? marker ?? (versions.count == 1 ? versions.first : nil),
            versions.contains(version), marker == nil || marker == version
        else { throw ProjectError.invalid("Missing or invalid current version for \(url.lastPathComponent)") }
        return version
    }

    static func currentVersion(at url: URL) throws -> String? {
        let file = url.appending(path: ".xccurrentversion")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        guard let info = try? PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil),
            let value = (info as? [String: Any])?["_XCCurrentVersionName"] as? String,
            value.hasSuffix(".xcdatamodel"), try component(value) == value
        else { throw ProjectError.invalid("Invalid .xccurrentversion in \(url.lastPathComponent)") }
        return value
    }
}

extension Project {
    func modelVersion(_ group: PBXObject, at url: URL) throws -> String {
        let invalid = ProjectError.invalid("Invalid Core Data version group \(url.lastPathComponent)")
        guard url.pathExtension == "xcdatamodeld", try group.string("versionGroupType") == "wrapper.xcdatamodel"
        else { throw invalid }
        let children = try group.ids("children")
        var versions = [String: String]()
        for id in children {
            let child = try object(id, kind: "PBXFileReference")
            let name = try child.requiredString("path")
            guard try (child.string("sourceTree") ?? "<group>") == "<group>",
                name.hasSuffix(".xcdatamodel"), try component(name) == name,
                FileManager.default.fileExists(atPath: url.appending(path: name + "/contents").path)
            else { throw invalid }
            versions[id] = name
        }
        let selected = try group.string("currentVersion").map { id in
            guard let name = versions[id] else { throw invalid }
            return name
        }
        guard let name = try CoreDataModel.validate(url, selected: selected), versions.values.contains(name)
        else { throw invalid }
        return name
    }
}

extension BundleBuilder {
    func processModel(_ input: URL, to output: URL, generate: Bool) throws {
        guard let platform = SDK(rawValue: sdk), let root = settings["SDKROOT"], root.hasPrefix("/") else {
            throw BuildError("Missing active SDK for \(input.lastPathComponent)")
        }
        let deployment: String
        switch platform {
        case .macosx: deployment = "macosx"
        case .iphonesimulator: deployment = "iphoneos"
        case .appletvsimulator: deployment = "appletvos"
        case .watchsimulator: deployment = "watchos"
        case .xrsimulator: deployment = "xros"
        }
        let files = FileManager.default
        var source = input
        var scratch: URL?
        defer { if let scratch { try? files.removeItem(at: scratch) } }
        // momc reads the marker, not the PBX object. Never modify the user's model package.
        if input.pathExtension == "xcdatamodeld" {
            guard let current = modelVersions[input] else {
                throw BuildError("Missing planned current version for \(input.lastPathComponent)")
            }
            if let marker = try CoreDataModel.currentVersion(at: input) {
                guard marker == current else {
                    throw BuildError("Changed current version for \(input.lastPathComponent)")
                }
            } else {
                let directory = work.appending(path: UUID().uuidString)
                try mkdir(directory)
                scratch = directory
                source = directory.appending(path: input.lastPathComponent)
                try files.copyItem(at: input, to: source)
                try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: source.path)
                try PropertyListSerialization.data(
                    fromPropertyList: ["_XCCurrentVersionName": current], format: .xml, options: 0
                ).write(to: source.appending(path: ".xccurrentversion"))
            }
        }
        try run(
            "/usr/bin/xcrun",
            [
                "--sdk", sdk, "momc", "--action", generate ? "generate" : "compile", "--sdkroot", root,
                "--\(deployment)-deployment-target", minimumOS, "--module", value("PRODUCT_MODULE_NAME") ?? product,
                "--swift-version", value("SWIFT_VERSION") ?? "5.0", source.path, output.path,
            ])
        if generate {
            let children = try files.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
            guard children.allSatisfy({ $0.pathExtension == "swift" }) else {
                throw BuildError("Expected Swift model code generation for \(input.lastPathComponent)")
            }
        } else if let current = modelVersions[input] {
            let version = (current as NSString).deletingPathExtension
            let info = try PropertyListSerialization.propertyList(
                from: Data(contentsOf: output.appending(path: "VersionInfo.plist")), format: nil)
            guard (info as? [String: Any])?["NSManagedObjectModel_CurrentVersionName"] as? String == version,
                files.fileExists(atPath: output.appending(path: version + ".mom").path)
            else { throw BuildError("Missing compiled model version \(version)") }
            try files.copyItem(
                at: source.appending(path: ".xccurrentversion"), to: output.appending(path: ".xccurrentversion"))
        }
    }
}
