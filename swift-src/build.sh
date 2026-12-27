#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
PROJECT="$(cd "$ROOT/.." && pwd)"
OUT="$PROJECT/dist/swift"
BUILD="$ROOT/build"
mkdir -p "$OUT" "$BUILD"

build_arch() {
  local arch="$1"
  local target="$2"
  local label="$3"
  local name="Codex-ZH-Swift-$label"
  local app="$OUT/$name.app"
  local macos="$app/Contents/MacOS"
  local resources="$app/Contents/Resources"
  rm -rf "$app"
  mkdir -p "$macos" "$resources"

  echo "Compiling $label ($target)"
  swiftc -swift-version 5 -O -whole-module-optimization \
    -target "$target" \
    -framework AppKit -framework Foundation \
    "$ROOT"/Sources/*.swift \
    -o "$macos/codex-zh"

  cp "$ROOT/Info.plist" "$app/Contents/Info.plist"
  cp "$PROJECT/mac-src/AppIcon.icns" "$resources/AppIcon.icns"
  chmod 755 "$macos/codex-zh"
  codesign --force --deep --sign - "$app"

  local stage="$BUILD/dmg-$label"
  rm -rf "$stage"
  mkdir -p "$stage"
  cp -R "$app" "$stage/Codex 汉化助手.app"
  ln -s /Applications "$stage/Applications"
  local dmg="$OUT/$name.dmg"
  rm -f "$dmg"
  hdiutil create -volname "Codex 汉化助手" -srcfolder "$stage" -ov -format UDZO "$dmg" >/dev/null
}

build_arch arm64 arm64-apple-macos11.0 arm64
build_arch x64 x86_64-apple-macos11.0 x64

(
  cd "$OUT"
  shasum -a 256 Codex-ZH-Swift-*.dmg > SHA256SUMS.txt
)

echo "Built:"
find "$OUT" -maxdepth 2 -type f -print
