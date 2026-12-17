#!/bin/bash
# Licensed GPL-3.0-only; see ../LICENSE for the full license text.
#
# Host-side assertions for the virtual audio driver.
#
# Builds BlackHoleTests/main.c (which includes BlackHole.c into the same
# translation unit) into a temporary directory and runs it in user space.
# Nothing is installed, /Library/Audio/Plug-Ins/HAL is never written, no
# privileges are escalated and the driver is never loaded into coreaudiod.
#
# Usage: bash blackhole-src/BlackHoleTests/run-host-tests.sh

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
TESTS="$HERE/main.c"
DRIVER="$HERE/../BlackHole/BlackHole.c"

if [ ! -f "$TESTS" ]; then
    echo "error: missing $TESTS" >&2
    exit 2
fi
if [ ! -f "$DRIVER" ]; then
    echo "error: missing $DRIVER" >&2
    exit 2
fi

# The SDK is required for the system headers (stdio.h and friends); fall back to
# a plain clang only when xcrun itself is unavailable.
if command -v xcrun >/dev/null 2>&1; then
    CC=(xcrun --sdk macosx clang)
else
    CC=(clang)
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/d3200mic-host-tests.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# -Wno-format-extra-args / -Wno-unused-but-set-variable silence upstream
# warnings that are unrelated to these assertions.
FLAGS=(
    -std=gnu11 -g -O0 -Wall -Wextra
    -Wno-format-extra-args -Wno-unused-but-set-variable
)

"${CC[@]}" "${FLAGS[@]}" \
    -o "$WORK/host-tests" "$TESTS" \
    -framework CoreAudio -framework CoreFoundation -framework Accelerate

"$WORK/host-tests"

# The same translation unit again with AddressSanitizer. A memory error in the
# property code (for example a list fill loop that walks past its object table)
# must fail the run even when the returned values happen to look right. Leak
# detection is off because the driver intentionally keeps process-lifetime
# objects such as the box name.
echo
echo "== AddressSanitizer =="
"${CC[@]}" "${FLAGS[@]}" -fsanitize=address -fno-omit-frame-pointer \
    -o "$WORK/host-tests-asan" "$TESTS" \
    -framework CoreAudio -framework CoreFoundation -framework Accelerate

ASAN_OPTIONS=detect_leaks=0 "$WORK/host-tests-asan"
