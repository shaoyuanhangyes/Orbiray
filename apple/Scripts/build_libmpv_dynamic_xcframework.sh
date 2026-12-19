#!/usr/bin/env bash
set -euo pipefail

# 构建纯 LGPL-3.0 动态 LibmpvDynamic.xcframework（严格排除 Libsmbclient 及任何 -GPL 产物）
# 原理：拉取并校验固定版本 MPVKit 1.1.1 纯 LGPL 归档（29 个组件），将每个目标平台重新链接为
# 独立可替换的 Mach-O 动态共享框架（MH_DYLIB），满足 LGPL 动态链接硬约束。

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APPLE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_DIR="${ORBIRAY_FRAMEWORKS_DIR:-$APPLE_DIR/.build/Frameworks}"
CACHE_DIR="${ORBIRAY_MPV_CACHE:-$APPLE_DIR/.build/mpv-lgpl-cache}"
WORK_DIR="${ORBIRAY_MPV_WORK:-$APPLE_DIR/.build/mpv-dynamic-build}"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

mkdir -p "$OUT_DIR" "$CACHE_DIR/zips" "$CACHE_DIR/extracted" "$WORK_DIR"

# 格式：Name|URL|SHA256|PlatformFilter(all|macos)
ARTIFACTS=(
  "Libmpv|https://github.com/mpvkit/MPVKit/releases/download/1.1.1/Libmpv.xcframework.zip|260b538f948e077afc1516b44ae3a4849651ceb4ee501392c54108b748398305|all"
  "Libavcodec|https://github.com/mpvkit/MPVKit/releases/download/1.1.1/Libavcodec.xcframework.zip|e597b100ea857e45dacad62672009a6370b0964ce1c39d0af79863708934b985|all"
  "Libavdevice|https://github.com/mpvkit/MPVKit/releases/download/1.1.1/Libavdevice.xcframework.zip|dacf84b1f6f7254ed73913b7d5db6f4ee6bfae3a8f6b0c49480cd76db47749eb|all"
  "Libavformat|https://github.com/mpvkit/MPVKit/releases/download/1.1.1/Libavformat.xcframework.zip|1cfb7753d4b22a6e16ad25e575a3ad1d6c8198bd853d5b91e41e356bd35551f9|all"
  "Libavfilter|https://github.com/mpvkit/MPVKit/releases/download/1.1.1/Libavfilter.xcframework.zip|aebc37aa113344c4f153614e6f54ca605343b936f56dde4caaa4179be21a5091|all"
  "Libavutil|https://github.com/mpvkit/MPVKit/releases/download/1.1.1/Libavutil.xcframework.zip|116a9a04bd6b5ff806bf81bfbf9522d9574a22fe734f79b9091afc1ae3c41e36|all"
  "Libswresample|https://github.com/mpvkit/MPVKit/releases/download/1.1.1/Libswresample.xcframework.zip|5bce241b231e006c31abb3023082b7b7474f8201bb126dfa93fc929ddf3aaef4|all"
  "Libswscale|https://github.com/mpvkit/MPVKit/releases/download/1.1.1/Libswscale.xcframework.zip|d81d4604a1020d4748e348d5316b4ab94efa04dced90a20fdd82a31ec99cd197|all"
  "Libass|https://github.com/mpvkit/libass-build/releases/download/0.17.5/Libass.xcframework.zip|3f4c576d2818ceb4544aa2a20e1f55846511c5e706fd19adc3ea9fd842270498|all"
  "Libfreetype|https://github.com/mpvkit/libass-build/releases/download/0.17.5/Libfreetype.xcframework.zip|496ca62488530e14b1e4624d20ee2b237c0bd675cd70c19da578a5768302d02d|all"
  "Libfribidi|https://github.com/mpvkit/libass-build/releases/download/0.17.5/Libfribidi.xcframework.zip|bc15e097b892f2f90424e4a27ba287070cc2f98a74a4da10e6d2481d15cf5ff9|all"
  "Libharfbuzz|https://github.com/mpvkit/libass-build/releases/download/0.17.5/Libharfbuzz.xcframework.zip|aa8e0b9ca0387dac74e3e93c86e34d11982bb013b28022d0e6966a8427a35b2e|all"
  "Libunibreak|https://github.com/mpvkit/libass-build/releases/download/0.17.5/Libunibreak.xcframework.zip|940d9833cf4477d0a260d9f2b4066125bc0ff7bbc111ac3c90e774765b77a559|all"
  "Libdav1d|https://github.com/mpvkit/libdav1d-build/releases/download/1.5.3/Libdav1d.xcframework.zip|d1a32ae6a1f0193e9f05c44c9176844af7f6d2a58cb33843f6f1b8dfd9224083|all"
  "Libplacebo|https://github.com/mpvkit/libplacebo-build/releases/download/7.387.0/Libplacebo.xcframework.zip|91ac15e77a4c26e69234c0f5e6c727a900c157fdcb62504eb8ec2f800dde627f|all"
  "Libshaderc_combined|https://github.com/mpvkit/libshaderc-build/releases/download/2025.5.0/Libshaderc_combined.xcframework.zip|758047b615708575b580eb960a2d083f760a29dc462d6eaa360416c946ce433b|all"
  "lcms2|https://github.com/mpvkit/lcms2-build/releases/download/2.17.0/lcms2.xcframework.zip|dc0dce0606f6ab6841a8ec5a6bd4448e2f3ef00661a050460f806c9393dc6982|all"
  "Libdovi|https://github.com/mpvkit/libdovi-build/releases/download/3.3.2/Libdovi.xcframework.zip|e693e239808350868e79c5448ef9f02e2716bc822dd8632a41a368a1eae5ca7d|all"
  "MoltenVK|https://github.com/mpvkit/moltenvk-build/releases/download/1.4.2/MoltenVK.xcframework.zip|aee189c54ad7c62bf734a3dc51eb4cfad5685d1d63b0ec519ecd1b437c332418|all"
  "Libbluray|https://github.com/mpvkit/libbluray-build/releases/download/1.4.0/Libbluray.xcframework.zip|bc037d34e2b0b5ab7f202fb371f5fb298136cc66fdf406c2172185d06f53f18d|all"
  "Libuchardet|https://github.com/mpvkit/libuchardet-build/releases/download/0.0.8/Libuchardet.xcframework.zip|ea4f548a230a755e059144657cc9e2ff563c1cdeae03974c38f8b6e1a40303fb|all"
  "Libuavs3d|https://github.com/mpvkit/libuavs3d-build/releases/download/1.2.1-fix/Libuavs3d.xcframework.zip|bd5256081486d16c51c868d755bf70266c424b54c895269580de44ec6707f789|all"
  "Libssl|https://github.com/mpvkit/openssl-build/releases/download/3.3.5/Libssl.xcframework.zip|ff5ffd43d015d7285fd37e4a3145b25cbd8d2842740bd629a711c299a20e226a|all"
  "Libcrypto|https://github.com/mpvkit/openssl-build/releases/download/3.3.5/Libcrypto.xcframework.zip|593283be2a90f7fd66f6e6ed331b2f099cf403e0926fe3b4ac09a7062b793965|all"
  "gnutls|https://github.com/mpvkit/gnutls-build/releases/download/3.8.11/gnutls.xcframework.zip|3dbec5809339189bf9679e218c6cff387ebf8fb72745927835afc2678f5c9f4d|all"
  "nettle|https://github.com/mpvkit/gnutls-build/releases/download/3.8.11/nettle.xcframework.zip|0fdf3ebf8bd7b8bc8eee837cf27261cb4c52ae520b6576a2f468656aa1691e02|all"
  "hogweed|https://github.com/mpvkit/gnutls-build/releases/download/3.8.11/hogweed.xcframework.zip|25727c9fa67287fa0a4f4722f88bb8be669b23cd7e837e2d00870eb8a25d3f27|all"
  "gmp|https://github.com/mpvkit/gnutls-build/releases/download/3.8.11/gmp.xcframework.zip|ad33c7a08f4cdcb9924c8f0e6d9a054dad33d7794b97667bf8b6fb2b236ae585|all"
  "Libluajit|https://github.com/mpvkit/libluajit-build/releases/download/2.1.0-fix/Libluajit.xcframework.zip|3a171ef1627fb88260893dc452f989bd93dd8510814771ba3aff7753470d3f3e|macos"
)

