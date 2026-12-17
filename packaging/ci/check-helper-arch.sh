#!/bin/bash
# Assert a bridge helper binary is universal: it must contain both arm64 and
# x86_64 Mach-O slices. Token matching is exact, so arm64e or x86_64h alone
# does not satisfy the check.
#
# Usage: bash packaging/ci/check-helper-arch.sh <binary>
# Exit codes: 0 both slices present, 1 check failed, 2 usage error.

set -euo pipefail

usage() {
  echo "usage: $0 <binary>" >&2
  exit 2
}

if [ "$#" -ne 1 ]; then
  usage
fi

BIN="$1"
if [ ! -f "$BIN" ]; then
  echo "FAIL: helper binary not found: $BIN" >&2
  exit 1
fi
if [ ! -r "$BIN" ]; then
  echo "FAIL: helper binary is not readable: $BIN" >&2
  exit 1
fi

if ! raw_archs="$(lipo -archs "$BIN" 2>&1)"; then
  echo "FAIL: lipo -archs failed for $BIN: $raw_archs" >&2
  exit 1
fi
archs="$(printf '%s' "$raw_archs" | tr -s '[:space:]' ' ')"
archs="${archs# }"
archs="${archs% }"
norm=" $archs "

missing=0
case "$norm" in
  *" arm64 "*) ;;
  *)
    echo "FAIL: arm64 slice missing (lipo -archs: ${archs:-<empty>})" >&2
    missing=1
    ;;
esac
case "$norm" in
  *" x86_64 "*) ;;
  *)
    echo "FAIL: x86_64 slice missing (lipo -archs: ${archs:-<empty>})" >&2
    missing=1
    ;;
esac

if [ "$missing" -ne 0 ]; then
  exit 1
fi
echo "ok: helper has arm64 and x86_64 ($archs)"
echo "RESULT: OK"
exit 0
