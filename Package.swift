// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "XcodeBadassBuild",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "xbb", targets: ["XBB"])],
    targets: [
        .executableTarget(name: "XBB"),
        .testTarget(name: "XBBTests", dependencies: ["XBB"])
    ]
)
