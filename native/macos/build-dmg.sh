#!/usr/bin/env bash
# Builds the app and puts it into build/SendCopy.dmg, for the processor of this Mac. The result is not notarized.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
bash "$HERE/build.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cp -R "$HERE/build/SendCopy.app" "$WORK/"
ln -s /Applications "$WORK/Applications"
# Another program, such as a virus scanner, can keep the new volume busy for a moment.
for attempt in 1 2 3; do
    if hdiutil create -volname SendCopy -srcfolder "$WORK" -format UDZO -ov "$HERE/build/SendCopy.dmg" >/dev/null; then break; fi
    [ "$attempt" -lt 3 ] || exit 1
    sleep 5
done
hdiutil verify "$HERE/build/SendCopy.dmg" >/dev/null 2>&1
echo "$HERE/build/SendCopy.dmg"