echo "==> Step 1: Downloading & SHA-256 verifying 29 LGPL artifacts..."
python3 - "$CACHE_DIR" "${ARTIFACTS[@]}" <<'PY'
import concurrent.futures, hashlib, os, subprocess, sys, zipfile

cache_dir = sys.argv[1]
zips_dir = os.path.join(cache_dir, "zips")
ext_dir = os.path.join(cache_dir, "extracted")

items = [arg.split("|") for arg in sys.argv[2:]]

def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

def fetch(entry):
    name, url, expected_sha, _ = entry
    zip_path = os.path.join(zips_dir, f"{name}.xcframework.zip")
    out_xcf = os.path.join(ext_dir, f"{name}.xcframework")

    if os.path.exists(zip_path) and sha256_file(zip_path) == expected_sha:
        pass
    else:
        tmp = zip_path + ".part"
        subprocess.run(["curl", "-fsSL", "--retry", "3", "-o", tmp, url], check=True)
        actual = sha256_file(tmp)
        if actual != expected_sha:
            os.remove(tmp)
            raise RuntimeError(f"Checksum mismatch for {name}: expected {expected_sha}, got {actual}")
        os.replace(tmp, zip_path)

    if not os.path.isdir(out_xcf):
        with zipfile.ZipFile(zip_path, "r") as zf:
            zf.extractall(ext_dir)
    return name

