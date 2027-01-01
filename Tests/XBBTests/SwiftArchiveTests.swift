import Foundation
import XBBHost
import XCTest

@testable import XBB

final class SwiftArchiveTests: XCTestCase {
    override func setUp() {
        super.setUp()
        // xcrun injects CPATH and LIBRARY_PATH into the XCTest host. Exercise
        // a directly invoked xbb and test explicit search paths separately.
        let environment = ProcessInfo.processInfo.environment
        for key in Toolchain.searchEnvironment {
            if let value = environment[key] {
                unsetenv(key)
                addTeardownBlock { setenv(key, value, 1) }
            }
        }
    }

    private func fixture() throws -> URL {
        let files = FileManager.default
        let parent = URL(fileURLWithPath: Paths.realpathOrStandardized(files.temporaryDirectory.path))
        let root = parent.appending(path: UUID().uuidString)
        try mkdir(root.appending(path: "Kit/Support.swiftmodule/Project"))
        try Data("!<arch>\n".utf8).write(to: root.appending(path: "Kit/libSupport.a"))
        try Data("A".utf8).write(to: root.appending(path: "Kit/Support.swiftmodule/arm64.swiftmodule"))
        return root
    }

    func testOnlyAClosedDirectoryOfLocalBinaryModulesIsEligible() throws {
        let files = FileManager.default
        let root = try fixture()
        defer { try? files.removeItem(at: root) }
        let kit = root.appending(path: "Kit")
        let path = kit.path
        func snapshot(_ flags: [String] = ["-lSupport"], _ overrides: [String: String] = [:]) throws -> SwiftArchive? {
            let settings = ["SWIFT_INCLUDE_PATHS": path, "LIBRARY_SEARCH_PATHS": path]
            return try SwiftArchive(settings: settings.merging(overrides) { _, new in new }, flags: flags)
        }
        let first = try XCTUnwrap(snapshot())
        for name in ["CPATH", "C_INCLUDE_PATH", "CPLUS_INCLUDE_PATH", "OBJC_INCLUDE_PATH", "LIBRARY_PATH"] {
            let settings = ["SWIFT_INCLUDE_PATHS": path, "LIBRARY_SEARCH_PATHS": path]
            XCTAssertNil(try SwiftArchive(settings: settings, flags: ["-lSupport"], environment: [name: "/extra"]))
        }
        XCTAssertEqual(try snapshot(["-lSupport", "-Wl,-export_dynamic"]), first)
        for flags in [[], ["-l"], ["-lOther"], ["-l../Support"], ["-lSupport", "-ObjC"], ["-lSupport", "-lSupport"]] {
            XCTAssertNil(try snapshot(flags))
        }
        for overrides in [
            ["SWIFT_INCLUDE_PATHS": path + " " + path], ["LIBRARY_SEARCH_PATHS": root.path],
            ["HEADER_SEARCH_PATHS": path], ["SWIFT_OBJC_BRIDGING_HEADER": "bridge.h"],
            ["SWIFT_INCLUDE_PATHS": "Kit", "LIBRARY_SEARCH_PATHS": "Kit"],
        ] {
            XCTAssertNil(try snapshot(["-lSupport"], overrides))
        }
        let alias = root.appending(path: "Alias")
        try files.createSymbolicLink(at: alias, withDestinationURL: kit)
        XCTAssertNil(
            try snapshot(["-lSupport"], ["SWIFT_INCLUDE_PATHS": alias.path, "LIBRARY_SEARCH_PATHS": alias.path]))
        for name in [
            "libSupport.dylib", "libSupport.tbd", "libExtra.a", "module.modulemap", "Headers.h",
            "Support.swiftmodule/arm64.swiftinterface", "Support.swiftmodule/Project/untracked", ".hidden",
        ] {
            let other = kit.appending(path: name)
            try Data().write(to: other)
            XCTAssertNil(try snapshot(), name)
            try files.removeItem(at: other)
        }
        let link = kit.appending(path: "Support.swiftmodule/x86_64.swiftmodule")
        try files.createSymbolicLink(at: link, withDestinationURL: first.binary)
        XCTAssertNil(try snapshot())
        try files.removeItem(at: link)
        for name in ["arm64.swiftdoc", "Project/arm64.swiftsourceinfo", "arm64.abi.json", "x86_64.swiftmodule"] {
            let file = kit.appending(path: "Support.swiftmodule/" + name)
            let before = try XCTUnwrap(snapshot())
            try Data("1".utf8).write(to: file)
            let after = try XCTUnwrap(snapshot())
            XCTAssertNotEqual(before.key, after.key)
            try files.removeItem(at: file)
            XCTAssertNotEqual(after.key, try snapshot()?.key)
        }
        let binary = kit.appending(path: "Support.swiftmodule/arm64.swiftmodule")
        let date = try XCTUnwrap(files.attributesOfItem(atPath: binary.path)[.modificationDate] as? Date)
        let before = try XCTUnwrap(snapshot())
        try Data("B".utf8).write(to: binary)
        try files.setAttributes([.modificationDate: date], ofItemAtPath: binary.path)
        XCTAssertNotEqual(before.key, try snapshot()?.key)
        try Data("A".utf8).write(to: binary, options: .atomic)
        try files.setAttributes([.modificationDate: date], ofItemAtPath: binary.path)
        XCTAssertNotEqual(before.key, try snapshot()?.key)
        try Data("!<thin>\n".utf8).write(to: first.binary)
        XCTAssertNil(try snapshot())
    }

