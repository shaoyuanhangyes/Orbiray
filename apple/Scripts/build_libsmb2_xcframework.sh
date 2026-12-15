#!/usr/bin/env bash
set -euo pipefail

# 构建纯 LGPL-2.1 动态 Libsmb2.xcframework（sahlberg/libsmb2 固定标签 libsmb2-6.2）
# 产物输出至 apple/.build/Frameworks/Libsmb2.xcframework，并通过 verify_lgpl_xcframework.sh 门禁。

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APPLE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_DIR="${ORBIRAY_FRAMEWORKS_DIR:-$APPLE_DIR/.build/Frameworks}"
WORK_DIR="${ORBIRAY_LIBSMB2_WORK:-$APPLE_DIR/.build/libsmb2-build}"
LIBSMB2_TAG="${LIBSMB2_TAG:-libsmb2-6.2}"
SRC_DIR="${LIBSMB2_SRC_DIR:-$WORK_DIR/src}"

mkdir -p "$OUT_DIR" "$WORK_DIR"

if [[ ! -d "$SRC_DIR/lib" ]]; then
  echo "==> Cloning sahlberg/libsmb2 ($LIBSMB2_TAG)..."
  rm -rf "$SRC_DIR"
  git clone --depth 1 --branch "$LIBSMB2_TAG" https://github.com/sahlberg/libsmb2.git "$SRC_DIR"
fi

# 确认许可证文件存在且为 LGPL-2.1
if [[ ! -f "$SRC_DIR/LICENCE-LGPL-2.1.txt" ]]; then
  echo "ERROR: Missing LICENCE-LGPL-2.1.txt in $SRC_DIR" >&2
  exit 1
fi

GEN_INC="$WORK_DIR/gen-include"
mkdir -p "$GEN_INC"
cat > "$GEN_INC/config.h" <<'EOF'
#ifndef ORBIRAY_LIBSMB2_CONFIG_H
#define ORBIRAY_LIBSMB2_CONFIG_H

#define HAVE_ARPA_INET_H 1
#define HAVE_DLFCN_H 1
#define HAVE_FCNTL_H 1
#define HAVE_INTTYPES_H 1
#define HAVE_LINGER 1
#define HAVE_MEMORY_H 1
#define HAVE_NETDB_H 1
#define HAVE_NETINET_IN_H 1
#define HAVE_NETINET_TCP_H 1
#define HAVE_NET_IF_H 1
#define HAVE_POLL_H 1
#define HAVE_SOCKADDR_LEN 1
#define HAVE_SOCKADDR_STORAGE 1
#define HAVE_STDDEF_H 1
#define HAVE_STDINT_H 1
#define HAVE_STDLIB_H 1
#define HAVE_STRINGS_H 1
#define HAVE_STRING_H 1
#define HAVE_STRLCPY 1
#define HAVE_SYS_FILIO_H 1
#define HAVE_SYS_IOCTL_H 1
#define HAVE_SYS_SOCKET_H 1
#define HAVE_SYS_STAT_H 1
#define HAVE_SYS_TIME_H 1
#define HAVE_SYS_TYPES_H 1
#define HAVE_SYS_UIO_H 1
#define HAVE_TIME_H 1
#define HAVE_UNISTD_H 1
#define PACKAGE_VERSION "6.2.0"

#include <stddef.h>
#include <stdint.h>

#endif
EOF

SOURCES=(
  aes.c aes128ccm.c alloc.c asn1-ber.c compat.c
  dcerpc.c dcerpc-lsa.c dcerpc-srvsvc.c errors.c init.c
  hmac.c hmac-md5.c krb5-wrapper.c libsmb2.c
  md4c.c md5.c ntlmssp.c pdu.c
  sha1.c sha224-256.c sha384-512.c
  smb2-cmd-close.c smb2-cmd-create.c smb2-cmd-echo.c smb2-cmd-error.c
  smb2-cmd-flush.c smb2-cmd-ioctl.c smb2-cmd-lock.c smb2-cmd-logoff.c
  smb2-cmd-negotiate.c smb2-cmd-notify-change.c smb2-cmd-oplock-break.c
  smb2-cmd-query-directory.c smb2-cmd-query-info.c smb2-cmd-read.c
  smb2-cmd-session-setup.c smb2-cmd-set-info.c smb2-cmd-tree-connect.c
  smb2-cmd-tree-disconnect.c smb2-cmd-write.c
  smb2-data-file-info.c smb2-data-filesystem-info.c smb2-data-reparse-point.c
  smb2-data-security-descriptor.c smb2-share-enum.c
  smb3-seal.c smb2-signing.c socket.c spnego-wrapper.c
  sync.c timestamps.c unicode.c usha.c
)

