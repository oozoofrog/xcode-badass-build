import Foundation
import XCTest

@testable import XBB

final class TrialWorkspaceTests: XCTestCase {
    func testBodyEditsKeepTheSignatureAndAlternateMarkersInGitAndPlainCopies() throws {
        for usesGit in [false, true] {
            try withFixture { fixture in
                let root = fixture.appending(path: "Repo")
                let project = try makeProject(at: root)
                let source = root.appending(path: "Sources/Main.swift")
                let initial = try Data(contentsOf: source)
                if usesGit { try seedGit(root) }
                let workspace = try TrialWorkspace(
                    project: project, directory: fixture.appending(path: "Trial"), source: source,
                    requiresGit: usesGit, kind: .body)
                let copy = workspace.project.deletingLastPathComponent()
                let trial = copy.appending(path: "Sources/Main.swift")
                XCTAssertEqual(try Data(contentsOf: trial), initial)
                let probe = workspace.probe
                var revisions = [Data]()
                for edited in [false, true, false] {
                    try workspace.setEdited(edited)
                    let bytes = try Data(contentsOf: trial)
                    XCTAssertEqual(try probe.verify(bytes, edited: edited), edited)
                    XCTAssertThrowsError(try probe.verify(bytes, edited: !edited))
                    if usesGit { XCTAssertEqual(try git(["status", "--porcelain"], in: copy), "") }
                    revisions.append(bytes)
                }
                XCTAssertEqual(revisions.first, revisions.last)
                XCTAssertEqual(revisions[0].count, revisions[1].count)
                let text = String(decoding: revisions[0], as: UTF8.self)
                XCTAssertEqual(
                    Data(text.replacingOccurrences(of: probe.control, with: probe.marker).utf8), revisions[1])
                XCTAssertThrowsError(try probe.verify(revisions[0] + revisions[1], edited: true))
                XCTAssertThrowsError(try probe.verify(initial, edited: false))
                XCTAssertEqual(try Data(contentsOf: source), initial)
                if usesGit { XCTAssertEqual(try git(["status", "--porcelain"], in: root), "") }
            }
        }
    }

