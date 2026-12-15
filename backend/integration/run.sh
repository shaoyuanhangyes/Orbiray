#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'if [[ -n "${pid:-}" ]]; then kill -INT "$pid" 2>/dev/null || true; wait "$pid" || true; fi; rm -rf "$tmp"' EXIT
export CARGO_TARGET_DIR="$PWD/target"
cargo build --locked -p media-server
swiftc -target "$(uname -m)-apple-macosx14.0" -emit-library -emit-module -module-name CorePlayer \
    ../apple/Packages/CorePlayer/Sources/CorePlayer/{PlayerTypes,PlayerProtocol,AVBackend}.swift \
    -emit-module-path "$tmp/CorePlayer.swiftmodule" -o "$tmp/libCorePlayer.dylib"
swiftc -target "$(uname -m)-apple-macosx14.0" -emit-library -emit-module -module-name VFSKit \
    ../apple/Packages/VFSKit/Sources/VFSKit/*.swift \
    -emit-module-path "$tmp/VFSKit.swiftmodule" -o "$tmp/libVFSKit.dylib"
swiftc -target "$(uname -m)-apple-macosx14.0" -emit-library -emit-module -module-name NetworkClient \
    ../apple/Packages/NetworkClient/Sources/NetworkClient/*.swift \
    -emit-module-path "$tmp/NetworkClient.swiftmodule" -o "$tmp/libNetworkClient.dylib"
swiftc -target "$(uname -m)-apple-macosx14.0" -parse-as-library -I "$tmp" -L "$tmp" -lNetworkClient -lVFSKit -lCorePlayer \
    integration/ClientCheck.swift -o "$tmp/check"
unset ORBIRAY_TMDB_TOKEN
export ORBIRAY_DATABASE_URL="sqlite://$tmp/test.sqlite" ORBIRAY_BIND=127.0.0.1:0
ORBIRAY_JWT_SECRET=$(openssl rand -hex 32)
export ORBIRAY_JWT_SECRET
target/debug/media-server > "$tmp/listen" &
pid=$!
unset ORBIRAY_JWT_SECRET
for _ in {1..100}; do
    if grep -q 'listening on' "$tmp/listen"; then break; fi
    sleep .05
done
host=$(awk '/listening on/{print $NF}' "$tmp/listen")
[[ "$host" == 127.0.0.1:* ]]
curl --noproxy '*' -fsS "http://$host/healthz" | grep -q '"ok"'
if command -v ffmpeg >/dev/null; then
    ffmpeg -nostdin -v error -f lavfi -i color=c=gray:s=64x64:r=1:d=2700 \
        -c:v h264_videotoolbox -allow_sw 1 -g 10 -movflags +faststart "$tmp/synthetic.mp4"
    "$tmp/check" "http://$host/api/v1" "$tmp/synthetic.mp4"
else
    echo "ffmpeg unavailable: skipping AVPlayer seek verification" >&2
    "$tmp/check" "http://$host/api/v1"
fi