build_slice() {
  local slice_id="$1"
  local platform_name="$2"
  local sdk_path="$3"
  local target_triple="$4"
  local install_name="$5"
  local is_macos="$6"

  echo "==> Building Libsmb2 dynamic framework slice: $slice_id ($target_triple)"
  local obj_dir="$WORK_DIR/obj-$slice_id"
  local fw_dir="$WORK_DIR/slices/$slice_id/Libsmb2.framework"
  rm -rf "$obj_dir" "$fw_dir"
  mkdir -p "$obj_dir"

  local objs=()
  for src in "${SOURCES[@]}"; do
    local obj="$obj_dir/${src%.c}.o"
    clang -O2 -fPIC -DHAVE_CONFIG_H \
      -D_U_='__attribute__((unused))' \
      -I"$GEN_INC" \
      -I"$SRC_DIR/include" \
      -I"$SRC_DIR/include/smb2" \
      -isysroot "$sdk_path" \
      -target "$target_triple" \
      -c "$SRC_DIR/lib/$src" -o "$obj"
    objs+=("$obj")
  done

  if [[ "$is_macos" == "1" ]]; then
    mkdir -p "$fw_dir/Versions/A/Headers/smb2" "$fw_dir/Versions/A/Modules" "$fw_dir/Versions/A/Resources"
    clang -dynamiclib \
      -isysroot "$sdk_path" \
      -target "$target_triple" \
      -install_name "$install_name" \
      -compatibility_version 6.0.0 -current_version 6.2.0 \
      "${objs[@]}" \
      -o "$fw_dir/Versions/A/Libsmb2"

    cp "$SRC_DIR"/include/smb2/*.h "$fw_dir/Versions/A/Headers/smb2/"
    cp "$SRC_DIR/LICENCE-LGPL-2.1.txt" "$fw_dir/Versions/A/Resources/LICENSE-LGPL-2.1.txt"
    cat > "$fw_dir/Versions/A/Modules/module.modulemap" <<'EOF'
framework module Libsmb2 {
    header "smb2/smb2.h"
    header "smb2/libsmb2.h"
    header "smb2/smb2-errors.h"
    export *
}
EOF
    cat > "$fw_dir/Versions/A/Resources/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>Libsmb2</string>
  <key>CFBundleIdentifier</key><string>org.orbiray.Libsmb2</string>
  <key>CFBundleName</key><string>Libsmb2</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>6.2.0</string>
  <key>CFBundleVersion</key><string>6.2.0</string>
  <key>CFBundleSupportedPlatforms</key><array><string>$platform_name</string></array>
</dict>
</plist>
EOF
    ln -s A "$fw_dir/Versions/Current"
    ln -s Versions/Current/Libsmb2 "$fw_dir/Libsmb2"
    ln -s Versions/Current/Headers "$fw_dir/Headers"
    ln -s Versions/Current/Modules "$fw_dir/Modules"
    ln -s Versions/Current/Resources "$fw_dir/Resources"
  else
    mkdir -p "$fw_dir/Headers/smb2" "$fw_dir/Modules"
    clang -dynamiclib \
      -isysroot "$sdk_path" \
      -target "$target_triple" \
      -install_name "$install_name" \
      -compatibility_version 6.0.0 -current_version 6.2.0 \
      "${objs[@]}" \
      -o "$fw_dir/Libsmb2"

    cp "$SRC_DIR"/include/smb2/*.h "$fw_dir/Headers/smb2/"
    cp "$SRC_DIR/LICENCE-LGPL-2.1.txt" "$fw_dir/LICENSE-LGPL-2.1.txt"
    cat > "$fw_dir/Modules/module.modulemap" <<'EOF'
framework module Libsmb2 {
    header "smb2/smb2.h"
    header "smb2/libsmb2.h"
    header "smb2/smb2-errors.h"
    export *
}
EOF
    cat > "$fw_dir/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>Libsmb2</string>
  <key>CFBundleIdentifier</key><string>org.orbiray.Libsmb2</string>
  <key>CFBundleName</key><string>Libsmb2</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>6.2.0</string>
  <key>CFBundleVersion</key><string>6.2.0</string>
  <key>CFBundleSupportedPlatforms</key><array><string>$platform_name</string></array>
</dict>
</plist>
EOF
  fi
}

MACOS_SDK="$(xcrun --sdk macosx --show-sdk-path)"
BUILT_SLICES=()

build_slice "macos-arm64" "MacOSX" "$MACOS_SDK" "arm64-apple-macos14.0" "@rpath/Libsmb2.framework/Versions/A/Libsmb2" "1"
BUILT_SLICES+=("macos-arm64|macos|arm64||Libsmb2.framework/Versions/A/Libsmb2")

# 如用户已签署 Xcode 许可，自动补充构建 iOS / tvOS 动态 slice
if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
  if DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -showsdks < /dev/null >/dev/null 2>&1; then
    IOS_SDK="$(DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun --sdk iphoneos --show-sdk-path)"
    IOSSIM_SDK="$(DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun --sdk iphonesimulator --show-sdk-path)"
    TVOS_SDK="$(DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun --sdk appletvos --show-sdk-path)"
    TVSIM_SDK="$(DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun --sdk appletvsimulator --show-sdk-path)"

    build_slice "ios-arm64" "iPhoneOS" "$IOS_SDK" "arm64-apple-ios17.0" "@rpath/Libsmb2.framework/Libsmb2" "0"
    BUILT_SLICES+=("ios-arm64|ios|arm64||Libsmb2.framework/Libsmb2")

    build_slice "ios-arm64-simulator" "iPhoneSimulator" "$IOSSIM_SDK" "arm64-apple-ios17.0-simulator" "@rpath/Libsmb2.framework/Libsmb2" "0"
    BUILT_SLICES+=("ios-arm64-simulator|ios|arm64|simulator|Libsmb2.framework/Libsmb2")

    build_slice "tvos-arm64" "AppleTVOS" "$TVOS_SDK" "arm64-apple-tvos17.0" "@rpath/Libsmb2.framework/Libsmb2" "0"
    BUILT_SLICES+=("tvos-arm64|tvos|arm64||Libsmb2.framework/Libsmb2")

    build_slice "tvos-arm64-simulator" "AppleTVSimulator" "$TVSIM_SDK" "arm64-apple-tvos17.0-simulator" "@rpath/Libsmb2.framework/Libsmb2" "0"
    BUILT_SLICES+=("tvos-arm64-simulator|tvos|arm64|simulator|Libsmb2.framework/Libsmb2")
  else
    echo "NOTE: Xcode license not accepted; built macos-arm64 dynamic slice only (iOS/tvOS slices will be built automatically once Xcode license is accepted)."
  fi
fi

XCF_PATH="$OUT_DIR/Libsmb2.xcframework"
rm -rf "$XCF_PATH"
mkdir -p "$XCF_PATH"

for item in "${BUILT_SLICES[@]}"; do
  IFS='|' read -r sid _ _ _ _ <<< "$item"
  cp -R "$WORK_DIR/slices/$sid" "$XCF_PATH/$sid"
done

python3 - "$XCF_PATH/Info.plist" "${BUILT_SLICES[@]}" <<'PY'
import plistlib, sys

out_plist = sys.argv[1]
libs = []
for raw in sys.argv[2:]:
    sid, plat, arch, variant, bin_path = raw.split("|")
    entry = {
        "BinaryPath": bin_path,
        "LibraryIdentifier": sid,
        "LibraryPath": "Libsmb2.framework",
        "SupportedArchitectures": [arch],
        "SupportedPlatform": plat,
    }
    if variant:
        entry["SupportedPlatformVariant"] = variant
    libs.append(entry)

plist = {
    "AvailableLibraries": libs,
    "CFBundlePackageType": "XFWK",
    "XCFrameworkFormatVersion": "1.0",
}
with open(out_plist, "wb") as f:
    plistlib.dump(plist, f)
PY

echo "==> Running LGPL dynamic framework audit..."
"$SCRIPT_DIR/verify_lgpl_xcframework.sh" "$XCF_PATH"
otool -L "$XCF_PATH/macos-arm64/Libsmb2.framework/Versions/A/Libsmb2"
echo "==> Done: $XCF_PATH"
