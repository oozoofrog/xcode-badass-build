import Foundation
import XCTest

@testable import XBB

/// Local repositories stand in for remote ones. No test uses the network.
final class RemotePackageTests: XCTestCase {
    private struct Fixture {
        let root: URL
        var project: URL { root.appending(path: "App.xcodeproj") }
        var resolved: URL {
            project.appending(path: "project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
        }

        func write(_ path: String, _ text: String) throws {
            let file = root.appending(path: path)
            try mkdir(file.deletingLastPathComponent())
            try Data(text.utf8).write(to: file)
        }

        func commit(_ name: String, manifest: String, source: String) throws -> String {
            let repository = "Repositories/\(name)"
            try write(
                repository + "/Package.swift", "// swift-tools-version: 6.0\nimport PackageDescription\n" + manifest)
            try write(repository + "/Sources/\(name)/Source.swift", source)
            let git = Git(directory: root.appending(path: repository))
            _ = try git.run(["init", "--quiet"])
            _ = try git.run(["add", "."])
            _ = try git.run([
                "-c", "user.name=XBB", "-c", "user.email=xbb@localhost", "commit", "--quiet", "--no-gpg-sign", "-m",
                name,
            ])
            return try git.run(["rev-parse", "HEAD"])
        }

        func app(
            version: [String: String], repository: String? = nil, local: String? = nil,
            members: [[String: String]] = [["product-name": "Online", "package": "Online"]]
        ) throws {
            let online = root.appending(path: "Repositories/Online").absoluteString
            var packages: [[String: Any]] = [
                ["kind": "remote", "repository": repository ?? online, "version": version]
            ]
            if let local { packages.append(["kind": "local", "path": local]) }
            let document: [String: Any] = [
                "configurations": ["Debug", "Release"],
                "packages": packages,
                "files": [["path": "main.swift", "target-membership": ["Client/compile-sources"]]],
                "targets": [
                    [
                        "name": "Client", "product-type": "application", "product": "Products/Client.app",
                        "build-phases": ["compile-sources", "frameworks"],
                        "package-product-members": members,
                    ]
                ],
                "build-settings": [
                    "MACOSX_DEPLOYMENT_TARGET": "14.0", "PRODUCT_BUNDLE_IDENTIFIER": "org.example.Client",
                    "SWIFT_VERSION": "6", "SDKROOT": "macosx",
                ],
            ]
            try mkdir(project)
            try JSONSerialization.data(withJSONObject: document).write(to: project.appending(path: "project.xcproj"))
            try write("main.swift", "import Online\nprint(answer())")
        }

        func pin(
            _ states: [String: [String: String]], format: Int = 3, kind: String = "remoteSourceControl",
            in file: URL? = nil
        ) throws {
            let resolved = file ?? resolved
            let pins = states.map { name, state -> [String: Any] in
                [
                    "identity": name.lowercased(), "kind": kind,
                    "location": root.appending(path: "Repositories/\(name)").absoluteString, "state": state,
                ]
            }
            try mkdir(resolved.deletingLastPathComponent())
            try JSONSerialization.data(withJSONObject: ["version": format, "pins": pins]).write(to: resolved)
        }

        func options(_ command: String = "build", flags: [String] = []) throws -> Options {
            try Options(
                [
                    command, "--project", project.path, "--target", "Client", "--sdk", "macosx",
                    "--state-dir", root.appending(path: "state").path, "--build-dir", root.appending(path: "out").path,
                ] + flags)
        }
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "XBB remote package \(UUID())")
            .resolvingSymlinksInPath()
        try mkdir(root)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return Fixture(root: root)
    }

    private let shared = """
        let package = Package(name: "Shared", products: [.library(name: "Shared", targets: ["Shared"])],
            targets: [.target(name: "Shared")])
        """
    private let online = """
        let package = Package(name: "Online", products: [.library(name: "Online", targets: ["Online"])],
            dependencies: [.package(url: "https://example.invalid/Shared.git", from: "2.0.0")],
            targets: [.target(name: "Online", dependencies: ["Shared"])])
        """

