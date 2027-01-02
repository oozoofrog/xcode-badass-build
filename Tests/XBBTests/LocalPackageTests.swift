import Darwin
import Foundation
import XCTest

@testable import XBB

final class LocalPackageTests: XCTestCase {
    private struct Fixture {
        let root: URL
        var project: URL { root.appending(path: "App.xcodeproj") }

        func write(_ path: String, _ text: String) throws {
            let file = root.appending(path: path)
            try mkdir(file.deletingLastPathComponent())
            try Data(text.utf8).write(to: file)
        }

        func modern(
            products: [[String: Any]], directories: [String] = ["First", "Second"],
            overrides: [String: Any] = [:]
        ) throws {
            var app: [String: Any] = [
                "name": "Client", "product-type": "application", "product": "Products/Client.app",
                "build-phases": ["compile-sources", "frameworks", "resources"],
                "package-product-members": products,
            ]
            app.merge(overrides) { _, new in new }
            let document: [String: Any] = [
                "configurations": ["Debug", "Release"],
                "packages": directories.map { ["kind": "local", "path": $0] },
                "files": [["path": "main.swift", "target-membership": ["Client/compile-sources"]]],
                "targets": [app],
                "build-settings": [
                    "MACOSX_DEPLOYMENT_TARGET": "14.0", "PRODUCT_BUNDLE_IDENTIFIER": "org.example.Client",
                    "SWIFT_VERSION": "6", "SDKROOT": "macosx",
                ],
            ]
            try mkdir(project)
            try JSONSerialization.data(withJSONObject: document).write(to: project.appending(path: "project.xcproj"))
        }

        func manifest(_ directory: String, name: String, product: String, module: String) throws {
            try write(
                directory + "/Package.swift",
                """
                // swift-tools-version: 6.0
                import PackageDescription
                let package = Package(name: "\(name)", products: [.library(name:"\(product)",targets:["\(module)"])],
                  targets: [.target(name:"\(module)")])
                """)
            try write(directory + "/Sources/\(module)/Sample.swift", "public let answer = 21")
        }

        func options(_ command: String = "build", flags: [String] = []) throws -> Options {
            try Options(
                [
                    command, "--project", project.path, "--target", "Client", "--sdk", "macosx",
                    "--state-dir", root.appending(path: "state").path, "--build-dir", root.appending(path: "out").path,
                ] + flags)
        }

