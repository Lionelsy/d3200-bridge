#!/bin/bash
# World-readable payload tests for the driver/installer build scripts.
#
# The HAL driver is loaded by coreaudiod, which does not run as the building
# user, so neither script may inherit the builder's umask (a 027/077 shell used
# to produce a pkg whose files root could not read). This test pins:
#   1. both scripts set `umask 022` before the first build/sign/pack command;
#   2. both scripts widen the staged payload with `chmod -R a+rX` before
#      pkgbuild, and the installer does it for the app bundle too;
#   3. the extracted chmod commands really make a restrictive tree readable
#      (the lines are lifted from the scripts and executed on a fixture).
#
# It never runs xcodebuild/flutter, never installs anything and never needs
# privileges; every fixture lives in a mktemp directory.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BUILD_DRIVER="$ROOT/packaging/build-driver.sh"
BUILD_INSTALLER="$ROOT/packaging/build-installer.sh"
PRODUCT_ENV="$ROOT/packaging/product.env"
for f in "$BUILD_DRIVER" "$BUILD_INSTALLER" "$PRODUCT_ENV"; do
  [ -f "$f" ] || { echo "missing required file: $f" >&2; exit 2; }
done
# shellcheck disable=SC1090
. "$PRODUCT_ENV"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/packaging-permissions-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

# ---- 1. umask 022 is set before the first command that creates payload --------
# Commands that create, copy, sign or pack files must all run under 022.
# Anchored to command lines so a comment that merely names a tool cannot win.
FIRST_ACTION_RE='^[[:space:]]*(pkgbuild|xcodebuild|swiftc|ditto|codesign|productbuild|install -m)'
check_umask() { # <script> <label>
  local script="$1" label="$2" umask_line action_line
  CASES=$((CASES + 1))
  umask_line="$(grep -nE '^umask 022$' "$script" | head -1 | cut -d: -f1 || true)"
  action_line="$(grep -nE "$FIRST_ACTION_RE" "$script" | head -1 | cut -d: -f1 || true)"
  if [ -n "$umask_line" ] && [ -n "$action_line" ] && [ "$umask_line" -lt "$action_line" ]; then
    ok "$label sets umask 022 before its first payload command (line $umask_line < $action_line)"
  else
    bad "$label does not set umask 022 before its first payload command (umask=${umask_line:-none}, action=${action_line:-none})"
  fi
}
check_umask "$BUILD_DRIVER" "build-driver.sh"
check_umask "$BUILD_INSTALLER" "build-installer.sh"

# ---- 2. the staged payload is widened before pkgbuild ------------------------
# driver root and app bundle are the two trees pkgbuild reads.
check_chmod_before_pkgbuild() { # <script> <target-expression> <label>
  local script="$1" target="$2" label="$3"
  local chmod_line pkgbuild_line
  CASES=$((CASES + 1))
  chmod_line="$(grep -nF "chmod -R a+rX $target" "$script" | head -1 | cut -d: -f1 || true)"
  pkgbuild_line="$(grep -nE '^pkgbuild ' "$script" | head -1 | cut -d: -f1 || true)"
  if [ -n "$chmod_line" ] && [ -n "$pkgbuild_line" ] && [ "$chmod_line" -lt "$pkgbuild_line" ]; then
    ok "$label widens the payload before pkgbuild (line $chmod_line < $pkgbuild_line)"
  else
    bad "$label does not chmod -R a+rX $target before pkgbuild"
  fi
}
check_chmod_before_pkgbuild "$BUILD_DRIVER" '"$PKGROOT/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME"' "build-driver.sh"
check_chmod_before_pkgbuild "$BUILD_INSTALLER" '"$WORK/driver-root"' "build-installer.sh driver root"
check_chmod_before_pkgbuild "$BUILD_INSTALLER" '"$APP"' "build-installer.sh app bundle"

# ---- 3. execute the lifted chmod lines on a restrictive fixture --------------
# The exact lines from the scripts run against a tree created under umask 077:
# directories 0700, regular files 0600, and an executable 0700 file. After the
# chmod they must be 0755 / 0644 / 0755 (a+rX adds x only to directories and
# already-executable files).
SEQ=0
check_executed_chmod() { # <script> <target-expression> <kind> <label>
  local script="$1" target="$2" kind="$3" label="$4" line
  local base outside_target
  CASES=$((CASES + 1))
  SEQ=$((SEQ + 1))
  line="$(grep -nF "chmod -R a+rX $target" "$script" | head -1 | cut -d: -f1 || true)"
  case "$kind" in
    pkgroot) base="$WORK/pkgroot-$SEQ"; outside_target="$base/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME" ;;
    driver-root) base="$WORK/installer-$SEQ"; outside_target="$base/driver-root" ;;
    app) base="$WORK/app-$SEQ"; outside_target="$base/app bundle" ;;
    *) bad "$label: unknown fixture kind $kind"; return 0 ;;
  esac
  if [ -n "$line" ] && (
      set -e
      umask 077
      mkdir -p "$outside_target/nested"
      : > "$outside_target/nested/plain"
      : > "$outside_target/run.sh"
      chmod 0700 "$outside_target/run.sh"
      # Provide every variable the lifted command may reference; the subshell
      # keeps them away from this test's own WORK.
      case "$kind" in
        pkgroot) PKGROOT="$base" ;;
        driver-root) WORK="$base" ;;
        app) APP="$outside_target" ;;
      esac
      eval "$(sed -n "${line}p" "$script")"
    ) >/dev/null 2>&1; then
    local dir_mode file_mode exec_mode
    dir_mode="$(stat -f '%Lp' "$outside_target/nested" 2>/dev/null || true)"
    file_mode="$(stat -f '%Lp' "$outside_target/nested/plain" 2>/dev/null || true)"
    exec_mode="$(stat -f '%Lp' "$outside_target/run.sh" 2>/dev/null || true)"
    if [ "$dir_mode" = "755" ] && [ "$file_mode" = "644" ] && [ "$exec_mode" = "755" ]; then
      ok "$label chmod makes the restrictive fixture readable ($dir_mode/$file_mode/$exec_mode)"
    else
      bad "$label chmod left unexpected modes (dir=$dir_mode file=$file_mode exec=$exec_mode)"
    fi
  else
    bad "$label chmod command could not be executed from the script"
  fi
}
check_executed_chmod "$BUILD_DRIVER" '"$PKGROOT/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME"' pkgroot "build-driver.sh"
check_executed_chmod "$BUILD_INSTALLER" '"$WORK/driver-root"' driver-root "build-installer.sh driver root"
check_executed_chmod "$BUILD_INSTALLER" '"$APP"' app "build-installer.sh app bundle"

if [ "$FAIL" -eq 0 ]; then
  echo "PACKAGING PERMISSIONS TESTS: ALL PASS ($CASES checks, lifted commands, temp fixtures only)"
else
  echo "PACKAGING PERMISSIONS TESTS: FAILURES PRESENT" >&2
  exit 1
fi
