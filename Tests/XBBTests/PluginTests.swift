import XCTest

@testable import XBB

final class PluginTests: XCTestCase {
    func testParsesTuistAndFrontendPluginFlagsWithoutLosingOtherOptions() throws {
        let flags = try PluginFlags([
            "-DTEST", "-load-plugin-executable", "$BUILD_DIR/Debug$EFFECTIVE_PLATFORM_NAME/Foo#Foo",
            "-Xfrontend", "-load-plugin-executable", "-Xfrontend", "/a b/Baz#Baz,Bar", "-D", "OTHER",
            "-load-plugin-executable=/a/Bop#Bop",
        ])
        XCTAssertEqual(flags.remaining, ["-DTEST", "-D", "OTHER"])
        XCTAssertEqual(flags.references.map(\.product), ["Foo", "Baz", "Bop"])
        XCTAssertEqual(flags.references.map(\.modules), [["Foo"], ["Baz", "Bar"], ["Bop"]])
        for flags in [
            ["-load-plugin-executable"], ["-load-plugin-executable", "-Xfrontend"],
            ["-load-plugin-executable", "missing"], ["-load-plugin-executable", "tool#Bad-Name"],
        ] {
            XCTAssertThrowsError(try PluginFlags(flags))
        }
    }
}
