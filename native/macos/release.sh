#!/usr/bin/env bash
# Builds what users of a Mac download from GitHub: build/SendCopy-<version>-macos-<processor>.dmg, signed and notarized.
# Set SENDCOPY_SIGN_IDENTITY to the "Developer ID Application" certificate, and SENDCOPY_NOTARY_PROFILE to a profile of notarytool.
# Copies of the app that are already installed accept an update only with this file name and these two signatures.
set -euo pipefail
: "${SENDCOPY_SIGN_IDENTITY:?Set SENDCOPY_SIGN_IDENTITY to the name of the Developer ID Application certificate}"
: "${SENDCOPY_NOTARY_PROFILE:?Set SENDCOPY_NOTARY_PROFILE to the name of the notarytool profile}"
HERE="$(cd "$(dirname "$0")" && pwd)"
sign() { codesign --force --timestamp --sign "$SENDCOPY_SIGN_IDENTITY" "$@"; }
bash "$HERE/build.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
APP="$WORK/SendCopy.app"
ditto "$HERE/build/SendCopy.app" "$APP"
ln -s /Applications "$WORK/Applications"
sign --options runtime "$APP/Contents/Frameworks/libsendcopy_core.dylib"
sign --options runtime --identifier com.azrapps.sendcopy.mcp "$APP/Contents/Helpers/sendcopy-mcp"
sign --options runtime "$APP"
codesign --verify --deep --strict "$APP"
VERSION="$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")"
IDENTIFIER="$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist")"
DMG="$HERE/build/SendCopy-$VERSION-macos-$(uname -m).dmg"
hdiutil create -volname SendCopy -srcfolder "$WORK" -fs APFS -format UDZO -ov "$DMG" >/dev/null
sign --identifier "$IDENTIFIER.dmg" "$DMG"
xcrun notarytool submit "$DMG" --keychain-profile "$SENDCOPY_NOTARY_PROFILE" --wait
xcrun stapler staple "$DMG"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
echo "$DMG"
