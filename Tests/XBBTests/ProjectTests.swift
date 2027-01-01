import Foundation
import XCTest

@testable import XBB

final class ProjectTests: XCTestCase {
    func testInventoryReportsDeclaredDependenciesAndPhasesWithoutResolvingPackages() throws {
        try fixture(
            appFields: "dependencies = (dep, packageDep); packageProductDependencies = (pkg);",
            appPhases: "script, sources, resources, frameworks, copy", otherType: "bundle.unit-test",
            frameworkFiles: "pkgBuild, implicitBuild",
            extraObjects: """
                dep = { isa = PBXTargetDependency; target = lib; };
                pkg = { isa = XCSwiftPackageProductDependency; productName = RemotePackage; };
                packageDep = { isa = PBXTargetDependency; productRef = pkg3; };
                pkg3 = { isa = XCSwiftPackageProductDependency; productName = DependencyOnly; };
                pkgBuild = { isa = PBXBuildFile; productRef = pkg; };
                implicitBuild = { isa = PBXBuildFile; productRef = pkg2; };
                pkg2 = { isa = XCSwiftPackageProductDependency; productName = LinkedProduct; };
                copy = { isa = PBXCopyFilesBuildPhase; name = Embed; files = (libBuild); };
                """
        ) { project, _ in
            let options = try Options(["inspect", "--project", project.path, "--inventory", "--target", "Example App"])
            XCTAssertTrue(options.inventory)
            let rows = try Project.inventory(options.project, target: options.target)
            XCTAssertEqual(rows.map(\.name), ["Core", "Example App"])
            let app = try XCTUnwrap(rows.last)
            XCTAssertEqual(app.dependencies, ["Core"])
            XCTAssertEqual(app.packageProducts, ["DependencyOnly", "LinkedProduct", "RemotePackage"])
            XCTAssertEqual(app.phases.compactMap(\.name), ["SwiftLint", "Embed"])
            XCTAssertEqual(app.phases.map(\.explicitFileCount), [0, 1, 2, 2, 1])
            XCTAssertEqual(try Project.inventory(project, target: nil).count, 3)
            XCTAssertThrowsError(try Project.inventory(project, target: "Unknown"))
            XCTAssertThrowsError(try Options(["build", "--inventory", "--project", project.path]))
            XCTAssertThrowsError(try Options(["inspect", "--inventory", "--probe", "foo", "--project", project.path]))
            XCTAssertThrowsError(
                try Project.load(project, target: options.target, configuration: "Debug", sdk: "iphonesimulator"))
        }
    }

    func testWeakStaticDependencyUsesScheduledArchiveAndRejectsDistribution() throws {
        try fixture(
            libraryPath: "subdir/CustomCore.a", frameworkFiles: "weakBuild",
            extraObjects:
                "weakBuild = { isa = PBXBuildFile; fileRef = libProduct; settings = { ATTRIBUTES = (Weak); }; };"
        ) { project, _ in
            let targets = try Project.load(project, target: nil, configuration: "Debug", sdk: "macosx")
            XCTAssertEqual(targets.map(\.name), ["Core", "Example App"])
            XCTAssertEqual(targets.last?.dependencies, ["Core"])
            XCTAssertEqual(targets.last?.linkage.weakInputs, [])
            XCTAssertThrowsError(
                try Project.load(
                    project, target: nil, configuration: "Debug", sdk: "macosx",
                    overrides: ["BUILD_LIBRARY_FOR_DISTRIBUTION": "YES"])
            ) {
                XCTAssertTrue(String(describing: $0).contains("BUILD_LIBRARY_FOR_DISTRIBUTION for static library Core"))
            }
        }
    }

