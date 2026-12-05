#!/bin/bash
# Driver identity / fail-closed cleanup test for driver-scripts/preinstall.
#
# The test runs the REAL preinstall script (never a copy) with HAL_DIR
# overridden to a throwaway directory, so the system HAL directory is never
# inspected, modified or reloaded. preinstall runs as the current user here;
# it only needs root to delete real HAL bundles, which this test does not.
#
# Identity rule under test: historical bundles are recognised by exact bundle
# FILE NAME + CFBundleIdentifier only. The bundle display name is never
# consulted, because the current virtual microphone and the oldest historical
# bundle are both called "soundcore Work" (same name, different objects).
# Nothing is globbed: a foreign bundle parked under a different name is left
# alone, and an ID mismatch aborts the installation instead of deleting.
#
# 8 cases:
#   1. empty HAL dir                      -> exit 0, no changes
#   2. both legacy bundles, name+ID ok    -> exit 0, both removed; a
#      (their CFBundleName is also            BlackHole2ch.driver bundle
#       "soundcore Work")                     survives untouched
#   3. AnkerMic.driver with a foreign ID  -> exit 1, bundle kept#   4. soundcoreWork.driver with a        -> exit 1, bundle kept
#      foreign ID but CFBundleName
#      "soundcore Work"
#   5. legacy path is a symlink           -> exit 1, target untouched
#   6. HAL/D3200Mic.driver with foreign ID-> exit 1, bundle kept
#   7. HAL/D3200Mic.driver with new ID    -> exit 0, bundle kept (upgrade)
#   8. legacy path is a regular file      -> exit 1, file kept
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PREINSTALL="$HERE/../driver-scripts/preinstall"
[ -f "$PREINSTALL" ] || { echo "preinstall not found: $PREINSTALL" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/driver-identity-test.XXXXXX")"
WORK="$(cd "$WORK" && pwd)"
trap 'rm -rf "$WORK"' EXIT

FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

# make_bundle <bundle-dir> <bundle-id> [cfbundlename]
make_bundle() {
  local dir="$1" id="$2" name="${3:-}"
  mkdir -p "$dir/Contents"
  /usr/bin/plutil -create xml1 "$dir/Contents/Info.plist" >/dev/null
  /usr/bin/plutil -insert CFBundleIdentifier -string "$id" "$dir/Contents/Info.plist" >/dev/null
  if [ -n "$name" ]; then
    /usr/bin/plutil -insert CFBundleName -string "$name" "$dir/Contents/Info.plist" >/dev/null
  fi
}

# run_case <n> <hal-dir>; sets rc and OUT (stderr+stdout).
run_case() {
  CASES=$((CASES + 1))
  set +e
  OUT="$(HAL_DIR="$2" bash "$PREINSTALL" 2>&1)"
  rc=$?
  set -e
}

# expect_rc <n> <desc> <want-rc>
expect_rc() {
  if [ "$rc" -eq "$3" ]; then
    ok "$1 $2 -> exit $3"
  else
    bad "$1 $2 -> exit $3 expected, got $rc"
    printf '%s\n' "$OUT" | sed 's/^/      /'
  fi
}

# ---- 1. empty HAL dir ---------------------------------------------------------
H="$WORK/case1/hal"
mkdir -p "$H"
run_case 1 "$H"
expect_rc 1 "empty HAL dir" 0
if [ -z "$(find "$H" -mindepth 1 -print -quit)" ]; then
  ok "1 empty HAL dir left untouched"
else
  bad "1 empty HAL dir gained entries"
fi

# ---- 2. both legacy bundles with matching name + ID --------------------------
H="$WORK/case2/hal"
mkdir -p "$H"
# Both historical bundles carry the CURRENT display name on purpose: deletion
# must still be driven by file name + ID, never by the display name.
make_bundle "$H/soundcoreWork.driver" "com.soundcore.work.driver" "soundcore Work"
make_bundle "$H/AnkerMic.driver" "com.anker.ankermic.driver" "soundcore Work"
make_bundle "$H/BlackHole2ch.driver" "audio.existential.BlackHole2ch" "BlackHole 2ch"
run_case 2 "$H"
expect_rc 2 "both legacy bundles (name+ID match)" 0
if [ ! -e "$H/soundcoreWork.driver" ] && [ ! -e "$H/AnkerMic.driver" ]; then
  ok "2 both legacy bundles removed"
else
  bad "2 a legacy bundle survived"
fi
if [ -d "$H/BlackHole2ch.driver" ] \
   && [ "$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$H/BlackHole2ch.driver/Contents/Info.plist" 2>/dev/null)" = "audio.existential.BlackHole2ch" ]; then
  ok "2 unrelated bundle left untouched (no globbing)"
else
  bad "2 unrelated bundle was touched"
fi

# ---- 3. legacy file name with a foreign ID -----------------------------------
H="$WORK/case3/hal"
make_bundle "$H/AnkerMic.driver" "com.example.foreign.driver" "soundcore Work"
run_case 3 "$H"
expect_rc 3 "AnkerMic.driver with foreign ID" 1
if [ -d "$H/AnkerMic.driver" ]; then
  ok "3 foreign-ID AnkerMic.driver kept (not deleted)"
else
  bad "3 foreign-ID AnkerMic.driver was deleted"
fi
if printf '%s\n' "$OUT" | grep -F 'refusing to delete a foreign bundle' >/dev/null; then
  ok "3 refusal is explicit"
else
  bad "3 refusal message missing"
fi

# ---- 4. oldest name with foreign ID but same CFBundleName --------------------
H="$WORK/case4/hal"
# Same display name as the current driver ("soundcore Work"), but the ID does
# not belong to the historical soundcoreWork.driver bundle.
make_bundle "$H/soundcoreWork.driver" "io.github.lionelsy.other" "soundcore Work"
run_case 4 "$H"
expect_rc 4 "same display name, foreign ID" 1
if [ -d "$H/soundcoreWork.driver" ]; then
  ok "4 bundle kept: CFBundleName cannot mark a bundle as legacy"
else
  bad "4 bundle was deleted based on display name"
fi

# ---- 5. legacy path is a symlink ---------------------------------------------
H="$WORK/case5/hal"
mkdir -p "$H"
TARGET="$WORK/case5/real-AnkerMic.driver"
make_bundle "$TARGET" "com.anker.ankermic.driver" "soundcore Work"
/bin/ln -s "$TARGET" "$H/AnkerMic.driver"
run_case 5 "$H"
expect_rc 5 "legacy path is a symlink" 1
if [ -L "$H/AnkerMic.driver" ] && [ -d "$TARGET" ]; then
  ok "5 symlink and its target kept"
else
  bad "5 symlink or target was removed"
fi

# ---- 6. current driver path with a foreign ID --------------------------------
H="$WORK/case6/hal"
make_bundle "$H/D3200Mic.driver" "com.anker.ankermic.driver" "soundcore Work"
run_case 6 "$H"
expect_rc 6 "HAL/D3200Mic.driver with foreign ID" 1
if [ -d "$H/D3200Mic.driver" ]; then
  ok "6 foreign bundle at the current driver path kept (not replaced)"
else
  bad "6 foreign bundle at the current driver path was removed"
fi
if printf '%s\n' "$OUT" | grep -F 'refusing to replace a foreign bundle' >/dev/null; then
  ok "6 refusal is explicit"
else
  bad "6 refusal message missing"
fi

# ---- 7. current driver already installed with the new ID ---------------------
H="$WORK/case7/hal"
make_bundle "$H/D3200Mic.driver" "io.github.lionelsy.d3200mic.driver" "D3200 Mic"
run_case 7 "$H"
expect_rc 7 "HAL/D3200Mic.driver with new ID (upgrade)" 0
if [ -d "$H/D3200Mic.driver" ] \
   && [ "$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$H/D3200Mic.driver/Contents/Info.plist" 2>/dev/null)" = "io.github.lionelsy.d3200mic.driver" ]; then
  ok "7 existing new-ID bundle kept for in-place upgrade"
else
  bad "7 existing new-ID bundle was disturbed"
fi

# ---- 8. legacy path is a regular file (not a bundle) -------------------------
H="$WORK/case8/hal"
mkdir -p "$H"
: > "$H/soundcoreWork.driver"
run_case 8 "$H"
expect_rc 8 "legacy path is a regular file" 1
if [ -f "$H/soundcoreWork.driver" ] && [ ! -d "$H/soundcoreWork.driver" ]; then
  ok "8 regular file kept (not deleted)"
else
  bad "8 regular file was removed or replaced"
fi

# ---- static: never read the display name ------------------------------------
if grep -n 'CFBundleName' "$PREINSTALL" >/dev/null; then
  bad "preinstall references CFBundleName; the display name must never decide identity"
else
  ok "static preinstall never reads CFBundleName"
fi

if [ "$FAIL" -eq 0 ]; then
  echo "DRIVER IDENTITY TESTS: ALL PASS ($CASES cases + 1 static check, real preinstall, temp HAL only)"
else
  echo "DRIVER IDENTITY TESTS: FAILURES PRESENT" >&2
  exit 1
fi
