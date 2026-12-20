import XCTest

@testable import XBB

final class DriverTests: XCTestCase {
    func testSwiftRoutesClangLinkFlagsAndPreservesExplicitPairs() {
        let flags = ["-Xlinker", "-interposable", "-fprofile-instr-generate"]
        let swift = Compiler.linkerFlags(flags, swift: true)
        XCTAssertEqual(swift.arguments, ["-Xlinker", "-interposable", "-Xclang-linker", "-fprofile-instr-generate"])
        XCTAssertTrue(swift.selfContained)
        XCTAssertEqual(Compiler.linkerFlags(flags, swift: false).arguments, flags)
        for other in [
            ["-Xlinker"], ["-Xlinker", "-fprofile-instr-generate"], ["-Xclang-linker", "-fprofile-instr-generate"],
            ["-lOther"], ["@args"],
        ] {
            let result = Compiler.linkerFlags(other, swift: true)
            XCTAssertEqual(result.arguments, other)
            XCTAssertFalse(result.selfContained)
        }
    }

    func testOnlySimpleBridgesCanReuseSwiftObjects() {
        XCTAssertTrue(Compiler.selfContainedBridge("// empty\n#ifndef Guard_h\n#define Guard_h\n\n#endif"))
        XCTAssertTrue(Compiler.selfContainedBridge("#ifndef A_h\n#define A_h\n#endif /* A_h */"))
        XCTAssertFalse(Compiler.selfContainedBridge("#ifndef A_h\n#define A_h\n#endif /* B_h */"))
        XCTAssertTrue(Compiler.selfContainedBridge("#import <Foundation/Foundation.h>"))
        for text in [
            "#include \"Local.h\"", "#ifndef A\n#define B\n#endif", "#if 1\n#import <Foundation/Foundation.h>\n#endif",
            "#import <Foundation/Foundation.h>\n@import Custom;", "#ifndef A\n#define A\n#include \"X.h\"\n#endif",
        ] {
            XCTAssertFalse(Compiler.selfContainedBridge(text))
        }
    }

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
