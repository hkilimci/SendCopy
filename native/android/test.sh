#!/usr/bin/env bash
# Tests the layers without Android APIs, with the real Rust core and a real relay. Needs Linux, Rust, Go, a C compiler, JDK 17+ and Gradle.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CORE="$ROOT/rust-core"
LIBS="$CORE/target/debug"
JAVA="${JAVA_HOME:-$(dirname "$(dirname "$(readlink -f "$(command -v javac)")")")}"
(cd "$CORE" && cargo build --locked --lib)
(cd "$ROOT/backend" && go build -o "$LIBS/sendcopy-relay" .)
cc -std=c11 -Wall -Wextra -Werror -shared -fPIC -I"$JAVA/include" -I"$JAVA/include/linux" -I"$CORE/native/include" \
    "$CORE/native/android/sendcopy_jni.c" -L"$LIBS" -lsendcopy_core -Wl,-rpath,"$LIBS" -o "$LIBS/libsendcopy_jni.so"
SENDCOPY_CORE_LIBS="$LIBS" SENDCOPY_TEST_BACKEND="$LIBS/sendcopy-relay" gradle -p "$ROOT/native/android" :domain:test :session:test :presentation:test "$@"
