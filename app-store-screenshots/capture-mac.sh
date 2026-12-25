#!/usr/bin/env bash
# Captures the Mac screens for the App Store with sample data, into screenshots/apple/macos/en-US.
# The terminal that runs this needs the permission Screen & System Audio Recording.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
xcodebuild -project native/macos/store/SendCopyStore.xcodeproj -scheme SendCopy -configuration Debug \
    -derivedDataPath "$WORK/build" CODE_SIGNING_ALLOWED=NO build -quiet
mkdir "$WORK/pictures"
SENDCOPY_SCREENSHOT_DIR="$WORK/pictures" "$WORK/build/Build/Products/Debug/SendCopy.app/Contents/MacOS/SendCopy"
for name in 01_History 02_Devices 03_Transfers 04_Settings; do
    [ -f "$WORK/pictures/$name.png" ] || { echo "$name was not captured. Nothing was replaced." >&2; exit 1; }
done
sips -z 900 1440 "$WORK"/pictures/*.png >/dev/null
cp "$WORK"/pictures/*.png screenshots/apple/macos/en-US/
echo "Four pictures are in screenshots/apple/macos/en-US."
