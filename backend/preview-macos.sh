#!/bin/bash
# Local, native-architecture development preview. Nothing is installed or launched.
set -euo pipefail
cd "$(dirname "$0")"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export PATH="$HOME/.cargo/bin:$PATH" CARGO_TARGET_DIR="$PWD/target" SQLX_OFFLINE=true
out="$CARGO_TARGET_DIR/preview"
mkdir -p "$out"
# 清理历次遗留的旧版备份与暂存目录，保证磁盘中始终仅保留最新一份 Orbiray.app
rm -rf "$out"/previous* "$out"/staging.*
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
trap 'LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister; "$LSREG" -u "$staging/Orbiray.app" >/dev/null 2>&1 || true; "$LSREG" -u "$staging/previous.app" >/dev/null 2>&1 || true; rm -rf "$staging"' EXIT
app="$staging/Orbiray.app"
ditto "$out/DerivedData/Build/Products/Debug/Orbiray.app" "$app"
# 清除 DerivedData 中间的未签名 .app，避免 macOS 储存空间与聚焦索引出现重复副本
rm -rf "$out"/DerivedData/Build/Products/*/*.app
[[ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" == "$identifier" ]]
[[ -s "$app/Contents/Resources/Assets.car" && -s "$app/Contents/Resources/AppIcon.icns" ]]
[[ -x "$app/Contents/MacOS/Orbiray" ]]
cmp ../apple/App/SubtitleFonts/NotoSansCJKsc-Regular.otf "$app/Contents/Resources/SubtitleFonts/NotoSansCJKsc-Regular.otf"
cmp ../apple/App/SubtitleFonts/LICENSE.txt "$app/Contents/Resources/NotoSansCJK-LICENSE.txt"
plutil -replace NSLocalNetworkUsageDescription -string '连接你选择的局域网媒体源，浏览目录并播放视频。' "$app/Contents/Info.plist"
# Keep the designated requirement stable across local rebuilds for Keychain ACLs.
identity="${ORBIRAY_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/"Apple Development:/{if (!found++) print $2}')}"
[[ -n "$identity" ]] || { echo "No Apple Development signing identity for the Mac preview." >&2; exit 1; }
for name in LibmpvDynamic Libsmb2; do
    xc="../apple/.build/Frameworks/$name.xcframework"
    src="$xc/macos-$(uname -m)/$name.framework"
    if [[ ! -d "$src" ]]; then
        echo "Missing required $name for $(uname -m)" >&2
        exit 1
    fi
    ../apple/Scripts/verify_lgpl_xcframework.sh "$xc"
    dst="$app/Contents/Frameworks/$name.framework"
    mkdir -p "$app/Contents/Frameworks"
    rm -rf "$dst"
    ditto "$src" "$dst"
    rm -rf "$dst/Headers" "$dst/Modules" "$dst/_CodeSignature" \
           "$dst/Versions/A/Headers" "$dst/Versions/A/Modules" "$dst/Versions/A/_CodeSignature"
    [[ -s "$dst/Resources/LICENSE-LGPL-3.0.txt" || -s "$dst/Resources/LICENSE-LGPL-2.1.txt" ]]
    codesign --force --sign "$identity" --options runtime --timestamp=none "$dst"
done
codesign --force --sign "$identity" --options runtime --entitlements ../apple/App/Orbiray-macOS.entitlements --timestamp=none "$app"
codesign --verify --strict --deep "$app"
if [[ -d "$bundle" ]]; then mv "$bundle" "$staging/previous.app"; fi
if ! mv "$app" "$bundle"; then
    if [[ -d "$staging/previous.app" ]]; then mv "$staging/previous.app" "$bundle"; fi
    exit 1
fi
printf 'Built %s\n' "$bundle"
