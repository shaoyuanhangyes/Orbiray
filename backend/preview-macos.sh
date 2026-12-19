#!/bin/bash
# Local, native-architecture development preview. Nothing is installed or launched.
set -euo pipefail
cd "$(dirname "$0")"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export PATH="$HOME/.cargo/bin:$PATH" CARGO_TARGET_DIR="$PWD/target" SQLX_OFFLINE=true
out="$CARGO_TARGET_DIR/preview"
mkdir -p "$out"
bundle="$out/Orbiray.app"
identifier=dev.orbiray.localpreview
if [[ -e "$bundle" ]]; then
    [[ "$(plutil -extract CFBundleIdentifier raw "$bundle/Contents/Info.plist")" == "$identifier" ]] ||
        { echo "Cannot replace a different application." >&2; exit 1; }
    if pgrep -f "^$bundle/Contents/MacOS/Orbiray( |$)" >/dev/null; then
        echo "Quit this Orbiray preview before rebuilding." >&2
        exit 1
    fi
fi
xcodebuild -quiet -project ../apple/PlayerApp.xcodeproj -scheme Orbiray \
    -configuration Debug -destination "platform=macOS,arch=$(uname -m)" \
    -derivedDataPath "$out/DerivedData" CODE_SIGNING_ALLOWED=NO \
    PRODUCT_BUNDLE_IDENTIFIER="$identifier" ENABLE_DEBUG_DYLIB=NO build
staging=$(mktemp -d "$out/staging.XXXXXX")
trap 'rm -rf "$staging"' EXIT
app="$staging/Orbiray.app"
ditto "$out/DerivedData/Build/Products/Debug/Orbiray.app" "$app"
[[ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" == "$identifier" ]]
[[ -s "$app/Contents/Resources/Assets.car" && -s "$app/Contents/Resources/AppIcon.icns" ]]
[[ -x "$app/Contents/MacOS/Orbiray" ]]
cmp ../apple/App/SubtitleFonts/NotoSansCJKsc-Regular.otf "$app/Contents/Resources/SubtitleFonts/NotoSansCJKsc-Regular.otf"
cmp ../apple/App/SubtitleFonts/LICENSE.txt "$app/Contents/Resources/NotoSansCJK-LICENSE.txt"
plutil -replace NSLocalNetworkUsageDescription -string '连接你选择的局域网媒体源，浏览目录并播放视频。' "$app/Contents/Info.plist"
for name in LibmpvDynamic Libsmb2; do
    xc="../apple/.build/Frameworks/$name.xcframework"
    src="$xc/macos-$(uname -m)/$name.framework"
    if [[ ! -d "$src" ]]; then
        echo "Skipping unavailable optional $name for $(uname -m)" >&2
        continue
    fi
    ../apple/Scripts/verify_lgpl_xcframework.sh "$xc"
    dst="$app/Contents/Frameworks/$name.framework"
    mkdir -p "$app/Contents/Frameworks"
    ditto "$src" "$dst"
    [[ -s "$dst/Resources/LICENSE-LGPL-3.0.txt" || -s "$dst/Resources/LICENSE-LGPL-2.1.txt" ]]
    codesign --force --sign - --timestamp=none "$dst"
done
# Keep the designated requirement stable across local rebuilds for Keychain ACLs.
identity="${ORBIRAY_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/"Apple Development:/{if (!found++) print $2}')}"
[[ -n "$identity" ]] || { echo "No Apple Development signing identity for the Mac preview." >&2; exit 1; }
codesign --force --sign "$identity" --timestamp=none "$app"
codesign --verify --strict --deep "$app"
if [[ -d "$bundle" ]]; then mv "$bundle" "$staging/previous.app"; fi
if ! mv "$app" "$bundle"; then
    if [[ -d "$staging/previous.app" ]]; then mv "$staging/previous.app" "$bundle"; fi
    exit 1
fi
printf 'Built %s\n' "$bundle"