    func testCopyAlternatesAnActualSwiftEditWithoutTouchingOriginal() throws {
        try withFixture { fixture in
            let files = FileManager.default
            let original = try makeProject(at: fixture.appendingPathComponent("Original"))
            let root = original.deletingLastPathComponent()
            let source = root.appendingPathComponent("Sources/Main.swift")
            let baseline = try Data(contentsOf: source)
            try Data("gitdir: elsewhere\n".utf8).write(to: root.appendingPathComponent(".git"))
            for name in [".build", ".xbb", ".xbb-state", "DerivedData"] {
                try files.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
            }

            let workspace = try TrialWorkspace(
                project: original, directory: fixture.appendingPathComponent("Trial"), source: source,
                requiresGit: false)
            let copiedRoot = workspace.project.deletingLastPathComponent()
            let copiedSource = copiedRoot.appendingPathComponent("Sources/Main.swift")
            XCTAssertTrue(files.fileExists(atPath: workspace.project.appendingPathComponent("project.xcproj").path))
            for name in [".git", ".build", ".xbb", ".xbb-state", "DerivedData"] {
                XCTAssertFalse(files.fileExists(atPath: copiedRoot.appendingPathComponent(name).path))
            }
            XCTAssertEqual(try Data(contentsOf: copiedSource), baseline)
            XCTAssertNotNil(workspace.probe.marker.range(of: #"^xbbProbe[0-9a-f]{14}$"#, options: .regularExpression))
            try workspace.setEdited(true)
            let edited = try String(contentsOf: copiedSource, encoding: .utf8)
            XCTAssertTrue(edited.contains("@_cdecl(\"\(workspace.probe.marker)\")"))
            XCTAssertTrue(edited.contains("public func \(workspace.probe.marker)() -> Int32 { 1 }"))
            try workspace.setEdited(true)
            XCTAssertEqual(try String(contentsOf: copiedSource, encoding: .utf8), edited)
            XCTAssertEqual(try Data(contentsOf: source), baseline)
            try workspace.setEdited(false)
            XCTAssertEqual(try Data(contentsOf: copiedSource), baseline)
        }
    }

    func testGitAlternatesCleanDetachedCommitsAndIncludesPinnedTool() throws {
        try withFixture { fixture in
            let root = fixture.appendingPathComponent("Repo")
            let original = try makeProject(at: root)
            let source = root.appendingPathComponent("Sources/Main.swift")
            let baseline = try Data(contentsOf: source)
            try Data("/.tools/\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
            let tools = root.appendingPathComponent(".tools/swiftlint")
            try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
            try Data("fixture tool".utf8).write(to: tools.appendingPathComponent("tool"))
            let excluded = root.appendingPathComponent(".build")
            try FileManager.default.createDirectory(at: excluded, withIntermediateDirectories: false)
            try Data("checked-in artifact".utf8).write(to: excluded.appendingPathComponent("file"))
            try seedGit(root)
            let head = try git(["rev-parse", "HEAD"], in: root)

            let workspace = try TrialWorkspace(
                project: original, directory: fixture.appendingPathComponent("Trial"), source: source, requiresGit: true
            )
            let copiedRoot = workspace.project.deletingLastPathComponent()
            let copiedSource = copiedRoot.appendingPathComponent("Sources/Main.swift")
            XCTAssertEqual(try git(["rev-parse", "HEAD"], in: copiedRoot), head)
            XCTAssertEqual(try git(["rev-parse", "--abbrev-ref", "HEAD"], in: copiedRoot), "HEAD")
            XCTAssertEqual(try git(["status", "--porcelain"], in: copiedRoot), "")
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: copiedRoot.appendingPathComponent(".tools/swiftlint/tool").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: copiedRoot.appendingPathComponent(".build").path))
            try workspace.setEdited(true)
            let edit = try git(["rev-parse", "HEAD"], in: copiedRoot)
            XCTAssertNotEqual(edit, head)
            XCTAssertEqual(try git(["rev-parse", "HEAD^"], in: copiedRoot), head)
            XCTAssertEqual(try git(["status", "--porcelain"], in: copiedRoot), "")
            XCTAssertTrue(try String(contentsOf: copiedSource, encoding: .utf8).contains(workspace.probe.marker))
            try workspace.setEdited(false)
            XCTAssertEqual(try git(["rev-parse", "HEAD"], in: copiedRoot), head)
            XCTAssertEqual(try Data(contentsOf: copiedSource), baseline)
            try workspace.setEdited(true)
            XCTAssertEqual(try git(["rev-parse", "HEAD"], in: copiedRoot), edit)
            XCTAssertEqual(try git(["rev-parse", "HEAD"], in: root), head)
            XCTAssertEqual(try git(["status", "--porcelain"], in: root), "")
            XCTAssertEqual(try Data(contentsOf: source), baseline)
        }
    }

    func testRejectsDirtyGitSourceAndUnsafePaths() throws {
        try withFixture { fixture in
            let files = FileManager.default
            let root = fixture.appendingPathComponent("Repo")
            let original = try makeProject(at: root)
            let source = root.appendingPathComponent("Sources/Main.swift")
            let scratch = fixture.appendingPathComponent("Trial")
            try seedGit(root)
            try Data("let dirty = 1\n".utf8).write(to: source)
            XCTAssertThrowsError(
                try TrialWorkspace(project: original, directory: scratch, source: source, requiresGit: true))
            XCTAssertThrowsError(
                try TrialWorkspace(
                    project: original, directory: root.appendingPathComponent("Trial"), source: source,
                    requiresGit: false))
            let outside = fixture.appendingPathComponent("Outside.swift")
            try Data("let outside = 1\n".utf8).write(to: outside)
            XCTAssertThrowsError(
                try TrialWorkspace(project: original, directory: scratch, source: outside, requiresGit: false))
            try files.createSymbolicLink(at: root.appendingPathComponent("Linked.swift"), withDestinationURL: outside)
            XCTAssertThrowsError(
                try TrialWorkspace(project: original, directory: scratch, source: source, requiresGit: false))
            XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "let outside = 1\n")
        }
    }

    private func withFixture(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("XBB Trial \(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func makeProject(at root: URL) throws -> URL {
        let project = root.appendingPathComponent("Demo.xcodeproj")
        let sources = root.appendingPathComponent("Sources")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: false)
        try Data("project\n".utf8).write(to: project.appendingPathComponent("project.xcproj"))
        try Data("struct Main {}".utf8).write(to: sources.appendingPathComponent("Main.swift"))
        return project
    }

    private func seedGit(_ root: URL) throws {
        _ = try git(["init", "--quiet"], in: root)
        _ = try git(["add", "--all"], in: root)
        _ = try git(["commit", "--quiet", "--no-gpg-sign", "-m", "Baseline"], in: root)
    }

    private func git(_ args: [String], in root: URL) throws -> String {
        try Runner(directory: root, verbose: false).execute(
            "/usr/bin/git",
            ["-c", "user.name=XBB", "-c", "user.email=xbb@localhost", "-c", "core.hooksPath=/dev/null"] + args,
            capture: true)
    }
}
