#!/bin/sh
set -eu
# libass/FreeType cannot open the protected PingFang UI collection.
fonts="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/SubtitleFonts"
mkdir -p "$fonts"
# Keep non-font resources outside the directory scanned by libass.
/usr/bin/install -m 644 "$SRCROOT/App/SubtitleFonts/NotoSansCJKsc-Regular.otf" "$fonts/"
/usr/bin/install -m 644 "$SRCROOT/App/SubtitleFonts/LICENSE.txt" "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/NotoSansCJK-LICENSE.txt"

# Reject a missing, empty or stale subtitle font before signing any Apple build.
font=NotoSansCJKsc-Regular.otf
test -s "$fonts/$font" && /usr/bin/cmp -s "$SRCROOT/App/SubtitleFonts/$font" "$fonts/$font" || {
    echo "error: Bundled subtitle font verification failed" >&2
    exit 1
}

case "$PLATFORM_NAME" in
    iphoneos) slice=ios-arm64 ;;
    iphonesimulator) slice=ios-arm64-simulator ;;
    appletvos) slice=tvos-arm64 ;;
    appletvsimulator) slice=tvos-arm64-simulator ;;
    *) exit 0 ;;
esac
for name in LibmpvDynamic Libsmb2; do
    source="$SRCROOT/.build/Frameworks/$name.xcframework/$slice/$name.framework"
    dest="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH/$name.framework"
    test -f "$source/$name" || { echo "error: Missing $source"; exit 1; }
    mkdir -p "$dest"
    /usr/bin/rsync -a --delete --exclude Headers --exclude Modules --exclude _CodeSignature "$source/" "$dest/"
    if [ "$CODE_SIGNING_ALLOWED" != NO ]; then
        /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --timestamp=none "$dest"
    fi
done
