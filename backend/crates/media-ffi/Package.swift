// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MediaCoreFFI",
    platforms: [.macOS(.v14), .iOS(.v17), .tvOS(.v17)],
    products: [.library(name: "MediaCoreFFI", targets: ["MediaCoreFFI"])],
    targets: [
        .binaryTarget(name: "media_ffiFFI", path: "Generated/media_ffiFFI.xcframework"),
        .target(name: "MediaCoreFFI", dependencies: ["media_ffiFFI"], path: "Generated/Swift"),
        .executableTarget(name: "CheckBindings", dependencies: ["MediaCoreFFI"], path: "Tests")
    ]
)
