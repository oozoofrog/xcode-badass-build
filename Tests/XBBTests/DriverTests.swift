import Foundation
import XCTest

@testable import XBB

final class DriverTests: XCTestCase {
    func testPredictedBatchesMatchInstalledSwiftDriverJobs() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try mkdir(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let names = (0..<73).map { "Source\($0).swift" }
        let runner = Runner(directory: root, verbose: false)
        for name in names { try Data().write(to: root.appending(path: name)) }
        for (count, seed) in [(3, nil as Int?), (5, 31), (8, 128)] {
            var args = [
                "swiftc", "-driver-print-jobs", "-driver-filelist-threshold", "99999",
                "-enable-batch-mode", "-driver-batch-count", String(count), "-c",
            ]
            if let seed { args += ["-driver-batch-seed", String(seed)] }
            let jobs = try runner.execute("/usr/bin/xcrun", args + names, capture: true)
            let actual = try jobs.split(separator: "\n").compactMap { line -> Set<String>? in
                let flags = try words(String(line))
                let files = zip(flags, flags.dropFirst()).compactMap { $0 == "-primary-file" ? $1 : nil }
                return files.isEmpty ? nil : Set(files)
            }
            let layout = BatchLayout.groups(files: names.count, count: count, seed: seed)
            let expected = (0..<count).map { group in
                Set(names.indices.filter { layout[$0] == group }.map { names[$0] })
            }
            XCTAssertEqual(actual.count, count)
            XCTAssertEqual(Set(actual), Set(expected))
        }
    }

    func testBalancedLayoutKeepsUniformInputsAndReducesPeak() throws {
        XCTAssertNil(BatchLayout.seed(sizes: [1, 2], count: 3))
        XCTAssertNil(BatchLayout.seed(sizes: [1, 2, 3], count: 1))
        XCTAssertNil(BatchLayout.seed(sizes: Array(repeating: 1, count: 80), count: 4))
        let sizes = (0..<100).map { $0 < 25 ? 100 : 1 }
        let choice = try XCTUnwrap(BatchLayout.seed(sizes: sizes, count: 4))
        XCTAssertEqual(BatchLayout.seed(sizes: sizes, count: 4), choice)
        let groups = BatchLayout.groups(files: sizes.count, count: 4, seed: choice)
        for i in 0..<4 {
            let load = sizes.indices.filter { groups[$0] == i }.reduce(0) { $0 + sizes[$1] }
            XCTAssertLessThan(load, 1000)
        }
    }

    func testSwiftRoutesClangLinkFlagsAndPreservesExplicitPairs() {
        let flags = ["-Xlinker", "-interposable", "-fprofile-instr-generate"]
        let swift = Compiler.linkerFlags(flags, swift: true)
        XCTAssertEqual(swift.arguments, ["-Xlinker", "-interposable", "-Xclang-linker", "-fprofile-instr-generate"])
        XCTAssertTrue(swift.selfContained)
        XCTAssertEqual(Compiler.linkerFlags(flags, swift: false).arguments, flags)
        XCTAssertEqual(Compiler.linkerFlags(["-ObjC"], swift: true).arguments, ["-Xlinker", "-ObjC"])
        XCTAssertEqual(Compiler.linkerFlags(["-ObjC"], swift: false).arguments, ["-ObjC"])
        XCTAssertEqual(Compiler.linkerFlags(["-Xlinker", "-ObjC"], swift: true).arguments, ["-Xlinker", "-ObjC"])
        let export = Compiler.linkerFlags(["-Wl,-export_dynamic"], swift: true)
        XCTAssertEqual(export.arguments, ["-Xclang-linker", "-Wl,-export_dynamic"])
        XCTAssertTrue(export.selfContained)
        let file = "-Wl,-force_load,/path with spaces/Support.a"
        let list = Compiler.linkerFlags([file, "-ObjC"], swift: true)
        XCTAssertEqual(list.arguments, ["-Xclang-linker", file, "-Xlinker", "-ObjC"])
        XCTAssertFalse(list.selfContained)
        XCTAssertEqual(Compiler.linkerFlags([file], swift: false).arguments, [file])
        for other in [
            ["-Xclang-linker", "-Wl,-export_dynamic"],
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

    func testSwiftDefinesAndPackageNamesAreSelfContained() {
        XCTAssertTrue(Compiler.selfContainedSwiftFlags([]))
        XCTAssertTrue(Compiler.selfContainedSwiftFlags(["-D", "DEBUG", "-DFEATURE_1"]))
        XCTAssertTrue(Compiler.selfContainedSwiftFlags(["-DFEATURE", "-package-name", "swift_syntax"]))
        for flags in [
            ["-D"], ["-D", "-I"], ["-D", "@file"], ["-DDEBUG", "-I", "/tmp"], ["-Xfrontend"],
            ["-package-name"], ["-package-name", "@flags"], ["-package-name", "-I"],
            ["-package-name", "A", "-package-name", "B"], ["-package-name", "A", "-I", "Headers"],
        ] {
            XCTAssertFalse(Compiler.selfContainedSwiftFlags(flags), "\(flags)")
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