    @MainActor func testBuildsTheTransitiveGraphAtPinnedCommitsAndFollowsANewPin() async throws {
        let f = try fixture()
        try f.app(version: ["up-to-next-major-version": "1.2.0"])
        let base = try f.commit("Shared", manifest: shared, source: "public let base = 40")
        let old = try f.commit(
            "Online", manifest: online, source: "import Shared\npublic func answer() -> Int { base + 2 }")
        let new = try f.commit(
            "Online", manifest: online, source: "import Shared\npublic func answer() -> Int { base + 3 }")
        // Neither pinned commit is the newest state of its repository.
        _ = try f.commit("Shared", manifest: "#error(\"not pinned\")", source: "#error(\"not pinned\")")
        _ = try f.commit("Online", manifest: "#error(\"not pinned\")", source: "#error(\"not pinned\")")
        let runner = Runner(directory: f.root, verbose: false)
        for (revision, version, expected) in [(old, "1.2.0", "42"), (new, "1.9.1", "43"), (old, "1.2.0", "42")] {
            try f.pin([
                "Online": ["revision": revision, "version": version], "Shared": ["revision": base, "version": "2.0.0"],
            ])
            let check = try WorkspacePreflight.inspect(
                f.options("inspect", flags: ["--preflight", "--evaluate-packages"]))
            XCTAssertTrue(check.ready, check.review)
            let app = try await build(f.options())
            try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
            let binary = app.appending(path: "Contents/MacOS/Client")
            XCTAssertEqual(try runner.execute(binary.path, [], capture: true), expected)
        }

        // An edited checkout is replaced by the pinned commit.
        let checkouts = try XCTUnwrap(FileManager.default.enumerator(at: f.root, includingPropertiesForKeys: nil))
        let copies = checkouts.compactMap { $0 as? URL }.filter {
            $0.path.contains("/checkouts/\(old)/") && $0.path.hasSuffix("/online/Sources/Online/Source.swift")
        }
        XCTAssertFalse(copies.isEmpty)
        for file in copies { try Data("public func answer() -> Int { 0 }".utf8).write(to: file) }
        let app = try await build(f.options())
        XCTAssertEqual(
            try runner.execute(app.appending(path: "Contents/MacOS/Client").path, [], capture: true), "42")

        // Xcode uses the workspace's pins for a project in a workspace.
        let workspace = f.root.appending(path: "Client.xcworkspace")
        try f.write(
            "Client.xcworkspace/contents.xcworkspacedata",
            #"<Workspace><FileRef location="group:App.xcodeproj"/></Workspace>"#)
        try f.pin(
            ["Online": ["revision": new, "version": "1.9.1"], "Shared": ["revision": base, "version": "2.0.0"]],
            in: workspace.appending(path: "xcshareddata/swiftpm/Package.resolved"))
        let member = try await build(
            Options([
                "build", "--workspace", workspace.path, "--target", "Client", "--sdk", "macosx",
                "--build-dir", f.root.appending(path: "out").path,
            ]))
        XCTAssertEqual(
            try runner.execute(member.appending(path: "Contents/MacOS/Client").path, [], capture: true), "43")
    }

    @MainActor func testPreflightOnlyBorrowsCleanPinnedCheckoutsWithCachedManifests() async throws {
        let f = try fixture()
        try f.app(version: ["version": "1.2.0"])
        let base = try f.commit("Shared", manifest: shared, source: "public let base = 40")
        let revision = try f.commit(
            "Online", manifest: online, source: "import Shared\npublic func answer() -> Int { base + 2 }")
        try f.pin([
            "Online": ["revision": revision, "version": "1.2.0"], "Shared": ["revision": base, "version": "2.0.0"],
        ])
        _ = try await build(f.options())
        let request = try f.options("inspect", flags: ["--preflight", "--evaluate-packages"])
        let checkout = stateDirectory(for: request.output).appending(path: "manifests/checkouts/\(revision)/online")
        let index = checkout.appending(path: ".git/index")
        let original = try Data(contentsOf: index)
        func inspect(_ count: Int) throws {
            let trace = BuildTrace([])
            let plan = try Runner.$fallbackTrace.withValue(trace) { try WorkspacePreflight.inspect(request) }
            XCTAssertTrue(plan.ready, plan.review)
            XCTAssertEqual(trace.snapshot().0.filter { $0.tool == "swift-package" }.count, count)
            XCTAssertEqual(try Data(contentsOf: index), original)
        }
        try inspect(0)
        let extra = checkout.appending(path: "untracked")
        try Data("sentinel".utf8).write(to: extra)
        try inspect(1)
        XCTAssertEqual(try Data(contentsOf: extra), Data("sentinel".utf8))
        try Data("untracked\n".utf8).write(to: checkout.appending(path: ".git/info/exclude"))
        try inspect(1)
        XCTAssertEqual(try Data(contentsOf: extra), Data("sentinel".utf8))
        try FileManager.default.removeItem(at: extra)
        try inspect(0)
        let manifest = checkout.appending(path: "Package.swift")
        try Data("INVALID".utf8).write(to: manifest)
        try inspect(1)
        XCTAssertEqual(try Data(contentsOf: manifest), Data("INVALID".utf8))
        try f.pin(["Online": ["revision": revision, "version": "1.2.1"]])
        let refused = try WorkspacePreflight.inspect(request)
        XCTAssertFalse(refused.ready)
        XCTAssertTrue(refused.checks.first?.detail?.contains("does not satisfy") == true, refused.review)
    }

    @MainActor func testPinnedPackageWithACommandLineTargetReusesItsManifest() async throws {
        let f = try fixture()
        try f.app(version: ["version": "1.2.0"])
        try f.write("Repositories/Online/Sources/CommandLine/main.swift", "print(42)")
        let manifest = """
            let package = Package(name: "Online", products: [
                .executable(name: "tool", targets: ["CommandLine"]),
                .library(name: "Online", targets: ["Online"])
            ], targets: [.target(name: "Online"), .executableTarget(name: "CommandLine")])
            """
        let revision = try f.commit("Online", manifest: manifest, source: "public func answer() -> Int { 42 }")
        try f.pin(["Online": ["revision": revision, "version": "1.2.0"]])
        let request = try f.options("inspect", flags: ["--preflight", "--evaluate-packages"])
        func evaluations() throws -> Int {
            let trace = BuildTrace([])
            let result = try Runner.$fallbackTrace.withValue(trace) { try WorkspacePreflight.inspect(request) }
            XCTAssertTrue(result.ready, result.review)
            return trace.snapshot().0.filter { $0.tool == "swift-package" }.count
        }
        XCTAssertEqual(try evaluations(), 1)
        _ = try await build(f.options())
        XCTAssertEqual(try evaluations(), 0)
        let denied = try WorkspacePreflight.inspect(f.options("inspect", flags: ["--preflight"]))
        XCTAssertFalse(denied.ready)
        XCTAssertEqual(denied.checks.first?.request, .packageConsent)
    }

    @MainActor func testPBXPreflightFindsThePinnedCheckoutBesideAnUnrelatedGraphCache() async throws {
        let f = try fixture()
        let revision = try f.commit("Shared", manifest: shared, source: "public let value = 42")
        try f.pin(["Shared": ["revision": revision, "version": "2.0.0"]])
        let location = f.root.appending(path: "Repositories/Shared").absoluteString
        try f.write("main.swift", "import Shared\nprint(value)")
        try f.write(
            "App.xcodeproj/project.pbxproj",
            """
            { rootObject = p; objects = {
                p = { isa = PBXProject; mainGroup = g; targets = (app); buildConfigurationList = list;
                    packageReferences = (remote); };
                g = { isa = PBXGroup; };
                list = { isa = XCConfigurationList; buildConfigurations = (debug); };
                debug = { isa = XCBuildConfiguration; name = Debug; buildSettings = {
                    SDKROOT = macosx; MACOSX_DEPLOYMENT_TARGET = 14.0; SWIFT_VERSION = 6;
                    PRODUCT_BUNDLE_IDENTIFIER = org.example.Client; }; };
                app = { isa = PBXNativeTarget; name = Client; productType = "com.apple.product-type.application";
                    buildConfigurationList = list; buildPhases = (src); packageProductDependencies = (shared); };
                remote = { isa = XCRemoteSwiftPackageReference; repositoryURL = "\(location)";
                    requirement = { kind = exactVersion; version = 2.0.0; }; };
                shared = { isa = XCSwiftPackageProductDependency; package = remote; productName = Shared; };
                src = { isa = PBXSourcesBuildPhase; files = (input); };
                input = { isa = PBXBuildFile; fileRef = main; };
                main = { isa = PBXFileReference; path = main.swift; sourceTree = SOURCE_ROOT; };
            }; }
            """)
        _ = try await build(f.options())
        let request = try f.options("inspect", flags: ["--preflight", "--evaluate-packages"])
        let state = stateDirectory(for: request.output)
        let manifests = state.appending(path: "manifests")
        let tools = try TuningGraph(f.options("inspect"), scratch: manifests).tools
        let key = try digest([locationKey(f.project), request.configuration, tools.identity])
        let graph = state.appending(path: key).appending(path: "manifests")
        try mkdir(graph)
        let checkout = manifests.appending(path: "checkouts/\(revision)/shared")
        let index = checkout.appending(path: ".git/index")
        let original = try Data(contentsOf: index)
        func evaluations() throws -> Int {
            let trace = BuildTrace([])
            let result = try Runner.$fallbackTrace.withValue(trace) { try WorkspacePreflight.inspect(request) }
            XCTAssertTrue(result.ready, result.review)
            return trace.snapshot().0.filter { $0.tool == "swift-package" }.count
        }
        XCTAssertEqual(try evaluations(), 0)
        let extra = checkout.appending(path: "untracked")
        try Data("sentinel".utf8).write(to: extra)
        XCTAssertEqual(try evaluations(), 1)
        XCTAssertEqual(try Data(contentsOf: extra), Data("sentinel".utf8))
        XCTAssertEqual(try Data(contentsOf: index), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: graph.path), [])
    }

