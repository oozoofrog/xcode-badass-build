import Foundation
import XCTest

@testable import XBB

final class ModernProjectTests: XCTestCase {
    func testResolvesNestedProductsAndSharedFileMembership() throws {
        let project = try makeProject()
        defer { try? FileManager.default.removeItem(at: project.deletingLastPathComponent()) }
        let targets = try ModernProject.load(project, target: nil, configuration: "Debug", sdk: "iphonesimulator")
        XCTAssertEqual(targets.map(\.name), ["Watch Widget", "Watch", "Phone"])
        XCTAssertEqual(
            targets.map { $0.settings["PLATFORM_NAME"] }, ["watchsimulator", "watchsimulator", "iphonesimulator"])
        XCTAssertEqual(targets.map(\.dependencies), [[], ["Watch Widget"], ["Watch"]])
        XCTAssertEqual(targets.map { $0.settings["PRODUCT_BUNDLE_PACKAGE_TYPE"] }, ["XPC!", "APPL", "APPL"])
        XCTAssertEqual(targets[0].sources.map(\.lastPathComponent), ["Included.swift"])
        XCTAssertEqual(targets[0].settings["WRAPPER_EXTENSION"], "appex")
        XCTAssertEqual(targets[0].settings["PRODUCT_MODULE_NAME"], "Watch_Widget")
        XCTAssertEqual(targets[1].sources.map(\.lastPathComponent), ["Included.swift", "Watch.swift"])
        XCTAssertEqual(targets[2].settings["PRODUCT_BUNDLE_IDENTIFIER"], "example.Phone.debug")
        XCTAssertEqual(
            targets[2].resources.map(\.lastPathComponent).sorted(), ["Assets.xcassets", "NOTICE.md", "sample.jpg"])
        let added = project.deletingLastPathComponent().appending(path: "Watch/New.swift")
        try Data().write(to: added)
        let release = try ModernProject.load(project, target: "Phone", configuration: "Release", sdk: "iphonesimulator")
        XCTAssertEqual(release[0].sources.map(\.lastPathComponent), ["Included.swift", "New.swift"])
        XCTAssertEqual(release[1].sources.map(\.lastPathComponent), ["Included.swift", "New.swift", "Watch.swift"])
        XCTAssertEqual(release.last?.resources.map(\.lastPathComponent).sorted(), ["Assets.xcassets", "NOTICE.md"])
    }

    func testSourcePlistUsesApplicationPackageTypeInInfoAndPkgInfo() throws {
        let project = try makeProject()
        let root = project.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let targets = try ModernProject.load(project, target: "Phone", configuration: "Debug", sdk: "iphonesimulator")
        var settings = try XCTUnwrap(targets.last?.settings)
        settings["INFOPLIST_FILE"] = "Source.plist"
        let source = ["CFBundlePackageType": "$(PRODUCT_BUNDLE_PACKAGE_TYPE)"]
        try PropertyListSerialization.data(fromPropertyList: source, format: .xml, options: 0)
            .write(to: root.appending(path: "Source.plist"))
        let app = root.appending(path: "Phone.app")
        let builder = BundleBuilder(
            sdk: "iphonesimulator", minimumOS: "17.0", product: "Phone", settings: settings, resources: [],
            app: app, work: root.appending(path: "work"), run: { tool, _ in XCTFail("Unexpected tool \(tool)") })
        try builder.prepareResources()
        try builder.finish(executable: URL(fileURLWithPath: "/usr/bin/true"), signProduct: false)
        let info =
            try PropertyListSerialization.propertyList(
                from: Data(contentsOf: builder.infoPlistURL), format: nil) as? [String: Any]
        XCTAssertEqual(info?["CFBundlePackageType"] as? String, "APPL")
        XCTAssertEqual(try Data(contentsOf: app.appending(path: "PkgInfo")), Data("APPL????".utf8))
    }

    func testRejectsUnrecognizedScriptEvenWithKnownName() throws {
        let project = try makeProject(
            extraPhase: #",{"kind":"script","name":"Pack Mate Clips","shell":"/bin/sh","script":"echo changed"}"#)
        defer { try? FileManager.default.removeItem(at: project.deletingLastPathComponent()) }
        XCTAssertThrowsError(
            try ModernProject.load(project, target: nil, configuration: "Debug", sdk: "iphonesimulator")
        ) {
            guard case ProjectError.unsupported = $0 else { return XCTFail("Unexpected error \($0)") }
        }
    }

    private func makeProject(extraPhase: String = "") throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let project = root.appending(path: "Phone.xcodeproj")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        for path in [
            "Watch/Watch.swift", "Watch/Included.swift", "Phone/Assets.xcassets/Contents.json",
            "Phone/Readme.docc/Article.md", "Phone/NOTICE.md", "Phone/sample.jpg",
        ] {
            let file = root.appending(path: path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        try """
        { "configurations": ["Debug", "Release",], "build-settings": {"SDKROOT":"iphoneos","SUFFIX[config=Debug]":".debug"},
          "files":[
            {"kind":"folder","path":"Watch","target-membership":["Watch","Watch Widget"],
             "membership-exceptions":[{"target":"Watch Widget","exclusions":["Watch.swift"]}]},
            {"kind":"folder","path":"Phone","target-membership":["Phone"]},
            {"path":"<PRODUCTS>/Watch.app","target-membership":[{"build-phase":"Phone/copy/Embed Watch Content"}]},
            {"path":"<PRODUCTS>/Watch Widget.appex","target-membership":[{"build-phase":"Watch/copy/Embed Foundation Extensions"}]},
          ],
          "targets":[
            {"name":"Phone","product":"Products/Phone.app","product-type":"application","dependencies":["Watch"],
             "build-settings":{"PRODUCT_BUNDLE_IDENTIFIER":"example.$(TARGET_NAME)$(SUFFIX)",
             "EXCLUDED_SOURCE_FILE_NAMES[config=Release]":"*.jpg"},
             "build-phases":["compile-sources","resources",{"kind":"copy","name":"Embed Watch Content",
             "bundle-base-path":"build-products-directory","relative-path":"$(CONTENTS_FOLDER_PATH)/Watch"}\(extraPhase)]},
            {"name":"Watch","product":"Products/Watch.app","product-type":"application","dependencies":["Watch Widget"],
             "build-settings":{"SDKROOT":"watchos"},"build-phases":["compile-sources","resources",
             {"kind":"copy","name":"Embed Foundation Extensions","bundle-base-path":"plugins-directory"}]},
            {"name":"Watch Widget","product":"Products/Watch Widget.appex","product-type":"app-extension",
             "build-settings":{"SDKROOT":"watchos"},"build-phases":["compile-sources","resources"]},
          ]}
        """.write(to: project.appending(path: "project.xcproj"), atomically: true, encoding: .utf8)
        return project
    }
}
