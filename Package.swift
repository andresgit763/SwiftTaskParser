// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SwiftTaskParser",
    platforms: [.macOS(.v12), .iOS(.v15)],
    products: [
        .library(name: "SwiftTaskParser", targets: ["SwiftTaskParser"])
    ],
    targets: [
        .target(name: "SwiftTaskParser"),
        .testTarget(name: "SwiftTaskParserTests", dependencies: ["SwiftTaskParser"])
    ]
)
