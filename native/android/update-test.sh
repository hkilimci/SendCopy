#!/usr/bin/env bash
# Checks on the connected emulator that the release app finds, downloads and installs a newer version of itself.
# Needs the same as release-test.sh, the core of build-core.sh, Gradle and Python. Both versions get the debug key.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
APP=com.azrapps.sendcopy
SCREEN=/data/local/tmp/sendcopy-screen.xml
PORT=8793
ADB="$ANDROID_HOME/platform-tools/adb"
if "$ADB" shell pm path "$APP" | grep -q package:; then
    echo "SendCopy is already on this device. Its data would change the result, so remove the app first." >&2
    exit 1
fi
WORK="$(mktemp -d)"
trap 'kill "${SERVER:-}" 2>/dev/null || true; rm -rf "$WORK"' EXIT
build() {
    gradle -p "$HERE" :app:assembleRelease -Psendcopy.version="$1" -Psendcopy.updates="http://localhost:$PORT/latest.json"
    cp "$HERE/app/build/outputs/apk/release/app-release.apk" "$WORK/SendCopy-$1-android.apk"
}
build 9.0.0
build 9.0.1
NEW="SendCopy-9.0.1-android.apk"
python3 - "$WORK" "$NEW" "$PORT" <<'PYTHON'
import hashlib, json, pathlib, sys
folder, name, port = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
apk = (folder / name).read_bytes()
asset = {"name": name, "size": len(apk), "digest": "sha256:" + hashlib.sha256(apk).hexdigest(), "browser_download_url": f"http://localhost:{port}/{name}"}
(folder / "latest.json").write_text(json.dumps({"tag_name": "v9.0.1", "draft": False, "prerelease": False, "assets": [asset]}))
PYTHON
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$WORK" &
SERVER=$!
"$ADB" reverse "tcp:$PORT" "tcp:$PORT"
"$ADB" shell settings put global hide_error_dialogs 1
"$ADB" install "$WORK/SendCopy-9.0.0-android.apk"
# The user allows this in the settings of Android, which look different on each phone.
"$ADB" shell appops set "$APP" REQUEST_INSTALL_PACKAGES allow
"$ADB" shell pm grant "$APP" android.permission.POST_NOTIFICATIONS 2>/dev/null || true

content=""
look() { content="$("$ADB" shell "rm -f $SCREEN; uiautomator dump $SCREEN >/dev/null 2>&1; cat $SCREEN 2>/dev/null" | tr '>' '\n' || true)"; }
# Taps the middle of the first element whose line on the screen matches the pattern.
tap() {
    local box
    box="$(grep -E -m1 "$1" <<<"$content" | sed -E 's/.*bounds="\[([0-9]+),([0-9]+)\]\[([0-9]+),([0-9]+)\]".*/\1 \2 \3 \4/')"
    [ -n "$box" ] || return 1
    read -r left top right bottom <<<"$box"
    "$ADB" shell input tap $(((left + right) / 2)) $(((top + bottom) / 2))
}
version() { "$ADB" shell dumpsys package "$APP" | sed -n 's/.*versionName=//p' | head -1 | tr -d '\r'; }
"$ADB" shell am start -W -n "$APP/com.sendcopy.app.MainActivity"
isAsked=no
for _ in $(seq 90); do
    if [ "$(version)" = 9.0.1 ]; then
        echo "Version 9.0.1 is installed. Android asked the user: $isAsked."
        # The receiver of the new version starts a moment later.
        for _ in $(seq 20); do
            if "$ADB" shell dumpsys notification --noredact | grep -q "SendCopy was updated"; then
                echo "The new version tells the user that it is ready."
                "$ADB" shell am start -W -n "$APP/com.sendcopy.app.MainActivity"
                exit 0
            fi
            sleep 1
        done
        echo "The new version did not tell the user that it is ready." >&2
        exit 1
    fi
    look
    # The window of Android is above the app, so it comes first.
    if grep -qE 'package="com\.(google\.)?android\.packageinstaller"' <<<"$content"; then
        if tap 'text="(Install|INSTALL|Update|UPDATE)"'; then isAsked=yes; fi
    elif tap 'resource-id="skipWelcome"'; then :
    elif tap 'resource-id="installUpdate"'; then :
    # The app looks for the new version by itself a moment after its start.
    elif grep -qE 'resource-id="(checkNow|cancelUpdate)"' <<<"$content"; then :
    # Slow, so that the page does not run past the button.
    elif grep -q 'resource-id="settings"' <<<"$content"; then "$ADB" shell input swipe 300 1200 300 600 1000
    else tap 'resource-id="section.Settings"' || true
    fi
    sleep 1
done
echo "The app did not update itself. Its version is $(version), and the screen shows:" >&2
grep -oE 'text="[^"]+"' <<<"$content" >&2 || true
"$ADB" logcat -d -t 200 '*:E' >&2
exit 1