with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
    for done_name in pool.map(fetch, items):
        print(f"  [OK] {done_name}")
PY

LICENSE_FILE="$CACHE_DIR/LICENSE-LGPL-3.0.txt"
if [[ ! -f "$LICENSE_FILE" ]]; then
  curl -fsSL https://raw.githubusercontent.com/mpvkit/MPVKit/main/LICENSE -o "$LICENSE_FILE"
fi

resolve_slice_bin() {
  local xcf="$1"
  local platform="$2"
  local variant="$3"
  python3 - "$xcf" "$platform" "$variant" <<'PY'
import os, plistlib, sys
xcf, plat, variant = sys.argv[1], sys.argv[2], sys.argv[3]
with open(os.path.join(xcf, "Info.plist"), "rb") as f:
    data = plistlib.load(f)
for lib in data.get("AvailableLibraries", []):
    if lib.get("SupportedPlatform") != plat:
        continue
    v = lib.get("SupportedPlatformVariant", "")
    if v != variant:
        continue
    if "arm64" not in lib.get("SupportedArchitectures", []):
        continue
    ident = lib["LibraryIdentifier"]
    bp = lib.get("BinaryPath", "")
    lp = lib.get("LibraryPath", "")
    if bp:
        p = os.path.join(xcf, ident, bp)
    elif lp.endswith(".framework"):
        fw = os.path.splitext(os.path.basename(lp))[0]
        p = os.path.join(xcf, ident, lp, fw)
    else:
        p = os.path.join(xcf, ident, lp)
    print(os.path.realpath(p))
    sys.exit(0)
sys.exit(1)
PY
}

# Match MPVKit 1.1.1's n9.1 ABI. Compile only additional LGPL components.
source_tar="$CACHE_DIR/ffmpeg-9.1.tar.xz"
if [[ ! -f "$source_tar" ]]; then
  curl -fsSL --retry 3 https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz -o "$source_tar.part"
  mv "$source_tar.part" "$source_tar"
fi
echo "1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433  $source_tar" | shasum -a 256 -c -
if [[ ! -f "$WORK_DIR/ffmpeg-9.1/configure" ]]; then
  tar -xJf "$source_tar" -C "$WORK_DIR"
fi

