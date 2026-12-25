#!/usr/bin/env bash
# Builds the Rust core and its JNI bridge for Android. `platform` packs the result into the app.
# Needs Rust and an NDK. Choose ABIs as arguments, for example `x86_64` for an emulator.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CORE="$(cd "$HERE/../../rust-core" && pwd)"
SDK="${ANDROID_HOME:?Set ANDROID_HOME to the Android SDK}"
NDK="${ANDROID_NDK_HOME:-$(ls -d "$SDK"/ndk/* | sort -V | tail -1)}"
TOOLS="$(echo "$NDK"/toolchains/llvm/prebuilt/*/bin)"
MIN_SDK=29
# Some phones have memory pages of 16 KB. An NDK before 28 needs this option for them.
PAGES=-Wl,-z,max-page-size=16384
[ $# -gt 0 ] || set -- arm64-v8a armeabi-v7a x86_64
for abi in "$@"; do
    case "$abi" in
        arm64-v8a) target=aarch64-linux-android clang=aarch64-linux-android ;;
        armeabi-v7a) target=armv7-linux-androideabi clang=armv7a-linux-androideabi ;;
        x86_64) target=x86_64-linux-android clang=x86_64-linux-android ;;
        *) echo "Unknown ABI $abi" >&2; exit 1 ;;
    esac
    CC="$TOOLS/$clang$MIN_SDK-clang"
    out="$HERE/platform/jniLibs/$abi"
    name="${target//-/_}"
    command -v rustup >/dev/null && rustup target add "$target" >/dev/null 2>&1
    # The soname lets the bridge find the core by its name, and not by its path on this computer.
    (cd "$CORE" && env "CC_$name=$CC" "AR_$name=$TOOLS/llvm-ar" "CARGO_TARGET_$(echo "$name" | tr a-z A-Z)_LINKER=$CC" \
        CARGO_PROFILE_RELEASE_STRIP=symbols cargo rustc --locked --release --lib --target "$target" --crate-type cdylib -- -C link-arg=-Wl,-soname,libsendcopy_core.so -C "link-arg=$PAGES")
    mkdir -p "$out"
    cp "$CORE/target/$target/release/libsendcopy_core.so" "$out/"
    "$CC" -std=c11 -O2 -Wall -Wextra -Werror -shared -fPIC -s -I"$CORE/native/include" "$CORE/native/android/sendcopy_jni.c" \
        -L"$out" -lsendcopy_core -Wl,-soname,libsendcopy_jni.so "$PAGES" -o "$out/libsendcopy_jni.so"
done
