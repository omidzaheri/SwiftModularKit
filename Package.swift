// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SwiftModularKit",
    platforms: [
        .iOS(.v16),
        .macOS(.v13)
    ],
    products: [
        .library(name: "SwiftModularKit", targets: ["SwiftModularKit"])
    ],
    targets: [
        .target(name: "SwiftModularKit"),
        .testTarget(name: "SwiftModularKitTests", dependencies: ["SwiftModularKit"])
    ]
)