link_dynamic_slice() {
  local slice_id="$1"
  local platform_key="$2"
  local variant="$3"
  local plist_platform="$4"
  local sdk_name="$5"
  local target_triple="$6"
  local install_name="$7"
  local is_macos="$8"

  local sdk_path
  sdk_path="$(xcrun --sdk "$sdk_name" --show-sdk-path)"
  echo "==> Linking dynamic LibmpvDynamic slice: $slice_id ($target_triple)"

  local fw_dir="$WORK_DIR/slices/$slice_id/LibmpvDynamic.framework"
  rm -rf "$fw_dir"

  local link_args=()
  for entry in "${ARTIFACTS[@]}"; do
    IFS='|' read -r name _ _ filter <<< "$entry"
    if [[ "$filter" == "macos" && "$is_macos" != "1" ]]; then
      continue
    fi
    local xcf="$CACHE_DIR/extracted/${name}.xcframework"
    local bin
    bin="$(resolve_slice_bin "$xcf" "$platform_key" "$variant")"
    if [[ "$name" == "Libmpv" ]]; then
      link_args+=("-Wl,-force_load,$bin")
    else
      link_args+=("$bin")
    fi
  done

  local extra="$WORK_DIR/extended-$slice_id"
  mkdir -p "$extra"
  (
    cd "$extra"
    "$WORK_DIR/ffmpeg-9.1/configure" --disable-autodetect --disable-everything --disable-programs \
      --disable-doc --disable-debug --enable-version3 --enable-pic --enable-cross-compile \
      --arch=aarch64 --target-os=darwin --sysroot="$sdk_path" --cc="clang -target $target_triple" \
      --extra-cflags="-Dff_mpegps_demuxer=ff_extra_mpegps_demuxer" \
      --enable-decoder=vvc,theora,dnxhd,sami --enable-parser=vvc,dnxhd \
      --enable-demuxer=vvc,dnxhd,ogg,sami,vobsub \
      --enable-filter=atadenoise,dynaudnorm,acompressor,blackdetect,signalstats,alimiter,highpass,lowpass
    python3 "$SCRIPT_DIR/extend_ffmpeg.py" "${link_args[1]}" "${link_args[3]}" "${link_args[4]}"
    make -j6 libavcodec/libavcodec.a libavformat/libavformat.a libavfilter/libavfilter.a
  )
  link_args=("$extra"/libavcodec/{allcodecs,parsers}.o "$extra"/libavformat/allformats.o
             "$extra"/libavfilter/allfilters.o "${link_args[@]}" "$extra"/libav{codec,format,filter}/libav*.a)

  local platform_frameworks=(
    -framework AVFoundation
    -framework CoreAudio
    -framework AudioToolbox
    -framework CoreVideo
    -framework CoreFoundation
    -framework CoreMedia
    -framework CoreText
    -framework Metal
    -framework VideoToolbox
    -framework QuartzCore
    -framework IOSurface
    -framework Foundation
    -framework Security
  )
  if [[ "$is_macos" == "1" ]]; then
    platform_frameworks+=(-framework AppKit -framework Cocoa -framework IOKit -framework CoreServices -framework CoreGraphics)
  else
    platform_frameworks+=(-framework UIKit -framework CoreGraphics -framework OpenGLES)
  fi

  local out_bin
  local headers_dir
  local modules_dir
  local license_dst
  local info_plist

  if [[ "$is_macos" == "1" ]]; then
    mkdir -p "$fw_dir/Versions/A/Headers" "$fw_dir/Versions/A/Modules" "$fw_dir/Versions/A/Resources"
    out_bin="$fw_dir/Versions/A/LibmpvDynamic"
    headers_dir="$fw_dir/Versions/A/Headers"
    modules_dir="$fw_dir/Versions/A/Modules"
    license_dst="$fw_dir/Versions/A/Resources/LICENSE-LGPL-3.0.txt"
    info_plist="$fw_dir/Versions/A/Resources/Info.plist"
  else
    mkdir -p "$fw_dir/Headers" "$fw_dir/Modules"
    out_bin="$fw_dir/LibmpvDynamic"
    headers_dir="$fw_dir/Headers"
    modules_dir="$fw_dir/Modules"
    license_dst="$fw_dir/LICENSE-LGPL-3.0.txt"
    info_plist="$fw_dir/Info.plist"
  fi

  local swift_toolchain_lib
  swift_toolchain_lib="$(cd "$(dirname "$(xcrun --find swift)")/../lib/swift/$sdk_name" && pwd)"

  clang++ -dynamiclib \
    -isysroot "$sdk_path" \
    -target "$target_triple" \
    -install_name "$install_name" \
    -compatibility_version 2.0.0 -current_version 2.3.0 \
    -L"$swift_toolchain_lib" \
    -Wl,-dead_strip \
    "${link_args[@]}" \
    "${platform_frameworks[@]}" \
    -lbz2 -liconv -lexpat -lresolv -lxml2 -lz -lc++ \
    -o "$out_bin"

  # 拷贝 Libmpv C 公共头文件
  local mpv_hdr_src
  mpv_hdr_src="$(find "$CACHE_DIR/extracted/Libmpv.xcframework" -type d -name Headers | head -n 1)"
  cp -R "$mpv_hdr_src"/* "$headers_dir/"
  cp "$LICENSE_FILE" "$license_dst"

  cat > "$modules_dir/module.modulemap" <<'EOF'
framework module LibmpvDynamic {
    header "mpv/client.h"
    header "mpv/render.h"
    header "mpv/stream_cb.h"
    export *
}
EOF

  cat > "$info_plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>LibmpvDynamic</string>
  <key>CFBundleIdentifier</key><string>org.orbiray.LibmpvDynamic</string>
  <key>CFBundleName</key><string>LibmpvDynamic</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>1.1.1</string>
  <key>CFBundleVersion</key><string>1.1.1</string>
  <key>CFBundleSupportedPlatforms</key><array><string>$plist_platform</string></array>
</dict>
</plist>
EOF

  if [[ "$is_macos" == "1" ]]; then
    ln -s A "$fw_dir/Versions/Current"
    ln -s Versions/Current/LibmpvDynamic "$fw_dir/LibmpvDynamic"
    ln -s Versions/Current/Headers "$fw_dir/Headers"
    ln -s Versions/Current/Modules "$fw_dir/Modules"
    ln -s Versions/Current/Resources "$fw_dir/Resources"
  fi
}

BUILT_SLICES=()

link_dynamic_slice "macos-arm64" "macos" "" "MacOSX" "macosx" "arm64-apple-macos14.0" "@rpath/LibmpvDynamic.framework/Versions/A/LibmpvDynamic" "1"
BUILT_SLICES+=("macos-arm64|macos|arm64||LibmpvDynamic.framework/Versions/A/LibmpvDynamic")

if xcodebuild -showsdks < /dev/null >/dev/null 2>&1; then
  link_dynamic_slice "ios-arm64" "ios" "" "iPhoneOS" "iphoneos" "arm64-apple-ios17.0" "@rpath/LibmpvDynamic.framework/LibmpvDynamic" "0"
  BUILT_SLICES+=("ios-arm64|ios|arm64||LibmpvDynamic.framework/LibmpvDynamic")

  link_dynamic_slice "ios-arm64-simulator" "ios" "simulator" "iPhoneSimulator" "iphonesimulator" "arm64-apple-ios17.0-simulator" "@rpath/LibmpvDynamic.framework/LibmpvDynamic" "0"
  BUILT_SLICES+=("ios-arm64-simulator|ios|arm64|simulator|LibmpvDynamic.framework/LibmpvDynamic")

  link_dynamic_slice "tvos-arm64" "tvos" "" "AppleTVOS" "appletvos" "arm64-apple-tvos17.0" "@rpath/LibmpvDynamic.framework/LibmpvDynamic" "0"
  BUILT_SLICES+=("tvos-arm64|tvos|arm64||LibmpvDynamic.framework/LibmpvDynamic")

  link_dynamic_slice "tvos-arm64-simulator" "tvos" "simulator" "AppleTVSimulator" "appletvsimulator" "arm64-apple-tvos17.0-simulator" "@rpath/LibmpvDynamic.framework/LibmpvDynamic" "0"
  BUILT_SLICES+=("tvos-arm64-simulator|tvos|arm64|simulator|LibmpvDynamic.framework/LibmpvDynamic")
fi

XCF_PATH="$OUT_DIR/LibmpvDynamic.xcframework"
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
        "LibraryPath": "LibmpvDynamic.framework",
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

echo "==> Step 2: Running LGPL dynamic framework audit..."
"$SCRIPT_DIR/verify_lgpl_xcframework.sh" "$XCF_PATH"

echo "==> Step 3: Verifying public mpv C ABI symbols & dynamic deps..."
nm -gU "$XCF_PATH/macos-arm64/LibmpvDynamic.framework/Versions/A/LibmpvDynamic" | grep -E ' _mpv_(create|initialize|command|set_option_string|get_property_string|wait_event|terminate_destroy)$'
otool -L "$XCF_PATH/macos-arm64/LibmpvDynamic.framework/Versions/A/LibmpvDynamic" | head -n 30
echo "==> Done: $XCF_PATH"
