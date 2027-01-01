import Foundation
import XCTest

@testable import XBB

final class BundleTests: XCTestCase {
    func testChildIntentActionsFollowBundleLayout() throws {
        try withFixture { root in
            let child = root.appending(path: "Widget.appex")
            let relative = "Metadata.appintents/extract.actionsdata"
            let flat = try write("flat", relative, in: child)
            XCTAssertEqual(Compiler.childIntentActions(child), flat)
            _ = try write("plist", "Contents/Info.plist", in: child)
            let mac = try write("mac", "Contents/Resources/" + relative, in: child)
            XCTAssertEqual(Compiler.childIntentActions(child), mac)
        }
    }

    func testMacBundleCopiesResourcesExpandsPlistAndSigns() throws {
        try withFixture { root in
            let plist = try writePlist(
                [
                    "CFBundleIdentifier": "com.example.$(PRODUCT_NAME:rfc1034identifier)",
                    "NSHumanReadableCopyright": "${COMPANY}",
                    "Nested": ["Value": ["$(EXECUTABLE_NAME)", "$(CURRENT_PROJECT_VERSION)"]],
                ], "Source.plist", in: root)
            _ = try writePlist(["com.apple.security.network.client": true], "App.entitlements", in: root)
            let strings = try write("\"hello\" = \"Bonjour\";", "fr.lproj/Localizable.strings", in: root)
            _ = try write("folder resource", "Documentation/Intro.txt", in: root)
            let folder = root.appendingPathComponent("Documentation", isDirectory: true)
            let app = root.appendingPathComponent("Sample App.app")
            let builder = BundleBuilder(
                sdk: "macosx", minimumOS: "14.0", product: "Sample App",
                settings: [
                    "SRCROOT": root.path, "INFOPLIST_FILE": "Source.plist", "COMPANY": "Example",
                    "CURRENT_PROJECT_VERSION": "42", "MARKETING_VERSION": "2.0", "EXECUTABLE_NAME": "Sample",
                    "CODE_SIGN_ENTITLEMENTS": "App.entitlements", "ENABLE_APP_SANDBOX": "YES",
                    "INFOPLIST_KEY_LSApplicationCategoryType": "public.app-category.utilities",
                ],
                resources: [plist, strings, folder], app: app,
                work: root.appendingPathComponent("work"), run: runTool
            )
            try builder.prepareResources()
            let generated = try builder.prepareSymbols()
            XCTAssertTrue(generated.isEmpty)
            try builder.finish(executable: URL(fileURLWithPath: "/usr/bin/true"))

            let contents = app.appendingPathComponent("Contents")
            let resources = contents.appendingPathComponent("Resources")
            XCTAssertEqual(builder.infoPlistURL.path, contents.appendingPathComponent("Info.plist").path)
            XCTAssertEqual(builder.executableURL.path, contents.appendingPathComponent("MacOS/Sample").path)
            XCTAssertEqual(builder.resourceRoot.path, resources.path)
            let info = try readPlist(contents.appendingPathComponent("Info.plist"))
            XCTAssertEqual(info["CFBundleIdentifier"] as? String, "com.example.Sample-App")
            XCTAssertEqual(info["CFBundleExecutable"] as? String, "Sample")
            XCTAssertEqual(info["CFBundleShortVersionString"] as? String, "2.0")
            XCTAssertEqual(info["LSMinimumSystemVersion"] as? String, "14.0")
            XCTAssertEqual(info["CFBundleSupportedPlatforms"] as? [String], ["MacOSX"])
            XCTAssertEqual(info["NSHumanReadableCopyright"] as? String, "Example")
            XCTAssertEqual(info["LSApplicationCategoryType"] as? String, "public.app-category.utilities")
            XCTAssertEqual(info["Nested"] as? [String: [String]], ["Value": ["Sample", "42"]])
            XCTAssertEqual(
                try String(
                    contentsOf: resources.appendingPathComponent("fr.lproj/Localizable.strings"), encoding: .utf8),
                "\"hello\" = \"Bonjour\";")
            XCTAssertEqual(
                try String(contentsOf: resources.appendingPathComponent("Documentation/Intro.txt"), encoding: .utf8),
                "folder resource")
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: resources.appendingPathComponent("Source.plist").path))
            XCTAssertEqual(try Data(contentsOf: contents.appendingPathComponent("PkgInfo")), Data("APPL????".utf8))
            try runTool("/usr/bin/codesign", ["--verify", "--strict", app.path])
            let signedEntitlements = try toolOutput(
                "/usr/bin/codesign", ["--display", "--entitlements", "-", app.path])
            XCTAssertTrue(signedEntitlements.contains("com.apple.security.network.client"))
            XCTAssertTrue(signedEntitlements.contains("com.apple.security.app-sandbox"))
            try runTool(contents.appendingPathComponent("MacOS/Sample").path, [])
        }
    }

    func testAssetCatalogCompilesMergesPartialPlistAndReusesGeneratedSource() throws {
        try withFixture { root in
            _ = try write(
                """
                {"info":{"author":"xcode","version":1}}
                """, "Assets.xcassets/Contents.json", in: root)
            _ = try write(
                """
                {"colors":[{"color":{"color-space":"srgb","components":{
                  "alpha":"1.000","blue":"0.000","green":"0.500","red":"1.000"
                }},"idiom":"universal"}],"info":{"author":"xcode","version":1}}
                """, "Assets.xcassets/AccentColor.colorset/Contents.json", in: root)
            let catalog = root.appendingPathComponent("Assets.xcassets")
            let work = root.appendingPathComponent("work")

            func builder(for name: String) -> BundleBuilder {
                BundleBuilder(
                    sdk: "macosx", minimumOS: "14.0", product: "Assets",
                    settings: [
                        "SRCROOT": root.path, "PRODUCT_BUNDLE_IDENTIFIER": "com.example.assets",
                        "ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME": "AccentColor", "CODE_SIGNING_ALLOWED": "NO",
                    ],
                    resources: [catalog], app: root.appendingPathComponent(name), work: work, run: runTool
                )
            }

            let first = builder(for: "First.app")
            let generated = try XCTUnwrap(first.prepareSymbols().first)
            let source = try String(contentsOf: generated, encoding: .utf8)
            XCTAssertTrue(source.contains("ColorResource(name: \"AccentColor\""))
            let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
            try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: generated.path)

            let second = builder(for: "Second.app")
            try second.prepareResources()
            XCTAssertEqual(try second.prepareSymbols(), [generated])
            let attributes = try FileManager.default.attributesOfItem(atPath: generated.path)
            XCTAssertEqual(attributes[.modificationDate] as? Date, timestamp)
            try second.finish(executable: URL(fileURLWithPath: "/usr/bin/true"))
            let info = try readPlist(second.app.appendingPathComponent("Contents/Info.plist"))
            XCTAssertEqual(info["NSAccentColorName"] as? String, "AccentColor")
            let data = try Data(contentsOf: second.app.appendingPathComponent("Contents/Resources/Assets.car"))
            XCTAssertFalse(data.isEmpty)
        }
    }

    func testSimulatorCompilesLocalizedInterfaceAndStringsCatalog() throws {
        try withFixture { root in
            let board = try write(
                """
                <?xml version="1.0" encoding="UTF-8"?>
                <document type="com.apple.InterfaceBuilder3.CocoaTouch.Storyboard.XIB"
                          version="3.0" toolsVersion="23094" targetRuntime="iOS.CocoaTouch"
                          initialViewController="main-controller">
                    <scenes>
                        <scene sceneID="main-scene">
                            <objects>
                                <viewController id="main-controller" sceneMemberID="viewController">
                                    <view key="view" id="main-view">
                                        <rect key="frame" x="0" y="0" width="390" height="844"/>
                                    </view>
                                </viewController>
                                <placeholder placeholderIdentifier="IBFirstResponder"
                                             id="responder" sceneMemberID="firstResponder"/>
                            </objects>
                        </scene>
                    </scenes>
                </document>
                """, "Base.lproj/Launch.storyboard", in: root)
            let nib = try write(
                """
                <?xml version="1.0" encoding="UTF-8"?>
                <document type="com.apple.InterfaceBuilder3.CocoaTouch.XIB"
                          version="3.0" toolsVersion="23094" targetRuntime="iOS.CocoaTouch">
                    <objects>
                        <view id="main-view">
                            <rect key="frame" x="0" y="0" width="390" height="844"/>
                        </view>
                    </objects>
                </document>
                """, "Accessory.xib", in: root)
            let strings = try write(
                """
                {"sourceLanguage":"en","version":"1.0","strings":{
                  "Hello":{"localizations":{"fr":{"stringUnit":{"state":"translated","value":"Bonjour"}}}}
                }}
                """, "Localizable.xcstrings", in: root)
            let app = root.appendingPathComponent("Simulator.app")
            let builder = BundleBuilder(
                sdk: "iphonesimulator", minimumOS: "17.0", product: "Simulator",
                settings: [
                    "SRCROOT": root.path, "PRODUCT_BUNDLE_IDENTIFIER": "com.example.simulator",
                    "TARGETED_DEVICE_FAMILY": "1,2", "INFOPLIST_KEY_UIMainStoryboardFile": "Launch",
                    "INFOPLIST_KEY_UISupportedInterfaceOrientations_iPhone": "UIInterfaceOrientationPortrait",
                    "INFOPLIST_KEY_UIApplicationSupportsIndirectInputEvents": "YES", "CODE_SIGNING_ALLOWED": "NO",
                    "INFOPLIST_KEY_UIFileSharingEnabled": "YES",
                    "STRING_CATALOG_GENERATE_SYMBOLS": "YES",
                ],
                resources: [board, nib, strings], app: app,
                work: root.appendingPathComponent("work"), run: runTool
            )
            try builder.prepareResources()
            let generated = try XCTUnwrap(builder.prepareSymbols().first)
            XCTAssertEqual(generated.lastPathComponent, "GeneratedStringSymbols_Localizable.swift")
            XCTAssertTrue(try Data(contentsOf: generated).isEmpty)
            try builder.finish(executable: URL(fileURLWithPath: "/usr/bin/true"))
            let info = try readPlist(app.appendingPathComponent("Info.plist"))
            XCTAssertEqual(info["CFBundleSupportedPlatforms"] as? [String], ["iPhoneSimulator"])
            XCTAssertEqual(info["MinimumOSVersion"] as? String, "17.0")
            XCTAssertEqual(info["UIDeviceFamily"] as? [Int], [1, 2])
            XCTAssertEqual(info["UIApplicationSupportsIndirectInputEvents"] as? Bool, true)
            XCTAssertNil(info["UIFileSharingEnabled"])
            XCTAssertEqual(info["UIMainStoryboardFile"] as? String, "Launch")
            XCTAssertEqual(
                info["UISupportedInterfaceOrientations~iphone"] as? [String], ["UIInterfaceOrientationPortrait"])
            let storyboard = try readPlist(app.appendingPathComponent("Base.lproj/Launch.storyboardc/Info.plist"))
            XCTAssertFalse(storyboard.isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(atPath: app.appendingPathComponent("Accessory.nib").path))
            let translated = try readPlist(app.appendingPathComponent("fr.lproj/Localizable.strings"))
            XCTAssertEqual(translated["Hello"] as? String, "Bonjour")
        }
    }

    @MainActor func testIntentDefinitionEditAndRestoreRebuildsSwiftAndLocalizedResource() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "XBB Intents " + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try write(
            """
            { rootObject = project; objects = {
                project = { isa = PBXProject; attributes = { CLASSPREFIX = XB; }; mainGroup = root; targets = (app); buildConfigurationList = list; };
                root = { isa = PBXGroup; children = (main, model); };
                app = { isa = PBXNativeTarget; name = Routes; productType = "com.apple.product-type.application"; buildConfigurationList = list; buildPhases = (sources); };
                list = { isa = XCConfigurationList; buildConfigurations = (debug); };
                debug = { isa = XCBuildConfiguration; name = Debug; buildSettings = { PRODUCT_BUNDLE_IDENTIFIER = org.example.Routes; IPHONEOS_DEPLOYMENT_TARGET = 17.0; SWIFT_VERSION = 5.0; }; };
                sources = { isa = PBXSourcesBuildPhase; files = (entry, definition); };
                entry = { isa = PBXBuildFile; fileRef = main; };
                main = { isa = PBXFileReference; path = main.swift; };
                definition = { isa = PBXBuildFile; fileRef = model; };
                model = { isa = PBXVariantGroup; name = Routes.intentdefinition; children = (base, german); };
                base = { isa = PBXFileReference; path = Base.lproj/Routes.intentdefinition; };
                german = { isa = PBXFileReference; path = de.lproj/Routes.strings; };
            }; }
            """, "Routes.xcodeproj/project.pbxproj", in: root
        ).deletingLastPathComponent()
        let options = try Options(["build", "--project", project.path, "--sdk", "iphonesimulator", "--no-profile"])
        _ = try write("print(\"Routes\")", "main.swift", in: root)
        let strings = try write("\"title\" = \"Richtung\";", "de.lproj/Routes.strings", in: root)
        let base = root.appending(path: "Base.lproj")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        // The ObjC enum's case names need not survive linking. Its generated class name does.
        let east = "EastBoundarySignal"
        let west = "WestBoundarySignal"
        for direction in [east, west, east] {
            _ = try writePlist(
                [
                    "INIntentDefinitionModelVersion": "1.2", "INIntentDefinitionNamespace": "Example",
                    "INEnums": [
                        [
                            "INEnumName": direction, "INEnumType": "Regular", "INEnumGeneratesHeader": true,
                            "INEnumDisplayName": "Direction", "INEnumDisplayNameID": "title",
                            "INEnumValues": [
                                ["INEnumValueName": "unknown", "INEnumValueDisplayName": "Unknown"],
                                [
                                    "INEnumValueName": "selected", "INEnumValueDisplayName": "Selected",
                                    "INEnumValueIndex": 1,
                                ],
                            ],
                        ]
                    ],
                ], "Routes.intentdefinition", in: base)
            let app = try await build(options)
            for file in ["Routes", "Base.lproj/Routes.intentdefinition"] {
                let data = try Data(contentsOf: app.appending(path: file))
                XCTAssertNotNil(data.range(of: Data(direction.utf8)), file)
                XCTAssertNil(data.range(of: Data((direction == east ? west : east).utf8)), file)
            }
            XCTAssertEqual(
                try Data(contentsOf: app.appending(path: "de.lproj/Routes.strings")), try Data(contentsOf: strings))
        }
    }

    func testResourceOnlyIntentDefinitionIsCopiedWithoutCodeGeneration() throws {
        try withFixture { root in
            let definition = try write("opaque resource", "Copy.intentdefinition", in: root)
            let app = root.appending(path: "Copy.app")
            let builder = BundleBuilder(
                sdk: "iphonesimulator", minimumOS: "17.0", product: "Copy", settings: [:],
                resources: [definition], app: app, work: root.appending(path: "work"),
                run: { command, _ in XCTFail("Unexpected tool \(command)") })
            XCTAssertTrue(try builder.prepareSymbols().isEmpty)
            try builder.prepareResources()
            XCTAssertEqual(
                try Data(contentsOf: app.appending(path: "Copy.intentdefinition")), try Data(contentsOf: definition))
        }
    }

    func testDetectsResourceCollisions() throws {
        try withFixture { root in
            let first = try write("1", "One/document.txt", in: root)
            let second = try write("2", "Two/document.txt", in: root)
            let builder = BundleBuilder(
                sdk: "macosx", minimumOS: "14.0", product: "Collision",
                settings: ["SRCROOT": root.path], resources: [first, second],
                app: root.appendingPathComponent("Collision.app"), work: root.appendingPathComponent("work"),
                run: runTool
            )
            XCTAssertThrowsError(try builder.prepareResources())
        }
    }

    func testWatchSimulatorBuildsAssetsAndStringSymbolsForWatchApp() throws {
        try withFixture { root in
            let assets = root.appendingPathComponent("Assets.xcassets")
            _ = try write(
                #"{"info":{"author":"xcode","version":1}}"#, "Assets.xcassets/Contents.json", in: root)
            _ = try write(
                """
                {"colors":[{"color":{"color-space":"srgb","components":{
                  "alpha":"1.000","blue":"0.000","green":"0.500","red":"1.000"
                }},"idiom":"universal"}],"info":{"author":"xcode","version":1}}
                """, "Assets.xcassets/AccentColor.colorset/Contents.json", in: root)
            let strings = try write(
                """
                {"sourceLanguage":"en","version":"1.0","strings":{
                  "Workout Ready":{"extractionState":"manual","localizations":{
                    "fr":{"stringUnit":{"state":"translated","value":"On y va"}}
                  }}
                }}
                """, "Localizable.xcstrings", in: root)
            let app = root.appendingPathComponent("Watch App.app")
            let builder = BundleBuilder(
                sdk: "watchsimulator", minimumOS: "26.0", product: "Watch App",
                settings: [
                    "PRODUCT_BUNDLE_IDENTIFIER": "com.example.watch", "TARGETED_DEVICE_FAMILY": "4",
                    "ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME": "AccentColor",
                    "STRING_CATALOG_GENERATE_SYMBOLS": "YES",
                    "INFOPLIST_KEY_WKCompanionAppBundleIdentifier": "com.example",
                ],
                resources: [assets, strings], app: app, work: root.appendingPathComponent("work"), run: runTool)
            let generated = try builder.prepareSymbols()
            let symbols = try XCTUnwrap(
                generated.first { $0.lastPathComponent == "GeneratedStringSymbols_Localizable.swift" })
            XCTAssertTrue(try String(contentsOf: symbols, encoding: .utf8).contains("static var workoutReady"))
            try builder.prepareResources()
            try builder.finish(executable: URL(fileURLWithPath: "/usr/bin/true"))

            let info = try readPlist(app.appendingPathComponent("Info.plist"))
            XCTAssertEqual(info["CFBundleSupportedPlatforms"] as? [String], ["WatchSimulator"])
            XCTAssertEqual(info["MinimumOSVersion"] as? String, "26.0")
            XCTAssertEqual(info["UIDeviceFamily"] as? [Int], [4])
            XCTAssertEqual(info["CFBundlePackageType"] as? String, "APPL")
            XCTAssertEqual(info["WKApplication"] as? Bool, true)
            XCTAssertEqual(info["WKCompanionAppBundleIdentifier"] as? String, "com.example")
            let translated = try readPlist(app.appendingPathComponent("fr.lproj/Localizable.strings"))
            XCTAssertEqual(translated["Workout Ready"] as? String, "On y va")
            XCTAssertFalse(try Data(contentsOf: app.appendingPathComponent("Assets.car")).isEmpty)
            try runTool("/usr/bin/codesign", ["--verify", "--strict", app.path])
        }
    }

    func testSimulatorExpandsTeamAndBundleInBothInfoAndEntitlements() throws {
        try withFixture { root in
            let group = "$(AppIdentifierPrefix)org.example.shared"
            let values: [String: Any] = [
                "keychain-access-groups": [group],
                "com.apple.developer.ubiquity-kvstore-identifier": "$(TeamIdentifierPrefix)$(CFBundleIdentifier)",
            ]
            _ = try writePlist(["AccessGroup": group], "Source.plist", in: root)
            let app = root.appending(path: "Client.app")
            let builder = BundleBuilder(
                sdk: "iphonesimulator", minimumOS: "17.0", product: "Client",
                settings: [
                    "SRCROOT": root.path, "INFOPLIST_FILE": "Source.plist", "DEVELOPMENT_TEAM": "TEAM123456",
                    "PRODUCT_BUNDLE_IDENTIFIER": "org.example.Client",
                ],
                resources: [], app: app, work: root.appending(path: "work"), run: runTool)
            try builder.prepareResources()
            try builder.finish(executable: URL(fileURLWithPath: "/usr/bin/true"))
            let info = try readPlist(app.appending(path: "Info.plist"))
            let access = try XCTUnwrap(info["AccessGroup"] as? String)
            XCTAssertEqual(access, "TEAM123456.org.example.shared")
            let entitlements = values.mapValues(builder.expandPlistValue)
            XCTAssertEqual(entitlements["keychain-access-groups"] as? [String], [access])
            XCTAssertEqual(
                entitlements["com.apple.developer.ubiquity-kvstore-identifier"] as? String,
                "TEAM123456.org.example.Client")
        }
    }

    func testRejectsMismatchedAppAndExtensionPackageTypesBeforeSigning() throws {
        try withFixture { root in
            for (suffix, invalid) in [("app", ""), ("appex", "APPL")] {
                let plist = try writePlist(["CFBundlePackageType": invalid], "\(suffix).plist", in: root)
                let builder = BundleBuilder(
                    sdk: "iphonesimulator", minimumOS: "17.0", product: "Client",
                    settings: [
                        "SRCROOT": root.path, "INFOPLIST_FILE": plist.lastPathComponent,
                        "PRODUCT_BUNDLE_IDENTIFIER": "org.example.Client",
                    ], resources: [], app: root.appending(path: "Client.\(suffix)"),
                    work: root.appending(path: "work-\(suffix)"), run: { tool, _ in XCTFail("Unexpected tool \(tool)") }
                )
                try builder.prepareResources()
                XCTAssertThrowsError(try builder.finish(executable: URL(fileURLWithPath: "/usr/bin/true"))) {
                    XCTAssertTrue(String(describing: $0).contains("Expected CFBundlePackageType"))
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: builder.infoPlistURL.path))
            }
        }
    }

    func testSimulatorPackagesAndSignsExtensions() throws {
        try withFixture { root in
            let plist = try writePlist(
                ["NSExtension": ["NSExtensionPointIdentifier": "com.apple.widgetkit-extension"]],
                "Source.plist", in: root)
            let entitlements = try writePlist(
                ["com.apple.security.application-groups": ["group.com.example.widget"]], "Widget.entitlements",
                in: root)
            for (sdk, families, platform) in [
                ("iphonesimulator", [1, 2], "iPhoneSimulator"), ("watchsimulator", [4], "WatchSimulator"),
            ] {
                let folder = root.appendingPathComponent(sdk)
                let appex = folder.appendingPathComponent("Widget.appex")
                let builder = BundleBuilder(
                    sdk: sdk, minimumOS: "26.0", product: "Widget",
                    settings: [
                        "SRCROOT": root.path, "INFOPLIST_FILE": plist.lastPathComponent,
                        "PRODUCT_BUNDLE_IDENTIFIER": "com.example.widget", "WRAPPER_EXTENSION": "appex",
                        "CODE_SIGN_ENTITLEMENTS": entitlements.lastPathComponent,
                        "XBB_SIMULATED_ENTITLEMENTS": "YES",
                    ],
                    resources: [plist], app: appex, work: folder.appendingPathComponent("work"), run: runTool)
                try builder.prepareResources()
                try builder.finish(executable: URL(fileURLWithPath: "/usr/bin/true")) {
                    _ = try self.write("Metadata", "Metadata.appintents", in: appex)
                }

                let info = try readPlist(appex.appendingPathComponent("Info.plist"))
                XCTAssertEqual(info["CFBundlePackageType"] as? String, "XPC!")
                XCTAssertEqual(info["CFBundleSupportedPlatforms"] as? [String], [platform])
                XCTAssertEqual(info["UIDeviceFamily"] as? [Int], families)
                XCTAssertEqual(
                    info["NSExtension"] as? [String: String],
                    ["NSExtensionPointIdentifier": "com.apple.widgetkit-extension"])
                XCTAssertNil(info["LSRequiresIPhoneOS"])
                XCTAssertNil(info["WKApplication"])
                XCTAssertFalse(FileManager.default.fileExists(atPath: appex.appendingPathComponent("PkgInfo").path))
                try runTool("/usr/bin/codesign", ["--verify", "--strict", appex.path])
                let signedEntitlements = try toolOutput(
                    "/usr/bin/codesign", ["--display", "--entitlements", "-", appex.path])
                XCTAssertFalse(signedEntitlements.contains("com.apple.security.application-groups"))
            }
        }
    }

    private func withFixture(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("XBB Bundle " + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func write(_ text: String, _ path: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func writePlist(_ plist: [String: Any], _ path: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(path)
        let bytes = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try bytes.write(to: url)
        return url
    }

    private func readPlist(_ url: URL) throws -> [String: Any] {
        let bytes = try Data(contentsOf: url)
        let plist = try PropertyListSerialization.propertyList(from: bytes, format: nil)
        return try XCTUnwrap(plist as? [String: Any])
    }

    private func runTool(_ command: String, _ arguments: [String]) throws {
        _ = try toolOutput(command, arguments)
    }
}

extension XCTestCase {
    func toolOutput(_ command: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        if process.terminationStatus != 0 {
            throw NSError(
                domain: command, code: Int(process.terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey: output
                ])
        }
        return output
    }
}
