import Foundation
import XCTest

@testable import XBB

final class ProjectLinkTests: XCTestCase {
    private let fm = FileManager.default

    private func fixture() throws -> URL {
        let base =
            ProcessInfo.processInfo.environment["EYEBUILD_ROOT"].map { URL(fileURLWithPath: $0) }
            ?? fm.temporaryDirectory
        let temp = base.appending(path: "Linked inputs \(UUID())")
        let root = temp.appending(path: "Checkout")
        let project = root.appending(path: "App/Client.xcodeproj")
        try mkdir(project)
        addTeardownBlock { try FileManager.default.removeItem(at: temp) }
        try Runner(directory: root, verbose: false).run("/usr/bin/git", ["init", "-q"])
        try mkdir(root.appending(path: "Shared"))
        try mkdir(root.appending(path: "App/Colors.xcassets/Tint.colorset"))
        try """
        {"configurations":["Debug"],"build-settings":{
            "PRODUCT_BUNDLE_IDENTIFIER":"org.example.Client","MACOSX_DEPLOYMENT_TARGET":"14.0",
            "SDKROOT":"macosx","SWIFT_VERSION":"6"},
         "files":[{"path":"main.swift","target-membership":["Client/compile-sources"]},
                  {"path":"Colors.xcassets","target-membership":["Client/resources"]},
                  {"path":"<PRODUCTS>/Client.app"}],
         "targets":[{"name":"Client","product":"Products/Client.app","product-type":"application",
                     "build-phases":["compile-sources","frameworks","resources"]}]}
        """.write(to: project.appending(path: "project.xcproj"), atomically: true, encoding: .utf8)
        try Data(#"{"info":{"author":"xcode","version":1}}"#.utf8)
            .write(to: root.appending(path: "App/Colors.xcassets/Contents.json"))
        try Data("print(11)".utf8).write(to: root.appending(path: "Shared/Source.swift"))
        try Data(color("0.25").utf8).write(to: root.appending(path: "Shared/Color.json"))
        for (name, destination) in [
            ("App/main.swift", "../Shared/Alias.swift"),
            ("Shared/Alias.swift", "Source.swift"),
            ("App/Colors.xcassets/Tint.colorset/Contents.json", "../../../Shared/Color.json"),
        ] {
            try fm.createSymbolicLink(atPath: root.appending(path: name).path, withDestinationPath: destination)
        }
        return root
    }

    private func color(_ red: String) -> String {
        """
        {"info":{"author":"xcode","version":1},"colors":[{"idiom":"universal","color":{
        "color-space":"srgb","components":{"red":"\(red)","green":"0.0","blue":"0.0","alpha":"1.0"}}}]}
        """
    }

    private func arguments(_ root: URL) -> [String] {
        ["--project", root.appending(path: "App/Client.xcodeproj").path, "--target", "Client", "--sdk", "macosx"]
    }

    @MainActor func testLinkedInputsInvalidateOnEqualLengthEditsWithRestoredDates() async throws {
        let root = try fixture()
        let runner = Runner(directory: root, verbose: false)
        let plan = try WorkspacePreflight.inspect(Options(["inspect", "--preflight"] + arguments(root)))
        XCTAssertTrue(plan.ready, plan.review)
        let options = try Options(
            ["build", "--no-profile", "--build-dir", root.appending(path: "out").path] + arguments(root))
        func replace(_ name: String, with text: String) throws {
            let url = root.appending(path: "Shared/" + name)
            let time = try XCTUnwrap(fm.attributesOfItem(atPath: url.path)[.modificationDate])
            try Data(text.utf8).write(to: url)
            try fm.setAttributes([.modificationDate: time], ofItemAtPath: url.path)
        }
        var car = Data()
        for iteration in 0...3 {
            if iteration == 2 { try replace("Source.swift", with: "print(22)") }
            if iteration == 3 { try replace("Color.json", with: color("0.75")) }
            let app = try await build(options)
            try runner.run("/usr/bin/codesign", ["--verify", "--strict", app.path])
            XCTAssertEqual(
                try runner.execute(app.appending(path: "Contents/MacOS/Client").path, [], capture: true),
                iteration < 2 ? "11" : "22")
            let current = try Data(contentsOf: app.appending(path: "Contents/Resources/Assets.car"))
            if iteration == 0 { car = current }
            if iteration == 3 { XCTAssertNotEqual(car, current) } else { XCTAssertEqual(car, current) }
        }
    }

    func testOnlyDeclaredProjectInputsMayFollowLinksAndRetargetingChangesTheKey() throws {
        let root = try fixture()
        let source = root.appending(path: "App/main.swift")
        let alias = root.appending(path: "Shared/Alias.swift")
        let project = (root.appending(path: "App"), [source])
        XCTAssertThrowsError(try fingerprint([source]))
        XCTAssertThrowsError(try fingerprint([source], project: (root, [])))
        let initial = try fingerprint([source], project: project)
        try fm.copyItem(at: root.appending(path: "Shared/Source.swift"), to: root.appending(path: "Shared/Other.swift"))
        try fm.removeItem(at: alias)
        try fm.createSymbolicLink(atPath: alias.path, withDestinationPath: "Other.swift")
        XCTAssertNotEqual(try fingerprint([source], project: project), initial)
    }

    func testCheckoutAliasCanReferenceASiblingLinkButNotALinkedDirectory() throws {
        let root = try fixture()
        let alias = root.deletingLastPathComponent().appending(path: "Alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        let app = alias.appending(path: "App")
        let source = alias.appending(path: "Shared/Alias.swift")
        let link = try projectLink(source, top: source, root: app)
        XCTAssertEqual(link.file.path, root.resolvingSymlinksInPath().appending(path: "Shared/Source.swift").path)
        XCTAssertEqual(link.paths, ["Source.swift"])
        let document = app.appending(path: "Client.xcodeproj/project.xcproj")
        let contents = try String(contentsOf: document, encoding: .utf8)
        try Data(contents.replacingOccurrences(of: "main.swift", with: "../Shared/Alias.swift").utf8).write(
            to: document)
        let report = try WorkspacePreflight.inspect(Options(["inspect", "--preflight"] + arguments(alias)))
        XCTAssertTrue(report.ready, report.review)
        try fm.createSymbolicLink(atPath: root.appending(path: "Redirect").path, withDestinationPath: "Shared")
        let redirected = alias.appending(path: "Redirect/Alias.swift")
        XCTAssertThrowsError(try projectLink(redirected, top: redirected, root: app))
    }

    func testPreflightRejectsMissingAssetCatalog() throws {
        let root = try fixture()
        try fm.removeItem(at: root.appending(path: "App/Colors.xcassets"))
        let report = try WorkspacePreflight.inspect(Options(["inspect", "--preflight"] + arguments(root)))
        XCTAssertFalse(report.ready)
        XCTAssertEqual(report.checks.first?.stage, .resources, report.review)
        XCTAssertTrue(report.checks.first?.detail?.contains("Missing asset catalog") == true, report.review)
    }

    func testPreflightRejectsUnsupportedInputsAndLinkedParents() throws {
        let root = try fixture()
        let app = root.appending(path: "App")
        let file = app.appending(path: "Client.xcodeproj/project.xcproj")
        var model = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let entries = try XCTUnwrap(model["files"] as? [[String: Any]])
        try fm.createSymbolicLink(atPath: app.appending(path: "Redirect").path, withDestinationPath: "../Shared")
        let viaParent = app.appending(path: "Redirect/Alias.swift")
        XCTAssertThrowsError(try fingerprint([viaParent], project: (app, [viaParent])))
        for (name, phase, stage) in [
            ("Redirect/Alias.swift", "compile-sources", PlanContext.Stage.sources),
            ("Feature.m", "compile-sources", .sources), ("Sample.json", "resources", .resources),
        ] {
            if !name.contains("/") {
                try Data("{}".utf8).write(to: app.appending(path: "File." + (name as NSString).pathExtension))
                try fm.createSymbolicLink(
                    atPath: app.appending(path: name).path,
                    withDestinationPath: "File." + (name as NSString).pathExtension)
            }
            model["files"] = entries + [["path": name, "target-membership": ["Client/" + phase]]]
            try JSONSerialization.data(withJSONObject: model).write(to: file)
            let report = try WorkspacePreflight.inspect(Options(["inspect", "--preflight"] + arguments(root)))
            XCTAssertEqual(report.checks.first?.status, .unsupported, name + " " + report.review)
            XCTAssertEqual(report.checks.first?.stage, stage, name)
        }
    }

    func testPreflightRejectsBrokenAbsoluteCyclicDirectoryAndEscapingLinks() throws {
        let root = try fixture()
        let outside = root.deletingLastPathComponent().appending(path: "Outside.json")
        try Data("{}".utf8).write(to: outside)
        try fm.createSymbolicLink(atPath: root.appending(path: "Redirect").path, withDestinationPath: "Shared")
        let options = try Options(["inspect", "--preflight"] + arguments(root))
        let catalog = root.appending(path: "App/Colors.xcassets")
        let input = catalog.appending(path: "Tint.colorset/Contents.json")
        for path in [
            "Missing.json", root.appending(path: "Shared/Color.json").path, "Contents.json", "../../../Shared",
            "../../../../Outside.json", "../../../Redirect/Color.json", "../../../Redirect/../Shared/Color.json",
        ] {
            try fm.removeItem(at: input)
            try fm.createSymbolicLink(atPath: input.path, withDestinationPath: path)
            XCTAssertThrowsError(try fingerprint([catalog], project: (root, [catalog])), path)
            let report = try WorkspacePreflight.inspect(options)
            XCTAssertEqual(report.checks.first?.status, .unsupported, path + " " + report.review)
            XCTAssertEqual(report.checks.first?.stage, .resources, path)
        }
        let source = root.appending(path: "App/main.swift")
        try fm.removeItem(at: source)
        try fm.createSymbolicLink(atPath: source.path, withDestinationPath: "../Shared/Gone.swift")
        let report = try WorkspacePreflight.inspect(options)
        XCTAssertEqual(report.checks.first?.status, .unsupported, report.review)
        XCTAssertEqual(report.checks.first?.stage, .sources)
    }
}
