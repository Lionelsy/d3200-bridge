#!/bin/bash
# Recompile the bridge helper for the arm64 / macOS 14.0 target, embed it into a
# Flutter macOS Debug app bundle, ad-hoc sign the helper (no entitlements),
# and re-sign the app with soundcore-manager/macos/Runner/DebugProfile.entitlements.
#
# The macOS debug build step does not recompile or re-embed
# Contents/Resources/pcm2blackhole; a Debug app built after bridge changes
# keeps the binary from the previous build. This helper refreshes it and runs
# packaging/check-embedded-helper.sh to prove the embedded binary matches the
# current bridge source surface and the marker contract.
#
# Usage:
#   packaging/embed-debug-helper.sh [--check] [--app <app-bundle>]
#
#   (default)     compile, replace embedded helper, ad-hoc sign helper, re-sign app
#                 (DebugProfile.entitlements), verify with packaging/check-embedded-helper.sh
#   --check       compile a fresh signed helper and run the verifier only; the
#                 app bundle is never modified
#   --app <path>  Debug app bundle (default:
#                 soundcore-manager/build/macos/Build/Products/Debug/<APP_NAME>)
#   -h, --help    show this usage
#
# It only touches the chosen Debug build product; it never modifies dist/, the
# Release build product, /Applications, the HAL driver, or a running app, and
# never escalates privileges. Quit the Debug app before embedding.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PRODUCT_ENV="$ROOT/packaging/product.env"
if [ ! -f "$PRODUCT_ENV" ]; then
  echo "missing required file: $PRODUCT_ENV" >&2
  exit 2
fi
# shellcheck disable=SC1090
. "$PRODUCT_ENV"

CHECK_ONLY=0
APP=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --check)
      CHECK_ONLY=1
      shift
      ;;
    --app)
      if [ "$#" -lt 2 ] || [ -z "${2:-}" ]; then
        echo "--app requires a bundle path" >&2
        exit 2
      fi
      APP="$2"
      shift 2
      ;;
    -h|--help)
      sed -n '2,25p' "$0"
      exit 0
      ;;
    *)
      echo "unknown argument: $1 (try --help)" >&2
      exit 2
      ;;
  esac
done

if [ -z "$APP" ]; then
  APP="$ROOT/soundcore-manager/build/macos/Build/Products/Debug/$APP_NAME"
fi
case "$APP" in
  /*) ;;
  *) APP="$PWD/$APP" ;;
esac

# Release and dist products share CFBundleIdentifier with Debug builds, so an
# identifier check alone would let --app overwrite a release artifact or an
# installed app. Refuse those paths before touching anything.
check_debug_target() { # <app-bundle>
  local app="$1" resolved part part_lower
  local prev_prev="" prev=""
  local -a parts=()
  resolved="$app"
  if [ -d "$resolved" ]; then
    resolved="$(cd "$resolved" && pwd -P)"
  fi
  case "$resolved" in
    /Applications|/Applications/*|/System/Applications|/System/Applications/*)
      echo "refusing to modify an installed app bundle: $resolved" >&2
      return 1
      ;;
    *)
      IFS='/' read -r -a parts <<< "$resolved"
      for part in "${parts[@]}"; do
        [ -n "$part" ] || continue
        part_lower="$(printf '%s' "$part" | tr '[:upper:]' '[:lower:]')"
        case "$part_lower" in
          dist)
            echo "refusing to modify a dist build artifact: $resolved" >&2
            return 1
            ;;
          release)
            echo "refusing to modify a Release build product: $resolved" >&2
            return 1
            ;;
        esac
        if [ "$prev_prev" = "Build" ] && [ "$prev" = "Products" ] && [ "$part" != "Debug" ]; then
          echo "refusing to modify a non-Debug build product ($part): $resolved" >&2
          return 1
        fi
        prev_prev="$prev"
        prev="$part"
      done
      return 0
      ;;
  esac
}

if ! check_debug_target "$APP"; then
  echo "embed-debug-helper.sh only targets a Debug build product." >&2
  exit 1
fi

need() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "missing required command: $1" >&2
    exit 2
  }
}
need swiftc
need codesign
need plutil

if [ ! -d "$APP" ]; then
  echo "Debug app bundle not found: $APP" >&2
  echo "Build the macOS Debug app first (see docs/contributing/verification.md)." >&2
  exit 1
fi

ENT="$ROOT/soundcore-manager/macos/Runner/DebugProfile.entitlements"
if [ "$CHECK_ONLY" -eq 0 ]; then
  PLIST="$APP/Contents/Info.plist"
  if [ ! -f "$PLIST" ]; then
    echo "app bundle has no Contents/Info.plist: $APP" >&2
    exit 1
  fi
  # Only a zero plutil exit yields a value: macOS 14/15 print a missing-key
  # error to STDOUT, which `|| true` would capture as the bundle ID.
  plist_id="$(plutil -extract CFBundleIdentifier raw -o - "$PLIST" 2>/dev/null)" || plist_id=""
  if [ "$plist_id" != "$APP_BUNDLE_ID" ]; then
    echo "refusing to sign a bundle with CFBundleIdentifier '$plist_id', expected '$APP_BUNDLE_ID'" >&2
    exit 1
  fi
  if [ ! -f "$ENT" ]; then
    echo "missing Debug entitlements: $ENT" >&2
    exit 1
  fi
  if [ ! -d "$APP/Contents/Resources" ]; then
    echo "app bundle has no Contents/Resources directory: $APP" >&2
    exit 1
  fi
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/embed-debug-helper.XXXXXX")"
trap 'rm -rf "${WORK:?}"' EXIT

echo "==> compiling bridge helper (arm64, macOS 14.0)"
(
  cd "$ROOT/bridge" || exit 2
  swiftc -swift-version 5 -target arm64-apple-macos14.0 -o "$WORK/pcm2blackhole" \
    main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift \
    -framework AVFoundation -framework CoreAudio
)
codesign --force -s - "$WORK/pcm2blackhole"

if [ "$CHECK_ONLY" -eq 1 ]; then
  echo "==> checking $APP against the freshly built helper (read-only)"
  bash "$ROOT/packaging/check-embedded-helper.sh" "$APP" "$WORK/pcm2blackhole"
  exit $?
fi

HELPER="$APP/Contents/Resources/pcm2blackhole"
echo "==> embedding and signing $HELPER"
cp "$WORK/pcm2blackhole" "$HELPER"
chmod 755 "$HELPER"
codesign --force -s - "$HELPER"
echo "==> re-signing $APP with DebugProfile.entitlements"
codesign --force -s - --entitlements "$ENT" "$APP"

echo "==> verifying embedded helper"
bash "$ROOT/packaging/check-embedded-helper.sh" "$APP" "$WORK/pcm2blackhole"
echo "EMBED-DEBUG-HELPER: OK"
