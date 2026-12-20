import Foundation
import XCTest

@testable import XBB

final class PreparedTests: XCTestCase {
    private let checkout = URL(fileURLWithPath: "/Local Checkout")
    private let bin = URL(fileURLWithPath: "/Xcode/bin")
    private let objects =
        "/Derived/Build/Intermediates.noindex/podcasts.build/Debug-iphonesimulator/podcasts.build/Objects-normal/arm64"
    private let app = "/Derived/Build/Products/Debug-iphonesimulator/podcasts.app"
    private var log: String {
        let suffix = "(in target 'podcasts' from project 'podcasts')"
        let driver =
            "-target arm64-apple-ios17.0-simulator -sdk /SDK -working-directory '/Local Checkout' -module-name podcasts -incremental @\(objects)/podcasts.SwiftFileList -output-file-map \(objects)/podcasts-OutputFileMap.json -emit-module-path \(objects)/podcasts.swiftmodule -explicit-module-build -module-cache-path /shared"
        let link = "/Xcode/bin/clang -isysroot /SDK -target arm64-apple-ios17.0-simulator"
        return """
            SwiftDriver podcasts normal arm64 com.apple.xcode.tools.swift.compiler \(suffix)
                cd /Local\\ Checkout
                builtin-SwiftDriver -- /Xcode/bin/swiftc \(driver)
            Ld \(app)/podcasts.debug.dylib normal \(suffix)
                cd '/Local Checkout'
                \(link) -filelist \(objects)/podcasts.LinkFileList -o \(app)/podcasts.debug.dylib
            Ld \(app)/podcasts normal \(suffix)
                cd '/Local Checkout'
                \(link) -o \(app)/podcasts
            ExtractAppIntentsMetadata \(suffix)
                cd '/Local Checkout'
                /Xcode/bin/appintentsmetadataprocessor --output \(app)
            AppIntentsSSUTraining \(suffix)
                cd '/Local Checkout'
                /Xcode/bin/appintentsnltrainingprocessor --temp-dir-path /temp --product-path \(app)
            ** BUILD SUCCEEDED **
            """
    }

    func testRebuildRequiresOptIn() throws {
        let args = [
            "--project", "podcasts.xcodeproj", "--target", "podcasts", "--sdk", "iphonesimulator", "--build-dir", "out",
        ]
        XCTAssertThrowsError(try Options(["rebuild"] + args))
        XCTAssertThrowsError(try Options(["build"] + args + ["--xcode-log", "raw.log"]))
        XCTAssertNotNil(try Options(["rebuild"] + args + ["--xcode-log", "raw.log"]).xcodeLog)
    }

    func testRecipeRebasesOutputsButRetainsInputFileList() throws {
        let recipe = try PreparedRecipe(log: log, checkout: checkout, bin: bin, sdk: "/SDK")
        let args = try recipe.compileArguments(
            work: URL(fileURLWithPath: "/work"), cache: URL(fileURLWithPath: "/cache"))
        XCTAssertEqual(try PreparedRecipe.value("-output-file-map", in: args), "/work/podcasts-OutputFileMap.json")
        XCTAssertEqual(try PreparedRecipe.value("-emit-module-path", in: args), "/work/podcasts.swiftmodule")
        XCTAssertEqual(try PreparedRecipe.value("-module-cache-path", in: args), "/cache")
        XCTAssertTrue(args.contains("@\(objects)/podcasts.SwiftFileList"))
        XCTAssertFalse(args.contains("-explicit-module-build"))
        XCTAssertEqual(recipe.reference.path, app)
    }

    func testRefusesAdditionalSwiftWritesToDerivedData() throws {
        let indexed = log.replacingOccurrences(of: "-incremental", with: "-incremental -index-store-path /original")
        let recipe = try PreparedRecipe(log: indexed, checkout: checkout, bin: bin, sdk: "/SDK")
        XCTAssertThrowsError(try recipe.compileArguments(work: checkout, cache: bin))
    }

    func testRejectsMismatchedIncompleteOrAmbiguousLogs() {
        for invalid in [
            log + "\n" + log, log.replacingOccurrences(of: "SUCCEEDED", with: "FAILED"),
            log.replacingOccurrences(of: "/Xcode/bin/clang", with: "/other/clang"),
            log.replacingOccurrences(of: "/Local", with: "/other"),
            log.replacingOccurrences(of: "-o \(app)/podcasts", with: "-o /outside/podcasts"),
            log.replacingOccurrences(of: "-sdk /SDK", with: "-sdk /device"),
            log.replacingOccurrences(of: "-module-name", with: "-module-name podcasts -module-name"),
        ] {
            XCTAssertThrowsError(try PreparedRecipe(log: invalid, checkout: checkout, bin: bin, sdk: "/SDK"))
        }
    }

    func testOutputStampSurvivesPublicationButCatchesRestoredMtime() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try mkdir(dir)
        defer { try? fm.removeItem(at: dir) }
        let first = dir.appendingPathComponent("staged")
        let second = dir.appendingPathComponent("app")
        try mkdir(first)
        try Data("old".utf8).write(to: first.appendingPathComponent("sample.o"))
        let stamp = try preparedTreeStamp(first)
        try fm.moveItem(at: first, to: second)
        XCTAssertEqual(try preparedTreeStamp(second), stamp)
        let file = second.appendingPathComponent("sample.o")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        let old = try preparedTreeStamp(second)
        Thread.sleep(forTimeInterval: 0.002)
        try Data("new".utf8).write(to: file)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        XCTAssertNotEqual(try preparedTreeStamp(second), old)
        try fm.removeItem(at: file)
        XCTAssertNotEqual(try preparedTreeStamp(second), old)
        try fm.createSymbolicLink(at: file, withDestinationURL: dir)
        XCTAssertThrowsError(try preparedTreeStamp(second))
    }
}
