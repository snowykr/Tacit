#!/bin/sh
set -eu

ROOT=$(CDPATH= cd "$(dirname "$0")/../.." && pwd)
mkdir -p "$ROOT/target"
WORK=$(mktemp -d "$ROOT/target/tacit-macos-tests.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

swiftc \
    "$ROOT/platforms/macos/InputTextContext.swift" \
    "$ROOT/platforms/macos/tests/InputTextContextTests.swift" \
    -o "$WORK/input-text-context-tests"
"$WORK/input-text-context-tests"

clang -fobjc-arc -fblocks \
    -c "$ROOT/platforms/macos/tests/RecordingClient.m" \
    -o "$WORK/RecordingClient.o"

# Separate static libraries and synthetic HOME directories prevent feature reuse and
# persistent learning from crossing editions or touching the installed input method.
for EDITION in enko enkoja; do
    TARGET="$WORK/target-$EDITION"
    TEST_HOME="$WORK/home-$EDITION"
    DATA="$TEST_HOME/Library/Application Support/tacit"
    mkdir -p "$DATA"
    if [ "$EDITION" = enkoja ]; then
        printf '%s\n' '{"languages":["ko","en","ja"]}' > "$DATA/settings.json"
        cargo build --manifest-path "$ROOT/Cargo.toml" -p tacit-ffi --features japanese,tacit-core/embedded-ja --target-dir "$TARGET"
    else
        printf '%s\n' '{"languages":["ko","en"]}' > "$DATA/settings.json"
        cargo build --manifest-path "$ROOT/Cargo.toml" -p tacit-ffi --target-dir "$TARGET"
    fi
    swiftc \
        -import-objc-header "$ROOT/platforms/macos/tests/RecordingClient.h" \
        "$ROOT/platforms/macos/InputTextContext.swift" \
        "$ROOT/platforms/macos/Controller.swift" \
        "$ROOT/platforms/macos/tests/ControllerTests.swift" \
        "$WORK/RecordingClient.o" \
        "$TARGET/debug/libtacit_ffi.a" \
        -framework Cocoa \
        -framework InputMethodKit \
        -framework Carbon \
        -framework Security \
        -framework CoreFoundation \
        -lresolv \
        -liconv \
        -o "$WORK/controller-tests-$EDITION"
    HOME="$TEST_HOME" TACIT_HOME="$DATA" TACIT_TEST_HOME="$TEST_HOME" "$WORK/controller-tests-$EDITION"
done