    func testVerifyEachCheckoutOncePerPlanButCheckEveryRequirement() throws {
        let f = try fixture()
        let revision = try f.commit("Shared", manifest: shared, source: "public let number = 1")
        try f.pin(["Shared": ["revision": revision, "version": "2.0.0"]])
        let repository = f.root.appending(path: "Repositories/Shared").absoluteString
        let cache = f.root.appending(path: "checkouts")
        let clones = f.root.appending(path: "empty")
        let reference = RemotePackage(location: repository, requirement: .exact("2.0.0"))
        let directory = try RemotePackages(project: f.project, directory: cache, clones: clones).checkout(reference)
        let trace = BuildTrace([], reporting: true)
        let plan = RemotePackages(project: f.project, directory: cache, clones: clones, trace: trace)
        XCTAssertEqual(try plan.checkout(reference), directory)
        XCTAssertEqual(
            try plan.checkout(RemotePackage(location: repository, requirement: .revision(revision))), directory)
        XCTAssertThrowsError(try plan.checkout(RemotePackage(location: repository, requirement: .exact("3.0.0"))))
        XCTAssertEqual(trace.snapshot().0.map(\.tool), ["git"])

        let added = directory.appending(path: "untracked")
        try Data("unexpected".utf8).write(to: added)
        _ = try RemotePackages(project: f.project, directory: cache, clones: clones).checkout(reference)
        XCTAssertFalse(FileManager.default.fileExists(atPath: added.path))
        let clean = "# branch.oid \(revision)\n# branch.head (detached)"
        XCTAssertTrue(RemotePackages.clean(clean, at: revision))
        XCTAssertFalse(RemotePackages.clean(clean, at: "wrong"))
        XCTAssertFalse(RemotePackages.clean(clean + "\n? unexpected", at: revision))
        XCTAssertFalse(RemotePackages.clean(clean + "\n1 .M changed", at: revision))
        XCTAssertFalse(RemotePackages.clean("", at: revision))
    }

