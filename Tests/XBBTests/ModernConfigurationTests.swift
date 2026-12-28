import Foundation
import XCTest

@testable import XBB

final class ModernConfigurationTests: XCTestCase {
    private typealias Object = [String: Any]

    private func fixture(
        _ configurations: Any, settings: Object = [:], target: Object = [:], files: [Object] = [],
        contents: [String: String] = [:], extraTargets: [Object] = []
    ) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let project = root.appending(path: "App.xcodeproj")
        try mkdir(project)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        var app: Object = ["name": "App", "product-type": "application"]
        app.merge(target) { _, new in new }
        let document: Object = [
            "configurations": configurations, "files": files, "build-settings": settings,
            "targets": [app] + extraTargets,
        ]
        try JSONSerialization.data(withJSONObject: document).write(to: project.appending(path: "project.xcproj"))
        for (path, text) in contents {
            let url = root.appending(path: path)
            try mkdir(url.deletingLastPathComponent())
            try Data(text.utf8).write(to: url)
        }
        return project
    }

    private func settings(_ project: URL, _ name: String = "Debug", sdk: String = "iphonesimulator") throws
        -> [String: String]
    {
        let targets = try ModernProject.load(project, target: "App", configuration: name, sdk: sdk)
        return try XCTUnwrap(targets.last).settings
    }

    func testReaderSharedFileAndInlineOverrides() throws {
        let shared = "Configs/Shared.xcconfig"
        let project = try fixture(
            [["name": "Debug", "file": shared], ["name": "Release", "file": shared]],
            settings: [
                "SWIFT_OPTIMIZATION_LEVEL[config=Debug]": "-Onone",
                "SWIFT_OPTIMIZATION_LEVEL[config=Release]": "-O",
            ],
            target: [
                "build-settings": [
                    "SDKROOT": "iphoneos", "INFOPLIST_FILE[config=Debug]": "Apps/iOS/DebugInfo.plist",
                    "INFOPLIST_FILE[config=Release]": "Apps/iOS/Info.plist",
                    "EXCLUDED_SOURCE_FILE_NAMES[config=Release]": ["RemoteDebugFeedback", "RemoteDebugFeedback.o"],
                ]
            ],
            contents: [
                shared: """
                BUNDLE_ID_PREFIX = dev.example
                PRODUCT_BUNDLE_IDENTIFIER = $(BUNDLE_ID_PREFIX).Reader
                PRODUCT_NAME = Reader
                CODE_SIGN_IDENTITY = Apple Development
                CODE_SIGN_IDENTITY[sdk=iphonesimulator*] = -
                SWIFT_OPTIMIZATION_LEVEL = -Osize
                """
            ])
        let debug = try settings(project)
        XCTAssertEqual(debug["PRODUCT_BUNDLE_IDENTIFIER"], "dev.example.Reader")
        XCTAssertEqual(debug["FULL_PRODUCT_NAME"], "Reader.app")
        XCTAssertEqual(debug["SDKROOT"], "iphonesimulator")
        XCTAssertEqual(debug["CODE_SIGN_IDENTITY"], "-")
        XCTAssertEqual(debug["SWIFT_OPTIMIZATION_LEVEL"], "-Onone")
        XCTAssertEqual(debug["INFOPLIST_FILE"], "Apps/iOS/DebugInfo.plist")
        XCTAssertNil(debug["EXCLUDED_SOURCE_FILE_NAMES"])
        let release = try settings(project, "Release", sdk: "iphoneos")
        XCTAssertEqual(release["CODE_SIGN_IDENTITY"], "Apple Development")
        XCTAssertEqual(release["SWIFT_OPTIMIZATION_LEVEL"], "-O")
        XCTAssertEqual(release["INFOPLIST_FILE"], "Apps/iOS/Info.plist")
        XCTAssertEqual(release["EXCLUDED_SOURCE_FILE_NAMES"], "RemoteDebugFeedback RemoteDebugFeedback.o")
    }

    func testNamedGroupResolvesOptionalIncludeBesidePhysicalFile() throws {
        let project = try fixture(
            [["name": "Debug", "file": "Remote/Base.xcconfig"]],
            settings: [
                "SWIFT_OPTIMIZATION_LEVEL[config=Debug]": "-Onone",
                "SWIFT_OPTIMIZATION_LEVEL[config=Debug][sdk=iphoneos*]": "-O",
            ],
            target: ["build-settings": ["PRODUCT_BUNDLE_IDENTIFIER": "$(IOS_BUNDLE_IDENTIFIER)"]],
            files: [
                ["kind": "group", "name": "Remote", "path": ".", "children": [["path": "Base.xcconfig"]]]
            ],
            contents: [
                "Base.xcconfig": """
                BUNDLE_ID_PREFIX = org.example
                IOS_BUNDLE_IDENTIFIER = $(BUNDLE_ID_PREFIX).ios
                #include? "Config.xcconfig"
                """
            ])
        let defaults = try settings(project)
        XCTAssertEqual(defaults["PRODUCT_BUNDLE_IDENTIFIER"], "org.example.ios")
        XCTAssertEqual(defaults["SWIFT_OPTIMIZATION_LEVEL"], "-Onone")
        try Data("BUNDLE_ID_PREFIX = dev.local".utf8).write(
            to: project.deletingLastPathComponent().appending(path: "Config.xcconfig"))
        let local = try settings(project, sdk: "iphoneos")
        XCTAssertEqual(local["PRODUCT_BUNDLE_IDENTIFIER"], "dev.local.ios")
        XCTAssertEqual(local["SWIFT_OPTIMIZATION_LEVEL"], "-O")
    }

    func testProjectAndSpecializedTargetPrecedenceWithInheritedValues() throws {
        let project = try fixture(
            [["name": "Debug", "file": "Config/Debug.xcconfig"], ["name": "Release", "file": "Release.xcconfig"]],
            settings: ["FLAGS": "$(inherited) project", "FLAGS[config=Debug]": ["$(inherited)", "debug"]],
            target: [
                "specialized-configurations": [["name": "Debug", "file": "Target.xcconfig"]],
                "build-settings": ["FLAGS": "${inherited} target", "FLAGS[config=Debug]": "$(inherited) last"],
            ],
            contents: [
                "Config/Debug.xcconfig": """
                #include "../Shared.xcconfig"
                FLAGS[config=Release] = wrong
                FLAGS[config=Debug][sdk=iphonesimulator*] = $(inherited) sim
                FLAGS = $(inherited) file
                """,
                "Shared.xcconfig": "FLAGS = shared",
                "Target.xcconfig": "FLAGS = $(inherited) specialized",
                "Release.xcconfig": "FLAGS = release",
            ])
        XCTAssertEqual(try settings(project)["FLAGS"], "shared sim file project debug specialized target last")
        XCTAssertEqual(try settings(project, "Release")["FLAGS"], "release project target")
    }

    func testConfigurationGlobsAndSDKSelectorsRetainOverridesOrReportAnError() throws {
        let project = try fixture(
            [["name": "Debug", "file": "Base.xcconfig"], "Release"],
            settings: [
                "FLAGS[config=Deb*][sdk=iphonesimulator*]": "$(inherited) inline",
                "FLAGS[config=Releas?]": "production",
            ],
            contents: ["Base.xcconfig": "FLAGS[sdk=iphonesimulator*][config=D*] = base"])
        XCTAssertEqual(try settings(project)["FLAGS"], "base inline")
        XCTAssertEqual(try settings(project, "Release")["FLAGS"], "production")
        for values in [
            ["FLAGS[config=Debug,sdk=macosx*]": "invalid"],
            ["FLAGS[sdk=iphonesimulator*,config=Debug]": "invalid"],
            ["FLAGS[sdk=iphonesimulator*,arch=arm64]": "invalid"],
            ["FLAGS[config=Debug][config=Debug]": "invalid"],
            ["FLAGS[config=Deb*]": "one", "FLAGS[config=Debug]": "two"],
        ] {
            let invalid = try fixture(["Debug"], settings: values)
            XCTAssertThrowsError(try settings(invalid))
        }
    }

    func testStringConfigurationsAndEmbeddedWatchReapplySettingsForDestination() throws {
        let project = try fixture(
            ["Debug", "Release"], settings: ["SDKROOT": "iphoneos"],
            target: [
                "dependencies": ["Watch"],
                "build-phases": [
                    [
                        "kind": "copy", "name": "Embed Watch Content", "bundle-base-path": "build-products-directory",
                        "relative-path": "$(CONTENTS_FOLDER_PATH)/Watch",
                    ]
                ],
            ],
            files: [
                ["path": "<PRODUCTS>/Watch.app", "target-membership": ["App/copy/Embed Watch Content"]],
                ["path": "<PRODUCTS>/Tile.appex", "target-membership": ["Watch/copy/Embed Extensions"]],
            ],
            contents: [
                "Watch.xcconfig": """
                SDKROOT = watchos
                FLAGS[sdk=iphonesimulator*] = phone
                FLAGS[sdk=watchsimulator*] = watch
                """
            ],
            extraTargets: [
                [
                    "name": "Watch", "product-type": "application", "product": "Products/Watch.app",
                    "specialized-configurations": [["name": "Debug", "file": "Watch.xcconfig"]],
                    "build-phases": [
                        ["kind": "copy", "name": "Embed Extensions", "bundle-base-path": "plugins-directory"]
                    ],
                ],
                [
                    "name": "Tile", "product-type": "app-extension", "product": "Products/Tile.appex",
                    "build-settings": ["SDKROOT": "auto", "SUPPORTED_PLATFORMS": "watchos watchsimulator"],
                ],
            ])
        let targets = try ModernProject.load(project, target: "App", configuration: "Debug", sdk: "iphonesimulator")
        XCTAssertEqual(targets.map { $0.settings["SDKROOT"] }, ["watchsimulator", "watchsimulator", "iphonesimulator"])
        XCTAssertEqual(targets[1].settings["FLAGS"], "watch")
        XCTAssertNil(targets.last?.settings["FLAGS"])
    }

    func testMalformedAndUnknownConfigurationsFailExplicitly() throws {
        let invalid: [(Any, String)] = [
            ([], "configurations"), ("Debug", "configurations"), (["Release"], "Debug"),
            (["Debug", "Debug"], "Duplicate"), ([["file": "A.xcconfig"]], "name"),
            ([["name": " "]], "name"), ([["name": "Debug"]], "file"),
            ([["name": "Debug", "file": 42]], "file"), ([["name": "Debug", "file": " "]], "file"),
            ([["name": "Debug", "file": "/A.xcconfig"]], "file"),
            ([["name": "Debug", "file": "A.xcconfig", "unknown": "field"]], "Unsupported"),
        ]
        for (list, detail) in invalid {
            let project = try fixture(list)
            XCTAssertThrowsError(try settings(project), "\(list)") { error in
                guard case ProjectError.configuration(let message, _, _) = error else {
                    return XCTFail("Unexpected error \(error)")
                }
                XCTAssertTrue(message.contains(detail), message)
            }
        }
        let project = try fixture(
            ["Debug"], target: ["specialized-configurations": [["name": "Other", "file": "Other.xcconfig"]]])
        XCTAssertThrowsError(try settings(project)) { XCTAssertTrue($0.localizedDescription.contains("Other")) }
    }

    func testOnlySelectedFilesAreReadAndRequiredIncludesReportLocations() throws {
        let project = try fixture(
            [["name": "Debug", "file": "Debug.xcconfig"], ["name": "Release", "file": "Missing.xcconfig"]],
            contents: ["Debug.xcconfig": "#include \"Required.xcconfig\""])
        XCTAssertThrowsError(try settings(project)) {
            XCTAssertTrue($0.localizedDescription.contains("Debug.xcconfig:1"))
            XCTAssertTrue($0.localizedDescription.contains("Required.xcconfig"))
        }
        XCTAssertThrowsError(try settings(project, "Release")) {
            XCTAssertTrue($0.localizedDescription.contains("Cannot read xcconfig"))
            XCTAssertTrue($0.localizedDescription.contains("Missing.xcconfig"))
        }
    }
}
