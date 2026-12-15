// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CorePlayer",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17)
    ],
    products: [
        .library(
            name: "CorePlayer",
            targets: ["CorePlayer"]
        )
    ],
    targets: [
        .target(
            name: "CorePlayer",
            path: "Sources/CorePlayer"
        ),
        .testTarget(
            name: "CorePlayerTests",
            dependencies: ["CorePlayer"],
            path: "Tests/CorePlayerTests"
        )
    ]
)