    func testLoadsClassicPhasesSettingsAndLocalLibraries() throws {
        try fixture { project, root in
            let targets = try Project.load(project, target: nil, configuration: "Debug", sdk: "macosx")
            XCTAssertEqual(targets.map(\.name), ["Core", "Example App"])
            XCTAssertEqual(targets.map(\.isApp), [false, true])
            XCTAssertEqual(targets[0].sources.map(\.path), [root.appending(path: "Core.c").path])

            let app = try XCTUnwrap(targets.last)
            XCTAssertEqual(app.dependencies, ["Core"])
            XCTAssertEqual(app.frameworks, ["AppKit"])
            XCTAssertEqual(app.sources.map(\.path), [root.appending(path: "Files/Main.swift").path])
            XCTAssertEqual(
                app.resources.map(\.path),
                [
                    root.appending(path: "Files/Media.xcassets").path,
                    root.appending(path: "Files/en.lproj/Localizable.strings").path,
                ])
            XCTAssertEqual(app.settings["PRODUCT_NAME"], "Example App")
            XCTAssertEqual(app.settings["PRODUCT_BUNDLE_PACKAGE_TYPE"], "APPL")
            XCTAssertNil(targets[0].settings["PRODUCT_BUNDLE_PACKAGE_TYPE"])
            XCTAssertEqual(app.settings["APP_PATH"], root.appending(path: "Example App.app").path)
            XCTAssertEqual(app.settings["OTHER_SWIFT_FLAGS"], "-D BASE -D MAC '-DSPACE=two words' -D APP")
            XCTAssertEqual(app.settings["SDKROOT"], "macosx")
        }
    }

    func testDiscoversSynchronizedSourcesAndResourcesAndRespectsExceptions() throws {
        try fixture(
            appFields: "fileSystemSynchronizedGroups = (sync);", groupChildren: "sync",
            extraObjects: """
                sync = { isa = PBXFileSystemSynchronizedRootGroup; sourceTree = "<group>"; path = Synced; exceptions = (syncExceptions); explicitFolders = (Raw); };
                syncExceptions = { isa = PBXFileSystemSynchronizedBuildFileExceptionSet; target = app; membershipExceptions = (Ignore.swift, Excluded); };
                """
        ) { project, root in
            let files = [
                "Synced/Info.plist",
                "Synced/Ignore.swift",
                "Synced/Excluded/Half.swift",
                "Synced/Nested/Extra.swift",
                "Synced/Assets.xcassets/Images.imageset/Contents.json",
                "Synced/en.lproj/Start.storyboard",
                "Synced/Raw/SwiftAsData.swift",
                "Synced/Properties.entitlements",
            ]
            for path in files {
                let file = root.appending(path: path)
                try FileManager.default.createDirectory(
                    at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: file)
            }
            let app = try XCTUnwrap(
                Project.load(project, target: "Example App", configuration: "Debug", sdk: "macosx").last)
            XCTAssertEqual(app.sources.map(\.lastPathComponent), ["Main.swift", "Extra.swift"])
            XCTAssertEqual(
                app.resources.map(\.lastPathComponent),
                [
                    "Media.xcassets", "Localizable.strings", "Assets.xcassets", "Raw", "Start.storyboard",
                ])
            XCTAssertEqual(
                app.resources.first(where: { $0.lastPathComponent == "Raw" })?.path,
                root.appending(path: "Synced/Raw").path)
        }
    }

    func testExtensionOptsIntoSelectedFilesFromAppGroup() throws {
        try fixture(
            appFields: "fileSystemSynchronizedGroups = (shared);", otherType: "app-extension",
            otherPhases: "sources, resources",
            groupChildren: "parent",
            extraObjects: """
                parent = { isa = PBXGroup; path = Host; children = (shared, unrelated); };
                shared = { isa = PBXFileSystemSynchronizedRootGroup; path = Classes; exceptions = (host, extension); };
                host = { isa = PBXFileSystemSynchronizedBuildFileExceptionSet; target = app; membershipExceptions = ("Nested/Helper+Ext.swift"); };
                extension = { isa = PBXFileSystemSynchronizedBuildFileExceptionSet; target = other; membershipExceptions = ("Nested/Helper+Ext.swift", Nested/Shared.swift, logo.png); };
                unrelated = { isa = PBXFileSystemSynchronizedRootGroup; path = Absent; exceptions = (ignored); };
                ignored = { isa = PBXFileSystemSynchronizedBuildFileExceptionSet; target = lib; membershipExceptions = (Missing.swift); };
                detached = { isa = PBXFileSystemSynchronizedRootGroup; path = Absent; exceptions = (extension); };
                """
        ) { project, root in
            let folder = root.appending(path: "Host/Classes")
            try FileManager.default.createDirectory(
                at: folder.appending(path: "Nested"), withIntermediateDirectories: true)
            for path in [
                "AppOnly.swift", "Nested/Helper+Ext.swift", "Nested/Shared.swift", "Nested/Unused.mlmodel", "logo.png",
            ] {
                try Data().write(to: folder.appending(path: path))
            }
            let ext = try XCTUnwrap(
                Project.load(project, target: "Other", configuration: "Debug", sdk: "iphonesimulator").last)
            XCTAssertEqual(ext.sources.map(\.lastPathComponent), ["Main.swift", "Helper+Ext.swift", "Shared.swift"])
            XCTAssertEqual(
                ext.resources.map(\.lastPathComponent), ["Media.xcassets", "Localizable.strings", "logo.png"])
        }
    }