        func plan() throws -> TuningGraph {
            try TuningGraph(options("inspect"), scratch: root.appending(path: "scratch"))
        }
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "XBB local package \(UUID())")
            .resolvingSymlinksInPath()
        try mkdir(root)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return Fixture(root: root)
    }

    @MainActor func testModernProductExpansionCompilesTransitiveLibrariesAndRepackagesResources() async throws {
        let f = try fixture()
        try f.modern(products: [
            ["product-name": "Display", "build-phase": ["build-phase": "frameworks"]],
            ["product-name": "Arithmetic"],
        ])
        try f.manifest("First", name: "FoundationKit", product: "Arithmetic", module: "Model")
        try f.write(
            "Second/Package.swift",
            """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "UI", defaultLocalization: "en",
                products: [.library(name: "Display", type: .static, targets: ["Renderer"])],
                dependencies: [.package(path: "../First")],
                targets: [
                    .target(name: "Renderer",
                        dependencies: [
                            .product(name: "Arithmetic", package: "First", condition: .when(platforms: [.macOS])),
                            .target(name: "Unused", condition: .when(platforms: [.iOS]))
                        ],
                        exclude: ["Samples/Omitted.txt"], resources: [.copy("Samples"), .process("Values")],
                        swiftSettings: [.define("SELECTED", .when(configuration: .debug)), .swiftLanguageMode(.v6),
                                        .enableUpcomingFeature("ExistentialAny"),
                                        .unsafeFlags(["-Xcc", "-DVALUE", "-O", "-warnings-as-errors"],
                                                     .when(configuration: .debug))],
                        linkerSettings: [.linkedFramework("Foundation"), .linkedFramework("UIKit", .when(platforms: [.iOS]))]),
                    .target(name: "Unused")
                ])
            """)
        try f.write(
            "Second/Sources/Renderer/Renderer.swift",
            """
            import Model
            import Foundation
            #if !SELECTED
            #error("missing conditional define")
            #endif
            public func message() throws -> String {
                let input = Bundle.module.url(forResource: "value", withExtension: "txt")!
                let sample = Bundle.module.url(forResource: "item", withExtension: "txt", subdirectory: "Samples")!
                return String(answer * 2) + (try String(contentsOf: input, encoding: .utf8))
                    + (try String(contentsOf: sample, encoding: .utf8))
            }
            """)
        let resource = "Second/Sources/Renderer/Values/Nested/value.txt"
        try f.write(resource, "A")
        try f.write("Second/Sources/Renderer/Samples/item.txt", "B")
        try f.write("Second/Sources/Renderer/Samples/Omitted.txt", "Do not ship")
        try f.write("Second/Sources/Renderer/Samples/Excluded.swift", "#error(\"copy must not compile\")")
        try f.write("main.swift", "import Renderer\nprint(try message())")
        let graph = try f.plan()
        XCTAssertEqual(graph.targets.map(\.name), ["Model", "Renderer", "Client"])
        XCTAssertEqual(graph.targets[1].frameworks, ["Foundation"])
        XCTAssertEqual(graph.targets[1].dependencies, ["Model"])
        XCTAssertEqual(graph.targets[1].settings["SWIFT_OPTIMIZATION_LEVEL"], "-O")
        XCTAssertEqual(graph.targets[1].settings["SWIFT_TREAT_WARNINGS_AS_ERRORS"], "YES")
        XCTAssertEqual(
            graph.targets[1].settings["OTHER_SWIFT_FLAGS"], "-enable-upcoming-feature ExistentialAny -Xcc -DVALUE")
        XCTAssertEqual(graph.targets[2].dependencies, ["Renderer", "Model"])
        let runner = Runner(directory: f.root, verbose: false)
        func run(_ expected: String) async throws -> [String] {
            var options = try f.options()
            let trace = BuildTrace(graph.targets.map(\.name))
            options.trace = trace
            let app = try await build(options)
            try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
            let samples = app.appending(path: "Contents/Resources/UI_Renderer.bundle/Contents/Resources/Samples")
            XCTAssertFalse(FileManager.default.fileExists(atPath: samples.appending(path: "Omitted.txt").path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: samples.appending(path: "Excluded.swift").path))
            let binary = app.appending(path: "Contents/MacOS/Client")
            XCTAssertEqual(try runner.execute(binary.path, [], capture: true), expected)
            return trace.snapshot().1.map(\.reason)
        }
        _ = try await run("42AB")
        let outputs = FileManager.default.enumerator(at: f.root.appending(path: "out"), includingPropertiesForKeys: nil)
        let files = try XCTUnwrap(outputs?.allObjects as? [URL])
        let archive = try XCTUnwrap(files.first { $0.lastPathComponent == "libRenderer.a" })
        let bytes = try Data(contentsOf: archive)
        let date = String(decoding: bytes.dropFirst(24).prefix(12), as: UTF8.self)
        XCTAssertEqual(date.trimmingCharacters(in: .whitespaces), "0")
        try FileManager.default.removeItem(at: archive)
        let repaired = try await run("42AB")
        XCTAssertEqual(repaired, ["unchanged", "invalid-output", "unchanged"])
        XCTAssertEqual(try Data(contentsOf: archive), bytes)
        try f.write(resource, "C")
        let updated = try await run("42CB")
        // Re-signing updates the executable's resource seal even without a recompile.
        XCTAssertEqual(updated, ["unchanged", "unchanged", "unchanged"])
        try f.write("First/Sources/Model/Sample.swift", "public let answer = 25")
        _ = try await run("50CB")
        try f.write("Second/Sources/Renderer/Values/value.txt", "collision")
        do {
            _ = try await build(f.options())
            XCTFail("Expected colliding resources to be rejected")
        } catch {
            XCTAssertTrue(String(describing: error).contains("value.txt"), "\(error)")
        }
        let binary = f.root.appending(path: "out/Client.app/Contents/MacOS/Client")
        XCTAssertEqual(try runner.execute(binary.path, [], capture: true), "50CB")
    }

    @MainActor func testPlatformResourcesAndVersionedModelsUseThePackageDestination() async throws {
        let f = try fixture()
        try f.modern(products: [["product-name": "Support"]], directories: ["First"])
        try f.write(
            "First/Package.swift",
            """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "Kit", defaultLocalization: "en",
                products: [.library(name: "Support", targets: ["Support"])],
                targets: [.target(name: "Support", resources: [.process("Store.xcdatamodeld")])])
            """)
        let sources = "First/Sources/Support/"
        try f.write(
            sources + "Store.xcdatamodeld/V1.xcdatamodel/contents",
            """
            <model type="com.apple.IDECoreDataModeler.DataModel" documentVersion="1.0" sourceLanguage="Swift">
              <entity name="Item" representedClassName="Item" syncable="YES">
                <attribute name="value" optional="YES" attributeType="String"/>
              </entity>
            </model>
            """)
        try f.write(sources + "en.lproj/Localizable.strings", #""test" = "Package";"#)
        try f.write(
            sources + "Sample.swift",
            """
            import Foundation
            public func message() -> String {
                Bundle.module.localizedString(forKey: "test", value: nil, table: nil)
            }
            """)
        try f.write("main.swift", "import Support\nprint(message())")
        let options = try f.options("inspect", flags: ["--preflight", "--evaluate-packages"])
        let result = try WorkspacePreflight.inspect(options)
        XCTAssertTrue(result.ready, result.review)
        let app = try await build(f.options())
        let resources = app.appending(path: "Contents/Resources/Kit_Support.bundle/Contents/Resources")
        XCTAssertTrue(FileManager.default.fileExists(atPath: resources.appending(path: "Store.momd/V1.mom").path))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: f.root.appending(
                    path: sources + "Store.xcdatamodeld/.xccurrentversion"
                ).path))
        let binary = app.appending(path: "Contents/MacOS/Client")
        let runner = Runner(directory: f.root, verbose: false)
        XCTAssertEqual(try runner.execute(binary.path, [], capture: true), "Package")
    }

    @MainActor func testImplicitAssetCatalogProvidesBundleWithoutAResourceDeclaration() async throws {
        let f = try fixture()
        try f.modern(products: [["product-name": "Support"]], directories: ["First"])
        try f.manifest("First", name: "Kit", product: "Support", module: "Support")
        let catalog = "First/Sources/Support/Assets.xcassets/"
        try f.write(catalog + "Contents.json", #"{"info":{"author":"xcode","version":1}}"#)
        try f.write(
            catalog + "Tint.colorset/Contents.json",
            """
            {"colors":[{"idiom":"universal","color":{"color-space":"srgb",
              "components":{"red":"0.2","green":"0.3","blue":"0.4","alpha":"1.0"}}}],
              "info":{"author":"xcode","version":1}}
            """)
        try f.write(
            "First/Sources/Support/Sample.swift",
            """
            import Foundation
            public func catalogName() -> String {
                Bundle.module.url(forResource: "Assets", withExtension: "car")?.lastPathComponent ?? "missing"
            }
            """)
        try f.write("main.swift", "import Support\nprint(catalogName())")
        let app = try await build(f.options())
        let binary = app.appending(path: "Contents/MacOS/Client")
        let runner = Runner(directory: f.root, verbose: false)
        XCTAssertEqual(try runner.execute(binary.path, [], capture: true), "Assets.car")
    }

    @MainActor func testAppTargetUsesItsSwiftPackageName() async throws {
        let f = try fixture()
        try f.modern(products: [], directories: [], overrides: ["build-settings": ["SWIFT_PACKAGE_NAME": "Example"]])
        try f.write("main.swift", "package func answer() -> Int { 42 }\nprint(answer())")
        let app = try await build(f.options())
        let runner = Runner(directory: f.root, verbose: false)
        XCTAssertEqual(
            try runner.execute(app.appending(path: "Contents/MacOS/Client").path, [], capture: true), "42")
    }

    func testPreflightRejectsNestedCopySymlinksAndModuleCollisions() throws {
        let f = try fixture()
        try f.manifest("First", name: "Kit", product: "Support", module: "Support")
        try f.write("main.swift", "print(1)")
        try f.write(
            "First/Package.swift",
            """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "Kit", products: [.library(name: "Support", targets: ["Support"])],
                targets: [.target(name: "Support", resources: [.copy("Samples")])])
            """)
        try f.write("First/Sources/Support/Samples/Sub/value.txt", "value")
        let alias = f.root.appending(path: "First/Sources/Support/Samples/Sub/link")
        try f.write("First/Sources/Support/Assets.xcassets/Sub/value.txt", "value")
        let assetAlias = f.root.appending(path: "First/Sources/Support/Assets.xcassets/Sub/link")
        let options = try f.options("inspect", flags: ["--preflight", "--evaluate-packages"])
        for link in [alias, assetAlias, nil] {
            let module = link == nil ? "Support" : "Client"
            let reason = link == nil ? "Duplicate module" : "symlink"
            if let link {
                try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "value.txt")
            }
            try f.modern(
                products: [["product-name": "Support"]], directories: ["First"],
                overrides: ["build-settings": ["PRODUCT_MODULE_NAME": module]])
            let result = try WorkspacePreflight.inspect(options)
            XCTAssertFalse(result.ready)
            XCTAssertEqual(result.checks.first?.stage, .packages)
            XCTAssertTrue(result.checks.first?.detail?.contains(reason) == true, "\(result.checks)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: options.output.path))
            if let link {
                XCTAssertTrue(result.checks.first?.detail?.contains(link.path) == true)
                try FileManager.default.removeItem(at: link)
            }
        }
    }

    func testUnqualifiedProductRequiresExactlyOneOwnerAndRespectsExplicitPackage() throws {
        let f = try fixture()
        try f.manifest("First", name: "FirstKit", product: "Support", module: "A")
        try f.manifest("Second", name: "SecondKit", product: "Support", module: "B")
        try f.write("main.swift", "print(1)")
        for (name, reason) in [("Support", "Ambiguous"), ("Missing", "No local owner")] {
            try f.modern(products: [["product-name": name]])
            XCTAssertThrowsError(try f.plan()) {
                XCTAssertTrue(String(describing: $0).contains(reason), "\($0)")
                XCTAssertTrue(String(describing: $0).contains(name), "\($0)")
            }
        }
        try f.modern(products: [["product-name": "Support", "package": "Second"]])
        XCTAssertEqual(try f.plan().targets.map(\.name), ["B", "Client"])
    }

    func testPackageClosureRejectsCyclesRemoteEdgesAndUntrackedFlags() throws {
        let f = try fixture()
        try f.modern(products: [["product-name": "Support"]], directories: ["First"])
        try f.write("main.swift", "print(1)")
        try f.write("First/Sources/Support/Value.swift", "public let supported = true")
        for (dependency, settings, reason) in [
            (#".target(name: "Other")"#, "", "cycle"),
            (#".product(name: "Online", package: "online")"#, "", "Remote"),
            ("", #".unsafeFlags(["-I", "/tmp"])"#, "Unsupported swift"),
        ] {
            try f.write(
                "First/Package.swift",
                """
                // swift-tools-version: 6.0
                import PackageDescription
                let package = Package(name: "Kit", products: [.library(name: "Support", targets: ["Support"])],
                    dependencies: [.package(url: "https://example.invalid/online.git", from: "1.0.0")],
                    targets: [.target(name: "Support", dependencies: [\(dependency)], swiftSettings: [\(settings)]),
                              .target(name: "Other", dependencies: ["Support"])])
                """)
            XCTAssertThrowsError(try f.plan()) {
                XCTAssertTrue(String(describing: $0).contains(reason), "\($0)")
                XCTAssertEqual(NativeResult(error: $0).code, reason == "cycle" ? 65 : 69)
            }
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: f.root.appending(path: "First/Package.resolved").path))
        }
    }

    func testDirectAndTransitiveReferencesToOneLocalDirectoryShareAModule() throws {
        let f = try fixture()
        try f.modern(products: [["product-name": "Support"], ["product-name": "Model"]])
        try f.write("main.swift", "print(1)")
        try f.manifest("Second", name: "Model", product: "Model", module: "Model")
        try f.write(
            "First/Package.swift",
            """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "First", products: [.library(name: "Support", targets: ["Support"])],
                dependencies: [.package(path: "../Second")],
                targets: [.target(name: "Support", dependencies: [.product(name: "Model", package: "Second")])])
            """)
        try f.write("First/Sources/Support/Value.swift", "import Model")
        XCTAssertEqual(try f.plan().targets.map(\.name), ["Model", "Support", "Client"])
    }

    @MainActor func testSwiftClientImportsClangPackageAndTracksHeaderAndSourceEdits() async throws {
        let f = try fixture()
        try f.modern(products: [["product-name": "Facade"]], directories: ["First"])
        try f.write("main.swift", "import Facade\nprint(value())")
        try f.write(
            "First/Package.swift",
            """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "First", products: [.library(name:"Facade", targets:["Facade"])],
              targets: [.target(name: "Bridge", linkerSettings: [.linkedFramework("Foundation")]),
                        .target(name: "Facade", dependencies: ["Bridge"])])
            """)
        try f.write(
            "First/Sources/Facade/Facade.swift", "import Bridge\npublic func value() -> Int32 { count() + extra() }")
        let root = "First/Sources/Bridge/"
        let header = root + "include/Numbers.h"
        try f.write(header, "int count(void);\nstatic inline int extra(void) { return 2; }\n")
        let source = """
            #import "Numbers.h"
            #import <Foundation/Foundation.h>
            #if !DEBUG || !SWIFT_PACKAGE || !__has_feature(objc_arc)
            #error Incorrect Clang package settings
            #endif
            @interface NSString (Extra)
            - (int)xbbLength;
            @end
            int count(void) {
                NSString *value = @"abcd";
                return [value respondsToSelector:@selector(xbbLength)] ? [value xbbLength] : -1;
            }
            """
        try f.write(root + "Numbers.m", source)
        try f.write(
            root + "Extra.m",
            """
            #import <Foundation/Foundation.h>
            @implementation NSString (Extra)
            - (int)xbbLength { return (int)self.length; }
            @end
            """)
        let runner = Runner(directory: f.root, verbose: false)
        let check = try WorkspacePreflight.inspect(f.options("inspect", flags: ["--preflight", "--evaluate-packages"]))
        XCTAssertEqual(NativeResult(preflight: check).code, 0, check.review)
        func run(_ expected: String) async throws {
            let app = try await build(f.options())
            try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
            XCTAssertEqual(
                try runner.execute(app.appending(path: "Contents/MacOS/Client").path, [], capture: true), expected)
        }
        try await run("6")
        try await run("6")
        let date = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: f.root.appending(path: header).path)[.modificationDate]
                as? Date)
        try f.write(header, "int count(void);\nstatic inline int extra(void) { return 3; }\n")
        try FileManager.default.setAttributes(
            [.modificationDate: date], ofItemAtPath: f.root.appending(path: header).path)
        try await run("7")
        try f.write(root + "Numbers.m", source.replacingOccurrences(of: "abcd", with: "abc"))
        try await run("6")
    }

    func testClangPackageDeclinesCustomMapsAndNonflatPublicHeaders() throws {
        let f = try fixture()
        try f.modern(products: [["product-name": "Bridge"]], directories: ["First"])
        try f.write("main.swift", "import Bridge\nprint(answer())")
        try f.write(
            "First/Package.swift",
            """
            // swift-tools-version: 5.9
            import PackageDescription
            let package = Package(name:"First", products: [.library(name:"Bridge",targets:["Bridge"])],
              targets: [.target(name:"Bridge")])
            """)
        let root = "First/Sources/Bridge/"
        try f.write(root + "Answer.c", "int answer(void) { return 42; }")
        try f.write(root + "include/Answer.h", "int answer(void);")
        XCTAssertEqual(try f.plan().targets.first?.headers.first?.source.lastPathComponent, "Answer.h")
        for name in ["module.modulemap", "Detail/Other.h", "Info.hpp"] {
            let path = root + "include/" + name
            try f.write(path, "")
            XCTAssertThrowsError(try f.plan()) { XCTAssertEqual(NativeResult(error: $0).code, 69) }
            try FileManager.default.removeItem(at: f.root.appending(path: path))
        }
    }

    func testMixedLanguagePackageFallsBackWithoutHidingCompilerErrors() throws {
        let f = try fixture()
        try f.modern(products: [["product-name": "Fixed"]], directories: ["First"])
        try f.write("main.swift", "print(1)")
        try f.manifest("First", name: "Fixed", product: "Fixed", module: "Fixed")
        try f.write("First/Sources/Fixed/input.c", "int answer(void) { return 42; }")
        XCTAssertThrowsError(try f.plan()) {
            XCTAssertEqual(NativeResult(error: $0).code, 69)
        }
        let check = try WorkspacePreflight.inspect(f.options("inspect", flags: ["--preflight", "--evaluate-packages"]))
        XCTAssertEqual(NativeResult(preflight: check).code, 69, check.review)
    }

    func testExplicitPackageInputsHonorExcludesAndRejectEscapesAndSymlinks() throws {
        let f = try fixture()
        try f.modern(products: [["product-name": "Support"]], directories: ["First"])
        try f.write("main.swift", "print(1)")
        try f.write("First/Kit/Keep.swift", "public let keep = true")
        try f.write("First/Kit/Ignored/Bad.swift", "#error(\"not compiled\")")
        try f.write("First/Kit/Unused.swift", "#error(\"not compiled\")")
        try f.write("First/Outside.swift", "public let other = true")
        try FileManager.default.createSymbolicLink(
            atPath: f.root.appending(path: "First/Kit/Alias.swift").path, withDestinationPath: "../Outside.swift")
        for input in ["Keep.swift", "../Outside.swift", "Alias.swift"] {
            try f.write(
                "First/Package.swift",
                """
                // swift-tools-version: 6.0
                import PackageDescription
                let package = Package(name: "Kit", products: [.library(name: "Support", targets: ["Support"])],
                    targets: [.target(name: "Support", path: "Kit", exclude: ["Ignored"],
                                       sources: ["\(input)", "Ignored/Bad.swift"])])
                """)
            if input == "Keep.swift" {
                XCTAssertEqual(try f.plan().targets.first?.sources.map(\.lastPathComponent), [input])
            } else {
                XCTAssertThrowsError(try f.plan(), input)
            }
        }
    }

    func testSamePackageUsesDifferentSDKsAndOnlyActiveSettings() throws {
        let f = try fixture()
        try f.manifest("First", name: "Shared", product: "Shared", module: "Core")
        try f.write(
            "First/Package.swift",
            """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "Shared", products: [.library(name: "Shared", targets: ["Core"])],
                targets: [.target(name: "Core", swiftSettings: [
                    .define("PHONE", .when(platforms: [.iOS])), .define("WATCH", .when(platforms: [.watchOS])),
                    .define("DEBUG_ONLY", .when(configuration: .debug)), .define("RELEASE_ONLY", .when(configuration: .release))
                ])])
            """)
        let runner = Runner(directory: f.root, verbose: false)
        let swift = try runner.execute("/usr/bin/xcrun", ["--find", "swiftc"], capture: true)
        let tools = try Toolchain(
            .iphonesimulator, bin: URL(fileURLWithPath: swift).deletingLastPathComponent(), runner: runner)
        let resolver = LocalPackages(
            tools: tools, runner: runner, scratch: f.root.appending(path: "scratch"),
            options: try f.options(flags: ["--configuration", "Release"]))
        let apps = [SDK.watchsimulator, SDK.iphonesimulator].map { sdk in
            BuildTarget(
                name: sdk.rawValue, settings: ["PLATFORM_NAME": sdk.rawValue, sdk.platform.deployment: "18.0"],
                sources: [], resources: [], frameworks: [], dependencies: [],
                packages: [LocalProduct(candidates: [f.root.appending(path: "First")], product: "Shared")], isApp: true)
        }
        let result = try resolver.expand(apps)
        XCTAssertEqual(result.count, 4)
        XCTAssertNotEqual(result[0].name, result[1].name)
        XCTAssertEqual(result[2].dependencies, [result[0].name])
        XCTAssertEqual(result[3].dependencies, [result[1].name])
        XCTAssertEqual(result[0].settings["SWIFT_ACTIVE_COMPILATION_CONDITIONS"], "SWIFT_PACKAGE WATCH RELEASE_ONLY")
        XCTAssertEqual(result[1].settings["SWIFT_ACTIVE_COMPILATION_CONDITIONS"], "SWIFT_PACKAGE PHONE RELEASE_ONLY")
        var defaults = apps
        defaults[0].settings["WATCHOS_DEPLOYMENT_TARGET"] = ""
        defaults[1].settings["IPHONEOS_DEPLOYMENT_TARGET"] = nil
        let expanded = try resolver.expand(defaults)
        let watch = try Toolchain(.watchsimulator, bin: tools.bin, runner: runner)
        XCTAssertEqual(expanded[0].settings["WATCHOS_DEPLOYMENT_TARGET"], watch.version)
        XCTAssertEqual(expanded[1].settings["IPHONEOS_DEPLOYMENT_TARGET"], tools.version)
    }

    func testHostToolPackageUsesTheEffectiveMacDeploymentTarget() throws {
        let f = try fixture()
        let workspace = f.root.appending(path: "Client.xcworkspace")
        try f.write(
            "Client.xcworkspace/contents.xcworkspacedata",
            #"<Workspace><FileRef location="group:App.xcodeproj"/></Workspace>"#)
        try f.write(
            "First/Package.swift",
            """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "Kit", platforms: [.macOS(.v14)],
                products: [.library(name: "Support", targets: ["Support"])], targets: [.target(name: "Support")])
            """)
        try f.write("First/Sources/Support/Answer.swift", "public let answer = 42")
        try f.write("main.swift", "import Support\nprint(answer)")
        let args = ["inspect", "--workspace", workspace.path, "--target", "Tool", "--sdk", "macosx"]
        for (declared, effective) in [("", "14.0"), ("12.0", "14.0"), ("15.0", "15.0")] {
            try f.write(
                "App.xcodeproj/project.pbxproj",
                """
                { rootObject = p; objects = {
                    p = { isa = PBXProject; mainGroup = g; targets = (tool); buildConfigurationList = list;
                        packageReferences = (local); };
                    g = { isa = PBXGroup; };
                    list = { isa = XCConfigurationList; buildConfigurations = (debug); };
                    debug = { isa = XCBuildConfiguration; name = Debug; buildSettings = {
                        SDKROOT = macosx; MACOSX_DEPLOYMENT_TARGET = "\(declared)"; }; };
                    tool = { isa = PBXNativeTarget; name = Tool; productType = "com.apple.product-type.tool";
                        buildConfigurationList = list; buildPhases = (src); packageProductDependencies = (support); };
                    local = { isa = XCLocalSwiftPackageReference; relativePath = First; };
                    support = { isa = XCSwiftPackageProductDependency; package = local; productName = Support; };
                    src = { isa = PBXSourcesBuildPhase; files = (input); };
                    input = { isa = PBXBuildFile; fileRef = main; };
                    main = { isa = PBXFileReference; path = main.swift; sourceTree = SOURCE_ROOT; };
                }; }
                """)
            let result = try WorkspacePreflight.inspect(Options(args + ["--preflight", "--evaluate-packages"]))
            XCTAssertTrue(result.ready, result.review)
            let graph = try TuningGraph(Options(args), scratch: f.root.appending(path: "scratch"))
            XCTAssertEqual(graph.targets.map(\.name), ["Support", "Tool"])
            XCTAssertEqual(
                graph.targets.compactMap { $0.settings["MACOSX_DEPLOYMENT_TARGET"] }, [effective, effective])
        }
        try f.write("First/Sources/Support/en.lproj/Localizable.strings", #""value" = "Value";"#)
        let result = try WorkspacePreflight.inspect(Options(args + ["--preflight", "--evaluate-packages"]))
        XCTAssertFalse(result.ready)
        XCTAssertEqual(result.checks.first?.stage, .packages)
        XCTAssertTrue(result.checks.first?.detail?.contains("standalone host tool Tool") == true, result.review)
    }

    func testOnlyASelfContainedManifestIsReused() throws {
        let f = try fixture()
        try f.modern(products: [["product-name": "Support"]], directories: ["First"])
        try f.manifest("First", name: "Kit", product: "Support", module: "Utilities")
        try f.write("main.swift", "print(1)")
        XCTAssertEqual(try evaluations { XCTAssertEqual(try f.plan().targets[0].name, "Utilities") }, 1)
        XCTAssertEqual(try evaluations { XCTAssertEqual(try f.plan().targets[0].name, "Utilities") }, 0)
        try f.manifest("First", name: "Kit", product: "Support", module: "Renamed")
        XCTAssertEqual(try evaluations { XCTAssertEqual(try f.plan().targets[0].name, "Renamed") }, 1)
        // The environment is not part of the text, so this manifest is read again for every build.
        let text = try String(contentsOf: f.root.appending(path: "First/Package.swift"), encoding: .utf8)
        try f.write("First/Package.swift", text + "\n_ = Context.environment[\"EXAMPLE\"]")
        for _ in 0..<2 { XCTAssertEqual(try evaluations { _ = try f.plan() }, 1) }
        for extra in ["import Foundation", "import\tFoundation", "_ = CommandLine.arguments"] {
            try f.write("First/Package.swift", text + "\n" + extra)
            for _ in 0..<2 { XCTAssertEqual(try evaluations { _ = try f.plan() }, 1) }
        }
    }

    func testQuotedCommandLineNameDoesNotHideArgumentReads() throws {
        let f = try fixture()
        try f.modern(products: [["product-name": "Support"]], directories: ["First"])
        try f.manifest("First", name: "CommandLine", product: "Support", module: "Utilities")
        try f.write("main.swift", "print(1)")
        let path = "First/Package.swift"
        let text = try String(contentsOf: f.root.appending(path: path), encoding: .utf8)
        XCTAssertEqual(try evaluations { _ = try f.plan() }, 1)
        XCTAssertEqual(try evaluations { _ = try f.plan() }, 0)
        let reads = ["_ = CommandLine.arguments", #"_ = "\(CommandLine.arguments.count)""#, "_ = Context.environment"]
        for extra in reads {
            try f.write(path, text + "\n" + extra)
            for _ in 0..<2 { XCTAssertEqual(try evaluations { _ = try f.plan() }, 1) }
        }
        try f.write(path, text)
        XCTAssertEqual(try evaluations { _ = try f.plan() }, 0)
    }

    private func evaluations(_ body: () throws -> Void) throws -> Int {
        let trace = BuildTrace([])
        try Runner.$fallbackTrace.withValue(trace) { try body() }
        return trace.snapshot().0.filter { $0.tool == "swift-package" }.count
    }

    func testRestoringAManifestDuringEvaluationDoesNotPublishTheWrongAnswer() throws {
        let f = try fixture()
        try f.modern(products: [["product-name": "Support"]], directories: ["First"])
        try f.manifest("First", name: "Kit", product: "Support", module: "Utilities")
        try f.write("main.swift", "print(1)")
        let tools = try f.plan().tools
        let bin = f.root.appending(path: "bin")
        try f.write(
            "bin/swift-package",
            #"""
            #!/bin/sh
            set -eu
            [ "$1" = "--package-path" ]
            mv "$2/Package.swift" "$2/old"
            sed 's/Support/Other/g' "$2/old" > "$2/Package.swift"
            /usr/bin/xcrun swift-package "$@"
            mv "$2/old" "$2/Package.swift"
            """#)
        let files = FileManager.default
        let command = bin.appending(path: "swift-package")
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        for name in ["swift-frontend", "clang", "ld"] {
            try files.createSymbolicLink(
                at: bin.appending(path: name), withDestinationURL: tools.bin.appending(path: name))
        }
        let runner = Runner(directory: f.root, verbose: false)
        let scratch = f.root.appending(path: "output")
        let resolver = LocalPackages(
            tools: try Toolchain(.macosx, bin: bin, runner: runner), runner: runner, scratch: scratch,
            options: try f.options())
        let client = BuildTarget(
            name: "Client", settings: ["MACOSX_DEPLOYMENT_TARGET": "14.0"], sources: [], resources: [],
            frameworks: [], dependencies: [],
            packages: [LocalProduct(candidates: [f.root.appending(path: "First")], product: "Support")], isApp: true)
        XCTAssertThrowsError(try resolver.expand([client])) { error in
            XCTAssertTrue(String(describing: error).contains("manifest changed during evaluation"), "\(error)")
        }
        let names = (try? files.contentsOfDirectory(atPath: scratch.path)) ?? []
        XCTAssertFalse(names.contains { $0.hasSuffix(".manifest.json") })
    }

    private func pbxApp(linkLibrary: Bool) throws -> Fixture {
        let f = try fixture()
        try f.manifest("First", name: "Kit", product: "Support", module: "Support")
        try f.write("main.swift", "import Support\nprint(answer)")
        try f.write("Core.swift", "public let version = 2")
        try f.write(
            "Client.xcworkspace/contents.xcworkspacedata",
            #"<Workspace><FileRef location="group:App.xcodeproj"/></Workspace>"#)
        try f.write(
            "App.xcodeproj/project.pbxproj",
            """
            { rootObject = p; objects = {
                p = { isa = PBXProject; mainGroup = g; targets = (app\(linkLibrary ? ", lib, other" : ""));
                    buildConfigurationList = list; packageReferences = (local); };
                g = { isa = PBXGroup; };
                list = { isa = XCConfigurationList; buildConfigurations = (debug); };
                debug = { isa = XCBuildConfiguration; name = Debug; buildSettings = {
                    SDKROOT = macosx; MACOSX_DEPLOYMENT_TARGET = 14.0; SWIFT_VERSION = 6;
                    PRODUCT_BUNDLE_IDENTIFIER = org.example.Client; }; };
                app = { isa = PBXNativeTarget; name = Client; productType = "com.apple.product-type.application";
                    buildConfigurationList = list; buildPhases = (src\(linkLibrary ? ", link" : ""));
                    packageProductDependencies = (support); };
                other = { isa = PBXNativeTarget; name = Other; productType = "com.apple.product-type.application";
                    buildConfigurationList = list; buildPhases = (src); packageProductDependencies = (support); };
                lib = { isa = PBXNativeTarget; name = Core; productType = "com.apple.product-type.library.static";
                    buildConfigurationList = list; buildPhases = (coreSrc); productReference = archive; };
                coreSrc = { isa = PBXSourcesBuildPhase; files = (coreInput); };
                coreInput = { isa = PBXBuildFile; fileRef = core; };
                core = { isa = PBXFileReference; path = Core.swift; sourceTree = SOURCE_ROOT; };
                link = { isa = PBXFrameworksBuildPhase; files = (linked); };
                linked = { isa = PBXBuildFile; fileRef = archive; };
                archive = { isa = PBXFileReference; path = libCore.a; sourceTree = BUILT_PRODUCTS_DIR; };
                local = { isa = XCLocalSwiftPackageReference; relativePath = First; };
                support = { isa = XCSwiftPackageProductDependency; package = local; productName = Support; };
                src = { isa = PBXSourcesBuildPhase; files = (input); };
                input = { isa = PBXBuildFile; fileRef = main; };
                main = { isa = PBXFileReference; path = main.swift; sourceTree = SOURCE_ROOT; };
            }; }
            """)
        return f
    }

    @MainActor func testStaticLibraryPBXPreflightUsesTheManifestForEachBuildPath() async throws {
        let f = try pbxApp(linkLibrary: true)
        let workspace = f.root.appending(path: "Client.xcworkspace")
        for (flag, container) in [("--project", f.project), ("--workspace", workspace)] {
            let output = f.root.appending(path: container.pathExtension)
            let args = [
                flag, container.path, "--target", "Client", "--sdk", "macosx", "--build-dir", output.path,
            ]
            _ = try await build(Options(["build"] + args))
            let standalone = stateDirectory(for: output).appending(path: "manifests")
            XCTAssertEqual(FileManager.default.fileExists(atPath: standalone.path), flag == "--project")
            let count = try evaluations {
                let request = try Options(["inspect", "--preflight", "--evaluate-packages"] + args)
                let result = try WorkspacePreflight.inspect(request)
                XCTAssertTrue(result.ready, result.review)
                XCTAssertEqual(result.checks.compactMap(\.name), ["Core", "Client"])
            }
            XCTAssertEqual(count, 0, flag)
        }
    }

    @MainActor func testWorkspacePreflightFindsBothGraphAndSingleBuildManifestsInOneOutput() async throws {
        let f = try pbxApp(linkLibrary: true)
        let args = [
            "--workspace", f.root.appending(path: "Client.xcworkspace").path, "--sdk", "macosx",
            "--build-dir", f.root.appending(path: "out").path,
        ]
        func count(_ target: String) throws -> Int {
            let request = try Options(["inspect", "--preflight", "--evaluate-packages", "--target", target] + args)
            return try evaluations {
                let result = try WorkspacePreflight.inspect(request)
                XCTAssertTrue(result.ready, result.review)
            }
        }
        _ = try await build(Options(["build", "--target", "Client"] + args))
        XCTAssertEqual(try count("Client"), 0)
        try f.manifest("First", name: "Revised", product: "Support", module: "Support")
        XCTAssertEqual(try count("Other"), 1)
        _ = try await build(Options(["build", "--target", "Other"] + args))
        XCTAssertEqual(try count("Other"), 0)
        try f.manifest("First", name: "Kit", product: "Support", module: "Support")
        XCTAssertEqual(try count("Client"), 0)
    }

    @MainActor func testSinglePBXAppPreflightReusesTheBuildManifestThroughEitherContainer() async throws {
        let f = try pbxApp(linkLibrary: false)
        let flags = ["--preflight", "--evaluate-packages"]
        let project = try f.options("inspect", flags: flags)
        let workspace = try Options(
            [
                "inspect", "--workspace", f.root.appending(path: "Client.xcworkspace").path,
                "--target", "Client", "--sdk", "macosx", "--build-dir", project.output.path,
            ] + flags)
        func count(_ request: Options) throws -> Int {
            try evaluations {
                let result = try WorkspacePreflight.inspect(request)
                XCTAssertTrue(result.ready, result.review)
            }
        }
        XCTAssertEqual(try count(project), 1)
        _ = try await build(f.options())
        let state = stateDirectory(for: project.output)
        let manifests = state.appending(path: "manifests")
        let before = try fingerprint([manifests])
        XCTAssertEqual(try count(project), 0)
        XCTAssertEqual(try count(workspace), 0)
        let denied = try WorkspacePreflight.inspect(f.options("inspect", flags: ["--preflight"]))
        XCTAssertEqual(denied.checks.first?.request, .packageConsent)
        let fd = open(state.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertEqual(try count(project), 1)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        try f.manifest("First", name: "Changed", product: "Support", module: "Support")
        XCTAssertEqual(try count(workspace), 1)
        XCTAssertEqual(try fingerprint([manifests]), before)
        try f.manifest("First", name: "Kit", product: "Support", module: "Support")
        XCTAssertEqual(try count(project), 0)
        let moved = f.root.appending(path: "moved")
        try FileManager.default.moveItem(at: manifests, to: moved)
        try FileManager.default.createSymbolicLink(at: manifests, withDestinationURL: moved)
        XCTAssertEqual(try count(project), 1)
    }

    @MainActor func testTrustedPreflightOnlyReadsAnIdleBuildsMatchingManifest() async throws {
        let f = try fixture()
        try f.modern(products: [["product-name": "Support"]], directories: ["First"])
        try f.manifest("First", name: "Kit", product: "Support", module: "Utilities")
        try f.write("main.swift", "import Utilities\nprint(answer)")
        let request = try f.options("inspect", flags: ["--preflight", "--evaluate-packages"])
        let state = stateDirectory(for: request.output)
        func count() throws -> Int {
            try evaluations {
                let result = try WorkspacePreflight.inspect(request)
                XCTAssertTrue(result.ready, result.review)
            }
        }
        XCTAssertEqual(try count(), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: state.path))
        _ = try await build(f.options())
        let manifests = state.appending(path: "manifests")
        let files = try FileManager.default.contentsOfDirectory(at: manifests, includingPropertiesForKeys: nil)
        let saved = try XCTUnwrap(files.first { $0.lastPathComponent.hasSuffix(".manifest.json") })
        let original = try Data(contentsOf: saved)
        let key = try fingerprint([manifests])
        let denied = try WorkspacePreflight.inspect(f.options("inspect", flags: ["--preflight"]))
        XCTAssertFalse(denied.ready)
        XCTAssertEqual(denied.checks.first?.request, .packageConsent)
        XCTAssertEqual(try count(), 0)
        let fd = open(state.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertEqual(try count(), 1)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        XCTAssertEqual(try count(), 0)
        let purpose = open(request.output.appending(path: ".eyebuild.lock").path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        XCTAssertGreaterThanOrEqual(purpose, 0)
        defer { close(purpose) }
        XCTAssertEqual(flock(purpose, LOCK_EX | LOCK_NB), 0)
        XCTAssertEqual(try count(), 1)
        XCTAssertEqual(flock(purpose, LOCK_UN), 0)
        do {
            let packages = LocalPackages(
                tools: try f.plan().tools, runner: Runner(directory: f.root, verbose: false),
                scratch: manifests, options: request)
            withExtendedLifetime(packages) {
                XCTAssertEqual(flock(purpose, LOCK_EX | LOCK_NB), -1)
                XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), -1)
            }
        }
        XCTAssertEqual(flock(purpose, LOCK_EX | LOCK_NB), 0)
        XCTAssertEqual(flock(purpose, LOCK_UN), 0)
        XCTAssertEqual(try count(), 0)
        try f.manifest("First", name: "Kit", product: "Support", module: "Renamed")
        XCTAssertEqual(try count(), 1)
        XCTAssertEqual(try fingerprint([manifests]), key)
        try f.manifest("First", name: "Kit", product: "Support", module: "Utilities")
        try Data("bad".utf8).write(to: saved)
        XCTAssertEqual(try count(), 1)
        XCTAssertEqual(try Data(contentsOf: saved), Data("bad".utf8))
        let copy = f.root.appending(path: "copy")
        try original.write(to: copy)
        try FileManager.default.removeItem(at: saved)
        try FileManager.default.createSymbolicLink(at: saved, withDestinationURL: copy)
        XCTAssertEqual(try count(), 1)
        XCTAssertEqual(try Data(contentsOf: copy), original)
        try FileManager.default.removeItem(at: saved)
        try original.write(to: saved)
        let moved = f.root.appending(path: "moved")
        try FileManager.default.moveItem(at: manifests, to: moved)
        let movedKey = try fingerprint([moved])
        try FileManager.default.createSymbolicLink(at: manifests, withDestinationURL: moved)
        XCTAssertEqual(try count(), 1)
        XCTAssertEqual(try fingerprint([moved]), movedKey)
    }

    func testPreflightAndInventoryDoNotEvaluateTheLocalManifest() throws {
        let f = try fixture()
        try f.modern(products: [["product-name": "Support"]], directories: ["First"])
        try f.write("First/Package.swift", "NOT A MANIFEST")
        try f.write("main.swift", "print(1)")
        XCTAssertEqual(try Project.inventory(f.project, target: nil).first?.packageProducts, ["Support"])
        let options = try f.options("inspect", flags: ["--preflight"])
        let result = try WorkspacePreflight.inspect(options)
        XCTAssertFalse(result.ready)
        XCTAssertNil(result.setupFailure)
        XCTAssertEqual(result.checks.first?.stage, .packages)
        XCTAssertTrue(result.checks.first?.detail?.contains("inspect --project") == true)
        XCTAssertEqual(NativeResult(preflight: result).code, 69)
        XCTAssertTrue(NativeResult(preflight: result).line.hasSuffix("reason=package-consent"))
        let summary = try WorkspacePreflight.inspect(f.options("inspect", flags: ["--preflight", "--summary-only"]))
        XCTAssertNil(summary.checks.first?.detail)
        XCTAssertEqual(NativeResult(preflight: summary), NativeResult(preflight: result))
        XCTAssertEqual(NativeResult(error: LocalPackages.deferred), NativeResult(preflight: result))
        XCTAssertFalse(FileManager.default.fileExists(atPath: options.output.path))
        let trusted = try f.options("inspect", flags: ["--preflight", "--evaluate-packages", "--summary-only"])
        let invalid = try WorkspacePreflight.inspect(trusted)
        XCTAssertFalse(invalid.ready)
        XCTAssertEqual(invalid.checks.first?.stage, .packages)
        XCTAssertNil(invalid.checks.first?.detail)
        XCTAssertNil(invalid.checks.first?.name)
        try f.manifest("First", name: "Kit", product: "Support", module: "Utilities")
        let resolved = try WorkspacePreflight.inspect(trusted)
        XCTAssertTrue(resolved.ready, resolved.review)
        XCTAssertEqual(resolved.checks.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: trusted.output.path))
        XCTAssertThrowsError(try f.options("build", flags: ["--evaluate-packages"]))
        XCTAssertThrowsError(try f.options("inspect", flags: ["--evaluate-packages"]))
        XCTAssertThrowsError(try Options(["inspect", "--workspace", "A.xcworkspace", "--evaluate-packages"]))
    }

    @MainActor func testAnAppUsesThePackageCopyInItsFramework() async throws {
        let f = try fixture()
        try f.write(
            "Client.xcworkspace/contents.xcworkspacedata",
            #"<Workspace><FileRef location="group:App.xcodeproj"/></Workspace>"#)
        try f.write("main.swift", "import Kit\nimport Model\nprint(value, Sample().value)")
        try f.write("Kit.swift", "public let value = 1")
        try f.manifest("First", name: "Shared", product: "Support", module: "Model")
        try f.write(
            "First/Sources/Model/Sample.swift", "public final class Sample { public init() {}; public let value = 2 }")
        func project(second: String = "", transitive: Bool = false) throws {
            let direct = transitive ? "" : "linked" + second
            let imports = transitive ? "linkedTwin" : "nested"
            try f.write(
                "App.xcodeproj/project.pbxproj",
                """
                { rootObject = p; objects = {
                    p = { isa = PBXProject; mainGroup = g; targets = (app,kit,twin,shim); buildConfigurationList = list;
                        packageReferences = (local); };
                    g = { isa = PBXGroup; };
                    list = { isa = XCConfigurationList; buildConfigurations = (debug); };
                    debug = { isa = XCBuildConfiguration; name = Debug; buildSettings = {
                        SDKROOT = iphoneos; IPHONEOS_DEPLOYMENT_TARGET = 17.0; SWIFT_VERSION = 6;
                        LD_RUNPATH_SEARCH_PATHS = "@executable_path/Frameworks";
                        PRODUCT_BUNDLE_IDENTIFIER = "org.example.$(TARGET_NAME)"; }; };
                    app = { isa = PBXNativeTarget; name = Client; productType = "com.apple.product-type.application";
                        buildConfigurationList = list; buildPhases = (appSrc, link, embed);
                        packageProductDependencies = (support); };
                    kit = { isa = PBXNativeTarget; name = Kit; productType = "com.apple.product-type.framework";
                        buildConfigurationList = list; buildPhases = (kitSrc, kitLink); productReference = product; };
                    twin = { isa = PBXNativeTarget; name = Twin; productType = "com.apple.product-type.framework";
                        buildConfigurationList = list; buildPhases = (kitSrc, twinLink); productReference = other; };
                    shim = { isa = PBXNativeTarget; name = Shim; productType = "com.apple.product-type.library.static";
                        buildConfigurationList = list; buildPhases = (kitSrc); productReference = archive;
                        packageProductDependencies = (support); };
                    local = { isa = XCLocalSwiftPackageReference; relativePath = First; };
                    support = { isa = XCSwiftPackageProductDependency; productName = Support; };
                    appSrc = { isa = PBXSourcesBuildPhase; files = (appInput); };
                    kitSrc = { isa = PBXSourcesBuildPhase; files = (kitInput); };
                    appInput = { isa = PBXBuildFile; fileRef = main; };
                    kitInput = { isa = PBXBuildFile; fileRef = source; };
                    main = { isa = PBXFileReference; path = main.swift; sourceTree = SOURCE_ROOT; };
                    source = { isa = PBXFileReference; path = Kit.swift; sourceTree = SOURCE_ROOT; };
                    product = { isa = PBXFileReference; path = Kit.framework; sourceTree = BUILT_PRODUCTS_DIR; };
                    archive = { isa = PBXFileReference; path = libShim.a; sourceTree = BUILT_PRODUCTS_DIR; };
                    other = { isa = PBXFileReference; path = Twin.framework; sourceTree = BUILT_PRODUCTS_DIR; };
                    link = { isa = PBXFrameworksBuildPhase; files = (\(direct)); };
                    linked = { isa = PBXBuildFile; fileRef = product; };
                    linkedTwin = { isa = PBXBuildFile; fileRef = other; };
                    kitLink = { isa = PBXFrameworksBuildPhase; files = (\(imports)); };
                    twinLink = { isa = PBXFrameworksBuildPhase; files = (nested); };
                    nested = { isa = PBXBuildFile; fileRef = archive; };
                    embed = { isa = PBXCopyFilesBuildPhase; files = (copied, copiedTwin); dstSubfolderSpec = 10; };
                    copied = { isa = PBXBuildFile; fileRef = product; settings = { ATTRIBUTES = (CodeSignOnCopy); }; };
                    copiedTwin = { isa = PBXBuildFile; fileRef = other; settings = { ATTRIBUTES = (CodeSignOnCopy); }; };
                }; }
                """)
        }
        let runner = Runner(directory: f.root, verbose: false)
        for (flag, path) in [("--project", "App.xcodeproj"), ("--workspace", "Client.xcworkspace")] {
            let input = [flag, f.root.appending(path: path).path, "--target", "Client", "--sdk", "iphonesimulator"]
            try project()
            let app = try await build(
                Options(["build"] + input + ["--no-profile", "--build-dir", f.root.appending(path: "out").path]))
            let trusted = try Options(
                ["inspect"] + input
                    + ["--preflight", "--evaluate-packages", "--build-dir", f.root.appending(path: "out").path])
            let evaluations = try evaluations {
                let checks = try WorkspacePreflight.inspect(trusted)
                XCTAssertTrue(checks.ready, checks.review)
            }
            XCTAssertEqual(evaluations, 0)
            let copies = try ["Client", "Frameworks/Kit.framework/Kit"].filter {
                try runner.execute("/usr/bin/nm", ["-U", app.appending(path: $0).path], capture: true)
                    .contains("_$s5Model6SampleCMn")
            }
            XCTAssertEqual(copies, ["Frameworks/Kit.framework/Kit"])

            // A Swift import changes an embed-only edge into an actual load.
            if flag == "--project" {
                try f.write("main.swift", "import Kit\nimport Twin\nprint(Kit.value, Twin.value)")
                do {
                    _ = try await build(
                        Options(
                            ["build"] + input + ["--no-profile", "--build-dir", f.root.appending(path: "out").path]))
                    XCTFail("An autolink must not introduce a second copy of Model")
                } catch {
                    XCTAssertTrue(String(describing: error).contains("module Model in both "), "\(error)")
                }
                try f.write("main.swift", "import Kit\nimport Model\nprint(value, Sample().value)")
            }

            // The app cannot share one copy if two of its frameworks each have their own.
            try project(second: ", linkedTwin")
            let result = try WorkspacePreflight.inspect(
                Options(["inspect"] + input + ["--preflight", "--evaluate-packages"]))
            XCTAssertTrue(
                result.checks.contains { $0.detail?.contains("module Model in both ") == true }, "\(result.checks)")
        }

        // Client embeds both images and links Model. Loading Kit implicitly
        // loads Twin, which links the second copy through the static shim.
        try project(transitive: true)
        let options = try Options([
            "build", "--project", f.root.appending(path: "App.xcodeproj").path, "--target", "Client",
            "--sdk", "iphonesimulator", "--no-profile", "--build-dir", f.root.appending(path: "out").path,
        ])
        try f.write("main.swift", "import Model\nprint(Sample().value)")
        let unused = try await build(options)
        let kit = unused.appending(path: "Frameworks/Kit.framework/Kit")
        XCTAssertTrue(try runner.execute("/usr/bin/otool", ["-L", kit.path], capture: true).contains("Twin.framework"))
        try f.write("main.swift", "import Kit\nimport Model\nprint(Kit.value, Sample().value)")
        for _ in 0...1 {
            do {
                _ = try await build(options)
                XCTFail("An indirect load of Twin would duplicate Model")
            } catch {
                XCTAssertTrue(String(describing: error).contains("module Model in both "), "\(error)")
            }
        }
    }

    @MainActor func testWorkspaceSharesArchivesButInstallsResourcesInBothMacBundles() async throws {
        let f = try fixture()
        let workspace = f.root.appending(path: "Client.xcworkspace")
        try f.write(
            "Client.xcworkspace/contents.xcworkspacedata",
            #"<Workspace><FileRef location="group:App.xcodeproj"/></Workspace>"#)
        try f.write(
            "App.xcodeproj/project.pbxproj",
            """
            { rootObject = p; objects = {
                p = { isa = PBXProject; mainGroup = g; targets = (app,ext); buildConfigurationList = list;
                    packageReferences = (local,other); };
                g = { isa = PBXGroup; };
                list = { isa = XCConfigurationList; buildConfigurations = (debug); };
                debug = { isa = XCBuildConfiguration; name = Debug; buildSettings = {
                    SDKROOT = macosx; MACOSX_DEPLOYMENT_TARGET = 14.0; SWIFT_VERSION = 6;
                    PRODUCT_BUNDLE_IDENTIFIER = "org.example.$(TARGET_NAME)"; }; };
                app = { isa = PBXNativeTarget; name = Client; productType = "com.apple.product-type.application";
                    buildConfigurationList = list; buildPhases = (appSrc, embed, copy);
                    packageProductDependencies = (support); };
                ext = { isa = PBXNativeTarget; name = Widget; productType = "com.apple.product-type.app-extension";
                    buildConfigurationList = list; buildPhases = (extSrc); productReference = product;
                    packageProductDependencies = (support); };
                local = { isa = XCLocalSwiftPackageReference; relativePath = First; };
                other = { isa = XCLocalSwiftPackageReference; relativePath = Second; };
                support = { isa = XCSwiftPackageProductDependency; productName = Support; };
                appSrc = { isa = PBXSourcesBuildPhase; files = (appInput); };
                extSrc = { isa = PBXSourcesBuildPhase; files = (extInput); };
                appInput = { isa = PBXBuildFile; fileRef = main; };
                extInput = { isa = PBXBuildFile; fileRef = widget; };
                main = { isa = PBXFileReference; path = main.swift; sourceTree = SOURCE_ROOT; };
                widget = { isa = PBXFileReference; path = Widget.swift; sourceTree = SOURCE_ROOT; };
                product = { isa = PBXFileReference; path = OriginalWidget.appex; sourceTree = BUILT_PRODUCTS_DIR; };
                embed = { isa = PBXCopyFilesBuildPhase; files = (child); dstSubfolderSpec = 13; };
                child = { isa = PBXBuildFile; fileRef = product; };
                copy = { isa = PBXCopyFilesBuildPhase; files = (folder,web); dstSubfolderSpec = 7; dstPath = Web; };
                folder = { isa = PBXBuildFile; fileRef = images; };
                images = { isa = PBXFileReference; path = images; lastKnownFileType = folder; sourceTree = SOURCE_ROOT; };
                web = { isa = PBXBuildFile; fileRef = page; };
                page = { isa = PBXFileReference; path = index.html; sourceTree = SOURCE_ROOT; };
            }; }
            """)
        try f.write("main.swift", "import CoreKit\nprint(message())")
        try f.write("Widget.swift", "import CoreKit\nimport Foundation\npublic func text() -> String { message() }")
        try f.write("images/icon.txt", "Icon")
        try f.write("index.html", "Page")
        try f.write(
            "First/Package.swift",
            """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "Shared", products: [.library(name: "Support", targets: ["CoreKit"])],
                targets: [.target(name: "CoreKit", dependencies: ["Model"], resources: [.process("Value.txt")]),
                          .target(name: "Model")])
            """)
        try f.write("First/Sources/Model/Value.swift", "public let answer = 21")
        try f.write(
            "First/Sources/CoreKit/Access.swift",
            """
            import Foundation
            import Model
            public func message() -> String {
                let input = Bundle.module.url(forResource: "Value", withExtension: "txt")!
                return String(answer) + (try! String(contentsOf: input, encoding: .utf8))
            }
            """)
        try f.write("First/Sources/CoreKit/Value.txt", "A")
        try f.manifest("Second", name: "Other", product: "Unused", module: "Omitted")
        for (flag, url) in [("--project", f.project), ("--workspace", workspace)] {
            let args = ["inspect", flag, url.path, "--target", "Client", "--sdk", "macosx", "--preflight"]
            let plain = try WorkspacePreflight.inspect(Options(args))
            XCTAssertEqual(plain.checks.map(\.stage), [.packages, .packages])
            let trusted = try WorkspacePreflight.inspect(Options(args + ["--evaluate-packages"]))
            XCTAssertTrue(trusted.ready, "\(trusted.checks)")
            XCTAssertEqual(trusted.checks.compactMap(\.name), ["Widget", "Client"])
        }
        let graph = try f.plan()
        XCTAssertEqual(graph.targets.map(\.name), ["Model", "CoreKit", "Widget", "Client"])
        XCTAssertEqual(graph.summary.map(\.dependencies), [[], [0], [1], [1, 2]])
        let runner = Runner(directory: f.root, verbose: false)
        for (flag, path, value) in [("--project", f.project, "A"), ("--workspace", workspace, "B")] {
            try f.write("First/Sources/CoreKit/Value.txt", value)
            let report = f.root.appending(path: "report" + value + ".json")
            let app = try await build(
                Options([
                    "build", flag, path.path, "--target", "Client", "--sdk", "macosx", "--no-profile",
                    "--build-dir", f.root.appending(path: "output").path, "--report", report.path,
                ]))
            let observed = try XCTUnwrap(BuildReport.readIfPresent(report))
            XCTAssertEqual(observed.targets.count, 4)
            XCTAssertEqual(observed.targets.compactMap(\.workspaceID).count, 2)
            let request = try Options([
                "inspect", flag, path.path, "--target", "Client", "--sdk", "macosx",
                "--build-dir", f.root.appending(path: "output").path, "--preflight", "--evaluate-packages",
            ])
            let count = try evaluations {
                let result = try WorkspacePreflight.inspect(request)
                XCTAssertTrue(result.ready, result.review)
            }
            XCTAssertEqual(count, 0)
            try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
            XCTAssertEqual(
                try runner.execute(app.appending(path: "Contents/MacOS/Client").path, [], capture: true), "21" + value)
            for bundle in [app, app.appending(path: "Contents/PlugIns/Widget.appex")] {
                let file = bundle.appending(
                    path: "Contents/Resources/Shared_CoreKit.bundle/Contents/Resources/Value.txt")
                XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), value)
            }
            let web = app.appending(path: "Contents/Resources/Web")
            XCTAssertEqual(try String(contentsOf: web.appending(path: "images/icon.txt"), encoding: .utf8), "Icon")
            XCTAssertEqual(try String(contentsOf: web.appending(path: "index.html"), encoding: .utf8), "Page")
        }
    }
}
