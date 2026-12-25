#!/usr/bin/env bash
# Builds the app bundle for Google Play: build/SendCopy.aab. Play makes the APK of each phone from it.
# Needs the same tools as build.sh. Play does not accept the debug key, so the three variables for signing are required here.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
: "${SENDCOPY_KEYSTORE:?Set SENDCOPY_KEYSTORE to the file with the release key}"
: "${SENDCOPY_KEYSTORE_PASSWORD:?Set SENDCOPY_KEYSTORE_PASSWORD}"
: "${SENDCOPY_KEY_ALIAS:?Set SENDCOPY_KEY_ALIAS}"
"$HERE/build-core.sh"
gradle -p "$HERE" :app:bundleRelease "$@"
mkdir -p "$HERE/build"
cp "$HERE/app/build/outputs/bundle/release/app-release.aab" "$HERE/build/SendCopy.aab"
echo "$HERE/build/SendCopy.aab"
