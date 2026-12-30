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

case "${PLATFORM_NAME:-}" in
    iphoneos) slice=ios-arm64 ;;
    iphonesimulator) slice=ios-arm64-simulator ;;
    appletvos) slice=tvos-arm64 ;;
    appletvsimulator) slice=tvos-arm64-simulator ;;
    macosx)
        # Resolve macOS slice from target ARCHS when possible so cross/universal builds never silently mismatch.
        archs_trimmed=$(echo "${ARCHS:-$(uname -m)}" | tr -s ' ' | sed 's/^ //;s/ $//')
        case "$archs_trimmed" in
            "arm64") slice="macos-arm64" ;;
            "x86_64") slice="macos-x86_64" ;;
            *)
                if [ -d "$SRCROOT/.build/Frameworks/LibmpvDynamic.xcframework/macos-arm64_x86_64" ] && \
                   [ -d "$SRCROOT/.build/Frameworks/Libsmb2.xcframework/macos-arm64_x86_64" ]; then
                    slice="macos-arm64_x86_64"
                else
                    echo "error: Universal macOS build ($archs_trimmed) requires macos-arm64_x86_64 slices in both LibmpvDynamic and Libsmb2 xcframeworks" >&2
                    exit 1
                fi
                ;;
        esac
        ;;
    *) exit 0 ;;
esac

signing_allowed="${CODE_SIGNING_ALLOWED:-YES}"
signing_required="${CODE_SIGNING_REQUIRED:-NO}"
build_config="${CONFIGURATION:-Debug}"
sign_identity="${EXPANDED_CODE_SIGN_IDENTITY:-}"
sign_name="${EXPANDED_CODE_SIGN_IDENTITY_NAME:-}"
is_simulator=0
case "${PLATFORM_NAME:-}" in
    iphonesimulator|appletvsimulator) is_simulator=1 ;;
esac

for name in LibmpvDynamic Libsmb2; do
    source="$SRCROOT/.build/Frameworks/$name.xcframework/$slice/$name.framework"
    dest="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH/$name.framework"
    if [ ! -f "$source/$name" ]; then
        rm -rf "$dest"
        echo "error: Missing $source for $PLATFORM_NAME ($slice)" >&2
        exit 1
    fi
    mkdir -p "$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH"
    if [ "${PLATFORM_NAME:-}" = "macosx" ]; then
        rm -rf "$dest"
        /usr/bin/ditto "$source" "$dest"
        # Strip development headers/modules/old signatures while preserving Versions/Current symlinks & LGPL licenses.
        rm -rf "$dest/Headers" "$dest/Modules" "$dest/_CodeSignature" \
               "$dest/Versions/A/Headers" "$dest/Versions/A/Modules" "$dest/Versions/A/_CodeSignature"
    else
        mkdir -p "$dest"
        /usr/bin/rsync -a --delete --delete-excluded --exclude Headers --exclude Modules --exclude _CodeSignature "$source/" "$dest/"
    fi
    if [ "$signing_allowed" != "NO" ]; then
        if [ -z "$sign_identity" ] || [ "$sign_identity" = "-" ]; then
            if [ "$is_simulator" -eq 0 ] && { [ "$signing_required" = "YES" ] || [ "$build_config" = "Release" ]; }; then
                echo "error: Missing valid signing identity for embedded $name.framework (refusing ad-hoc fallback in $build_config)" >&2
                exit 1
            fi
            effective_sign="-"
        else
            effective_sign="$sign_identity"
        fi
        case "$sign_name" in
            *"Developer ID"*|*"Distribution"*|*"3rd Party Mac"*) ts_flag="--timestamp" ;;
            "")
                if [ "$effective_sign" != "-" ] && [ "$build_config" = "Release" ] && [ "$is_simulator" -eq 0 ]; then
                    ts_flag="--timestamp"
                else
                    ts_flag="--timestamp=none"
                fi
                ;;
            *) ts_flag="--timestamp=none" ;;
        esac
        if [ "${PLATFORM_NAME:-}" = "macosx" ] && [ "$effective_sign" != "-" ]; then
            /usr/bin/codesign --force --sign "$effective_sign" --options runtime "$ts_flag" "$dest"
        else
            /usr/bin/codesign --force --sign "$effective_sign" "$ts_flag" "$dest"
        fi
    fi
done

if [ "${PLATFORM_NAME:-}" = "macosx" ] && [ -f "$SRCROOT/Scripts/orbiray-cli" ]; then
    cli_dst="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/orbiray-cli"
    mkdir -p "$(dirname "$cli_dst")"
    cp "$SRCROOT/Scripts/orbiray-cli" "$cli_dst"
    chmod 755 "$cli_dst"
fi
