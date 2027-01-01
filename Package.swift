// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "XcodeBadassBuild",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "xbb", targets: ["XBB"])],
    targets: [
        .target(name: "XBBGovernor"),
        .target(name: "XBBCacheKit", linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(
            name: "XBBHost", dependencies: ["XBBGovernor", "XBBCacheKit"],
            linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(
            name: "XBB", dependencies: ["XBBHost", "XBBGovernor", "XBBCacheKit"],
            resources: [.embedInCode("CompilerPlugin.swift.txt"), .embedInCode("Revision.txt")]),
        .testTarget(name: "XBBTests", dependencies: ["XBB", "XBBGovernor"]),
        .testTarget(name: "XBBHostTests", dependencies: ["XBBHost"]),
        .testTarget(name: "XBBGovernorTests", dependencies: ["XBBGovernor"]),
        .testTarget(name: "XBBCacheKitTests", dependencies: ["XBBCacheKit"]),
        .testTarget(name: "XBBStorageTests", dependencies: ["XBBHost"]),
        .testTarget(name: "XBBInsightsTests", dependencies: ["XBBHost"]),
    ]
)
