#!/bin/bash
# Behaviour test for build-driver.sh's stale-artifact archiving.
#
# The real mv_to_archive function and the Step 0 legacy loop are lifted from
# packaging/build-driver.sh and executed in a throwaway dist/ tree where the
# same legacy bundle/pkg name exists at both dist/X and dist/r4/X. Archiving
# must keep the relative sub-path (no flat "Directory not empty" collision),
# remove the originals and log the relative paths.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SCRIPT="$ROOT/packaging/build-driver.sh"
PRODUCT_ENV="$ROOT/packaging/product.env"
for f in "$SCRIPT" "$PRODUCT_ENV"; do
  [ -f "$f" ] || { echo "missing required file: $f" >&2; exit 2; }
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/build-driver-archive-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

# Lift the function from the script body (anchor -> closing brace at column 0).
extract_func() { # <name>
  awk -v fn="$1" '
    $0 ~ "^" fn "\\(\\) \\{" { flag=1 }
    flag { print }
    flag && /^\}$/ { exit }
  ' "$SCRIPT"
}

MV_FN="$(extract_func mv_to_archive)"
[ -n "$MV_FN" ] || { echo "cannot extract mv_to_archive from $SCRIPT" >&2; exit 2; }
# The Step 0 legacy loop starts with `for stale in \` and ends at the next done.
LN_LOOP="$(grep -n '^for stale in \\$' "$SCRIPT" | head -1 | cut -d: -f1 || true)"
[ -n "$LN_LOOP" ] || { echo "cannot find the Step 0 archive loop" >&2; exit 2; }
LN_DONE="$(awk -v s="$LN_LOOP" 'NR > s && $0 == "done" { print NR; exit }' "$SCRIPT")"
[ -n "$LN_DONE" ] || { echo "cannot find the end of the Step 0 archive loop" >&2; exit 2; }
LOOP_BLOCK="$(sed -n "${LN_LOOP},${LN_DONE}p" "$SCRIPT")"

FAKE="$WORK/root"
mkdir -p "$FAKE"

# Same-named legacy artifacts at dist/ and dist/r4/ (the old flat mv tried to
# move the second directory into an existing directory of the same name).
. "$PRODUCT_ENV"
mkdir -p "$FAKE/dist/$LEGACY_DRIVER_NAME_A/Contents" "$FAKE/dist/r4/$LEGACY_DRIVER_NAME_A/Contents"
printf 'top\n' > "$FAKE/dist/$LEGACY_DRIVER_NAME_A/Contents/top.txt"
printf 'r4\n' > "$FAKE/dist/r4/$LEGACY_DRIVER_NAME_A/Contents/r4.txt"
mkdir -p "$FAKE/dist/$LEGACY_DRIVER_NAME_B/Contents" "$FAKE/dist/r4/$LEGACY_DRIVER_NAME_B/Contents"
printf 'top-b\n' > "$FAKE/dist/$LEGACY_DRIVER_NAME_B/Contents/top.txt"
printf 'r4-b\n' > "$FAKE/dist/r4/$LEGACY_DRIVER_NAME_B/Contents/r4.txt"
printf 'top-pkg\n' > "$FAKE/dist/${LEGACY_DRIVER_NAME_B%.driver}-Driver.pkg"
printf 'r4-pkg\n' > "$FAKE/dist/r4/${LEGACY_DRIVER_NAME_B%.driver}-Driver.pkg"
printf 'sw-top\n' > "$FAKE/dist/SoundcoreWork-Driver.pkg"
printf 'sw-r4\n' > "$FAKE/dist/r4/SoundcoreWork-Driver.pkg"

OUTLOG="$WORK/archive.out"
CASES=$((CASES + 1))
set +e
(
  set -euo pipefail
  ROOT="$FAKE"
  DIST="$ROOT/dist"
  ARCH=""
  . "$PRODUCT_ENV"
  eval "$MV_FN"
  eval "$LOOP_BLOCK"
) > "$OUTLOG" 2>&1
rc=$?
set -e

