#!/usr/bin/env bash
# Builds what users of a phone download from GitHub: build/SendCopy-<version>-android.apk, which finds later releases there by itself.
# Needs the same as build.sh, and the release key. Installed copies accept an update only with this file name and this key.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
: "${SENDCOPY_KEYSTORE:?Set SENDCOPY_KEYSTORE to the file with the release key}"
: "${SENDCOPY_KEYSTORE_PASSWORD:?Set SENDCOPY_KEYSTORE_PASSWORD}"
: "${SENDCOPY_KEY_ALIAS:?Set SENDCOPY_KEY_ALIAS}"
"$HERE/build.sh" -Psendcopy.phoneOnly -Psendcopy.updates=https://api.github.com/repos/hkilimci/SendCopy/releases/latest "$@"
VERSION="$(sed -n 's/.*"versionName": "\(.*\)".*/\1/p' "$HERE/app/build/outputs/apk/release/output-metadata.json")"
APK="$HERE/build/SendCopy-$VERSION-android.apk"
mv "$HERE/build/SendCopy.apk" "$APK"
echo "$APK"
