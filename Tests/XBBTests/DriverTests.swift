import XCTest

@testable import XBB

final class DriverTests: XCTestCase {
    func testOnlySwiftDefinesAreSelfContained() {
        XCTAssertTrue(Compiler.onlySwiftDefines([]))
        XCTAssertTrue(Compiler.onlySwiftDefines(["-D", "DEBUG", "-DFEATURE_1"]))
        for flags in [["-D"], ["-D", "-I"], ["-D", "@file"], ["-DDEBUG", "-I", "/tmp"], ["-Xfrontend"]] {
            XCTAssertFalse(Compiler.onlySwiftDefines(flags))
        }
    }

    func testRejectsAmbiguousOptions() {
        for args in [
            ["build", "--sdk", "iphoneos"], ["build", "--jobs", "0"], ["build", "--project"],
            ["build", "--mode", "slow"], ["build", "--unknown"],
        ] {
            XCTAssertThrowsError(try Options(args))
        }
    }

    func testListSettings() throws {
        XCTAssertEqual(
            try words(#"-D FIRST -I "A Path" a\ b '$(not-a-command)' "#),
            ["-D", "FIRST", "-I", "A Path", "a b", "$(not-a-command)"])
        XCTAssertThrowsError(try words("a 'b"))
    }

    func testContentKeyTracksRecursiveEditsEvenWithPreservedDates() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("text")
        try Data("AAA".utf8).write(to: file)
        let date = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
        let before = try fingerprint([dir])
        try Data("BBB".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        XCTAssertNotEqual(try fingerprint([dir]), before)
    }
}
