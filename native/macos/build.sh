#!/usr/bin/env bash
set -euo pipefail
[[ "$(uname -s)" == Darwin ]] || { echo "Run this on macOS with Xcode command-line tools and Rust." >&2; exit 1; }
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HERE="$ROOT/native/macos"
CORE="$ROOT/rust-core"
PROFILE="${SENDCOPY_PROFILE:-release}"
# Override only the build profile; output is always a fresh app bundle.
case "$PROFILE" in
  release) (cd "$CORE" && cargo build --locked --lib --release);;
  debug) (cd "$CORE" && cargo build --locked --lib);;
  *) echo "Invalid profile"; exit 1;;
esac
BUILD="$HERE/build"
APP="$BUILD/SendCopy.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
cp "$HERE/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/LICENSE" "$ROOT/THIRD-PARTY-NOTICES.md" "$APP/Contents/Resources/"
ICON_WORK="$(mktemp -d "$BUILD/icon.XXXXXX")"
trap 'rm -rf "$ICON_WORK"' EXIT
ICONSET="$ICON_WORK/SendCopy.iconset"
ICON_SOURCE="$ROOT/native/ios/App/SendCopy/Assets.xcassets/AppIcon.appiconset/icon.png"
mkdir "$ICONSET"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$ICON_SOURCE" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    retina_size=$((size * 2))
    sips -z "$retina_size" "$retina_size" "$ICON_SOURCE" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/SendCopy.icns"
cp "$CORE/target/$PROFILE/libsendcopy_core.dylib" "$APP/Contents/Frameworks/"
install_name_tool -id @rpath/libsendcopy_core.dylib "$APP/Contents/Frameworks/libsendcopy_core.dylib"
# AI agents run this program. It asks the app, so it needs no rights of its own.
(cd "$ROOT/native/mcp" && MACOSX_DEPLOYMENT_TARGET=13.0 cargo build --locked --release)
mkdir "$APP/Contents/Helpers"
cp "$ROOT/native/mcp/target/release/sendcopy-mcp" "$APP/Contents/Helpers/"
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx13.0" \
    -import-objc-header "$CORE/native/include/sendcopy_core.h" \
    "$CORE/native/swift/SendCopyCore.swift" "$ROOT/native/apple/PictureText.swift" "$HERE"/Sources/*.swift \
    -L "$APP/Contents/Frameworks" -lsendcopy_core \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -framework AppKit -framework SwiftUI -framework Security -framework Carbon -framework Quartz \
    -o "$APP/Contents/MacOS/SendCopy"
codesign --force --sign - "$APP/Contents/Frameworks/libsendcopy_core.dylib"
codesign --force --sign - "$APP/Contents/Helpers/sendcopy-mcp"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
echo "$APP"
