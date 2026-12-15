#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
products="$PWD/target/preview/DerivedData/Build/Products/Debug"
helper="$PWD/target/preview/Orbiray.app/Contents/Helpers/media-server"
[[ -x "$helper" ]] || { echo "Run ./preview-macos.sh first." >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
xcrun swiftc -D DEBUG -target "$(uname -m)-apple-macosx14.0" -parse-as-library \
    -I "$products" "$products"/{CorePlayer,NetworkClient,VFSKit,SharedUI,PlatformHUD}.o \
    ../apple/App/Sources/{AppState,PlaybackLaunchRequest}.swift \
    integration/AppCheck.swift -o "$tmp/check"
mkdir "$tmp/Fixtures"
ffmpeg -nostdin -v error -f lavfi -i testsrc2=s=320x180:r=5:d=120 \
    -c:v h264_videotoolbox -allow_sw 1 -g 5 -movflags +faststart "$tmp/Fixtures/Series.S01E02.mp4"
cp "$tmp/Fixtures/Series.S01E02.mp4" "$tmp/Fixtures/Series.S01E01.mp4"
cp "$tmp/Fixtures/Series.S01E02.mp4" "$tmp/Fixtures/Movie.2026.mp4"
echo '<movie><title>Test Film</title></movie>' > "$tmp/Fixtures/Movie.2026.nfo"
export ORBIRAY_DEBUG_PROFILE_DIR="$tmp/profile" ORBIRAY_DEBUG_INITIAL_MEDIA_DIR="$tmp/Fixtures"
python3 -I integration/preview.py "$helper" "$tmp/check"
