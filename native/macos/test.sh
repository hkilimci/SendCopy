#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CORE="$ROOT/rust-core"
HERE="$ROOT/native/macos"
(cd "$CORE" && cargo test --locked --lib clipboard_bundle && cargo build --locked --lib)
(cd "$ROOT/native/mcp" && cargo test --locked && cargo build --locked)
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx13.0" \
    -import-objc-header "$CORE/native/include/sendcopy_core.h" \
    "$CORE/native/swift/SendCopyCore.swift" "$ROOT/native/apple/PictureText.swift" "$HERE/Sources/Clipboard.swift" "$HERE/Sources/Core.swift" "$HERE/Sources/Meeting.swift" "$HERE/Sources/Paste.swift" "$HERE/Sources/Shortcut.swift" "$HERE/Sources/History.swift" "$HERE/Sources/Transfers.swift" "$HERE/Sources/Update.swift" "$HERE/Sources/Agents.swift" "$HERE/Tests/Smoke.swift" \
    -L "$CORE/target/debug" -lsendcopy_core -Xlinker -rpath -Xlinker "$CORE/target/debug" \
    -framework AppKit -framework Security -framework Carbon -o "$WORK/smoke"
SENDCOPY_MCP="$ROOT/native/mcp/target/debug/sendcopy-mcp" "$WORK/smoke"
# The whole model of the app against a real relay.
command -v go >/dev/null || { echo "Go is missing, so the live test is skipped."; exit 0; }
(cd "$ROOT/backend" && go build -o "$WORK/relay" .)
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx13.0" \
    -import-objc-header "$CORE/native/include/sendcopy_core.h" \
    "$CORE/native/swift/SendCopyCore.swift" "$ROOT/native/apple/PictureText.swift" $(ls "$HERE"/Sources/*.swift | grep -v /Main.swift) "$HERE/Tests/Live.swift" \
    -L "$CORE/target/debug" -lsendcopy_core -Xlinker -rpath -Xlinker "$CORE/target/debug" -o "$WORK/sendcopy-live"
SENDCOPY_TEST_BACKEND="$WORK/relay" "$WORK/sendcopy-live"
