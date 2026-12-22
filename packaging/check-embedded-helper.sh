#!/bin/bash
# Assert the helper embedded in a flutter-built app matches the current bridge
# source surface. This is a read-only gate: it never re-embeds or re-signs.
#
#   bash packaging/check-embedded-helper.sh <app-bundle> <fresh-helper>
#
# <fresh-helper> is the binary just compiled from bridge/main.swift,
# BridgePolicy.swift, BridgeSelfTest.swift, AudioProcessor.swift and
# DriftResampler.swift (verify-offline.sh builds it in a temp dir). The bridge
# targets arm64 / macOS 14.0, so both binaries must be Mach-O, executable,
# carry the host architecture, verify their own code signature, and contain the
# stable marker strings the app depends on, in this order:
#   --parent-pid            (helper supervision)
#   --tcp                   (the app's PCM input path)
#   --monitor-idle-sleep    (the app's ninth helper argument; old helpers exit)
#   engine restart succeeded (bridge_health.dart's recovery signal)
#   the virtual-microphone name (product.env DEVICE_NAME)
#   the HAL plug-in bundle ID (product.env DRIVER_BUNDLE_ID)
#
# The Flutter build step does not recompile or re-embed
# Contents/Resources/pcm2blackhole; this check is what catches a stale Debug
# helper. On failure the script prints the exact rebuild/re-embed/re-sign
# commands for the Debug build product.
#
# It never touches /Applications, dist/, the Release build product, the HAL
# driver, or a running app, and never escalates privileges.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PRODUCT_ENV="$ROOT/packaging/product.env"
if [ ! -f "$PRODUCT_ENV" ]; then
  echo "missing required file: $PRODUCT_ENV" >&2
  exit 2
fi
# shellcheck disable=SC1090
. "$PRODUCT_ENV"
APP="${1:-}"
FRESH="${2:-}"
FAIL=0

usage() {
  echo "usage: $0 <app-bundle> <fresh-helper>" >&2
  exit 2
}

fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL: %s\n' "$*" >&2
}

ok() {
  printf 'ok: %s\n' "$*"
}

need() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "missing required command: $1" >&2
    exit 2
  }
}

[ -n "$APP" ] && [ -n "$FRESH" ] || usage
case "$APP" in
  /*) ;;
  *) APP="$PWD/$APP" ;;
esac
case "$FRESH" in
  /*) ;;
  *) FRESH="$PWD/$FRESH" ;;
esac
for tool in file lipo strings codesign; do
  need "$tool"
done

HOST_ARCH="$(uname -m)"
HELPER="$APP/Contents/Resources/pcm2blackhole"

check_binary() { # <path> <label>
  local path="$1" label="$2" kind archs marker strings_out
  if [ ! -f "$path" ]; then
    fail "$label: helper not found: $path"
    return 0
  fi
  if [ ! -x "$path" ]; then
    fail "$label: helper is not executable: $path"
  else
    ok "$label: executable"
  fi

  kind="$(file -b "$path" 2>&1 || true)"
  case "$kind" in
    *Mach-O*) ok "$label: Mach-O ($kind)" ;;
    *) fail "$label: not a Mach-O executable: $kind" ;;
  esac

  archs="$(lipo -archs "$path" 2>/dev/null || true)"
  case " $archs " in
    *" $HOST_ARCH "*) ok "$label: has host architecture $HOST_ARCH ($archs)" ;;
    *) fail "$label: host architecture $HOST_ARCH missing (lipo -archs: ${archs:-unknown})" ;;
  esac

  if codesign --verify --strict "$path" >/dev/null 2>&1; then
    ok "$label: code signature verifies (codesign --verify --strict)"
  else
    fail "$label: helper code signature does not verify (codesign --verify --strict)"
  fi

  strings_out="$(strings -a "$path" 2>/dev/null || true)"
  for marker in '--parent-pid' '--tcp' '--monitor-idle-sleep' 'engine restart succeeded' "$DEVICE_NAME" "$DRIVER_BUNDLE_ID"; do
    # Reuse one strings run for all markers; drain the stream without -q.
    if printf '%s' "$strings_out" | grep -F -- "$marker" >/dev/null; then
      ok "$label: marker '$marker'"
    else
      fail "$label: helper is missing '$marker'"
    fi
  done
  return 0
}

if [ ! -d "$APP" ]; then
  fail "app bundle not found: $APP"
fi
check_binary "$FRESH" "fresh bridge"
check_binary "$HELPER" "embedded helper"

if [ "$FAIL" -ne 0 ]; then
  cat >&2 <<EOF

The embedded helper does not match the current bridge source surface.
Recovery (Debug build product only; quit the Debug app first if it is running):
  (cd "$ROOT/bridge" && swiftc -swift-version 5 -target arm64-apple-macos14.0 -o /tmp/pcm2blackhole \\
    main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift \\
    -framework AVFoundation -framework CoreAudio)
  cp /tmp/pcm2blackhole "$HELPER"
  codesign --force -s - "$HELPER"
  codesign --force -s - \\
    --entitlements "$ROOT/soundcore-manager/macos/Runner/DebugProfile.entitlements" \\
    "$APP"

Deployment artifacts are rebuilt separately: ./packaging/build-installer.sh
--build-app rebuilds the Release app and dist/; it does not update this Debug
build product. This checker never modifies /Applications, dist/, the driver or
a running installed app.
EOF
  echo "RESULT: FAIL"
  exit 1
fi
echo "RESULT: OK"
