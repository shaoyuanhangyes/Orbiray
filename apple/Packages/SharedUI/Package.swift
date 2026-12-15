// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SharedUI",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17)
    ],
    products: [
        .library(
            name: "SharedUI",
            targets: ["SharedUI"]
        )
    ],
    dependencies: [
        .package(path: "../CorePlayer"),
        .package(path: "../VFSKit"),
        .package(path: "../NetworkClient"),
        .package(path: "../PlatformHUD")
    ],
    targets: [
        .target(
            name: "SharedUI",
            dependencies: ["CorePlayer", "VFSKit", "NetworkClient", "PlatformHUD"],
            path: "Sources/SharedUI"
        ),
        .testTarget(
            name: "SharedUITests",
            dependencies: ["SharedUI", "CorePlayer", "VFSKit", "NetworkClient"],
            path: "Tests/SharedUITests"
        )
    ]
)
