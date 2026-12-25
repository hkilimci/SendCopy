#!/usr/bin/env bash
# Tests `platform` and the screens of `app` on the connected x86_64 emulator, with the real Rust core and a real relay on this computer.
# Needs ANDROID_HOME, an NDK, Rust, Go, JDK 17+ and Gradle. ANDROID_SERIAL selects one of several emulators.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PORT="${RELAY_PORT:-18080}"
WORK="$(mktemp -d)"
"$HERE/build-core.sh" x86_64
(cd "$HERE/../../backend" && go build -o "$WORK/relay" .)
(cd "$WORK" && HOST=127.0.0.1 PORT="$PORT" DB_PATH="$WORK/relay.db" exec ./relay > relay.log 2>&1) &
RELAY=$!
trap 'kill "$RELAY" 2>/dev/null || true; rm -rf "$WORK"' EXIT
# The emulator then reaches the relay as its own port. Only this address works without TLS.
"$ANDROID_HOME/platform-tools/adb" reverse "tcp:$PORT" "tcp:$PORT"
# On a slow emulator Android says that its own apps do not respond, and that window would take the focus from the tests.
"$ANDROID_HOME/platform-tools/adb" shell settings put global hide_error_dialogs 1
RESULT=0
gradle -p "$HERE" :platform:lintDebug :platform:connectedDebugAndroidTest \
    :app:lintDebug :app:connectedDebugAndroidTest --continue \
    "-Pandroid.testInstrumentationRunnerArguments.relayPort=$PORT" "$@" || RESULT=$?
# Gradle names only a report file, and nobody can open that in the log of a CI run.
[ "$RESULT" = 0 ] || find "$HERE"/{platform,app}/build/outputs/androidTest-results -name '*.xml' -exec grep -hE -A25 '<testcase|<failure' {} + | grep -vE '^\s+at (androidx|android|java|kotlin|kotlinx|org)\.' | cut -c1-400 | head -200
exit "$RESULT"
