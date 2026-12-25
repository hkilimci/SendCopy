#!/usr/bin/env bash
# Builds the Rust core as `build/SendCopyCore.xcframework`. The Xcode project needs it, so run this first and after each change of the core.
# Needs a Mac with Xcode and Rust. Without an argument it builds for iPhones and for the simulator of Macs with Apple silicon.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CORE="$HERE/../../rust-core"
OUT="$HERE/build"
[ $# -gt 0 ] || set -- device simulator
mkdir -p "$OUT/headers"
cp "$CORE/native/include/sendcopy_core.h" "$OUT/headers/"
printf 'module CSendCopyCore {\n    header "sendcopy_core.h"\n    export *\n}\n' > "$OUT/headers/module.modulemap"
libraries=()
for kind in "$@"; do
    case "$kind" in
        device) target=aarch64-apple-ios ;;
        simulator) target=aarch64-apple-ios-sim ;;
        *) echo "Use: $0 [device] [simulator]" >&2; exit 1 ;;
    esac
    command -v rustup >/dev/null && rustup target add "$target"
    # The debug information makes the library ten times larger, and nobody reads it on a phone.
    (cd "$CORE" && IPHONEOS_DEPLOYMENT_TARGET=17.0 CARGO_PROFILE_RELEASE_STRIP=debuginfo cargo rustc --locked --release --lib --target "$target" --crate-type staticlib)
    libraries+=(-library "$CORE/target/$target/release/libsendcopy_core.a" -headers "$OUT/headers")
done
rm -rf "$OUT/SendCopyCore.xcframework"
xcodebuild -create-xcframework "${libraries[@]}" -output "$OUT/SendCopyCore.xcframework"
