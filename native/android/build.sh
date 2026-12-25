#!/usr/bin/env bash
# Builds the app as users get it: build/SendCopy.apk, for phones and emulators.
# Needs ANDROID_HOME, an NDK, Rust, JDK 17+ and Gradle. Set SENDCOPY_KEYSTORE, SENDCOPY_KEYSTORE_PASSWORD and SENDCOPY_KEY_ALIAS to sign it.
# Without them it gets the debug key of this computer, which is only good for tests.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
"$HERE/build-core.sh"
gradle -p "$HERE" :app:assembleRelease "$@"
mkdir -p "$HERE/build"
cp "$HERE/app/build/outputs/apk/release/app-release.apk" "$HERE/build/SendCopy.apk"
echo "$HERE/build/SendCopy.apk"
