// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ImmichScreenSaver",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "ImmichKit", targets: ["ImmichKit"]),
        .library(name: "SaverCore", targets: ["SaverCore"]),
        .library(name: "SaverUI", targets: ["SaverUI"]),
    ],
    targets: [
        .target(name: "ImmichKit"),
        .target(name: "SaverCore", dependencies: ["ImmichKit"]),
        .target(
            name: "SaverUI", dependencies: ["ImmichKit", "SaverCore"],
            resources: [.process("Resources")]),
        .target(
            name: "TestSupport", dependencies: ["ImmichKit"], path: "Tests/TestSupport",
            resources: [.copy("Fixtures")]),
        .testTarget(name: "ImmichKitTests", dependencies: ["ImmichKit", "TestSupport"]),
        .testTarget(name: "SaverCoreTests", dependencies: ["SaverCore", "ImmichKit", "TestSupport"]),
        .testTarget(name: "SaverUITests", dependencies: ["SaverUI", "SaverCore", "ImmichKit", "TestSupport"]),
        .testTarget(name: "IntegrationTests", dependencies: ["ImmichKit", "SaverCore", "TestSupport"]),
    ]
)
