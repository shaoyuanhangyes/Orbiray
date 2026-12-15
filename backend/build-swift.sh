#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export CARGO_TARGET_DIR="$PWD/target"
export MACOSX_DEPLOYMENT_TARGET=14.0
swift_dir="$PWD/crates/media-ffi/Generated"
mkdir -p "$swift_dir/Swift" target/headers
cargo build --locked -p media-ffi --features cli --bin uniffi-bindgen
cargo build --locked -p media-ffi --lib
target/debug/uniffi-bindgen generate --library target/debug/libmedia_ffi.dylib --language swift --out-dir target/swift --no-format
cp target/swift/media_ffi.swift "$swift_dir/Swift/"
cp target/swift/media_ffiFFI.h target/headers/
cp target/swift/media_ffiFFI.modulemap target/headers/module.modulemap

# Only the project's own metadata parser is linked here. No playback libraries.
bundle="$swift_dir/media_ffiFFI.xcframework"
stage=$(mktemp -d "$PWD/target/package.XXXXXX")
trap 'rm -rf "$stage"' EXIT
out="$stage/media_ffiFFI.xcframework"
if [[ ${1:-} == --apple ]]; then
    export IPHONEOS_DEPLOYMENT_TARGET=17.0 TVOS_DEPLOYMENT_TARGET=17.0
    xcodebuild -checkFirstLaunchStatus
    args=(-library "$PWD/target/debug/libmedia_ffi.a" -headers "$PWD/target/headers")
    for platform in aarch64-apple-ios aarch64-apple-ios-sim aarch64-apple-tvos aarch64-apple-tvos-sim; do
        cargo build --locked -p media-ffi --lib --target "$platform"
        args+=(-library "$PWD/target/$platform/debug/libmedia_ffi.a" -headers "$PWD/target/headers")
    done
    xcodebuild -create-xcframework "${args[@]}" -output "$out"
else
    # Command Line Tools only. Package the native macOS slice for SwiftPM tests.
    arch=$(uname -m)
    slice="macos-$arch"
    mkdir -p "$out/$slice"
    cp target/debug/libmedia_ffi.a "$out/$slice/"
    cp -R target/headers "$out/$slice/Headers"
    cat > "$out/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundlePackageType</key><string>XFWK</string>
<key>XCFrameworkFormatVersion</key><string>1.0</string>
<key>AvailableLibraries</key><array><dict>
<key>LibraryIdentifier</key><string>$slice</string>
<key>LibraryPath</key><string>libmedia_ffi.a</string>
<key>HeadersPath</key><string>Headers</string>
<key>SupportedArchitectures</key><array><string>$arch</string></array>
<key>SupportedPlatform</key><string>macos</string>
</dict></array></dict></plist>
PLIST
fi
if [[ -d "$bundle" ]]; then mv "$bundle" "$stage/old"; fi
mv "$out" "$bundle"
swift run --package-path crates/media-ffi CheckBindings
