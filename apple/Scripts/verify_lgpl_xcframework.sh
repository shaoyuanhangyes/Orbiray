#!/usr/bin/env bash
set -euo pipefail

# Orbiray M0/M1 LGPL 动态库合规核验脚本
# 校验规则：
# 1. 路径名与 Info.plist 中不得出现 GPL 变体标识（如 -GPL、libsmbclient）
# 2. 解析 Info.plist 中每个 slice 的真实二进制路径，确认全部为 Mach-O 动态共享库
#    （dynamically linked shared library），严禁放行静态归档（current ar archive）
# 3. 检查符号表中不得包含已知 GPL 强特征符号（如 x264_encoder_open / x265_encoder_open / smbc_init）

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <path-to-xcframework> [more-xcframeworks...]" >&2
  exit 2
fi

FAIL=0

check_xcframework() {
  local xcf="$1"
  echo "==> Auditing: $xcf"

  if [[ ! -d "$xcf" ]]; then
    echo "  [FAIL] Not a directory: $xcf"
    FAIL=1
    return
  fi

  local base
  base="$(basename "$xcf")"
  if echo "$base" | grep -qiE '(-gpl|smbclient)'; then
    echo "  [FAIL] Forbidden GPL variant name detected: $base"
    FAIL=1
  fi

  local plist="$xcf/Info.plist"
  if [[ ! -f "$plist" ]]; then
    echo "  [FAIL] Missing Info.plist in $xcf"
    FAIL=1
    return
  fi

  local binaries
  binaries="$(python3 - "$xcf" "$plist" <<'PY'
import os, plistlib, sys
xcf, plist_path = sys.argv[1], sys.argv[2]
with open(plist_path, "rb") as f:
    data = plistlib.load(f)
for lib in data.get("AvailableLibraries", []):
    ident = lib.get("LibraryIdentifier", "")
    lib_path = lib.get("LibraryPath", "")
    bin_path = lib.get("BinaryPath", "")
    if bin_path:
        p = os.path.join(xcf, ident, bin_path)
    elif lib_path.endswith(".framework"):
        fw_name = os.path.splitext(os.path.basename(lib_path))[0]
        p = os.path.join(xcf, ident, lib_path, fw_name)
    else:
        p = os.path.join(xcf, ident, lib_path)
    print(f"{ident}\t{os.path.realpath(p)}")
PY
)"

  local found_bins=0
  while IFS=$'\t' read -r ident bin; do
    [[ -z "$bin" ]] && continue
    found_bins=$((found_bins + 1))
    if [[ ! -f "$bin" ]]; then
      echo "  [FAIL] Missing binary for slice $ident: $bin"
      FAIL=1
      continue
    fi
    local fdesc
    fdesc="$(file "$bin")"
    echo "  [SLICE] $ident"
    echo "          $fdesc"

    if echo "$fdesc" | grep -qi "current ar archive"; then
      echo "  [FAIL] Static archive detected (violates LGPL dynamic linking constraint)"
      FAIL=1
    elif ! echo "$fdesc" | grep -qi "dynamically linked shared library"; then
      echo "  [FAIL] Binary is not a Mach-O dynamically linked shared library"
      FAIL=1
    else
      echo "  [PASS] Dynamic Mach-O shared library verified."
    fi

    if nm -gU "$bin" 2>/dev/null | grep -qE '(x264_encoder_open|x265_encoder_open|smbc_init|smbc_new_context)'; then
      echo "  [FAIL] Forbidden GPL symbol detected in $bin"
      FAIL=1
    fi
  done <<< "$binaries"

  if [[ $found_bins -eq 0 ]]; then
    echo "  [FAIL] No binary slices found in $plist"
    FAIL=1
  fi
}

for arg in "$@"; do
  check_xcframework "$arg"
done

if [[ $FAIL -ne 0 ]]; then
  echo "AUDIT RESULT: FAILED (LGPL dynamic linking gate blocked integration)" >&2
  exit 1
fi

echo "AUDIT RESULT: PASSED"
