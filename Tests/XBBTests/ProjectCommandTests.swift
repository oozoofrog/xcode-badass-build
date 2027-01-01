import Foundation
import XCTest

@testable import XBB

final class ProjectCommandTests: XCTestCase {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "project \(UUID())")
        try mkdir(root)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    func testGeneratedAppUsesNativeFormatAndExistingSources() throws {
        let root = try fixture()
        let project = root.appending(path: "Sample.xcodeproj")
        try ProjectCommand.run(["init", project.path])
        let target = try XCTUnwrap(
            ModernProject.load(project, target: nil, configuration: "Debug", sdk: "macosx").first)
        XCTAssertEqual(target.settings["PRODUCT_BUNDLE_IDENTIFIER"], "com.example.Sample")
        XCTAssertEqual(target.sources.map(\.lastPathComponent), ["App.swift"])
        XCTAssertEqual(target.settings["SWIFT_OPTIMIZATION_LEVEL"], "-Onone")
        XCTAssertThrowsError(try ProjectCommand.run(["init", project.path]))
        try mkdir(root.appending(path: "Shared/Sources"))
        try Data("let greeting = 1".utf8).write(to: root.appending(path: "Shared/Sources/Greeting.swift"))
        let phone = root.appending(path: "Mobile.xcodeproj")
        try ProjectCommand.run([
            "init", phone.path, "--target", "Phone", "--sdk", "iphonesimulator", "--bundle-id", "org.example.Client",
            "--sources", "Shared/Sources/",
        ])
        let mobile = try XCTUnwrap(
            ModernProject.load(phone, target: "Phone", configuration: "Release", sdk: "iphonesimulator").first)
        XCTAssertEqual(mobile.settings["PRODUCT_BUNDLE_IDENTIFIER"], "org.example.Client")
        XCTAssertEqual(mobile.settings["PLATFORM_NAME"], "iphonesimulator")
        XCTAssertEqual(mobile.sources.map(\.lastPathComponent), ["Greeting.swift"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "Phone").path))
    }

    func testExportJSON5ApplyAndImportWithoutExecutingScripts() throws {
        let root = try fixture()
        let project = root.appending(path: "Plain.xcodeproj")
        let file = project.appending(path: "project.xcproj")
        try ProjectCommand.run(["init", project.path])
        let original = try String(contentsOf: file, encoding: .utf8)
        try ("// JSON5\n" + original).write(to: file, atomically: true, encoding: .utf8)
        let output = root.appending(path: "document.json")
        let export = ["export", project.path, "--to", output.path]
        try ProjectCommand.run(export)
        XCTAssertThrowsError(try ProjectCommand.run(export))
        _ = try JSONSerialization.jsonObject(with: Data(contentsOf: output))
        let edited = try String(contentsOf: output, encoding: .utf8)
            .replacingOccurrences(of: "com.example.Plain", with: "org.example.Renamed")
        try Data(edited.utf8).write(to: output)
        let other = root.appending(path: "Other.xcodeproj")
        try ProjectCommand.run(["init", other.path, "--from", output.path])
        try ProjectCommand.run(["apply", project.path, "--from", output.path])
        for url in [project, other] {
            let target = try XCTUnwrap(
                ModernProject.load(url, target: nil, configuration: "Debug", sdk: "macosx").first)
            XCTAssertEqual(target.settings["PRODUCT_BUNDLE_IDENTIFIER"], "org.example.Renamed")
        }
        let unchanged = try Data(contentsOf: file)
        for invalid in [
            "{", "{}", #"{"targets":[{"name":"A","dependencies":["missing"]}],"files":[]}"#,
            #"{"targets":[{"name":"A"},{"name":"A"}],"files":[]}"#,
        ] {
            try Data(invalid.utf8).write(to: output)
            XCTAssertThrowsError(try ProjectCommand.run(["apply", project.path, "--from", output.path]))
            XCTAssertEqual(try Data(contentsOf: file), unchanged)
        }
        XCTAssertFalse(
            try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".xbb-") })
    }

    func testLegacySymlinkAndInvalidPathsAreNeverOverwritten() throws {
        let root = try fixture()
        let fm = FileManager.default
        let link = root.appending(path: "Link")
        try fm.createSymbolicLink(at: link, withDestinationURL: root)
        let sample = root.appending(path: "Sample.xcodeproj")
        for path in ["Link", "../other", "missing", "..", "/tmp", ""] {
            XCTAssertThrowsError(try ProjectCommand.run(["init", sample.path, "--sources", path]))
            XCTAssertFalse(fm.fileExists(atPath: sample.path))
        }
        try mkdir(sample)
        let old = sample.appending(path: "project.pbxproj")
        try Data("original".utf8).write(to: old)
        XCTAssertThrowsError(try ProjectCommand.run(["init", sample.path]))
        XCTAssertThrowsError(try ProjectCommand.run(["apply", sample.path, "--from", old.path]))
        let file = sample.appending(path: "project.xcproj")
        try fm.createSymbolicLink(at: file, withDestinationURL: old)
        XCTAssertThrowsError(try ProjectCommand.run(["export", sample.path]))
        XCTAssertEqual(try String(contentsOf: old, encoding: .utf8), "original")
    }
}
