#!/usr/bin/env bash
# 预置 PDFium 二进制，绕过 pdfium_dart 构建钩子对 github.com 的直连依赖。
#
# 用法：bash tool/seed_pdfium.sh
# 说明：文件写入 .dart_tool（构建缓存），flutter clean 后需要重新执行。
set -euo pipefail

RELEASE="chromium%2F7811"
SUBDIR="chromium_7811"
MIRROR="${PDFIUM_MIRROR:-https://ghfast.top/}"
BASE="https://github.com/bblanchon/pdfium-binaries/releases/download/${RELEASE}"
DEST="$(cd "$(dirname "$0")/.." && pwd)/.dart_tool/hooks_runner/shared/pdfium_dart/build/${SUBDIR}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fetch() {
  local name="$1" member="$2" outdir="$3"
  mkdir -p "$DEST/$outdir"
  if [ -f "$DEST/$outdir/$(basename "$member")" ]; then
    echo "skip  $outdir（已存在）"
    return
  fi
  echo "fetch $name"
  curl -sSL --ssl-no-revoke -o "$TMP/$name.tgz" "${MIRROR}${BASE}/pdfium-${name}.tgz"
  tar -xzf "$TMP/$name.tgz" -C "$TMP" "$member"
  cp "$TMP/$member" "$DEST/$outdir/"
}

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) fetch "win-x64" "bin/pdfium.dll" "win-x64" ;;
  Darwin)                fetch "mac-x64" "lib/libpdfium.dylib" "mac-x64" ;;
  Linux)                 fetch "linux-x64" "lib/libpdfium.so" "linux-x64" ;;
esac

fetch "android-arm64" "lib/libpdfium.so" "android-arm64"
fetch "android-x64"   "lib/libpdfium.so" "android-x64"
fetch "android-arm"   "lib/libpdfium.so" "android-arm"

echo "完成：$DEST"
find "$DEST" -type f \( -name '*.dll' -o -name '*.so' -o -name '*.dylib' \) -exec ls -lh {} \;