    @MainActor func testNestedProjectUsesItsLocalPackagePinUntilXcodeWritesItsOwn() async throws {
        let parent = try fixture()
        let child = Fixture(root: parent.root.appending(path: "Apps/Example"))
        // SwiftPM's dump-package records a local source-control path literally,
        // including spaces. The corresponding pin contains a file URL.
        let remote = parent.root.appending(path: "Repositories/Shared").path
        let first = try parent.commit("Shared", manifest: shared, source: "public let base = 41")
        let second = try parent.commit("Shared", manifest: shared, source: "public let base = 42")
        try parent.write(
            "Package.swift",
            """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name:"Root", products:[.library(name:"Online",targets:["Online"])],
                dependencies:[.package(url:"\(remote)",from:"2.0.0")],
                targets:[.target(name:"Online", dependencies:[.product(name:"Shared",package:"Shared")])])
            """)
        try parent.write("Sources/Online/Code.swift", "import Shared\npublic func answer() -> Int { base }")
        try child.app(version: ["version": "1.0.0"])
        let file = child.project.appending(path: "project.xcproj")
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        document["packages"] = [["kind": "local", "path": "../.."]]
        var targets = try XCTUnwrap(document["targets"] as? [[String: Any]])
        targets[0]["package-product-members"] = [["product-name": "Online"]]
        document["targets"] = targets
        try JSONSerialization.data(withJSONObject: document).write(to: file)
        let primary = parent.root.appending(path: "Package.resolved")
        let runner = Runner(directory: child.root, verbose: false)
        func preflight() throws -> WorkspacePreflight {
            try WorkspacePreflight.inspect(child.options("inspect", flags: ["--preflight", "--evaluate-packages"]))
        }
        func run(_ value: String) async throws {
            let check = try preflight()
            XCTAssertTrue(check.ready, check.review)
            let app = try await build(child.options())
            XCTAssertEqual(
                try runner.execute(app.appending(path: "Contents/MacOS/Client").path, [], capture: true), value)
        }
        XCTAssertFalse(try preflight().ready)
        try parent.pin(["Shared": ["revision": first, "version": "1.0.0"]], in: primary)
        XCTAssertFalse(try preflight().ready)
        let fork = Fixture(root: parent.root.appending(path: "Other"))
        try fork.pin(["Shared": ["revision": first, "version": "2.0.0"]], in: primary)
        let mismatch = try preflight()
        XCTAssertFalse(mismatch.ready)
        let detail = try XCTUnwrap(mismatch.checks.first?.detail)
        XCTAssertTrue(detail.contains("does not satisfy"), detail)
        try parent.pin(["Shared": ["revision": first, "version": "2.0.0"]], in: primary)
        let contents = try Data(contentsOf: primary)
        try await run("41")
        XCTAssertFalse(FileManager.default.fileExists(atPath: child.resolved.path))
        try parent.pin([:], in: child.resolved)
        XCTAssertFalse(try preflight().ready)
        try parent.pin(["Shared": ["revision": second, "version": "2.1.0"]], in: child.resolved)
        try await run("42")
        XCTAssertEqual(try Data(contentsOf: primary), contents)
        let workspace = parent.root.appending(path: "Group.xcworkspace")
        try parent.write(
            "Group.xcworkspace/contents.xcworkspacedata",
            #"<Workspace><FileRef location="group:Apps/Example/App.xcodeproj"/></Workspace>"#)
        let flags = [
            "inspect", "--workspace", workspace.path, "--target", "Client", "--sdk", "macosx",
            "--preflight", "--evaluate-packages",
        ]
        let missing = try WorkspacePreflight.inspect(Options(flags))
        XCTAssertFalse(missing.ready, missing.review)
        XCTAssertEqual(NativeResult(preflight: missing), .packageResolution)
        try parent.pin(
            ["Shared": ["revision": first, "version": "2.0.0"]],
            in: workspace.appending(path: "xcshareddata/swiftpm/Package.resolved"))
        let own = try WorkspacePreflight.inspect(Options(flags))
        XCTAssertTrue(own.ready, own.review)
    }

    func testPackageSourceControlLocationsAndLocalRepositoryCase() throws {
        for raw in [#""https://example.invalid/Kit.git""#, #"{"urlString":"https://example.invalid/Kit.git"}"#] {
            let data = Data(#"{"identity":"kit","location":{"remote":[\#(raw)]}}"#.utf8)
            let source = try JSONDecoder().decode(PackageManifest.Dependency.Source.self, from: data)
            XCTAssertEqual(source.location?.remote?.first?.urlString, "https://example.invalid/Kit.git")
        }
        XCTAssertNotEqual(RemotePackage.repository("file:///One/Kit"), RemotePackage.repository("file:///one/Kit"))
    }

    func testUnqualifiedProductsRequireOneOwnerAcrossLocalAndPinnedPackages() throws {
        let f = try fixture()
        let revision = try f.commit(
            "Online", manifest: shared.replacingOccurrences(of: "Shared", with: "Online"),
            source: "public func answer() -> Int { 42 }")
        try f.app(
            version: ["revision": revision], local: "Kit",
            members: [["product-name": "Online"], ["product-name": "Shared"]])
        let header = "// swift-tools-version: 6.0\nimport PackageDescription\n"
        try f.write("Kit/Package.swift", header + shared)
        try f.write("Kit/Sources/Shared/Source.swift", "public let base = 1")
        let flags = ["--preflight", "--evaluate-packages"]
        func inspect() throws -> WorkspacePreflight {
            try WorkspacePreflight.inspect(f.options("inspect", flags: flags))
        }
        let unpinned = try inspect()
        XCTAssertFalse(unpinned.ready)
        XCTAssertTrue(unpinned.checks.first?.detail?.contains("Package.resolved") == true, unpinned.review)
        try f.pin(["Online": ["revision": revision]])
        let ready = try inspect()
        XCTAssertTrue(ready.ready, ready.review)
        try f.write(
            "Kit/Package.swift",
            header
                + shared.replacingOccurrences(
                    of: "products: [", with: #"products: [.library(name: "Online", targets: ["Shared"]),"#))
        let conflict = try inspect()
        XCTAssertFalse(conflict.ready)
        XCTAssertTrue(conflict.checks.first?.detail?.contains("Ambiguous owners") == true, conflict.review)
    }

    func testLocalAndRemoteDeclarationsWithOneIdentityAreAmbiguous() throws {
        let f = try fixture()
        for member in [["product-name": "Online"], ["product-name": "Online", "package": "Online"]] {
            try f.app(version: ["version": "1.0.0"], local: "Online", members: [member])
            let check = try WorkspacePreflight.inspect(
                f.options("inspect", flags: ["--preflight", "--evaluate-packages"]))
            XCTAssertFalse(check.ready)
            XCTAssertTrue(check.checks.first?.detail?.contains("Ambiguous local and remote") == true, check.review)
        }
    }

    func testAnUnusedRemoteDependencyNeedsNoPin() throws {
        let f = try fixture()
        try f.app(version: ["version": "1.2.0"], local: "Kit", members: [["product-name": "Online", "package": "Kit"]])
        try f.write(
            "Kit/Package.swift",
            """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "Kit", products: [.library(name: "Online", targets: ["Online"])],
                dependencies: [.package(path: "../Base"), .package(url: "https://example.invalid/Extra.git", from: "1.0.0")],
                targets: [.target(name: "Online", dependencies: ["Base"]),
                          .testTarget(name: "KitTests", dependencies: [.product(name: "Extra", package: "Extra")])])
            """)
        try f.write("Kit/Sources/Online/Source.swift", "import Base")
        try f.write(
            "Base/Package.swift",
            "// swift-tools-version: 6.0\nimport PackageDescription\n"
                + shared.replacingOccurrences(of: "Shared", with: "Base"))
        try f.write("Base/Sources/Base/Source.swift", "public let base = 1")
        let check = try WorkspacePreflight.inspect(f.options("inspect", flags: ["--preflight", "--evaluate-packages"]))
        XCTAssertTrue(check.ready, check.review)
    }

    func testRequiresAPinThatSatisfiesTheProject() throws {
        let f = try fixture()
        let base = try f.commit("Shared", manifest: shared, source: "public let base = 40")
        let commit = try f.commit(
            "Online", manifest: online, source: "import Shared\npublic func answer() -> Int { base }")
        func reason(_ request: ProjectError.Request? = nil) throws -> String? {
            let check = try WorkspacePreflight.inspect(
                f.options("inspect", flags: ["--preflight", "--evaluate-packages"]))
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appending(path: "out").path))
            XCTAssertEqual(check.checks.first?.request, request, check.review)
            if request == .packageResolution {
                XCTAssertEqual(NativeResult(preflight: check), .packageResolution)
                XCTAssertNil(check.legacyOutput.checks.first?.request)
            }
            return check.ready ? nil : check.checks.first?.detail ?? ""
        }
        func pin(_ state: [String: String], format: Int = 3, kind: String = "remoteSourceControl") throws {
            try f.pin(
                ["Online": state.merging(["revision": commit]) { old, _ in old }, "Shared": ["revision": base]],
                format: format, kind: kind)
        }
        try f.app(version: ["version": "1.2.0"])
        XCTAssertTrue(try XCTUnwrap(reason(.packageResolution)).contains("without"))
        try mkdir(f.resolved.deletingLastPathComponent())
        try FileManager.default.createSymbolicLink(at: f.resolved, withDestinationURL: f.root.appending(path: "absent"))
        XCTAssertTrue(try XCTUnwrap(reason()).contains("Cannot read"))
        try FileManager.default.removeItem(at: f.resolved)
        try f.pin(["Shared": ["revision": base]])
        XCTAssertTrue(try XCTUnwrap(reason(.packageResolution)).contains("not in Package.resolved"))
        try f.pin(["Online": ["revision": commit, "version": "1.2.0"]])
        XCTAssertTrue(try XCTUnwrap(reason(.packageResolution)).contains("package shared is not in Package.resolved"))
        try pin(["version": "1.2.0"], format: 1)
        XCTAssertTrue(try XCTUnwrap(reason()).contains("Package.resolved version 1"))
        try pin(["version": "1.2.0"], kind: "registry")
        XCTAssertTrue(try XCTUnwrap(reason()).contains("not pinned to a Git commit"))
        try pin(["version": "1.2.0", "revision": "--upload-pack=touch"])
        XCTAssertTrue(try XCTUnwrap(reason()).contains("not pinned to a Git commit"))
        try pin(["version": "1.2.0", "revision": String(repeating: "0", count: 40)])
        XCTAssertTrue(try XCTUnwrap(reason()).contains("Cannot fetch Swift package online"))

        for (requirement, state, current) in [
            (["version": "1.2.0"], ["version": "1.2.0"], true),
            (["version": "1.2.1"], ["version": "1.2.0"], false),
            (["branch": "main"], ["branch": "main"], true),
            (["branch": "main"], ["version": "1.2.0"], false),
            (["revision": commit], [:], true),
            (["revision": base], [:], false),
            (["up-to-next-major-version": "1.2.0"], ["version": "1.10.0"], true),
            (["up-to-next-major-version": "1.2.0"], ["version": "1.1.9"], false),
            (["up-to-next-major-version": "1.2.0"], ["version": "1.2.0-beta.1"], false),
            (["up-to-next-major-version": "1.2.0-beta"], ["version": "1.2.0-beta.1"], true),
            (["up-to-next-major-version": "1.2.0"], ["version": "2.0.0"], false),
            (["up-to-next-minor-version": "1.2.0"], ["version": "1.3.0"], false),
            (["version-range": "1.0.0..<1.5.0"], ["version": "1.4.9"], true),
            (["version-range-min": "1.0.0", "version-range-max": "1.5.0"], ["version": "1.5.0"], false),
        ] as [([String: String], [String: String], Bool)] {
            try f.app(version: requirement)
            try pin(state)
            let detail = try reason(current ? nil : .packageResolution)
            XCTAssertEqual(detail == nil, current, "\(requirement) \(state) \(detail ?? "")")
            if let detail { XCTAssertTrue(detail.contains("does not satisfy"), detail) }
        }
        // Another package's version requirement also applies, unless the project replaces the version.
        try f.app(version: ["branch": "main"])
        try f.pin([
            "Online": ["revision": commit, "branch": "main"], "Shared": ["revision": base, "version": "1.9.0"],
        ])
        XCTAssertTrue(try XCTUnwrap(reason(.packageResolution)).contains("requirement for shared"))
        try f.pin(["Online": ["revision": commit, "branch": "main"], "Shared": ["revision": base, "branch": "next"]])
        XCTAssertNil(try reason())
        try f.app(version: ["branch": "main"], repository: "https://example.invalid/Fork/Online.git")
        XCTAssertTrue(try XCTUnwrap(reason()).contains("requirement for online"))
        try f.app(version: ["newest": "1.0.0"])
        XCTAssertTrue(try XCTUnwrap(reason()).contains("Version requirement"))
    }

    func testRefusesSubmodules() throws {
        let f = try fixture()
        try f.app(version: ["branch": "main"])
        try f.write("Repositories/Online/.gitmodules", "")
        let commit = try f.commit("Online", manifest: shared, source: "")
        try f.pin(["Online": ["revision": commit, "branch": "main"]])
        let check = try WorkspacePreflight.inspect(f.options("inspect", flags: ["--preflight", "--evaluate-packages"]))
        XCTAssertTrue(check.checks.first?.detail?.contains("Git submodules") == true, check.review)
    }

    func testReadsBothProjectFormatsAndURLStyles() throws {
        for location in ["https://example.com/Team/Kit.git", "https://example.com/Kit/", "git@example.com:Kit.git"] {
            XCTAssertEqual(RemotePackage(location: location).identity, "kit")
        }
        XCTAssertEqual(
            RemotePackage.repository("https://example.com/Team/Kit.git"),
            RemotePackage.repository("git@example.com:team/Kit"))
        for (pbx, modern) in [
            (["kind": "exactVersion", "version": "1.2.0"], ["version": "1.2.0"]),
            (["kind": "branch", "branch": "main"], ["branch": "main"]),
            (["kind": "revision", "revision": "abc"], ["revision": "abc"]),
            (["kind": "upToNextMajorVersion", "minimumVersion": "1.2.0"], ["up-to-next-major-version": "1.2.0"]),
            (["kind": "upToNextMinorVersion", "minimumVersion": "1.2.0"], ["up-to-next-minor-version": "1.2.0"]),
            (
                ["kind": "versionRange", "minimumVersion": "1.0.0", "maximumVersion": "1.5.0"],
                ["version-range": "1.0.0..<1.5.0"]
            ),
        ] {
            XCTAssertEqual(
                try RemotePackage.requirement(pbx, of: "Kit"), try RemotePackage.requirement(modern, of: "Kit"))
        }
        XCTAssertThrowsError(try RemotePackage.requirement(["kind": "exactVersion"], of: "Kit"))
    }
}
