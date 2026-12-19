// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "OrbirayApple",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17)
    ],
    products: [
        .executable(name: "OrbirayApp", targets: ["OrbirayApp"]),
        .executable(name: "OrbiraySelfTest", targets: ["OrbiraySelfTest"])
    ],
    dependencies: [
        .package(path: "Packages/CorePlayer"),
        .package(path: "Packages/VFSKit"),
        .package(path: "Packages/NetworkClient"),
        .package(path: "Packages/PlatformHUD"),
        .package(path: "Packages/SharedUI")
    ],
    targets: [
        .executableTarget(
            name: "OrbirayApp",
            dependencies: [
                .product(name: "CorePlayer", package: "CorePlayer"),
                .product(name: "VFSKit", package: "VFSKit"),
                .product(name: "NetworkClient", package: "NetworkClient"),
                .product(name: "PlatformHUD", package: "PlatformHUD"),
                .product(name: "SharedUI", package: "SharedUI")
            ],
            path: "App/Sources"
        ),
        .testTarget(
            name: "LibraryTests",
            dependencies: ["OrbirayApp", .product(name: "VFSKit", package: "VFSKit")],
            path: "Tests"
        ),
        .executableTarget(
            name: "OrbiraySelfTest",
            dependencies: [
                .product(name: "CorePlayer", package: "CorePlayer"),
                .product(name: "VFSKit", package: "VFSKit"),
                .product(name: "NetworkClient", package: "NetworkClient"),
                .product(name: "PlatformHUD", package: "PlatformHUD"),
                .product(name: "SharedUI", package: "SharedUI")
            ],
            path: "SelfTest"
        )
    ]
)
