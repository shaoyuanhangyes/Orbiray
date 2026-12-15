// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "NetworkClient",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17)
    ],
    products: [
        .library(
            name: "NetworkClient",
            targets: ["NetworkClient"]
        )
    ],
    targets: [
        .target(
            name: "NetworkClient",
            path: "Sources/NetworkClient"
        ),
        .testTarget(
            name: "NetworkClientTests",
            dependencies: ["NetworkClient"],
            path: "Tests/NetworkClientTests"
        )
    ]
)
