#!/usr/bin/env bash
# Builds "SendCopy Monitor.app". Needs macOS 14 or later and Xcode 16 or later. It does not need Rust.
set -euo pipefail
[[ "$(uname -s)" == Darwin ]] || { echo "Run this on macOS with Xcode." >&2; exit 1; }
HERE="$(cd "$(dirname "$0")" && pwd)"
BUILD="$HERE/build"
APP="$BUILD/SendCopy Monitor.app"
swift build --package-path "$HERE" -c release --product SendCopyMonitor
PROGRAMS="$(swift build --package-path "$HERE" -c release --show-bin-path)"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$HERE/Info.plist" "$APP/Contents/Info.plist"
cp "$PROGRAMS/SendCopyMonitor" "$APP/Contents/MacOS/SendCopyMonitor"
WORK="$(mktemp -d "$BUILD/icon.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
ICONSET="$WORK/SendCopyMonitor.iconset"
mkdir "$ICONSET"
for size in 16 32 128 256 512; do
    double=$((size * 2))
    sips -z "$size" "$size" "$HERE/icon.png" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    sips -z "$double" "$double" "$HERE/icon.png" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/SendCopyMonitor.icns"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
echo "$APP"
