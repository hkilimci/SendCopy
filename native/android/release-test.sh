#!/usr/bin/env bash
# Checks on the connected emulator that the APK of build.sh opens. The other tests use the debug app,
# and only the release app has classes that R8 renamed or removed. Needs ANDROID_HOME and an emulator without SendCopy.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
APK="${1:-$HERE/build/SendCopy.apk}"
APP=com.azrapps.sendcopy
SCREEN=/data/local/tmp/sendcopy-screen.xml
ADB="$ANDROID_HOME/platform-tools/adb"
if "$ADB" shell pm path "$APP" | grep -q package:; then
    echo "SendCopy is already on this device. Its data would change the result, so remove the app first." >&2
    exit 1
fi
# On a slow emulator Android says that its own apps do not respond, and that window would cover the app.
"$ADB" shell settings put global hide_error_dialogs 1
"$ADB" install "$APK"
# The second start reads what the first one saved.
for start in first second; do
    "$ADB" shell am force-stop "$APP"
    "$ADB" shell am start -W -n "$APP/com.sendcopy.app.MainActivity"
    # This button appears only after the Rust core and the Android Keystore have worked.
    for _ in $(seq 30); do
        content="$("$ADB" shell "rm -f $SCREEN; uiautomator dump $SCREEN >/dev/null 2>&1; cat $SCREEN 2>/dev/null" || true)"
        if [[ "$content" == *skipWelcome* ]]; then
            echo "The $start start works."
            continue 2
        fi
        sleep 1
    done
    echo "The app did not open at the $start start. The screen shows:" >&2
    echo "$content" | grep -oE 'text="[^"]+"' >&2 || true
    "$ADB" logcat -d -t 200 '*:E' >&2
    exit 1
done