if [ "$rc" -eq 0 ]; then
  ok "archive loop exits 0 with same-named legacy artifacts in dist/ and dist/r4/"
else
  bad "archive loop failed (rc=$rc)"
  sed 's/^/      /' "$OUTLOG"
fi

CASES=$((CASES + 1))
if [ -z "$(find "$FAKE/dist" -maxdepth 2 \( -name "$LEGACY_DRIVER_NAME_A" -o -name "$LEGACY_DRIVER_NAME_B" -o -name "${LEGACY_DRIVER_NAME_B%.driver}-Driver.pkg" -o -name 'SoundcoreWork-Driver.pkg' \) -print -quit 2>/dev/null)" ]; then
  ok "legacy paths under dist/ and dist/r4/ are gone"
else
  bad "legacy artifact still present after archiving"
  find "$FAKE/dist" -maxdepth 2 | sed 's/^/      /'
fi

ARCH_DIRS="$(find "$FAKE/dist/archive" -mindepth 1 -maxdepth 1 -type d 2>/dev/null || true)"
ARCH_COUNT="$(printf '%s\n' "$ARCH_DIRS" | grep -c . || true)"
ARCH_DIR="$(printf '%s\n' "$ARCH_DIRS" | head -1)"
CASES=$((CASES + 1))
if [ "$ARCH_COUNT" -eq 1 ] && [ -d "$ARCH_DIR/$LEGACY_DRIVER_NAME_A/Contents" ] \
   && [ -d "$ARCH_DIR/r4/$LEGACY_DRIVER_NAME_A/Contents" ] \
   && [ "$(cat "$ARCH_DIR/$LEGACY_DRIVER_NAME_A/Contents/top.txt" 2>/dev/null || true)" = "top" ] \
   && [ "$(cat "$ARCH_DIR/r4/$LEGACY_DRIVER_NAME_A/Contents/r4.txt" 2>/dev/null || true)" = "r4" ] \
   && [ -d "$ARCH_DIR/$LEGACY_DRIVER_NAME_B/Contents" ] \
   && [ -d "$ARCH_DIR/r4/$LEGACY_DRIVER_NAME_B/Contents" ] \
   && [ "$(cat "$ARCH_DIR/${LEGACY_DRIVER_NAME_B%.driver}-Driver.pkg" 2>/dev/null || true)" = "top-pkg" ] \
   && [ "$(cat "$ARCH_DIR/r4/${LEGACY_DRIVER_NAME_B%.driver}-Driver.pkg" 2>/dev/null || true)" = "r4-pkg" ] \
   && [ -f "$ARCH_DIR/SoundcoreWork-Driver.pkg" ] \
   && [ -f "$ARCH_DIR/r4/SoundcoreWork-Driver.pkg" ]; then
  ok "archived tree keeps the relative dist/ sub-path (${ARCH_DIR#"$FAKE"/})"
else
  bad "archived tree layout is wrong"
  find "$FAKE/dist/archive" | sed 's/^/      /'
fi

CASES=$((CASES + 1))
if grep -qF "archived: $LEGACY_DRIVER_NAME_A -> dist/archive/" "$OUTLOG" \
   && grep -qF "archived: r4/$LEGACY_DRIVER_NAME_A -> dist/archive/" "$OUTLOG"; then
  ok "archive log keeps the relative path for both locations"
else
  bad "archive log lost relative paths"
  sed 's/^/      /' "$OUTLOG"
fi

if [ "$FAIL" -eq 0 ]; then
  echo "BUILD-DRIVER ARCHIVE TESTS: ALL PASS ($CASES checks, lifted functions, temp tree only)"
else
  echo "BUILD-DRIVER ARCHIVE TESTS: FAILURES PRESENT" >&2
  exit 1
fi
