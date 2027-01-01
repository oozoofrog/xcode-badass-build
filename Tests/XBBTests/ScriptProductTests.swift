import Foundation
import XCTest

@testable import XBB

final class ScriptProductTests: XCTestCase {
    private func fixture(_ sdk: SDK, pbx: String) throws -> (URL, [String]) {
        let temp =
            ProcessInfo.processInfo.environment["EYEBUILD_ROOT"].map { URL(filePath: $0) }
            ?? FileManager.default.temporaryDirectory
        let root = temp.appending(path: "Script Products \(UUID())")
            .resolvingSymlinksInPath()
        let project = root.appending(path: "Client.xcodeproj")
        try mkdir(project)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        try Data(pbx.utf8).write(to: project.appending(path: "project.pbxproj"))
        let args = [
            "--project", project.path, "--target", "Client", "--sdk", sdk.rawValue,
            "--build-dir", root.appending(path: "out").path, "--state-dir", root.appending(path: "state").path,
        ]
        return (root, args)
    }

    @MainActor func testCopiedFrameworkAutolinksOnlyWhenImportedAndStagesItsPackageResources() async throws {
        let pbx = #"""
            {rootObject = p; objects = {
              p = {isa = PBXProject; mainGroup = g; targets = (a,k); buildConfigurationList = list;
                packageReferences = (local); };
              g = {isa = PBXGroup; };
              list = {isa = XCConfigurationList; buildConfigurations = (conf); };
              conf = {isa = XCBuildConfiguration; name = Debug; buildSettings = {
                SDKROOT = iphoneos; IPHONEOS_DEPLOYMENT_TARGET = 17.0; SWIFT_VERSION = 5.0;
                SWIFT_OBJC_INTERFACE_HEADER_NAME = "Generated.h"; SWIFT_INSTALL_OBJC_HEADER = YES;
                LD_RUNPATH_SEARCH_PATHS = "@executable_path/Frameworks";
                PRODUCT_BUNDLE_IDENTIFIER = "org.example.$(TARGET_NAME)";
              }; };
              a = {isa = PBXNativeTarget; name = Client; buildConfigurationList = list;
                productType = "com.apple.product-type.application"; buildPhases = (asrc,embed); };
              k = {isa = PBXNativeTarget; name = Kit; productReference = kit; buildConfigurationList = list;
                productType = "com.apple.product-type.framework"; buildPhases = (ksrc,link,copy,interface);
                packageProductDependencies = (support); };
              local = {isa = XCLocalSwiftPackageReference; relativePath = Fixed; };
              support = {isa = XCSwiftPackageProductDependency; productName = Fixed; package = local; };
              kit = {isa = PBXFileReference; sourceTree = BUILT_PRODUCTS_DIR; path = Kit.framework; };
              asrc = {isa = PBXSourcesBuildPhase; files = (ab); };
              ksrc = {isa = PBXSourcesBuildPhase; files = (kb); };
              ab = {isa = PBXBuildFile; fileRef = main; };
              kb = {isa = PBXBuildFile; fileRef = library; };
              main = {isa = PBXFileReference; path = main.swift; sourceTree = SOURCE_ROOT; };
              library = {isa = PBXFileReference; path = Kit.swift; sourceTree = SOURCE_ROOT; };
              link = {isa = PBXFrameworksBuildPhase; files = (dep); };
              dep = {isa = PBXBuildFile; productRef = support; };
              embed = {isa = PBXCopyFilesBuildPhase; files = (copied); dstSubfolderSpec = 10; };
              copied = {isa = PBXBuildFile; fileRef = kit; settings = { ATTRIBUTES = (CodeSignOnCopy); }; };
              interface = {isa = PBXShellScriptBuildPhase; name = "Check generated header";
                inputPaths = ("$(DERIVED_SOURCES_DIR)/$(SWIFT_OBJC_INTERFACE_HEADER_NAME)");
                shellScript = "test -s \"$SCRIPT_INPUT_FILE_0\""; };
              copy = {isa = PBXShellScriptBuildPhase; name = "Copy resources";
                inputPaths = ("$(BUILT_PRODUCTS_DIR)/Fixed_Fixed.bundle");
                outputPaths = ("$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)/Fixed_Fixed.bundle");
                shellScript = "set -eu\nrm -rf \"$SCRIPT_OUTPUT_FILE_0\"\ncp -R \"$SCRIPT_INPUT_FILE_0\" \"$SCRIPT_OUTPUT_FILE_0\""; };
            }; }
            """#
        let (root, args) = try fixture(.iphonesimulator, pbx: pbx)
        let sources = root.appending(path: "Fixed/Sources/Fixed")
        try mkdir(sources)
        let manifest = """
            // swift-tools-version: 5.9
            import PackageDescription
            let package = Package(name: "Fixed", products: [.library(name: "Fixed", targets: ["Fixed"])],
                targets: [.target(name: "Fixed", resources: [.process("message.txt")])])
            """
        try Data(manifest.utf8).write(to: root.appending(path: "Fixed/Package.swift"))
        let content = """
            import Foundation
            public func text() -> String {
                try! String(contentsOf: Bundle.module.url(forResource: "message", withExtension: "txt")!)
            }
            """
        try Data(content.utf8).write(to: sources.appending(path: "Value.swift"))
        try Data("import Fixed\npublic func readMessage() -> String { text() }".utf8)
            .write(to: root.appending(path: "Kit.swift"))
        let runner = Runner(directory: root, verbose: false)
        for message in ["first", "other", "unused"] {
            let imported = message != "unused"
            let source = imported ? "import Kit\nprint(readMessage())" : "print(42)"
            try Data(source.utf8).write(to: root.appending(path: "main.swift"))
            try Data(message.utf8).write(to: sources.appending(path: "message.txt"))
            if message == "first" {
                let denied = try WorkspacePreflight.inspect(
                    Options(["inspect", "--preflight", "--evaluate-packages", "SWIFT_INSTALL_OBJC_HEADER=NO"] + args))
                XCTAssertTrue(
                    denied.checks.contains { $0.stage == .script && $0.status == .unsupported }, denied.review)
                let check = try WorkspacePreflight.inspect(
                    Options(["inspect", "--preflight", "--evaluate-packages"] + args))
                XCTAssertTrue(check.ready, check.review)
            }
            let app = try await build(Options(["build", "--allow-scripts"] + args))
            try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
            let links = try runner.execute("/usr/bin/otool", ["-L", app.appending(path: "Client").path], capture: true)
            XCTAssertEqual(links.contains("@rpath/Kit.framework/Kit"), imported)
            XCTAssertFalse(FileManager.default.fileExists(atPath: app.appending(path: "Fixed_Fixed.bundle").path))
            let installed = app.appending(path: "Frameworks/Kit.framework/Fixed_Fixed.bundle/message.txt")
            XCTAssertEqual(try String(contentsOf: installed, encoding: .utf8), message)
        }
    }

    @MainActor func testDeclaredHelperAndGeneratedHeaderReachOnlyTheirPostScripts() async throws {
        let pbx = #"""
            {rootObject = p; objects = {
              p = {isa = PBXProject; mainGroup = g; targets = (a,t,l,b); buildConfigurationList = list; };
              g = {isa = PBXGroup; children = (app,helper,lib); };
              list = {isa = XCConfigurationList; buildConfigurations = (conf); };
              conf = {isa = XCBuildConfiguration; name = Debug; buildSettings = {
                SDKROOT = macosx; MACOSX_DEPLOYMENT_TARGET = 14.0; SWIFT_VERSION = 5.0;
                OTHER_LDFLAGS = ("-ObjC");
                PRODUCT_BUNDLE_IDENTIFIER = org.example.Client;
              }; };
              a = {isa = PBXNativeTarget; name = Client; productReference = app; buildConfigurationList = list;
                productType = "com.apple.product-type.application"; buildPhases = (asrc,link,stage,embed); dependencies = (dep); };
              dep = {isa = PBXTargetDependency; target = t; };
              t = {isa = PBXNativeTarget; name = Helper; productReference = helper; buildConfigurationList = list;
                productType = "com.apple.product-type.tool"; buildPhases = (tsrc); };
              l = {isa = PBXNativeTarget; name = Support; productReference = lib; buildConfigurationList = list;
                productType = "com.apple.product-type.library.static"; buildPhases = (lsrc,header); dependencies = (order); };
              order = {isa = PBXTargetDependency; target = b; };
              b = {isa = PBXNativeTarget; name = BaseKit; productReference = base; buildConfigurationList = list;
                productType = "com.apple.product-type.library.static"; buildPhases = (bsrc); };
              base = {isa = PBXFileReference; sourceTree = BUILT_PRODUCTS_DIR; path = libBaseKit.a; };
              bsrc = {isa = PBXSourcesBuildPhase; files = (bb); };
              bb = {isa = PBXBuildFile; fileRef = api; };
              api = {isa = PBXFileReference; path = BaseKit.swift; sourceTree = SOURCE_ROOT; };
              app = {isa = PBXFileReference; sourceTree = BUILT_PRODUCTS_DIR; path = Client.app; };
              helper = {isa = PBXFileReference; sourceTree = BUILT_PRODUCTS_DIR; path = Helper; };
              lib = {isa = PBXFileReference; sourceTree = BUILT_PRODUCTS_DIR; path = libSupport.a; };
              asrc = {isa = PBXSourcesBuildPhase; files = (ab); };
              tsrc = {isa = PBXSourcesBuildPhase; files = (tb); };
              lsrc = {isa = PBXSourcesBuildPhase; files = (lb); };
              ab = {isa = PBXBuildFile; fileRef = main; };
              tb = {isa = PBXBuildFile; fileRef = tool; };
              lb = {isa = PBXBuildFile; fileRef = support; };
              main = {isa = PBXFileReference; path = main.swift; sourceTree = SOURCE_ROOT; };
              tool = {isa = PBXFileReference; path = Tool/main.swift; sourceTree = SOURCE_ROOT; };
              support = {isa = PBXFileReference; path = Support.swift; sourceTree = SOURCE_ROOT; };
              link = {isa = PBXFrameworksBuildPhase; files = (library,linkedBase); };
              linkedBase = {isa = PBXBuildFile; fileRef = base; };
              library = {isa = PBXBuildFile; fileRef = lib; };
              header = {isa = PBXShellScriptBuildPhase; name = "Copy interface";
                inputPaths = ("$(DERIVED_SOURCES_DIR)/$(SWIFT_OBJC_INTERFACE_HEADER_NAME)");
                outputPaths = ("$(SRCROOT)/Checked.h");
                shellScript = "cp \"$SCRIPT_INPUT_FILE_0\" \"$SCRIPT_OUTPUT_FILE_0\""; };
              stage = {isa = PBXShellScriptBuildPhase; name = "Stage helper";
                inputPaths = ("$(BUILT_PRODUCTS_DIR)/Helper");
                outputPaths = ("$(BUILT_PRODUCTS_DIR)/StagedHelper");
                shellScript = "cp \"$SCRIPT_INPUT_FILE_0\" \"$SCRIPT_OUTPUT_FILE_0\""; };
              embed = {isa = PBXShellScriptBuildPhase; name = "Install helper";
                inputPaths = ("$(BUILT_PRODUCTS_DIR)/StagedHelper");
                outputPaths = ("$(TARGET_BUILD_DIR)/$(CONTENTS_FOLDER_PATH)/Helpers/Helper");
                shellScript = "set -eu\nmkdir -p \"$(dirname \"$SCRIPT_OUTPUT_FILE_0\")\"\n/usr/bin/install -m 755 \"$SCRIPT_INPUT_FILE_0\" \"$SCRIPT_OUTPUT_FILE_0\""; };
            }; }
            """#
        let (root, args) = try fixture(.macosx, pbx: pbx)
        try mkdir(root.appending(path: "Tool"))
        try Data("public let value = 42".utf8).write(to: root.appending(path: "BaseKit.swift"))
        try Data("print(1)".utf8).write(to: root.appending(path: "main.swift"))
        let header = root.appending(path: "Checked.h")
        let runner = Runner(directory: root, verbose: false)
        for name in ["First", "Second"] {
            try Data("print(\"\(name)\")".utf8).write(to: root.appending(path: "Tool/main.swift"))
            let api = """
                import Foundation
                import BaseKit
                @objc public class \(name): NSObject { let x = BaseKit.value }
                """
            try Data(api.utf8).write(to: root.appending(path: "Support.swift"))
            let settings = name == "First" ? [] : ["SWIFT_OBJC_INTERFACE_HEADER_NAME=Protocol.h"]
            let check = try WorkspacePreflight.inspect(Options(["inspect", "--preflight"] + args + settings))
            XCTAssertTrue(check.ready, check.review)
            XCTAssertFalse(FileManager.default.fileExists(atPath: header.path))
            let options = try Options(["build", "--allow-scripts"] + args + settings)
            let app = try await build(options)
            try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
            XCTAssertTrue(try String(contentsOf: header, encoding: .utf8).contains("@interface \(name)"))
            try FileManager.default.removeItem(at: header)
            let tool = app.appending(path: "Contents/Helpers/Helper")
            XCTAssertEqual(try runner.execute(tool.path, [], capture: true), name)
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: app.deletingLastPathComponent().appending(path: "Helper").path))
        }
        let missing = pbx.replacingOccurrences(of: "$(BUILT_PRODUCTS_DIR)/Helper", with: "$(BUILT_PRODUCTS_DIR)/Other")
        try Data(missing.utf8).write(to: root.appending(path: "Client.xcodeproj/project.pbxproj"))
        let refused = try WorkspacePreflight.inspect(Options(["inspect", "--preflight"] + args))
        XCTAssertFalse(refused.ready)
        XCTAssertTrue(refused.checks.contains { $0.stage == .script && $0.status == .unsupported })
    }
}
