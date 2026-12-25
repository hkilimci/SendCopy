#!/usr/bin/env bash
# Tests the part without macOS APIs, with a real relay. Needs Go and Swift 6.1 or later. It also works on Linux.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
RELAY="$HERE/build/sendcopy-relay"
mkdir -p "$HERE/build"
(cd "$HERE/../../backend" && go build -o "$RELAY" .)
SENDCOPY_TEST_BACKEND="$RELAY" swift test --package-path "$HERE" "$@"
