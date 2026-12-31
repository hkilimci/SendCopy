#!/usr/bin/env bash
# Tests the layers without iOS APIs, with the real Rust core and a real relay. Needs Linux or a Mac, Rust, Go and Swift 6.1 or later.
# Further arguments go to swift test, for example `--filter LiveTests`.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CORE="$HERE/../../rust-core"
LIBS="$(mkdir -p "$CORE/target/debug" && cd "$CORE/target/debug" && pwd)"
(cd "$CORE" && cargo build --locked --lib)
(cd "$HERE/../../backend" && go build -o "$LIBS/sendcopy-relay" .)
SENDCOPY_TEST_BACKEND="$LIBS/sendcopy-relay" swift test --package-path "$HERE" -Xlinker "-L$LIBS" -Xlinker -rpath -Xlinker "$LIBS" "$@"
