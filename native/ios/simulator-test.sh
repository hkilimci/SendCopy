#!/usr/bin/env bash
# Builds the app, and tests `Platform`, the screens and the share extension on a small and on a large iPhone and on an iPad mini in the simulator, with a live relay on this Mac.
# Needs a Mac with Xcode 26, Rust and Go. `PHONES=small`, `PHONES=large` or `PHONES=tablet` tests one of them. Further arguments go to xcodebuild.
# The findings appear at once. The full log and the result with the pictures are in `build/<phone>.log` and `build/<phone>.xcresult`.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/build"
PORT="${RELAY_PORT:-18080}"
LIMIT="${LIMIT_SECONDS:-3600}"
mkdir -p "$OUT"
[ -d "$OUT/SendCopyCore.xcframework" ] || "$HERE/build-core.sh" simulator
note() { echo "$(date +%T) $*"; }

RELAY=
devices=
finish() {
    [ -z "$RELAY" ] || kill "$RELAY" 2>/dev/null || true
    for id in $devices; do xcrun simctl delete "$id" || true; done
}
trap finish EXIT

# One simulator after another: two at the same time are much slower on a Mac with few cores. The first one starts during the build.
create() {
    local pattern='iPhone-SE-3rd-generation' type
    [ "$1" != large ] || pattern='iPhone-[0-9]*-Pro-Max'
    [ "$1" != tablet ] || pattern='iPad-mini-A[0-9]*-Pro'
    # The newest one that the installed iOS supports.
    for type in $(xcrun simctl list devicetypes | grep -o "com.apple.CoreSimulator.SimDeviceType.$pattern" | sort -rV); do
        device="$(xcrun simctl create "SendCopy $1" "$type" 2>/dev/null)" && break
    done
    devices="$devices $device"
    xcrun simctl boot "$device"
}
phones="${PHONES:-small large tablet}"
create "${phones%% *}"
first="$device"

build() {
    xcodebuild "$1" -project "$HERE/App/SendCopy.xcodeproj" -scheme SendCopy -derivedDataPath "$OUT/derived" -destination "$2" \
        COMPILER_INDEX_STORE_ENABLE=NO ARCHS=arm64 "${@:3}"
}
note "Build"
build build-for-testing "generic/platform=iOS Simulator" -quiet -IDEBuildingContinueBuildingAfterErrors=YES

(cd "$HERE/../../backend" && go build -o "$OUT/relay" .)
(cd "$OUT" && HOST=127.0.0.1 PORT="$PORT" DB_PATH="$OUT/relay.db" exec ./relay > relay.log 2>&1) &
RELAY=$!

result=0
for phone in $phones; do
    if [ "$phone" = "${phones%% *}" ]; then device="$first"; else create "$phone"; fi
    note "Start the $phone device"
    xcrun simctl bootstatus "$device" > /dev/null
    # The first start of a new simulator shows hints about the keyboard, which cover the screens.
    xcrun simctl spawn "$device" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool true
    rm -rf "$OUT/$phone.xcresult"
    note "Test on the $phone device"
    # With its own process group, so that the time limit can interrupt it. Then it still writes the result.
    set -m
    TEST_RUNNER_RELAY_PORT="$PORT" build test-without-building "id=$device" -parallel-testing-enabled NO \
        -test-timeouts-enabled YES -default-test-execution-time-allowance 1200 -maximum-test-execution-time-allowance 1200 \
        -resultBundlePath "$OUT/$phone.xcresult" "$@" > "$OUT/$phone.log" 2>&1 &
    tests=$!
    set +m
    tail -n +1 -f "$OUT/$phone.log" | grep --line-buffered -E "^Test (Case|Suite)|error:|^[✔✘]|Test run|Restarting|\*\* TEST" &
    (sleep "$LIMIT" > /dev/null 2>&1; echo "The time is over."; kill -INT -- "-$tests") 2>/dev/null &
    limit=$!
    wait "$tests" || result=$?
    sleep 1
    pkill -P "$limit" sleep || true
    kill "$limit" 2>/dev/null || true
    pkill -P $$ tail || true
    xcrun simctl shutdown "$device" || true
done
note "End"
exit "$result"
