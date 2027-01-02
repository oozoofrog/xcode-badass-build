import Foundation
import XCTest

@testable import XBB

final class ModernProductTests: XCTestCase {
    private func project() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "Modern Products \(UUID())")
        let project = root.appending(path: "Client.xcodeproj")
        try mkdir(project)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        try mkdir(root.appending(path: "Tool"))
        for (file, source) in [
            "Feature.swift": "public func status() -> String { \"Example\" }",
            "main.swift": "import Feature\nprint(status())",
            "Tool/main.swift": "import Feature\nprint(\"Tool \" + status())",
            "Notes.txt": "Included",
        ] {
            try Data(source.utf8).write(to: root.appending(path: file))
        }
        try """
        {"configurations":["Debug"], "build-settings":{
            "MACOSX_DEPLOYMENT_TARGET":"14.0", "SDKROOT":"macosx", "SWIFT_VERSION":"6",
            "PRODUCT_BUNDLE_IDENTIFIER":"org.example.$(TARGET_NAME)",
            "ENABLE_HARDENED_RUNTIME":"YES",
            "LD_RUNPATH_SEARCH_PATHS":["@executable_path/../Frameworks"]},
          "files":[
            {"path":"main.swift","target-membership":["Client/compile-sources"]},
            {"path":"Feature.swift","target-membership":["Feature/compile-sources"]},
            {"path":"Tool/main.swift","target-membership":["Helper/compile-sources"]},
            {"path":"Notes.txt","target-membership":["Client/copy/Documentation"]},
            {"path":"<PRODUCTS>/Client.app"},
            {"path":"<PRODUCTS>/Feature.framework","id":"FW","target-membership":[
              "Client/frameworks","Helper/frameworks",
              {"build-phase":"Client/copy/Embed Dependencies", "code-sign-on-copy":true,
               "header-preservation":"remove-on-copy"}]},
            {"path":"<PRODUCTS>/helper","target-membership":[
              {"build-phase":"Client/copy/Copy Files","code-sign-on-copy":true}]}
          ],
          "targets":[
            {"name":"Client","product":"Products/Client.app","product-type":"application",
             "dependencies":["Helper","Feature"],"build-phases":["compile-sources","frameworks",
                {"kind":"copy","name":"Embed Dependencies","bundle-base-path":"frameworks-directory"},
                {"kind":"copy","name":"Documentation","bundle-base-path":"resources-directory",
                 "relative-path":"Docs/Help"},
                {"kind":"copy","name":"Copy Files","bundle-base-path":"executables-directory"}]},
            {"name":"Feature","product":"id:FW","product-type":"framework",
             "build-phases":["headers","compile-sources","frameworks","resources"]},
            {"name":"Helper","product":"Products/helper","product-type":"tool",
             "build-settings":{"PRODUCT_NAME":"helper"},
             "build-phases":["compile-sources","frameworks",
                {"kind":"copy","name":"Manpages","relative-path":"/usr/share/man/man1/","scope":"install"}]}
          ]}
        """.write(to: project.appending(path: "project.xcproj"), atomically: true, encoding: .utf8)
        return project
    }

    @MainActor func testEmbeddedToolAndFrameworkLoadFromMacApp() async throws {
        let project = try project()
        let root = project.deletingLastPathComponent()
        let runner = Runner(directory: root, verbose: false)
        let options = try Options([
            "build", "--project", project.path, "--sdk", "macosx", "--no-profile",
            "--build-dir", root.appending(path: "out").path,
        ])
        for value in ["Example", "Changed"] {
            try Data("public func status() -> String { \"\(value)\" }".utf8)
                .write(to: root.appending(path: "Feature.swift"))
            let app = try await build(options)
            let contents = app.appending(path: "Contents")
            let framework = contents.appending(path: "Frameworks/Feature.framework")
            let binary = contents.appending(path: "MacOS/Client")
            let helper = contents.appending(path: "MacOS/helper")
            let note = contents.appending(path: "Resources/Docs/Help/Notes.txt")
            XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "Included")
            for path in ["Headers", "Modules", "Versions/A/Headers", "Versions/A/Modules"] {
                XCTAssertFalse(FileManager.default.fileExists(atPath: framework.appending(path: path).path))
            }
            try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
            try runner.run("/usr/bin/codesign", ["--verify", "--strict", helper.path])
            let linked = try runner.execute("/usr/bin/otool", ["-L", binary.path], capture: true)
            XCTAssertTrue(linked.contains("@rpath/Feature.framework/Versions/A/Feature"), linked)
            XCTAssertEqual(try runner.execute(binary.path, [], capture: true), value)
            XCTAssertEqual(try runner.execute(helper.path, [], capture: true), "Tool " + value)
        }
        // Each packaging pass publishes a new bundle, so an unchanged build keeps the file number.
        let app = root.appending(path: "out/Client.app")
        let note = app.appending(path: "Contents/Resources/Docs/Help/Notes.txt")
        let packaged = try number(app)
        _ = try await build(options)
        XCTAssertEqual(try number(app), packaged)
        try Data("Damaged".utf8).write(to: note)
        _ = try await build(options)
        XCTAssertNotEqual(try number(app), packaged)
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "Included")
        try Data("Edited".utf8).write(to: root.appending(path: "Notes.txt"))
        _ = try await build(options)
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "Edited")
        try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
    }

    private func number(_ file: URL) throws -> NSNumber {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber)
    }

    @MainActor func testResourceBundleFollowsTheFrameworkThatLinksThePackage() async throws {
        let project = try project()
        let root = project.deletingLastPathComponent()
        let file = project.appending(path: "project.xcproj")
        let text = try String(contentsOf: file, encoding: .utf8)
            .replacingOccurrences(of: #""targets":["#, with: #""packages":[{"kind":"local","path":"Kit"}],"targets":["#)
            .replacingOccurrences(
                of: #""product-type":"framework""#,
                with: #""product-type":"framework","package-product-members":[{"product-name":"Support"}]"#)
        try text.write(to: file, atomically: true, encoding: .utf8)
        let sources = root.appending(path: "Kit/Sources/Support")
        try mkdir(sources)
        try Data(
            """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "Kit", products: [.library(name: "Support", targets: ["Support"])],
                                  targets: [.target(name: "Support", resources: [.process("Tag.txt")])])
            """.utf8
        ).write(to: root.appending(path: "Kit/Package.swift"))
        try Data(
            """
            import Foundation
            public func tag() -> String {
                let file = Bundle.module.url(forResource: "Tag", withExtension: "txt")!
                return try! String(contentsOf: file, encoding: .utf8)
            }
            """.utf8
        ).write(to: sources.appending(path: "Tag.swift"))
        try Data("import Support\npublic func status() -> String { tag() }".utf8).write(
            to: root.appending(path: "Feature.swift"))
        let runner = Runner(directory: root, verbose: false)
        let options = try Options([
            "build", "--project", project.path, "--sdk", "macosx", "--no-profile",
            "--build-dir", root.appending(path: "out").path,
        ])
        for tag in ["One", "Two"] {
            try Data(tag.utf8).write(to: sources.appending(path: "Tag.txt"))
            let app = try await build(options)
            let contents = app.appending(path: "Contents")
            let bundle = "Kit_Support.bundle"
            XCTAssertFalse(FileManager.default.fileExists(atPath: contents.appending(path: "Resources/" + bundle).path))
            XCTAssertTrue(
                FileManager.default.fileExists(
                    atPath:
                        contents.appending(path: "Frameworks/Feature.framework/Resources/" + bundle).path))
            try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
            XCTAssertEqual(try runner.execute(contents.appending(path: "MacOS/Client").path, [], capture: true), tag)
            XCTAssertEqual(
                try runner.execute(contents.appending(path: "MacOS/helper").path, [], capture: true), "Tool " + tag)
        }

        // The app uses the copy in its framework, even for code that the framework itself does not call.
        try text.replacingOccurrences(
            of: #""dependencies":["Helper","Feature"]"#,
            with: #""dependencies":["Helper","Feature"],"package-product-members":[{"product-name":"Support"}]"#
        ).write(to: file, atomically: true, encoding: .utf8)
        try Data("public final class Extra { public init() {}; public let text = \"Extra\" }".utf8).write(
            to: sources.appending(path: "Extra.swift"))
        try Data("import Feature\nimport Support\nprint(status() + tag() + Extra().text)".utf8).write(
            to: root.appending(path: "main.swift"))
        let app = try await build(options)
        let contents = app.appending(path: "Contents")
        let binary = contents.appending(path: "MacOS/Client")
        XCTAssertEqual(try runner.execute(binary.path, [], capture: true), "TwoTwoExtra")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: contents.appending(path: "Resources/Kit_Support.bundle").path))
        let descriptor = "_$s7Support5ExtraCMn"
        let framework = contents.appending(path: "Frameworks/Feature.framework/Feature")
        XCTAssertTrue(try runner.execute("/usr/bin/nm", ["-U", framework.path], capture: true).contains(descriptor))
        XCTAssertFalse(try runner.execute("/usr/bin/nm", ["-U", binary.path], capture: true).contains(descriptor))
    }

    @MainActor func testToolPackageLivesInHostResourcesAndMayBeSharedWithTheApp() async throws {
        let project = try project()
        let root = project.deletingLastPathComponent()
        let file = project.appending(path: "project.xcproj")
        let text = try String(contentsOf: file, encoding: .utf8)
            .replacingOccurrences(
                of: #""targets":["#, with: #""packages":[{"kind":"local","path":"ToolKit"}],"targets":["#
            )
            .replacingOccurrences(
                of: #""product-type":"tool""#,
                with: #""product-type":"tool","package-product-members":[{"product-name":"Support"}]"#)
        try text.write(to: file, atomically: true, encoding: .utf8)
        let sources = root.appending(path: "ToolKit/Sources/Support")
        try mkdir(sources)
        try Data(
            """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "ToolKit", products: [.library(name: "Support", targets: ["Support"])],
                targets: [.target(name: "Support", resources: [.copy("Value.txt")])])
            """.utf8
        ).write(to: root.appending(path: "ToolKit/Package.swift"))
        try Data(
            """
            import Foundation
            public func load() throws -> String {
                try String(contentsOf: Bundle.module.url(forResource: "Value", withExtension: "txt")!, encoding: .utf8)
            }
            """.utf8
        ).write(to: sources.appending(path: "Load.swift"))
        try Data("import Support\nprint(try load())".utf8).write(to: root.appending(path: "Tool/main.swift"))
        let runner = Runner(directory: root, verbose: false)
        let options = try Options([
            "build", "--project", project.path, "--sdk", "macosx", "--no-profile",
            "--build-dir", root.appending(path: "out").path,
        ])
        for value in ["Tool sample", "Updated"] {
            try Data(value.utf8).write(to: sources.appending(path: "Value.txt"))
            let app = try await build(options)
            try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
            let helper = app.appending(path: "Contents/MacOS/helper")
            XCTAssertEqual(try runner.execute(helper.path, [], capture: true), value)
        }
        // Keep both products runnable on the minimum supported macOS 14 host.
        let shared = text.replacingOccurrences(
            of: #""MACOSX_DEPLOYMENT_TARGET":"14.0""#, with: #""MACOSX_DEPLOYMENT_TARGET":"13.0""#
        ).replacingOccurrences(
            of: #""product-type":"application""#,
            with:
                #""product-type":"application","package-product-members":[{"product-name":"Support"}],"build-settings":{"MACOSX_DEPLOYMENT_TARGET":"14.0"}"#
        )
        try shared.write(to: file, atomically: true, encoding: .utf8)
        try Data("import Support\nprint(try load())".utf8).write(to: root.appending(path: "main.swift"))
        let graph = try TuningGraph(options, scratch: root.appending(path: "scratch"))
        let packages = graph.targets.filter { $0.packageResources != nil }
        XCTAssertEqual(packages.compactMap { $0.settings["MACOSX_DEPLOYMENT_TARGET"] }.sorted(), ["13.0", "14.0"])
        let app = try await build(options)
        try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        for executable in ["Client", "helper"] {
            let binary = app.appending(path: "Contents/MacOS/" + executable)
            XCTAssertEqual(try runner.execute(binary.path, [], capture: true), "Updated")
        }
    }

    @MainActor func testMacAppShortcutTrainsInsideSignedResourcesAndSurvivesReuse() async throws {
        let folder = try project().deletingLastPathComponent()
        let project = folder.appending(path: "Shortcut.xcodeproj")
        try ProjectCommand.run(["init", project.path, "--sdk", "macosx"])
        let shortcut = #"""
            import AppIntents
            struct ExampleIntent: AppIntent {
                static var title: LocalizedStringResource = "Show the example"
                func perform() async throws -> some IntentResult { .result() }
            }
            struct Shortcuts: AppShortcutsProvider {
                static var appShortcuts: [AppShortcut] {
                    AppShortcut(intent: ExampleIntent(), phrases: ["Show an example in \(.applicationName)"],
                                shortTitle: "Show example", systemImageName: "star")
                }
            }
            """#
        try Data(shortcut.utf8).write(to: folder.appending(path: "Shortcut/Shortcut.swift"))
        let runner = Runner(directory: folder, verbose: false)
        let args = try Options([
            "build", "--project", project.path, "--sdk", "macosx", "--target", "Shortcut",
            "--no-profile", "--build-dir", folder.appending(path: "out").path,
        ])
        for _ in 0...1 {
            let app = try await build(args)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: app.path), ["Contents"])
            let metadata = app.appending(path: "Contents/Resources/Metadata.appintents")
            let training = metadata.appending(path: "nlu")
            XCTAssertTrue(FileManager.default.fileExists(atPath: metadata.appending(path: "extract.actionsdata").path))
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: training.path).isEmpty)
            try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
            try FileManager.default.removeItem(at: app)
        }
    }

    func testSourceEditorExtensionRequiresTheSelectedToolchainsFrameworkAndEntryArchive() throws {
        let developer = try project().deletingLastPathComponent().appending(path: "Developer")
        let bin = developer.appending(path: "Toolchains/Custom.xctoolchain/usr/bin")
        let kit = developer.appending(path: "Library/Frameworks/XcodeKit.framework")
        let archive = developer.appending(path: "usr/lib/libXcodeExtension.a")
        try mkdir(kit)
        try mkdir(archive.deletingLastPathComponent())
        XCTAssertThrowsError(try Toolchain.xcodeExtensionInputs(bin: bin)) {
            XCTAssertTrue(String(describing: $0).contains("XcodeKit.framework"))
        }
        try Data("framework".utf8).write(to: kit.appending(path: "XcodeKit"))
        XCTAssertThrowsError(try Toolchain.xcodeExtensionInputs(bin: bin)) {
            XCTAssertTrue(String(describing: $0).contains("libXcodeExtension.a"))
        }
        try Data("archive".utf8).write(to: archive)
        let inputs = try Toolchain.xcodeExtensionInputs(bin: bin)
        XCTAssertEqual(inputs.framework.path, kit.path)
        XCTAssertEqual(inputs.archive.path, archive.path)
    }

    @MainActor func testSourceEditorExtensionLinksTheXcodeEntryPoint() async throws {
        let project = try project()
        let root = project.deletingLastPathComponent()
        try Data("print(1)".utf8).write(to: root.appending(path: "main.swift"))
        try Data("import XcodeKit\nfinal class Editor: NSObject, XCSourceEditorExtension {}".utf8)
            .write(to: root.appending(path: "Editor.swift"))
        let json = """
            {"configurations":["Debug"],"build-settings":{
                "MACOSX_DEPLOYMENT_TARGET":"14.0","SWIFT_VERSION":"5.0","ENABLE_APP_SANDBOX":"YES",
                "PRODUCT_BUNDLE_IDENTIFIER":"org.example.$(TARGET_NAME)"},
             "files":[{"path":"main.swift","target-membership":["Client/compile-sources"]},
                      {"path":"Editor.swift","target-membership":["Editor/compile-sources"]},
                      {"path":"<DEVELOPER>/Library/Frameworks/XcodeKit.framework","target-membership":["Editor/frameworks"]},
                      {"path":"<PRODUCTS>/Editor.appex","target-membership":[
                        {"build-phase":"Client/copy/Extensions","header-preservation":"remove-on-copy"}]}],
             "targets":[{"name":"Client","product":"Products/Client.app","product-type":"application",
                 "build-phases":["compile-sources",{"kind":"copy","name":"Extensions","bundle-base-path":"plugins-directory"}]},
                 {"name":"Editor","product":"Products/Editor.appex","product-type":"xcode-extension",
                  "build-phases":["compile-sources","frameworks"]}]}
            """
        let file = project.appending(path: "project.xcproj")
        try Data(json.utf8).write(to: file)
        XCTAssertThrowsError(
            try ModernProject.load(project, target: nil, configuration: "Debug", sdk: "iphonesimulator"))
        let options = try Options([
            "build", "--project", project.path, "--sdk", "macosx", "--no-profile",
            "--build-dir", root.appending(path: "out").path,
        ])
        let app = try await build(options)
        let runner = Runner(directory: root, verbose: false)
        try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        let child = app.appending(path: "Contents/PlugIns/Editor.appex")
        let binary = child.appending(path: "Contents/MacOS/Editor")
        XCTAssertTrue(
            try runner.execute("/usr/bin/nm", ["-U", binary.path], capture: true).contains("_XCExtensionMain"))
        XCTAssertTrue(
            try runner.execute("/usr/bin/otool", ["-L", binary.path], capture: true).contains(
                "@rpath/XcodeKit.framework"))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: child.appending(path: "Contents/Frameworks/XcodeKit.framework").path)
        )
        XCTAssertTrue(
            try runner.execute(
                "/usr/bin/codesign", ["--display", "--xml", "--entitlements", "-", child.path], capture: true
            ).contains("com.apple.security.app-sandbox"))
        let packaged = try number(app)
        _ = try await build(options)
        XCTAssertEqual(try number(app), packaged)
        try Data(json.replacingOccurrences(of: "XcodeKit.framework", with: "Other.framework").utf8).write(to: file)
        XCTAssertThrowsError(try ModernProject.load(project, target: nil, configuration: "Debug", sdk: "macosx"))
    }

    @MainActor func testSignedExtensionRetainsSandboxAndEntitlementFileAfterCopy() async throws {
        let project = try project()
        let root = project.deletingLastPathComponent()
        try Data("import Foundation\npublic class Child: NSObject {}".utf8).write(
            to: root.appending(path: "Child.swift"))
        try Data("print(1)".utf8).write(to: root.appending(path: "main.swift"))
        try PropertyListSerialization.data(
            fromPropertyList: ["com.apple.security.network.client": true],
            format: .xml, options: 0
        ).write(to: root.appending(path: "Child.entitlements"))
        try Data(
            """
            {"configurations":["Debug"], "build-settings":{
                "MACOSX_DEPLOYMENT_TARGET":"14.0","SDKROOT":"macosx","SWIFT_VERSION":"6",
                "PRODUCT_BUNDLE_IDENTIFIER":"org.example.$(TARGET_NAME)"},
             "files":[{"path":"main.swift","target-membership":["Client/compile-sources"]},
                      {"path":"Child.swift","target-membership":["Child/compile-sources"]},
                      {"path":"<PRODUCTS>/Child.appex","target-membership":[
                          {"build-phase":"Client/copy/Extensions","code-sign-on-copy":true}]}],
             "targets":[{"name":"Client","product":"Products/Client.app","product-type":"application",
                 "build-phases":["compile-sources",{"kind":"copy","name":"Extensions","bundle-base-path":"plugins-directory"}]},
                 {"name":"Child","product":"Products/Child.appex","product-type":"app-extension",
                  "build-phases":["compile-sources"],"build-settings":{"ENABLE_APP_SANDBOX":"YES",
                     "ENABLE_HARDENED_RUNTIME":"YES","CODE_SIGN_ENTITLEMENTS":"Child.entitlements"}}]}
            """.utf8
        ).write(to: project.appending(path: "project.xcproj"))
        let options = try Options([
            "build", "--project", project.path, "--sdk", "macosx", "--no-profile",
            "--build-dir", root.appending(path: "out").path,
        ])
        let app = try await build(options)
        let runner = Runner(directory: root, verbose: false)
        try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        let child = app.appending(path: "Contents/PlugIns/Child.appex")
        let packaged = try number(app)
        _ = try await build(options)
        XCTAssertEqual(try number(app), packaged)
        let signature = try toolOutput("/usr/bin/codesign", ["--display", "--verbose=4", child.path])
        let flags = try XCTUnwrap(signature.split(separator: "\n").first { $0.hasPrefix("CodeDirectory ") })
        XCTAssertTrue(flags.contains("adhoc"), signature)
        XCTAssertFalse(flags.contains("runtime"), signature)
        let output = try runner.execute(
            "/usr/bin/codesign", ["--display", "--xml", "--entitlements", "-", child.path], capture: true)
        let entitlements = try XCTUnwrap(
            PropertyListSerialization.propertyList(
                from: Data(output.utf8), format: nil) as? [String: Bool])
        XCTAssertEqual(entitlements["com.apple.security.app-sandbox"], true)
        XCTAssertEqual(entitlements["com.apple.security.network.client"], true)
        try PropertyListSerialization.data(
            fromPropertyList: ["com.apple.security.network.server": true], format: .xml, options: 0
        ).write(to: root.appending(path: "Child.entitlements"))
        _ = try await build(options)
        XCTAssertTrue(
            try runner.execute(
                "/usr/bin/codesign", ["--display", "--xml", "--entitlements", "-", child.path], capture: true
            ).contains("network.server"))
    }

    func testRejectsInvalidEmbedAttributesDestinationsAndMissingRunpaths() throws {
        let project = try project()
        let file = project.appending(path: "project.xcproj")
        let original = try String(contentsOf: file, encoding: .utf8)
        for (from, to) in [
            ("Docs/Help", "../outside"), ("Docs/Help", "Frameworks"),
            ("remove-on-copy", "invalid"), ("code-sign-on-copy", "unexpected"),
            (#""code-sign-on-copy":true"#, #""code-sign-on-copy":1"#),
            (#""code-sign-on-copy":true"#, #""code-sign-on-copy":false"#),
            (#""Docs/Help""#, "42"),
            (#""PRODUCT_NAME":"helper""#, #""PRODUCT_NAME":"../outside""#),
            (#""PRODUCT_NAME":"helper""#, #""PRODUCT_NAME":"helper","LD_RUNPATH_SEARCH_PATHS":[]"#),
            (#""SDKROOT":"macosx""#, #""SDKROOT":"macosx","WRAPPER_EXTENSION":"app/../../other""#),
            ("@executable_path/../Frameworks", "@unsupported"),
            ("frameworks-directory", "plugins-directory"), ("executables-directory", "frameworks-directory"),
            ("Client/copy/Embed Dependencies", "Other/copy/Embed Dependencies"),
        ] {
            let modified = original.replacingOccurrences(of: from, with: to)
            XCTAssertNotEqual(modified, original)
            try modified.write(to: file, atomically: true, encoding: .utf8)
            XCTAssertThrowsError(
                try ModernProject.load(project, target: nil, configuration: "Debug", sdk: "macosx"), to)
        }
    }

    func testSDKFrameworkPathsAreNotResolvedAsProjectFiles() throws {
        let project = try project()
        let file = project.appending(path: "project.xcproj")
        let original = try String(contentsOf: file, encoding: .utf8)
        for prefix in ["", "<SDK>", "/tmp", "/System/Library/Frameworks/../.."] {
            let path = prefix + "/System/Library/Frameworks/WidgetKit.framework"
            let modified = original.replacingOccurrences(
                of: #""files":["#, with: #""files":[{"path":"\#(path)","target-membership":["Client/frameworks"]},"#)
            try modified.write(to: file, atomically: true, encoding: .utf8)
            func plan() throws -> [BuildTarget] {
                try ModernProject.load(project, target: nil, configuration: "Debug", sdk: "macosx")
            }
            if prefix == "" || prefix == "<SDK>" {
                XCTAssertEqual(try plan().last?.frameworks, ["WidgetKit"])
            } else {
                XCTAssertThrowsError(try plan())
            }
        }
    }
}
