#!/bin/bash
# Assert the pcm2text helper binary matches the arm64 macOS 14 distribution
# contract:
#   - lipo -archs is exactly "arm64" (x86_64 and other slices are rejected);
#   - vtool -show-build reports macOS minos 14.0;
#   - LC_RPATH is exactly @executable_path/pcm2text-libs;
#   - otool -L links only system libraries plus the two @rpath sidecars
#     (Cmlx.framework/Versions/A/Cmlx and libswiftCompatibilitySpan.dylib);
#   - nm contains no XKCP, Keccak, Kangaroo or FIPS202 symbols.
#
# Usage: bash packaging/ci/check-helper-arch.sh <binary>
# Exit codes: 0 contract satisfied, 1 check failed, 2 usage error.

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

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

normalize_archs() {
  printf '%s' "$1" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'
}

if ! raw_archs="$(lipo -archs "$BIN" 2>&1)"; then
  fail "lipo -archs failed for $BIN: $raw_archs"
fi
archs="$(normalize_archs "$raw_archs")"
if [ -z "$archs" ]; then
  fail "lipo -archs reported no architectures for $BIN"
fi
case " $archs " in
  *" x86_64 "*)
    fail "x86_64 slice present; helper must be arm64-only (lipo -archs: $archs)"
    ;;
esac
case " $archs " in
  *" arm64 "*) ;;
  *)
    fail "arm64 slice missing (lipo -archs: $archs)"
    ;;
esac
if [ "$archs" != "arm64" ]; then
  fail "unexpected architecture slice(s); helper must be arm64-only (lipo -archs: $archs)"
fi

if ! raw_vtool="$(vtool -show-build "$BIN" 2>&1)"; then
  fail "vtool -show-build failed for $BIN: $raw_vtool"
fi
minos="$(printf '%s\n' "$raw_vtool" | awk '
  /platform[[:space:]]+MACOS/ && /minos[[:space:]]+/ {
    line = $0
    sub(/.*minos[[:space:]]+/, "", line)
    sub(/[;[:space:]].*/, "", line)
    if (line != "") {
      print line
      exit
    }
  }
  $1 == "platform" {
    in_macos = ($2 == "MACOS")
    next
  }
  $1 == "minos" && in_macos {
    print $2
    exit
  }
')"
if [ -z "$minos" ]; then
  fail "vtool -show-build reported no macOS minos for $BIN"
fi
if [ "$minos" != "14.0" ]; then
  fail "minos is $minos; helper must target macOS 14.0"
fi

if ! otool_l="$(otool -l "$BIN" 2>&1)"; then
  fail "otool -l failed for $BIN: $otool_l"
fi
rpaths="$(printf '%s\n' "$otool_l" | awk '/LC_RPATH/{f=1;next} f&&/ path /{print $2;f=0}')"
rpath_count=0
bad_rpaths=""
while IFS= read -r p; do
  [ -n "$p" ] || continue
  rpath_count=$((rpath_count + 1))
  if [ "$p" != "@executable_path/pcm2text-libs" ]; then
    bad_rpaths="$bad_rpaths $p"
  fi
done <<< "$rpaths"
if [ "$rpath_count" -eq 0 ]; then
  fail "missing rpath @executable_path/pcm2text-libs"
fi
if [ -n "$bad_rpaths" ]; then
  fail "unexpected rpath(s):$bad_rpaths (only @executable_path/pcm2text-libs is allowed)"
fi
if [ "$rpath_count" -ne 1 ]; then
  fail "duplicate rpath @executable_path/pcm2text-libs"
fi

if ! otool_libs="$(otool -L "$BIN" 2>&1)"; then
  fail "otool -L failed for $BIN: $otool_libs"
fi
deps="$(printf '%s\n' "$otool_libs" | awk '
  /^[[:space:]]+/ {
    line = $0
    sub(/^[[:space:]]+/, "", line)
    sub(/ \(compatibility version .*$/, "", line)
    sub(/ \(current version .*$/, "", line)
    if (line != "") print line
  }
')"
if [ -z "$deps" ]; then
  fail "otool -L listed no dependencies for $BIN"
fi
dep_count=0
bad_deps=""
seen_cmlx=0
seen_span=0
while IFS= read -r dep; do
  [ -n "$dep" ] || continue
  dep_count=$((dep_count + 1))
  case "$dep" in
    /usr/lib/*|/System/Library/Frameworks/*|/System/Library/PrivateFrameworks/*)
      continue
      ;;
    @rpath/Cmlx.framework/Versions/A/Cmlx|@executable_path/pcm2text-libs/Cmlx.framework/Versions/A/Cmlx)
      seen_cmlx=1
      continue
      ;;
    @rpath/libswiftCompatibilitySpan.dylib|@executable_path/pcm2text-libs/libswiftCompatibilitySpan.dylib)
      seen_span=1
      continue
      ;;
  esac
  bad_deps="$bad_deps $dep"
done <<< "$deps"
if [ "$dep_count" -eq 0 ]; then
  fail "otool -L listed no dependencies for $BIN"
fi
if [ -n "$bad_deps" ]; then
  fail "non-system dependency/dependencies not allowed:$bad_deps"
fi
missing_deps=""
[ "$seen_cmlx" -eq 1 ] || missing_deps="$missing_deps Cmlx.framework/Versions/A/Cmlx"
[ "$seen_span" -eq 1 ] || missing_deps="$missing_deps libswiftCompatibilitySpan.dylib"
if [ -n "$missing_deps" ]; then
  fail "missing required dependency:$missing_deps"
fi

if ! nm_out="$(nm -a "$BIN" 2>&1)"; then
  fail "nm failed for $BIN: $nm_out"
fi
if [ -z "$nm_out" ] || printf '%s\n' "$nm_out" | grep -q 'no symbols'; then
  fail "nm reported no symbols for $BIN (cannot prove zero XKCP symbols)"
fi
xkcp_hits="$(printf '%s\n' "$nm_out" | grep -Ei 'XKCP|Keccak|Kangaroo|FIPS202' | head -n 3 || true)"
if [ -n "$xkcp_hits" ]; then
  fail "forbidden XKCP/Keccak/Kangaroo/FIPS202 symbol(s) present: $(printf '%s' "$xkcp_hits" | tr '\n' ' ')"
fi

echo "ok: helper is arm64-only, minos 14.0, rpath @executable_path/pcm2text-libs, dependencies and symbols OK"
echo "RESULT: OK"
exit 0
