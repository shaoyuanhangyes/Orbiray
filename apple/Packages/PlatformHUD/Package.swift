// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PlatformHUD",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17)
    ],
    products: [
        .library(
            name: "PlatformHUD",
            targets: ["PlatformHUD"]
        )
    ],
    dependencies: [
        .package(path: "../CorePlayer")
    ],
    targets: [
        .target(
            name: "PlatformHUD",
            dependencies: ["CorePlayer"],
            path: "Sources/PlatformHUD"
        ),
        .testTarget(
            name: "PlatformHUDTests",
            dependencies: ["PlatformHUD", "CorePlayer"],
            path: "Tests/PlatformHUDTests"
        )
    ]
)
