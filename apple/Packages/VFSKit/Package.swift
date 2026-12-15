// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "VFSKit",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17)
    ],
    products: [
        .library(
            name: "VFSKit",
            targets: ["VFSKit"]
        )
    ],
    targets: [
        .target(
            name: "VFSKit",
            path: "Sources/VFSKit"
        ),
        .testTarget(
            name: "VFSKitTests",
            dependencies: ["VFSKit"],
            path: "Tests/VFSKitTests"
        )
    ]
)