    func testRejectsUnsafeOrMissingSharedMembers() throws {
        for member in [
            "", "../Outside.swift", "Nested/../Outside.swift", "/Outside.swift", "Link/Outside.swift", "Missing.swift",
        ] {
            try fixture(
                groupChildren: "shared",
                extraObjects: """
                    shared = { isa = PBXFileSystemSynchronizedRootGroup; path = Classes; exceptions = (selected); };
                    selected = { isa = PBXFileSystemSynchronizedBuildFileExceptionSet; target = app; membershipExceptions = ("\(member)"); };
                    """
            ) { project, root in
                let folder = root.appending(path: "Classes")
                try FileManager.default.createDirectory(
                    at: folder.appending(path: "Nested"), withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(at: folder.appending(path: "Link"), withDestinationURL: root)
                try Data().write(to: root.appending(path: "Outside.swift"))
                try Data().write(to: folder.appending(path: "Outside.swift"))
                XCTAssertThrowsError(
                    try Project.load(project, target: nil, configuration: "Debug", sdk: "iphonesimulator")
                ) {
                    error in
                    guard case ProjectError.invalid = error else { return XCTFail("Unexpected error \(error)") }
                }
            }
        }
    }

    func testRejectsUnsupportedSharedMemberMetadataForSelectedTarget() throws {
        try fixture(
            groupChildren: "shared",
            extraObjects: """
                shared = { isa = PBXFileSystemSynchronizedRootGroup; path = Classes; exceptions = (selected); };
                selected = { isa = PBXFileSystemSynchronizedBuildFileExceptionSet; target = app; additionalCompilerFlagsByRelativePath = { Helper.swift = "-D DEBUG"; }; };
                """
        ) { project, _ in
            XCTAssertThrowsError(try Project.load(project, target: nil, configuration: "Debug", sdk: "iphonesimulator"))
            {
                error in
                XCTAssertTrue(String(describing: error).contains("additionalCompilerFlagsByRelativePath"))
            }
        }
    }

    func testReportsUnsupportedScriptAndSelectsPlatformFiles() throws {
        try fixture(appPhases: "sources, resources, frameworks, script") { project, _ in
            XCTAssertThrowsError(try Project.load(project, target: nil, configuration: "Debug", sdk: "macosx")) {
                error in
                guard case ProjectError.unsupported(let detail, _, _, _) = error else {
                    return XCTFail("Unexpected error \(error)")
                }
                XCTAssertTrue(detail.contains("PBXShellScriptBuildPhase (SwiftLint)"))
            }
        }
        try fixture(mainBuildFields: "platformFilters = (ios, tvos);") { project, _ in
            let mac = try Project.load(project, target: nil, configuration: "Debug", sdk: "macosx")
            let ios = try Project.load(project, target: nil, configuration: "Debug", sdk: "iphonesimulator")
            XCTAssertEqual(mac.last?.sources.count, 0)
            XCTAssertEqual(ios.last?.sources.map(\.lastPathComponent), ["Main.swift"])
        }
        try fixture(mainBuildFields: "platformFilter = unknown;") { project, _ in
            XCTAssertThrowsError(try Project.load(project, target: nil, configuration: "Debug", sdk: "macosx"))
        }
    }

    func testIOSAppSeparatesIntentDefinitionsFromTranslations() throws {
        try fixture(
            projectFields: "attributes = { CLASSPREFIX = SJ; };",
            sourceFiles: "mainBuild, intentBuild, plainBuild", extraObjects: intentObjects()
        ) { project, root in
            let app = try XCTUnwrap(
                Project.load(project, target: nil, configuration: "Debug", sdk: "iphonesimulator").last)
            XCTAssertEqual(
                app.sources.map(\.lastPathComponent),
                ["Main.swift", "Actions.intentdefinition", "Plain.intentdefinition"])
            XCTAssertEqual(
                app.intentDefinitions.map(\.path),
                [
                    root.appending(path: "Intents/Base.lproj/Actions.intentdefinition").path,
                    root.appending(path: "Plain.intentdefinition").path,
                ])
            XCTAssertEqual(app.resources.first?.path, root.appending(path: "Intents/fr-CA.lproj/Actions.strings").path)
            XCTAssertEqual(app.settings["CLASS_PREFIX"], "SJ")
        }
    }

    func testRejectsMalformedIntentVariantGroups() throws {
        for (children, translation) in [
            ("localized", "fr-CA.lproj/Actions.strings"),
            ("base, localized", "fr-CA.lproj/Actions.intentdefinition"),
            ("base, localized", "fr-CA.lproj/Other.strings"),
            ("base, localized", "de.lproj/Actions.strings"),
            ("base, localized", "Elsewhere/fr-CA.lproj/Actions.strings"),
            ("base, localized, localized", "fr-CA.lproj/Actions.strings"),
            ("base, localized", "fr-CA.lproj/Extra.swift"),
        ] {
            try fixture(sourceFiles: "mainBuild, intentBuild", extraObjects: intentObjects(children, translation)) {
                project, _ in
                XCTAssertThrowsError(
                    try Project.load(project, target: nil, configuration: "Debug", sdk: "iphonesimulator"))
            }
        }
    }

    func testOnlyAcceptsIntentSourcesOnSwiftIOSApplications() throws {
        for (appSources, libSources, sdk) in [
            ("mainBuild, intentBuild", "coreBuild", "macosx"),
            ("mainBuild", "coreBuild, plainBuild", "iphonesimulator"),
            ("coreBuild, plainBuild", "coreBuild", "iphonesimulator"),
            ("mainBuild, localizationBuild", "coreBuild", "iphonesimulator"),
        ] {
            try fixture(sourceFiles: appSources, librarySourceFiles: libSources, extraObjects: intentObjects()) {
                project, _ in
                XCTAssertThrowsError(try Project.load(project, target: nil, configuration: "Debug", sdk: sdk)) {
                    error in
                    guard case ProjectError.unsupported = error else { return XCTFail("Unexpected error \(error)") }
                }
            }
        }
    }

    private func intentObjects(
        _ children: String = "base, localized", _ translation: String = "fr-CA.lproj/Actions.strings"
    ) -> String {
        """
        folder = { isa = PBXGroup; path = Intents; children = (variants); };
        variants = { isa = PBXVariantGroup; name = Actions.intentdefinition; children = (\(children)); };
        base = { isa = PBXFileReference; name = Base; path = Base.lproj/Actions.intentdefinition; };
        localized = { isa = PBXFileReference; name = "fr-CA"; path = "\(translation)"; };
        plain = { isa = PBXFileReference; path = Plain.intentdefinition; };
        intentBuild = { isa = PBXBuildFile; fileRef = variants; };
        plainBuild = { isa = PBXBuildFile; fileRef = plain; settings = { ATTRIBUTES = (codegen); }; };
        """
    }

    func testStandaloneExtensionRequiresExplicitSimulatorSelection() throws {
        try fixture(
            otherType: "app-extension", otherPhases: "sources",
            sourceFiles: "mainBuild, intentBuild, plainBuild", extraObjects: intentObjects()
        ) { project, _ in
            func load(_ name: String?, sdk: String = "iphonesimulator") throws -> [BuildTarget] {
                try Project.load(project, target: name, configuration: "Debug", sdk: sdk)
            }
            XCTAssertEqual(try load(nil).last?.name, "Example App")
            let targets = try load("Other")
            XCTAssertEqual(targets.map(\.name), ["Other"])
            let root = try XCTUnwrap(targets.last)
            XCTAssertTrue(root.isApp)
            XCTAssertEqual(root.settings["WRAPPER_EXTENSION"], "appex")
            XCTAssertEqual(root.settings["EXECUTABLE_NAME"], "Other")
            XCTAssertEqual(root.settings["FULL_PRODUCT_NAME"], "Other.appex")
            XCTAssertEqual(root.settings["PRODUCT_BUNDLE_PACKAGE_TYPE"], "XPC!")
            XCTAssertEqual(root.settings["APPLICATION_EXTENSION_API_ONLY"], "YES")
            XCTAssertEqual(
                root.intentDefinitions.map(\.lastPathComponent), ["Actions.intentdefinition", "Plain.intentdefinition"])
            XCTAssertEqual(root.resources.map(\.lastPathComponent), ["Actions.strings"])
            for sdk in ["macosx", "iphoneos", "watchsimulator"] {
                XCTAssertThrowsError(try load("Other", sdk: sdk))
            }
        }
    }

    func testRejectsExtensionScriptsAndNonStaticDependencies() throws {
        try fixture(otherType: "app-extension", otherPhases: "sources, script") { project, _ in
            XCTAssertThrowsError(
                try Project.load(project, target: "Other", configuration: "Debug", sdk: "iphonesimulator")
            ) { error in
                XCTAssertTrue(String(describing: error).contains("PBXShellScriptBuildPhase (SwiftLint)"))
            }
        }
        try fixture(
            appFields: "dependencies = (extensionDep);", otherType: "app-extension", otherPhases: "sources",
            extraObjects: "extensionDep = { isa = PBXTargetDependency; target = other; };"
        ) { project, _ in
            XCTAssertThrowsError(
                try Project.load(project, target: nil, configuration: "Debug", sdk: "iphonesimulator")
            ) { error in
                XCTAssertTrue(String(describing: error).contains("Non-static target dependency Other"))
            }
        }
    }

    func testReportsAmbiguousApplicationAndMissingConfiguration() throws {
        try fixture(otherType: "application") { project, _ in
            XCTAssertThrowsError(try Project.load(project, target: nil, configuration: "Debug", sdk: "macosx")) {
                error in
                guard case ProjectError.target = error else { return XCTFail("Unexpected error \(error)") }
            }
            XCTAssertEqual(
                try Project.load(project, target: "Example App", configuration: "Debug", sdk: "macosx").last?.name,
                "Example App")
            XCTAssertThrowsError(
                try Project.load(project, target: "Example App", configuration: "Release", sdk: "macosx")
            ) { error in
                guard case ProjectError.configuration = error else { return XCTFail("Unexpected error \(error)") }
            }
        }
    }

    func testDetectsDependencyCycles() throws {
        try fixture(libraryFields: "dependencies = (appDep);") { project, _ in
            XCTAssertThrowsError(try Project.load(project, target: nil, configuration: "Debug", sdk: "macosx")) {
                error in
                guard case ProjectError.invalid(let detail, _, _) = error else {
                    return XCTFail("Unexpected error \(error)")
                }
                XCTAssertTrue(detail.contains("cycle"))
            }
        }
    }

    func testResolvesSDKRootAndVersionBeforeSettingsExpansion() throws {
        try fixture { project, _ in
            let app = try XCTUnwrap(
                Project.load(
                    project, target: nil, configuration: "Debug", sdk: "macosx",
                    sdkRoot: "/Developer/SDKs/MacOSX SDK.sdk", sdkVersion: "26.0"
                ).last)
            XCTAssertEqual(app.settings["SDK_HEADER"], "/Developer/SDKs/MacOSX SDK.sdk/usr/include")
            XCTAssertEqual(app.settings["SDK_BUILD"], "macosx26.0")
            XCTAssertEqual(app.settings["DEVELOPMENT_LANGUAGE"], "fr")
        }
    }

    func testResolvesAndDeduplicatesLocalSwiftPackageProducts() throws {
        try fixture(
            appFields: "packageProductDependencies = (declared, linked);",
            projectFields: "packageReferences = (local, remote);",
            frameworkFiles: "appKitBuild, libBuild, packageBuild",
            extraObjects: """
                local = { isa = XCLocalSwiftPackageReference; relativePath = "Packages/Example Package"; };
                remote = { isa = XCRemoteSwiftPackageReference; repositoryURL = "https://example.com/remote.git"; };
                declared = { isa = XCSwiftPackageProductDependency; productName = Explicit; package = local; };
                linked = { isa = XCSwiftPackageProductDependency; productName = Inferred; };
                packageBuild = { isa = PBXBuildFile; productRef = linked; };
                """
        ) { project, root in
            let app = try XCTUnwrap(Project.load(project, target: nil, configuration: "Debug", sdk: "macosx").last)
            let directory = root.appending(path: "Packages/Example Package")
            XCTAssertEqual(
                app.packages,
                [
                    LocalProduct(directory: directory, product: "Explicit"),
                    LocalProduct(directory: directory, product: "Inferred"),
                ])
        }
    }

    func testDefersVisibleWrapperPackagesWithManifestsToTheProductResolver() throws {
        try fixture(
            appFields: "packageProductDependencies = (dependency);",
            projectFields: "packageReferences = ();", groupChildren: "modules, otherFolder",
            extraObjects: """
                modules = { isa = PBXFileReference; sourceTree = SOURCE_ROOT; lastKnownFileType = wrapper; path = Modules; };
                otherFolder = { isa = PBXFileReference; explicitFileType = wrapper; path = Extras; };
                detached = { isa = PBXFileReference; lastKnownFileType = wrapper; path = Detached; };
                dependency = { isa = XCSwiftPackageProductDependency; productName = Support; };
                """
        ) { project, root in
            func load() throws -> [LocalProduct] {
                try Project.load(project, target: nil, configuration: "Debug", sdk: "iphonesimulator").flatMap(
                    \.packages)
            }
            func package(_ name: String) throws -> URL {
                let directory = root.appending(path: name, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try Data().write(to: directory.appending(path: "Package.swift"))
                return directory
            }
            _ = try package("Detached")
            XCTAssertThrowsError(try load())
            let modules = try package("Modules")
            XCTAssertEqual(try load(), [LocalProduct(directory: modules, product: "Support")])
            let extras = try package("Extras")
            XCTAssertEqual(try load(), [LocalProduct(candidates: [extras, modules], product: "Support")])
        }
    }

    func testReadsRemoteAndDefersUnqualifiedLocalProductsToManifestEvaluation() throws {
        try fixture(
            appFields: "packageProductDependencies = (dependency);",
            projectFields: "packageReferences = (remote);",
            extraObjects: """
                remote = { isa = XCRemoteSwiftPackageReference; repositoryURL = "https://example.com/Remote.git";
                    requirement = { kind = upToNextMinorVersion; minimumVersion = 1.2.0; }; };
                dependency = { isa = XCSwiftPackageProductDependency; productName = External; package = remote; };
                """
        ) { project, _ in
            let app = try Project.load(project, target: nil, configuration: "Debug", sdk: "macosx").last
            let remote = RemotePackage(
                location: "https://example.com/Remote.git", requirement: .range("1.2.0", below: "1.3.0"))
            XCTAssertEqual(remote.identity, "remote")
            XCTAssertEqual(app?.packages, [LocalProduct(remotes: [remote], product: "External")])
        }
        try fixture(
            appFields: "packageProductDependencies = (dependency);",
            projectFields: "packageReferences = (first, second);",
            extraObjects: """
                first = { isa = XCLocalSwiftPackageReference; relativePath = Packages/First; };
                second = { isa = XCLocalSwiftPackageReference; relativePath = Packages/Second; };
                dependency = { isa = XCSwiftPackageProductDependency; productName = Ambiguous; };
                """
        ) { project, root in
            let targets = try Project.load(project, target: nil, configuration: "Debug", sdk: "macosx")
            let product = try XCTUnwrap(targets.last?.packages.first)
            XCTAssertEqual(product.product, "Ambiguous")
            XCTAssertEqual(product.candidates, ["First", "Second"].map { root.appending(path: "Packages/" + $0) })
        }
    }

    private func fixture(
        appFields: String = "",
        appPhases: String = "sources, resources, frameworks",
        mainBuildFields: String = "",
        otherType: String? = nil,
        otherPhases: String = "",
        libraryFields: String = "",
        libraryPath: String = "libCore.a",
        projectFields: String = "",
        groupChildren: String = "",
        frameworkFiles: String = "appKitBuild, libBuild",
        sourceFiles: String = "mainBuild",
        librarySourceFiles: String = "coreBuild",
        extraObjects: String = "",
        run: (URL, URL) throws -> Void
    ) throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "XBB Project \(UUID())", directoryHint: .isDirectory)
        let project = root.appending(path: "Sample.xcodeproj", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let pbx = """
            // !$*UTF8*$!
            {
                archiveVersion = 1;
                objectVersion = 77;
                objects = {
                    project = { isa = PBXProject; mainGroup = root; targets = (app, lib\(otherType == nil ? "" : ", other")); buildConfigurationList = projectList; developmentRegion = fr; \(projectFields) };
                    root = { isa = PBXGroup; sourceTree = "<group>"; children = (files, core, appProduct, libProduct, appKit, \(groupChildren)); };
                    files = { isa = PBXGroup; name = VirtualName; path = Files; sourceTree = "<group>"; children = (main, catalog, localizations); };
                    main = { isa = PBXFileReference; sourceTree = "<group>"; path = Main.swift; };
                    catalog = { isa = PBXFileReference; sourceTree = "<group>"; path = Media.xcassets; };
                    localizations = { isa = PBXVariantGroup; name = Localizable.strings; sourceTree = "<group>"; children = (english); };
                    english = { isa = PBXFileReference; sourceTree = "<group>"; path = en.lproj/Localizable.strings; };
                    core = { isa = PBXFileReference; sourceTree = SOURCE_ROOT; path = Core.c; };
                    appKit = { isa = PBXFileReference; sourceTree = SDKROOT; path = System/Library/Frameworks/AppKit.framework; };
                    appProduct = { isa = PBXFileReference; sourceTree = BUILT_PRODUCTS_DIR; path = "Example App.app"; };
                    libProduct = { isa = PBXFileReference; sourceTree = BUILT_PRODUCTS_DIR; path = \(libraryPath); };
                    app = { isa = PBXNativeTarget; name = "Example App"; productType = "com.apple.product-type.application"; productReference = appProduct; buildConfigurationList = appList; buildPhases = (\(appPhases)); \(appFields) };
                    lib = { isa = PBXNativeTarget; name = Core; productType = "com.apple.product-type.library.static"; productReference = libProduct; buildConfigurationList = libList; buildPhases = (libSources); \(libraryFields) };
                    other = { isa = PBXNativeTarget; name = Other; productType = "com.apple.product-type.\(otherType ?? "application")"; buildConfigurationList = appList; buildPhases = (\(otherPhases)); };
                    sources = { isa = PBXSourcesBuildPhase; files = (\(sourceFiles)); };
                    resources = { isa = PBXResourcesBuildPhase; files = (catalogBuild, localizationBuild); };
                    frameworks = { isa = PBXFrameworksBuildPhase; files = (\(frameworkFiles)); };
                    script = { isa = PBXShellScriptBuildPhase; name = SwiftLint; files = (); shellScript = "exit 0"; };
                    libSources = { isa = PBXSourcesBuildPhase; files = (\(librarySourceFiles)); };
                    appDep = { isa = PBXTargetDependency; target = app; };
                    mainBuild = { isa = PBXBuildFile; fileRef = main; \(mainBuildFields) };
                    catalogBuild = { isa = PBXBuildFile; fileRef = catalog; };
                    localizationBuild = { isa = PBXBuildFile; fileRef = localizations; };
                    appKitBuild = { isa = PBXBuildFile; fileRef = appKit; };
                    libBuild = { isa = PBXBuildFile; fileRef = libProduct; };
                    coreBuild = { isa = PBXBuildFile; fileRef = core; };
                    projectList = { isa = XCConfigurationList; buildConfigurations = (projectDebug); };
                    appList = { isa = XCConfigurationList; buildConfigurations = (appDebug); };
                    libList = { isa = XCConfigurationList; buildConfigurations = (libDebug); };
                    projectDebug = { isa = XCBuildConfiguration; name = Debug; buildSettings = {
                        PRODUCT_NAME = "$(TARGET_NAME)";
                        SDKROOT = iphoneos;
                        SUPPORTED_PLATFORMS = "macosx iphoneos iphonesimulator";
                        OTHER_SWIFT_FLAGS = "-D BASE";
                        "OTHER_SWIFT_FLAGS[sdk=macosx*]" = "$(inherited) -D MAC";
                        "OTHER_SWIFT_FLAGS[sdk=iphoneos*]" = "$(inherited) -D DEVICE";
                    }; };
                    appDebug = { isa = XCBuildConfiguration; name = Debug; buildSettings = {
                        INFOPLIST_FILE = "$(SRCROOT)/Synced/Info.plist";
                        APP_PATH = "${PROJECT_DIR}/$(PRODUCT_NAME).app";
                        SDK_HEADER = "$(SDKROOT)/usr/include";
                        SDK_BUILD = "$(SDK_NAME)";
                        OTHER_SWIFT_FLAGS = ("$(inherited)", "-DSPACE=two words", "-D", APP);
                    }; };
                    libDebug = { isa = XCBuildConfiguration; name = Debug; buildSettings = {}; };
                    \(extraObjects)
                };
                rootObject = project;
            }
            """
        try pbx.write(to: project.appending(path: "project.pbxproj"), atomically: true, encoding: .utf8)
        try run(project, root)
    }
}
