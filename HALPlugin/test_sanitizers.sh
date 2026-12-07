#!/bin/zsh
# Build and run HALPlugin/LSOutput.driver + harness.c under ASan+UBSan and ThreadSanitizer.
set -euo pipefail
SRC_DIR="${0:A:h}"
TMP_ROOT=$(mktemp -d)
trap 'rm -rf "$TMP_ROOT"' EXIT

run_san() {
    local label="$1"
    local san_flags="$2"
    local dir="$TMP_ROOT/$label"
    mkdir -p "$dir/LSOutput.driver/Contents/MacOS"
    echo "=== [$label] compiling LSOutput.driver + harness ==="
    clang -bundle -O1 -g $san_flags -fno-omit-frame-pointer \
        -Wall -Wextra -Wno-unused-function -Wno-unused-parameter \
        -Werror=implicit-function-declaration \
        -framework CoreAudio -framework CoreFoundation \
        -o "$dir/LSOutput.driver/Contents/MacOS/LSOutput" "$SRC_DIR/LSOutput.c"
    cp "$SRC_DIR/Info.plist" "$dir/LSOutput.driver/Contents/Info.plist"
    clang -O1 -g $san_flags -fno-omit-frame-pointer \
        -o "$dir/harness" "$SRC_DIR/harness.c" \
        -framework CoreAudio -framework CoreFoundation
    echo "=== [$label] running harness ==="
    if [ "$label" = "asan-ubsan" ]; then
        UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=1 ASAN_OPTIONS=detect_leaks=0 "$dir/harness" "$dir/LSOutput.driver"
    else
        TSAN_OPTIONS=halt_on_error=1 "$dir/harness" "$dir/LSOutput.driver"
    fi
}

run_san "asan-ubsan" "-fsanitize=address,undefined"
run_san "tsan" "-fsanitize=thread"
echo "=== All HALPlugin sanitizer runs passed ==="
