#!/bin/bash
# macOS, Xcode and FFmpeg. No private media or network required.
set -euo pipefail
cd "$(dirname "$0")/../.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swift build --package-path apple --product OrbirayApp
p=$(swift build --package-path apple --show-bin-path)
swiftc -parse-as-library -target "$(uname -m)-apple-macos14.0" -I "$p/Modules" \
    "$p"/CorePlayer.build/*.swift.o apple/Scripts/PlaybackStress.swift -o "$tmp/stress"
for spec in 3840x2160:60 7680x4320:30 1920x1080:120; do
    ffmpeg -nostdin -loglevel error -f lavfi -i "testsrc2=s=${spec%:*}:r=${spec#*:}" \
        -t 8 -c:v hevc_videotoolbox -b:v 48M -pix_fmt p010le "$tmp/${spec/:/_}.mkv"
done
ffmpeg -nostdin -loglevel error -f lavfi -i testsrc2=s=720x480:r=60 \
    -f lavfi -i anullsrc=cl=5.1:r=48000 -t 8 -vf tinterlace=interleave_top \
    -flags +ilme+ildct -c:v mpeg2video -c:a aac "$tmp/fields.mkv"
if [[ ${ORBIRAY_STRESS_SECONDS:-6} =~ ^[0-9]+$ ]] && (( ${ORBIRAY_STRESS_SECONDS:-6} > 6 )); then
    mkdir "$tmp/long"
    for file in "$tmp"/*_*.mkv; do
        ffmpeg -nostdin -loglevel error -stream_loop "$((ORBIRAY_STRESS_SECONDS / 8 + 2))" \
            -i "$file" -c copy "$tmp/long/$(basename "$file")"
    done
    "$tmp/stress" "$tmp"/long/*.mkv
else
    "$tmp/stress" "$tmp"/*.mkv "$@"
fi
ORBIRAY_TEST_STALL=1 "$tmp/stress" "$tmp/3840x2160_60.mkv"
