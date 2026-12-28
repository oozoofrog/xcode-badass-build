import Foundation
import XCTest

@testable import XBB

final class WorkspaceFilesTests: XCTestCase {
    func testNestedGroupsResolveAndDeduplicateReferences() throws {
        try fixture { workspace, root in
            let xml = """
                <?xml version="1.0" encoding="UTF-8"?>
                <Workspace version="1.0">
                  <Group location="group:Modules" name="Components">
                    <Group location="group:Nested">
                      <FileRef location="group:Core &amp; UI.xcodeproj"/>
                      <FileRef location="container:App.xcodeproj"/>
                      <FileRef location="absolute:\(root.path)/Lib.xcodeproj"/>
                    </Group>
                    <FileRef location="group:../App.xcodeproj"/>
                    <FileRef location="group:Sibling.xcodeproj"/>
                    <Group location="container:Tools">
                      <FileRef location="group:Generator.xcodeproj"/>
                    </Group>
                  </Group>
                  <Group name="Virtual" location="group:">
                    <FileRef location="group:Lib.xcodeproj"/>
                    <FileRef location="group:README.md"/>
                  </Group>
                </Workspace>
                """
            try write(xml, to: workspace)
            let expected = [
                "App.xcodeproj", "Lib.xcodeproj", "Modules/Nested/Core & UI.xcodeproj",
                "Modules/Sibling.xcodeproj", "Tools/Generator.xcodeproj",
            ]
            XCTAssertEqual(
                try WorkspaceFiles.projects(in: workspace).map(\.path),
                expected.map { root.appending(path: $0).path })
        }
    }

    func testEmbeddedWorkspaceSelfReference() throws {
        try fixture(name: "Example.xcodeproj/project.xcworkspace") { workspace, root in
            try write(#"<Workspace><FileRef location="self:"/></Workspace>"#, to: workspace)
            XCTAssertEqual(
                try WorkspaceFiles.projects(in: workspace).map(\.path),
                [root.appending(path: "Example.xcodeproj").path])
        }
    }

    func testOnlyPackageDirectoriesWithoutAnyProjectRouteToSwiftPM() throws {
        try fixture { workspace, root in
            let package = root.appending(path: "Components/Core")
            try mkdir(package)
            let xml =
                #"<Workspace><Group location="group:Components"><FileRef location="group:Core"/></Group></Workspace>"#
            try write(xml, to: workspace)
            XCTAssertThrowsError(try WorkspaceGraph(workspace)) {
                XCTAssertTrue(String(describing: $0).contains("Workspace has no Xcode projects"))
            }
            try Data("fatalError()".utf8).write(to: package.appending(path: "Package.swift"))
            XCTAssertThrowsError(try WorkspaceGraph(workspace)) {
                for word in ["SwiftPM", "swift build", "swift test"] {
                    XCTAssertTrue(String(describing: $0).contains(word))
                }
            }
            try write(
                xml.replacingOccurrences(
                    of: "</Workspace>",
                    with:
                        #"<FileRef location="group:App.xcodeproj"/></Workspace>"#), to: workspace)
            XCTAssertEqual(try WorkspaceFiles.projects(in: workspace).map(\.lastPathComponent), ["App.xcodeproj"])
        }
    }

    func testInvalidWorkspaceNeverReturnsPartialInventory() throws {
        try fixture { workspace, _ in
            XCTAssertThrowsError(try WorkspaceFiles.projects(in: workspace))
            for xml in [
                "<Project/>",
                "<Workspace><Group></Workspace>",
                #"<!DOCTYPE Workspace SYSTEM "file:///unavailable"><Workspace/>"#,
                #"<Workspace><FileRef location="group:App.xcodeproj"/><FileRef/></Workspace>"#,
                #"<Workspace><FileRef location="unknown:App.xcodeproj"/></Workspace>"#,
                #"<Workspace><FileRef location="absolute:App.xcodeproj"/></Workspace>"#,
                #"<Workspace><FileRef location="App.xcodeproj"/></Workspace>"#,
                #"<Workspace><Group location="custom:"><FileRef location="group:A.xcodeproj"/></Group></Workspace>"#,
            ] {
                try write(xml, to: workspace)
                XCTAssertThrowsError(try WorkspaceFiles.projects(in: workspace), xml)
            }
        }
    }

    private func write(_ xml: String, to workspace: URL) throws {
        try Data(xml.utf8).write(to: workspace.appending(path: "contents.xcworkspacedata"))
    }

    private func fixture(name: String = "Example.xcworkspace", run: (URL, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).standardizedFileURL
        let workspace = root.appending(path: name)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try run(workspace, root)
    }
}
