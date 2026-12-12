// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "TapTrail",
    platforms: [.iOS(.v15), .macOS(.v12), .tvOS(.v15)],
    products: [.library(name: "TapTrail", targets: ["TapTrail"])],
    targets: [
        .target(name: "TapTrail"),
        .testTarget(name: "TapTrailTests", dependencies: ["TapTrail"]),
    ]
)
