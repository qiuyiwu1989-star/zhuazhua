#!/bin/bash
# Builds Tendedero.app into ./build without needing Xcode.
# Usage: scripts/build-app.sh [debug|release]
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
DEST="${APP_OUTPUT:-build/ZhuaZhua.app}"
source ./VERSION
REVISION="$(git rev-parse --short=12 HEAD)"

# Builds one architecture and prints the binary's path.
# The Command Line Tools for macOS 27 ship an SDK whose SwiftUI needs a macro
# plugin they do not include. If the default SDK fails, fall back to the
# newest macOS 26 SDK installed alongside it.
build_arch() {
  local triple="$1-apple-macosx14.0"
  if [ -z "${SDKROOT:-}" ] && ! swift build -c "$CONFIG" --triple "$triple" >&2; then
    FALLBACK="$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk 2>/dev/null | sort -V | tail -1)"
    if [ -z "$FALLBACK" ]; then exit 1; fi
    echo "Retrying with $FALLBACK" >&2
    export SDKROOT="$FALLBACK"
  fi
  if [ -n "${SDKROOT:-}" ]; then swift build -c "$CONFIG" --triple "$triple" >&2; fi
  cp "$(swift build -c "$CONFIG" --triple "$triple" --show-bin-path)/Tendedero" "$OUT/Tendedero-$1"
}

# A universal binary, so it runs on Apple silicon and on Intel Macs, from
# macOS 14 Sonoma onwards.
mkdir -p .build
OUT="$(mktemp -d "$PWD/.build/zz-universal.XXXXXXXX")"
trap 'rm -rf "$OUT"' EXIT
build_arch arm64
build_arch x86_64
lipo -create "$OUT/Tendedero-arm64" "$OUT/Tendedero-x86_64" -output "$OUT/Tendedero"
BIN="$OUT/Tendedero"

if [[ "$DEST" != *.app || "$DEST" == /Applications/* || "$DEST" == "$HOME/Applications/"* || -L "$DEST" ]]; then
  echo "Choose a build destination ending in .app, outside Applications" >&2
  exit 2
fi
APP="$OUT/ZhuaZhua.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Tendedero"

cp LICENSE "$APP/Contents/Resources/LICENSE"
cp scripts/zhuazhua_mcp.py "$APP/Contents/Resources/zhuazhua_mcp.py"

# Icon
WORK="$OUT/icon"
mkdir "$WORK"
swift scripts/make-capture-icon.swift "$WORK/icon.png"
ICONSET="$WORK/Tendedero.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s "$WORK/icon.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$WORK/icon.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/Tendedero.icns"
rm -rf "$WORK"

# Translations: one folder per language, listed in Info.plist so macOS knows
# which languages the app speaks.
LANGUAGES=""
for dir in Sources/Tendedero/Resources/*.lproj; do
  cp -R "$dir" "$APP/Contents/Resources/"
  LANGUAGES="$LANGUAGES<string>$(basename "$dir" .lproj)</string>"
done

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>ZhuaZhua</string>
  <key>CFBundleDisplayName</key><string>爪爪</string>
  <key>CFBundleIdentifier</key><string>com.qiuyiwu.capture</string>
  <key>CFBundleExecutable</key><string>Tendedero</string>
  <key>CFBundleIconFile</key><string>Tendedero</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
  <key>ZhuaZhuaRevision</key><string>${REVISION}</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array>${LANGUAGES}</array>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><false/>
  <key>NSServices</key>
  <array><dict>
    <key>NSMenuItem</key><dict><key>default</key><string>划线到爪爪</string></dict>
    <key>NSMessage</key><string>collectQuote</string>
    <key>NSPortName</key><string>ZhuaZhua</string>
    <key>NSSendTypes</key><array><string>public.utf8-plain-text</string><string>NSStringPboardType</string></array>
  </dict><dict>
    <key>NSMenuItem</key><dict><key>default</key><string>批注到爪爪</string></dict>
    <key>NSMessage</key><string>annotateQuote</string>
    <key>NSPortName</key><string>ZhuaZhua</string>
    <key>NSSendTypes</key><array><string>public.utf8-plain-text</string><string>NSStringPboardType</string></array>
  </dict></array>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSScreenCaptureUsageDescription</key>
  <string>你使用爪爪截图时，会截取选定的屏幕、区域或窗口。</string>
  <key>NSDesktopFolderUsageDescription</key>
  <string>ZhuaZhua watches the folder where macOS saves your screenshots so it can hang them on the line.</string>
  <key>NSDocumentsFolderUsageDescription</key>
  <string>ZhuaZhua watches the folder you chose so it can hang new images on the line.</string>
  <key>NSDownloadsFolderUsageDescription</key>
  <string>ZhuaZhua watches the folder you chose so it can hang new images on the line.</string>
</dict>
</plist>
PLIST

# Remove local build paths in the debug symbol map before signing releases.
if [ "$CONFIG" = release ]; then
  /usr/bin/strip -S "$APP/Contents/MacOS/Tendedero"
fi

# Sign with a Developer ID when one is in the keychain (or SIGN_IDENTITY is
# set), with the hardened runtime and a secure timestamp that notarization
# requires. Without one, sign ad hoc so the app still runs locally.
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application/{print $2; exit}')}"
if [ -n "$IDENTITY" ] && [ "$IDENTITY" != "-" ]; then
  codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
  echo "Signed with $IDENTITY"
else
  codesign --force --deep --sign - "$APP" >/dev/null
  echo "Signed ad hoc (no Developer ID found)"
fi
codesign --verify --deep --strict "$APP"
mkdir -p "$(dirname "$DEST")"
if [[ -e "$DEST" ]]; then
  [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$DEST/Contents/Info.plist")" == com.qiuyiwu.capture ]] || exit 2
  mv "$DEST" "$OUT/prior.app"
fi
if ! mv "$APP" "$DEST"; then
  if [[ -e "$OUT/prior.app" ]]; then mv "$OUT/prior.app" "$DEST"; fi
  exit 1
fi
echo "Built $DEST"
