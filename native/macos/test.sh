#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CORE="$ROOT/rust-core"
HERE="$ROOT/native/macos"
(cd "$CORE" && cargo test --locked --lib clipboard_bundle && cargo build --locked --lib)
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx13.0" \
    -import-objc-header "$CORE/native/include/sendcopy_core.h" \
    "$CORE/native/swift/SendCopyCore.swift" "$ROOT/native/apple/PictureText.swift" "$HERE/Sources/Clipboard.swift" "$HERE/Sources/Core.swift" "$HERE/Sources/Paste.swift" "$HERE/Sources/Shortcut.swift" "$HERE/Sources/History.swift" "$HERE/Sources/Transfers.swift" "$HERE/Sources/Update.swift" "$HERE/Tests/Smoke.swift" \
    -L "$CORE/target/debug" -lsendcopy_core -Xlinker -rpath -Xlinker "$CORE/target/debug" \
    -framework AppKit -framework Security -framework Carbon -o "$WORK/smoke"
"$WORK/smoke"