    func testLinkerRuntimeNamesRequireLoadedSDKStubs() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let sdk = root.appending(path: "Platform.sdk")
        try mkdir(sdk)
        let stub = sdk.appending(path: "Shared.tbd")
        let outside = root.appending(path: "Elsewhere.tbd")
        let system = "/usr/lib/system/libSample.dylib"
        let framework = "/System/Library/PrivateFrameworks/Kit.framework/Kit"
        let header = "--- !tapi-tbd\ntbd-version:     4\n"
        let data = Data("\(header)install-name:    '\(system)'\n\(header)install-name: '\(framework)'\n...\n".utf8)
        try data.write(to: stub)
        try data.write(to: outside)
        func matches(_ names: Set<String>, _ path: URL) throws -> Bool {
            try SwiftArchive.sdkInstallNames(names, linked: [path.path], sdk: sdk.path)
        }
        XCTAssertTrue(try matches([system, framework], stub))
        XCTAssertFalse(try matches([system, "/usr/lib/system/libUnknown.dylib"], stub))
        XCTAssertFalse(try matches([framework], outside))
        let link = sdk.appending(path: "Link.tbd")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertFalse(try matches([framework], link))
        for line in [
            "libraries: [ '\(framework)' ]", "install-name: '\(framework)More'", "install-name: \(framework)",
        ] {
            try Data("\(header)\(line)\n".utf8).write(to: stub)
            XCTAssertFalse(try matches([framework], stub))
        }
    }

    func testBothCompilerAndLinkerMustAccountForEveryExternalInput() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let kit = root.appending(path: "Kit")
        let settings = ["SWIFT_INCLUDE_PATHS": kit.path, "LIBRARY_SEARCH_PATHS": kit.path]
        let archive = try XCTUnwrap(SwiftArchive(settings: settings, flags: ["-lSupport"]))
        let sdk = root.appending(path: "iPhoneSimulator.platform/Developer/SDKs/iPhoneSimulator.sdk")
        let plugins = root.appending(path: "iPhoneOS.platform/Developer/usr/lib/swift/host/plugins")
        let macro = plugins.appending(path: "libKitMacros.dylib")
        try mkdir(plugins)
        try Data("1".utf8).write(to: macro)
        func withMacros() throws -> SwiftArchive {
            try XCTUnwrap(SwiftArchive(settings: settings, flags: ["-lSupport"], sdkRoot: sdk.path))
        }
        let runner = Runner(directory: root, verbose: false)
        let swift = try runner.execute("/usr/bin/xcrun", ["--find", "swiftc"], capture: true)
        let tools = try Toolchain(.macosx, bin: URL(fileURLWithPath: swift).deletingLastPathComponent(), runner: runner)
        let source = root.appending(path: "main.swift")
        let module = root.appending(path: "Client.swiftmodule")
        let image = root.appending(path: "executable")
        let inputs = try source.path + " " + XCTUnwrap(archive.modules.first)
        let object = root.appending(path: "swift-0.o").path
        let rule = "\(object) : \(inputs)\n"
        let rules = ["swiftmodule", "swiftdoc", "swiftsourceinfo"].map {
            "\(root.path)/Client.\($0) : \(inputs)\n"
        }.joined()
        let header = "\0@(#)PROGRAM:ld PROJECT:ld-27200\n\0"
        let body = "\u{10}\(archive.binary.path)\0\u{10}\(object)\0\u{11}\(kit.path)/libSupport.tbd\0"
        let end = "@\(image.path)\0"
        func verifies(_ objects: String, _ modules: String, _ linked: String, for kit: SwiftArchive? = nil) throws
            -> Bool
        {
            try Data(objects.utf8).write(to: root.appending(path: "swift-0.d"))
            try Data(modules.utf8).write(to: root.appending(path: "module.d"))
            try Data((header + linked + end).utf8).write(to: root.appending(path: "dependencies.dat"))
            return try (kit ?? archive).verified(
                sources: [source], libraries: [], tools: tools, module: module, executable: image, receipts: root)
        }
        XCTAssertTrue(try verifies(rule, rules, body))
        XCTAssertFalse(try verifies("wrong : \(inputs)", rules, body))
        XCTAssertFalse(try verifies(rule, "", body))
        XCTAssertFalse(try verifies(rule, rules + rules, body))
        XCTAssertFalse(try verifies("\(object) : \(inputs) /Other/Side.h", rules, body))
        XCTAssertFalse(try verifies(rule, rules, "\u{10}\(object)\0"))
        XCTAssertFalse(try verifies(rule, rules, body + "\u{10}/Other/libLink.a\0"))
        XCTAssertFalse(try verifies(rule, rules, body + "\u{11}/Other/libOptional.dylib\0"))
        XCTAssertFalse(try verifies(rule, rules, body + "\u{10}\(tools.root)/../Other.h\0"))
        let original = try withMacros()
        let usingMacro = "\(object) : \(inputs) \(macro.path)\n"
        XCTAssertFalse(try verifies(usingMacro, rules, body))
        XCTAssertTrue(try verifies(usingMacro, rules, body, for: original))
        XCTAssertFalse(try verifies("\(object) : \(inputs) \(macro.path).bak", rules, body, for: original))
        try Data("2".utf8).write(to: macro)
        XCTAssertNotEqual(original.key, try withMacros().key)
    }

    func testCxxLinkProofRequiresOnlyTheSDKStubAndNoNewLibrary() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let sdk = root.appending(path: "Platform.sdk")
        let lib = sdk.appending(path: "usr/lib")
        try mkdir(lib)
        let stub = lib.appending(path: "libc++.tbd")
        let earlier = root.appending(path: "libc++.a")
        let output = root.appending(path: "app")
        let versioned = lib.appending(path: "libc++.1.tbd")
        try Data().write(to: versioned)
        try FileManager.default.createSymbolicLink(at: stub, withDestinationURL: versioned)
        func proof(_ inputs: [URL], missing: URL? = nil) -> Bool {
            let files = inputs.map { "\u{10}\($0.path)\0" }.joined()
            let search = missing.map { "\u{11}\($0.path)\0" } ?? ""
            let bytes = Data("\0@(#)PROGRAM:ld test\0\(files)\(search)@\(output.path)\0".utf8)
            return Compiler.linkedSDKStub(.library("c++"), bytes, output: output, sdk: sdk.path)
        }
        XCTAssertTrue(proof([stub], missing: earlier))
        XCTAssertFalse(proof([versioned]))
        XCTAssertFalse(Compiler.linkedSDKStub(.library("c++"), Data(), output: output, sdk: sdk.path))
        try Data().write(to: earlier)
        XCTAssertFalse(proof([stub], missing: earlier))
        XCTAssertFalse(proof([stub, earlier]))
        XCTAssertFalse(proof([earlier]))
        try FileManager.default.removeItem(at: stub)
        try FileManager.default.createSymbolicLink(at: stub, withDestinationURL: earlier)
        XCTAssertFalse(proof([stub]))
    }

    func testFrameworkProofRejectsShadowedSDKFrameworksAndInvalidLinkRecords() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let sdk = root.appending(path: "Platform.sdk")
        let framework = sdk.appending(path: "System/Library/Frameworks/Example.framework")
        try mkdir(framework)
        let stub = framework.appending(path: "Example.tbd")
        let shadow = root.appending(path: "example.framework/Example")
        let output = root.appending(path: "app")
        try Data().write(to: stub)
        func proof(_ inputs: [URL], missing: URL? = nil, name: String = "Example") -> Bool {
            let files = inputs.map { "\u{10}\($0.path)\0" }.joined()
            let search = missing.map { "\u{11}\($0.path)\0" } ?? ""
            let bytes = Data("\0@(#)PROGRAM:ld test\0\(files)\(search)@\(output.path)\0".utf8)
            return Compiler.linkedSDKStub(.framework(name), bytes, output: output, sdk: sdk.path)
        }
        XCTAssertTrue(proof([stub], missing: shadow))
        XCTAssertFalse(proof([]))
        XCTAssertFalse(proof([stub, stub]))
        XCTAssertFalse(proof([stub], name: "../Example"))
        XCTAssertFalse(Compiler.linkedSDKStub(.framework("Example"), Data(), output: output, sdk: sdk.path))
        try mkdir(shadow.deletingLastPathComponent())
        try Data().write(to: shadow)
        XCTAssertFalse(proof([shadow]))
        XCTAssertFalse(proof([stub, shadow]))
        XCTAssertFalse(proof([stub], missing: shadow))
        try FileManager.default.removeItem(at: stub)
        try FileManager.default.createSymbolicLink(at: stub, withDestinationURL: shadow)
        XCTAssertFalse(proof([stub]))
    }

    @MainActor func testUnchangedExtensionWithExplicitSDKFrameworkStillTracksSourceAndSearchPaths() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appending(path: "Client.xcodeproj")
        try mkdir(project)
        let file = project.appending(path: "project.xcproj")
        let kit = root.appending(path: "Kit")
        let sources = kit.appending(path: "Sources/Support")
        try mkdir(sources)
        let manifest = """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "Kit", products: [.library(name: "Support", targets: ["Support"])],
                                  targets: [.target(name: "Support")])
            """
        try Data(manifest.utf8).write(to: kit.appending(path: "Package.swift"))
        func package(_ value: String) throws {
            try Data("public func supportTag() -> String { \"\(value)\" }".utf8)
                .write(to: sources.appending(path: "Tag.swift"))
        }
        func entitlements(_ group: String) throws {
            try PropertyListSerialization.data(
                fromPropertyList: ["com.apple.security.application-groups": [group]], format: .xml, options: 0
            ).write(to: root.appending(path: "Child.entitlements"))
        }
        let text = """
            {"configurations":["Debug"],"build-settings":{
               "SDKROOT":"iphoneos","IPHONEOS_DEPLOYMENT_TARGET":"17.0","SWIFT_VERSION":"6",
               "PRODUCT_BUNDLE_IDENTIFIER":"org.example.$(TARGET_NAME)"},
             "packages":[{"kind":"local","path":"Kit"}],
             "files":[{"path":"main.swift","target-membership":["Client/compile-sources"]},
                      {"path":"Child.swift","target-membership":["Child/compile-sources"]},
                      {"path":"<PRODUCTS>/Child.appex","target-membership":[
                        {"build-phase":"Client/copy/Extensions","code-sign-on-copy":true}]}],
             "targets":[{"name":"Client","product":"Products/Client.app","product-type":"application",
               "build-phases":["compile-sources",{"kind":"copy","name":"Extensions","bundle-base-path":"plugins-directory"}]},
              {"name":"Child","product":"Products/Child.appex","product-type":"app-extension",
               "package-product-members":[{"product-name":"Support"}],
               "build-phases":["compile-sources","frameworks"],"build-settings":{
                "CODE_SIGN_ENTITLEMENTS":"Child.entitlements",
                "PRODUCT_BUNDLE_IDENTIFIER":"org.example.Client.Child","OTHER_LDFLAGS":["-framework","UserNotificationsUI"]}}]}
            """
        try Data(text.utf8).write(to: file)
        try Data("print(1)".utf8).write(to: root.appending(path: "main.swift"))
        let runner = Runner(directory: root, verbose: false)
        let args = [
            "build", "--project", project.path, "--target", "Client", "--sdk", "iphonesimulator",
            "--build-dir", root.appending(path: "out").path, "--no-profile",
        ]
        var tag = "OriginalLibraryValue"
        var group = "group.org.example.alpha"
        try package(tag)
        try entitlements(group)
        func run(_ marker: String, reuse: Bool) async throws {
            let trace = BuildTrace(["Client", "Child"])
            var options = try Options(args)
            options.trace = trace
            let app = try await build(options)
            try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
            let image = app.appending(path: "PlugIns/Child.appex/Child")
            let loaded = try runner.execute("/usr/bin/xcrun", ["otool", "-L", image.path], capture: true)
            XCTAssertTrue(loaded.contains("/System/Library/Frameworks/UserNotificationsUI.framework/"))
            let content = try Data(contentsOf: image)
            for value in [marker, tag, group] {
                XCTAssertNotNil(content.range(of: Data(value.utf8)), value)
            }
            let event = try XCTUnwrap(trace.snapshot().1.first { $0.target == trace.id(for: "Child") })
            XCTAssertEqual(event.reason, reuse ? "unchanged" : "external-inputs")
        }
        for marker in ["FirstProbe", "OtherProbe"] {
            let source = """
                import Foundation
                import UserNotificationsUI
                import Support
                public class Child: NSObject { public let name = "\(marker)"; public let label = supportTag() }
                """
            try Data(source.utf8).write(to: root.appending(path: "Child.swift"))
            try await run(marker, reuse: false)
            try await run(marker, reuse: true)
        }
        group = "group.org.example.bravo"
        try entitlements(group)
        try await run("OtherProbe", reuse: false)
        try await run("OtherProbe", reuse: true)
        tag = "ModifiedLibraryValue"
        try package(tag)
        try await run("OtherProbe", reuse: false)
        try await run("OtherProbe", reuse: true)
        let custom = text.replacingOccurrences(
            of: #""OTHER_LDFLAGS""#, with: #""FRAMEWORK_SEARCH_PATHS":["$(SRCROOT)"],"OTHER_LDFLAGS""#)
        try Data(custom.utf8).write(to: file)
        try await run("OtherProbe", reuse: false)
        try await run("OtherProbe", reuse: false)
    }

    @MainActor func testSDKCxxRuntimeKeepsBridgeDependenciesAndRejectsExtraSearchPaths() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appending(path: "Client.xcodeproj")
        try mkdir(project)
        let sources = root.appending(path: "Sources")
        try mkdir(sources)
        try """
        {"configurations":["Debug"],"files":[{"kind":"folder","path":"Sources","target-membership":["Client"]}],
         "targets":[{"name":"Client","product":"Products/Client.app","product-type":"application",
         "build-phases":["compile-sources","frameworks","resources"],
         "build-settings":{"PRODUCT_BUNDLE_IDENTIFIER":"org.example.Client","SDKROOT":"iphonesimulator",
         "SWIFT_OBJC_BRIDGING_HEADER":"Bridge.h","OTHER_LDFLAGS":["-lc++"]}}]}
        """.write(to: project.appending(path: "project.xcproj"), atomically: true, encoding: .utf8)
        try Data("print(answer())".utf8).write(to: sources.appending(path: "main.swift"))
        try Data("#include \"Number.h\"\n".utf8).write(to: root.appending(path: "Bridge.h"))
        let header = root.appending(path: "Number.h")
        try Data("static inline int answer(void) { return 3; }\n".utf8).write(to: header)
        let args = [
            "build", "--project", project.path, "--sdk", "iphonesimulator",
            "--build-dir", root.appending(path: "out").path, "--no-profile",
        ]
        func run() async throws -> String? {
            var options = try Options(args)
            let trace = BuildTrace(["Client"])
            options.trace = trace
            let app = try await build(options)
            let runner = Runner(directory: root, verbose: false)
            try runner.run("/usr/bin/codesign", ["--verify", "--strict", app.path])
            let loaded = try runner.execute(
                "/usr/bin/xcrun", ["otool", "-L", app.appending(path: "Client").path], capture: true)
            XCTAssertTrue(loaded.contains("/usr/lib/libc++.1.dylib"), loaded)
            return trace.snapshot().1.first?.reason
        }
        _ = try await run()
        let second = try await run()
        XCTAssertEqual(second, "unchanged")
        try Data("static inline int answer(void) { return 4; }\n".utf8).write(to: header)
        let edit = try await run()
        XCTAssertNotEqual(edit, "unchanged")
        do {
            setenv("LIBRARY_PATH", root.path, 1)
            defer { unsetenv("LIBRARY_PATH") }
            let inherited = try await run()
            XCTAssertEqual(inherited, "external-inputs")
        }
        let file = project.appending(path: "project.xcproj")
        let text = try String(contentsOf: file, encoding: .utf8)
        try text.replacingOccurrences(
            of: "\"-lc++\"]", with: "\"-lc++\"],\"LIBRARY_SEARCH_PATHS\":[\"\(root.path)\"]"
        ).write(to: file, atomically: true, encoding: .utf8)
        let custom = try await run()
        XCTAssertEqual(custom, "external-inputs")
    }

    @MainActor func testNoChangeRequiresAnUnchangedArchiveAndAllModules() async throws {
        let files = FileManager.default
        let parent = URL(fileURLWithPath: Paths.realpathOrStandardized(files.temporaryDirectory.path))
        let root = parent.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let lib = root.appending(path: "Kit")
        let module = lib.appending(path: "Support.swiftmodule")
        let archive = lib.appending(path: "libSupport.a")
        let source = root.appending(path: "Sources")
        let project = root.appending(path: "Client.xcodeproj")
        try mkdir(module)
        try mkdir(source)
        let runner = Runner(directory: root, verbose: false)
        #if arch(arm64)
            let arch = "arm64"
        #else
            let arch = "x86_64"
        #endif
        let platform = "\(arch)-apple-macos"
        let binary = module.appending(path: "\(platform).swiftmodule")
        func library(_ value: Int, emitModule: Bool) throws {
            try Data("public func value() -> Int { \(value) }".utf8).write(to: root.appending(path: "Support.swift"))
            var flags = ["swiftc", "-module-name", "Support", "-target", platform + "x14.0", "-g"]
            if emitModule { flags += ["-emit-module", "-emit-module-path", binary.path] }
            try runner.run("/usr/bin/xcrun", flags + ["-emit-library", "-static", "-o", archive.path, "Support.swift"])
        }
        try library(12, emitModule: true)
        let flags = ["-lSupport", "-Wl,-export_dynamic"]
        let settings = ["SWIFT_INCLUDE_PATHS": lib.path, "LIBRARY_SEARCH_PATHS": lib.path]
        let original = try XCTUnwrap(SwiftArchive(settings: settings, flags: flags))
        XCTAssertEqual(original.binary, archive)
        XCTAssertEqual(original.modules, [binary.path])
        try Data("import Support\nprint(value() + offset())".utf8).write(to: source.appending(path: "main.swift"))
        let other = source.appending(path: "Other.swift")
        try Data("func offset() -> Int { 1 }".utf8).write(to: other)
        try mkdir(project)
        try """
        {"configurations":["Debug"],"files":[{"kind":"folder","path":"Sources","target-membership":["Client"]}],
         "targets":[{"name":"Client","product":"Products/Client.app","product-type":"application",
         "build-phases":["compile-sources","frameworks","resources"],
         "build-settings":{"PRODUCT_BUNDLE_IDENTIFIER":"org.example.Client","SDKROOT":"macosx",
         "SWIFT_INCLUDE_PATHS":["\(lib.path)"],"LIBRARY_SEARCH_PATHS":["\(lib.path)"],
         "SWIFT_OPTIMIZATION_LEVEL":"-Onone","SWIFT_COMPILATION_MODE":"singlefile",
         "OTHER_LDFLAGS":["-lSupport","-Wl,-export_dynamic"]}}]}
        """.write(to: project.appending(path: "project.xcproj"), atomically: true, encoding: .utf8)
        let out = root.appending(path: "out")
        var options = try Options(["build", "--project", project.path, "--build-dir", out.path, "--no-profile"])
        let graph = try TuningGraph(options, scratch: root.appending(path: "scratch"))
        let baseline = try graph.inputDigest()
        do {
            setenv("CPATH", "/usr/local/include", 1)
            defer { unsetenv("CPATH") }
            XCTAssertEqual(try graph.inputDigest(), baseline)
            let data = try Data(contentsOf: archive)
            try (data + Data([0])).write(to: archive)
            XCTAssertNotEqual(try graph.inputDigest(), baseline)
            try data.write(to: archive)
        }
        func run(_ expected: Int, reuse: Bool, line: UInt = #line) async throws {
            let trace = BuildTrace(["Client"])
            options.trace = trace
            let app = try await build(options)
            let executable = app.appending(path: "Contents/MacOS/Client")
            XCTAssertEqual(try runner.execute(executable.path, [], capture: true), String(expected), line: line)
            try runner.run("/usr/bin/codesign", ["--verify", "--strict", app.path])
            let events = trace.snapshot().1
            XCTAssertEqual(events.count, 1, line: line)
            XCTAssertEqual(events.first?.reason, reuse ? "unchanged" : "external-inputs", line: line)
        }

        try await run(13, reuse: false)
        try await run(13, reuse: true)
        let paths = try XCTUnwrap(files.enumerator(atPath: out.path)?.allObjects as? [String])
        let object = try XCTUnwrap(paths.first { $0.hasSuffix("/objects/swift-0.o") })
        try Data("damaged".utf8).write(to: out.appending(path: object))
        try await run(13, reuse: false)
        try library(23, emitModule: false)
        XCTAssertNotEqual(try graph.inputDigest(), baseline)
        try await run(24, reuse: false)
        try await run(24, reuse: true)
        try Data("func offset() -> Int { 3 }".utf8).write(to: other)
        try await run(26, reuse: false)
        let metadata = module.appending(path: "\(platform).abi.json")
        try Data("[]".utf8).write(to: metadata)
        try await run(26, reuse: false)
        let date = try XCTUnwrap(files.attributesOfItem(atPath: metadata.path)[.modificationDate] as? Date)
        try Data("{}".utf8).write(to: metadata)
        try files.setAttributes([.modificationDate: date], ofItemAtPath: metadata.path)
        try await run(26, reuse: false)
        try await run(26, reuse: true)
        let extra = lib.appending(path: "Other.h")
        try Data().write(to: extra)
        try await run(26, reuse: false)
        try await run(26, reuse: false)
        try files.removeItem(at: extra)
        try await run(26, reuse: false)
        try await run(26, reuse: true)
    }
}
