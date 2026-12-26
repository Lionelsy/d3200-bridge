#!/bin/bash
# Builds everything a fresh Mac needs, with no developer tools on the target:
#
#   dist/D3200 Bridge.app                   release app (arm64, bridge and pcm2text embedded)
#   dist/D3200Bridge-Installer.pkg          one-click installer (driver + app, arm64, macOS 14.0+)
#   dist/D3200Mic-Driver.pkg                virtual microphone driver only (arm64, macOS 14.0+)
#   dist/uninstall.sh                       uninstaller (copy of packaging/uninstall.sh)
#   dist/INSTALL-NOTES.txt                       end-user notes
#   dist/build-manifest.txt                 deployment fingerprint; kept only when
#                                           the self-check and verify.sh
#                                           --deployable both pass
#   dist/SHA256SUMS                         SHA-256 of the deployable payload;
#                                           written after the manifest and before
#                                           the deployable verify
#
# This script only builds. It never installs anything and never needs sudo.
#
# Default: requires an existing Release app. Pass --build-app to build one
# first (the only place this script runs Flutter; intended for deployment).
# Reusing an existing app is only safe when its App.framework carries the
# helper parent-pid binding; stale apps are refused before anything is packed.
# The driver bundle comes from dist/r4/D3200Mic.driver (build-driver.sh).
# The local transcription helper comes from dist/r4/pcm2text plus its runtime
# sidecars in dist/r4/pcm2text-libs/{Cmlx.framework,libswiftCompatibilitySpan.dylib}
# (Swift MLX helper, arm64 macOS 14). This script always runs
# packaging/build-engine.sh before touching previous deployment state so a
# stale helper can never be packaged.
set -euo pipefail
# Every file this script creates must stay world-readable: the HAL driver is
# loaded by coreaudiod, which does not run as the building user. A restrictive
# umask (027/077) in the builder's shell would otherwise produce a driver or
# app bundle that root cannot read. The chmod steps below re-assert this on the
# staged payload before each pkgbuild.
umask 022

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
WORK="$ROOT/build-packaging"
PRODUCT_ENV="$ROOT/packaging/product.env"
if [ ! -f "$PRODUCT_ENV" ]; then
  echo "missing required file: $PRODUCT_ENV" >&2
  exit 1
fi
# shellcheck disable=SC1090
. "$PRODUCT_ENV"
DEFAULT_APP_SRC="$ROOT/soundcore-manager/build/macos/Build/Products/Release/$APP_NAME"
# Unset or empty APP_SRC falls back to the default Release app. An explicit
# APP_SRC may be absolute or relative to the invocation directory; it is
# normalized below so checks and error messages always show one canonical path.
APP_SRC="${APP_SRC:-$DEFAULT_APP_SRC}"
app_dir="$(dirname "$APP_SRC")"
app_base="$(basename "$APP_SRC")"
case "$app_dir" in
  /*) ;;
  *) app_dir="$PWD/$app_dir" ;;
esac
if [ -d "$app_dir" ]; then
  APP_SRC="$(cd "$app_dir" && pwd)/$app_base"
else
  APP_SRC="$app_dir/$app_base"
fi
# A normalized APP_SRC that lands on the default location counts as the
# default, so exporting the default path explicitly is not treated as a
# pinned override by the --build-app exclusivity check below.
case "$APP_SRC" in
  "$DEFAULT_APP_SRC") APP_SRC_IS_DEFAULT=1 ;;
  *) APP_SRC_IS_DEFAULT=0 ;;
esac
RELEASE_ENT="$ROOT/soundcore-manager/macos/Runner/Release.entitlements"
MANIFEST="$DIST/build-manifest.txt"
SUMS="$DIST/SHA256SUMS"
DRIVER_ID="$DRIVER_BUNDLE_ID"
# Parse the app manifest version ("1.6.0+17") into its short version and build
# number. A missing, blank or malformed value must never fall back to a
# made-up number that could disagree with the app bundle.
parse_pubspec_version() { # <pubspec.yaml> <short-var> <build-var>
  local pubspec="$1" short_var="$2" build_var="$3" raw short build
  if [ ! -f "$pubspec" ]; then
    echo "missing version manifest: $pubspec" >&2
    return 1
  fi
  raw="$(sed -n 's/^version:[[:space:]]*\(.*\)$/\1/p' "$pubspec" | head -1 | tr -d '[:space:]')"
  if ! grep -Eq '^[0-9][0-9A-Za-z.-]*(\+[0-9]+)?$' <<< "$raw"; then
    echo "version manifest has no parseable version (need MAJOR.MINOR.PATCH+BUILD): '${raw}'" >&2
    return 1
  fi
  case "$raw" in
    *+*)
      short="${raw%%+*}"
      build="${raw#*+}"
      ;;
    *)
      echo "version manifest version '$raw' has no +BUILD suffix" >&2
      return 1
      ;;
  esac
  if [ -z "$short" ] || ! grep -Eq '^[0-9]+$' <<< "$build"; then
    echo "version manifest version '$raw' has an empty version or build number" >&2
    return 1
  fi
  printf -v "$short_var" '%s' "$short"
  printf -v "$build_var" '%s' "$build"
  return 0
}

# VERSION and BUILD_NUMBER may still override for a one-off build; VERSION must
# be the short version (no +build) and BUILD_NUMBER must be all digits.
apply_version_overrides() {
  VERSION="${VERSION:-$PUB_VERSION_SHORT}"
  BUILD_NUMBER="${BUILD_NUMBER:-$PUB_BUILD_NUMBER}"
  case "$VERSION" in
    *+*) echo "VERSION must be the short version without +build (got: $VERSION)" >&2; return 1 ;;
    '') echo "VERSION is empty" >&2; return 1 ;;
  esac
  if ! grep -Eq '^[0-9]+$' <<< "$BUILD_NUMBER"; then
    echo "BUILD_NUMBER must be all digits (got: $BUILD_NUMBER)" >&2
    return 1
  fi
  return 0
}

PUB_VERSION_SHORT=""
PUB_BUILD_NUMBER=""
if ! parse_pubspec_version "$ROOT/soundcore-manager/pubspec.yaml" PUB_VERSION_SHORT PUB_BUILD_NUMBER; then
  echo "VERSION/BUILD_NUMBER cannot be derived from soundcore-manager/pubspec.yaml" >&2
  exit 1
fi
apply_version_overrides || exit 1

# Write a pkgbuild component property list. pkgbuild requires a top-level array
# of dictionaries, and BundleIsRelocatable=false is stated explicitly so the
# result does not depend on the OS default (macOS 13.5-26 differ).
write_component_plist() { # <out> <root-relative-bundle-path>
  local out="$1" bundle_path="$2"
  cat > "$out" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<array>
  <dict>
    <key>BundleHasStrictIdentifier</key>
    <true/>
    <key>BundleIsRelocatable</key>
    <false/>
    <key>BundleIsVersionChecked</key>
    <true/>
    <key>BundleOverwriteAction</key>
    <string>upgrade</string>
    <key>RootRelativeBundlePath</key>
    <string>$bundle_path</string>
  </dict>
</array>
</plist>
EOF
}

# Run `strings -a` on one binary at a time and reuse the result for every
# marker check. The key includes path, size and mtime so a changed file is
# re-read; the cache lives in globals so it survives a single call site (not a
# subshell).
LOADED_STRINGS_KEY=""
LOADED_STRINGS=""
load_strings_once() { # <path>
  local path="$1" key size mtime
  [ -f "$path" ] || return 1
  size="$(stat -f '%z' "$path" 2>/dev/null || echo 0)"
  mtime="$(stat -f '%m' "$path" 2>/dev/null || echo 0)"
  key="${path}|${size}|${mtime}"
  if [ "$key" != "$LOADED_STRINGS_KEY" ]; then
    LOADED_STRINGS="$(strings -a "$path")"
    LOADED_STRINGS_KEY="$key"
  fi
  return 0
}

# The product is arm64-only on macOS 14.0+: every executable we build
# (bridge, pcm2text helper, driver, app main executable, App.framework AOT)
# must carry exactly one arm64 slice. Prebuilt Flutter frameworks are only
# required to carry an arm64 slice; their x86_64 slice is allowed because we
# do not rebuild them.
normalize_arch_list() {
  printf '%s' "$1" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'
}

require_arm64_only_binary() { # <path> <label>
  local bin="$1" label="$2" archs norm
  if [ ! -f "$bin" ]; then
    echo "$label not found: $bin" >&2
    return 1
  fi
  archs="$(lipo -archs "$bin" 2>/dev/null || true)"
  norm="$(normalize_arch_list "$archs")"
  if [ "$norm" = "arm64" ]; then
    return 0
  fi
  if grep -q 'x86_64' <<< "$norm"; then
    echo "$label is not arm64-only (lipo -archs: ${norm:-empty})" >&2
  else
    echo "$label is missing the arm64 slice (lipo -archs: ${norm:-empty})" >&2
  fi
  return 1
}

require_arm64_slice_binary() { # <path> <label>
  local bin="$1" label="$2" archs norm
  if [ ! -f "$bin" ]; then
    echo "$label not found: $bin" >&2
    return 1
  fi
  archs="$(lipo -archs "$bin" 2>/dev/null || true)"
  norm="$(normalize_arch_list "$archs")"
  case " $norm " in
    *" arm64 "*) return 0 ;;
  esac
  echo "$label is missing the arm64 slice (lipo -archs: ${norm:-empty})" >&2
  return 1
}

# Compare a copied helper sidecar (Cmlx.framework directory or a dylib file)
# with its source. diff -rq exits 0 for identical framework trees even though
# it warns about the framework's Versions/Current symlink loop.
pcm2text_libs_entry_matches() { # <path-a> <path-b>
  local a="$1" b="$2"
  if [ -f "$a" ] && [ -f "$b" ] && [ ! -d "$a" ] && [ ! -d "$b" ]; then
    cmp -s "$a" "$b"
    return $?
  fi
  if [ -d "$a" ] && [ -d "$b" ]; then
    diff -rq "$a" "$b" >/dev/null 2>&1
    return $?
  fi
  return 1
}

BUILD_APP=0

# Any failure after this run invalidates the deployment fingerprint and the
# checksum list together: a stale SHA256SUMS must never describe new packages.
fail_undeliverable() { # <message>
  rm -f "$MANIFEST" "$SUMS"
  echo "$*" >&2
}

# Ship the repository license/notice material with the binary payload. This
# runs before the app is signed and again when the app is copied to dist/, so
# the signature seals the notices and a release directory always carries them.
# Fail closed: a release tree without the license payload must not produce an
# App or installer that silently omits the notices.
stage_license_payload() { # <dest-dir>
  local dest="$1" name
  mkdir -p "$dest"
  for name in LICENSE NOTICE THIRD-PARTY.md; do
    [ -f "$ROOT/$name" ] || {
      echo "missing required license/notice file: $ROOT/$name" >&2
      exit 1
    }
    install -m 0644 "$ROOT/$name" "$dest/$name"
  done
  [ -d "$ROOT/LICENSES" ] || {
    echo "missing required license directory: $ROOT/LICENSES" >&2
    exit 1
  }
  rm -rf "$dest/LICENSES"
  ditto "$ROOT/LICENSES" "$dest/LICENSES"
}

# A previous product name can leave its app bundle, one-click installer or
# driver pkg in dist/. They still embed the old identity and must never sit
# next to the new outputs; move every top-level output that is not the current
# name into dist/archive/. Matching by pattern (instead of a literal legacy
# name) also covers future renames.
quarantine_foreign_outputs() {
  local path base stamp=""
  for path in "$DIST"/*.app "$DIST"/*-Installer.pkg "$DIST"/*-Driver.pkg; do
    [ -e "$path" ] || continue
    base="$(basename "$path")"
    case "$base" in
      "$APP_NAME"|"$INSTALLER_NAME"|"$DRIVER_PKG_NAME") continue ;;
    esac
    if [ -z "$stamp" ]; then
      stamp="$DIST/archive/$(date +%Y%m%d-%H%M%S)"
      mkdir -p "$stamp"
    fi
    echo "    archived stale output: $base -> ${stamp#"$ROOT"/}/"
    mv "$path" "$stamp/"
  done
}

# Driver source: dist/r4 by default, or an explicit DRIVER_SRC (absolute, or
# relative to the invocation directory). Quarantine output is never an input.
if [ -n "${DRIVER_SRC:-}" ]; then
  dsrc_dir="$(dirname "$DRIVER_SRC")"
  dsrc_base="$(basename "$DRIVER_SRC")"
  case "$dsrc_dir" in
    /*) ;;
    *) dsrc_dir="$PWD/$dsrc_dir" ;;
  esac
  if [ -d "$dsrc_dir" ]; then
    DRIVER="$(cd "$dsrc_dir" && pwd)/$dsrc_base"
  else
    DRIVER="$dsrc_dir/$dsrc_base"
  fi
else
  DRIVER="$ROOT/dist/r4/$DRIVER_NAME"
fi
case "$DRIVER" in
  "$ROOT/dist/archive/"*)
    echo "refusing DRIVER_SRC under dist/archive/ (that is quarantine, not a build input): $DRIVER" >&2
    exit 1 ;;
esac
case "$DRIVER" in
  "$ROOT/dist/r4/$DRIVER_NAME")
    DRIVER_SOURCE="dist/r4/$DRIVER_NAME"
    DRIVER_FROM_R4=1 ;;
  "$ROOT/"*)
    DRIVER_SOURCE="${DRIVER#"$ROOT/"}"
    DRIVER_FROM_R4=0 ;;
  *)
    DRIVER_SOURCE="$DRIVER"
    DRIVER_FROM_R4=0 ;;
esac

# Driver identity contract: the pkg identifier, the HAL install path and the
# app's plug-in filter all assume this exact bundle. Refuse anything else
# before touching the manifest or building the app. The check reads the
# bundle's Info.plist only; it never consults CFBundleName of an existing
# installed bundle to decide what is "legacy" (the current driver and the
# oldest historical bundle share the display name).
DRIVER_PLIST="$DRIVER/Contents/Info.plist"
d_id=""
d_name=""
d_exe=""
preflight_driver_identity() {
  if [ ! -d "$DRIVER" ]; then
    echo "driver bundle not found: $DRIVER" >&2
    echo "build it first with: ./packaging/build-driver.sh" >&2
    echo "(or set DRIVER_SRC=/path/to/$DRIVER_NAME)" >&2
    exit 1
  fi
  if [ ! -f "$DRIVER_PLIST" ]; then
    echo "ERROR: refusing driver bundle: $DRIVER" >&2
    echo "  missing Contents/Info.plist" >&2
    exit 1
  fi
  # plutil reports a missing key with a non-zero exit and, on macOS 14/15,
  # prints the error to STDOUT; `|| true` would capture that text as the value.
  d_id=$(plutil -extract CFBundleIdentifier raw -o - "$DRIVER_PLIST" 2>/dev/null) || d_id=""
  d_name=$(plutil -extract CFBundleName raw -o - "$DRIVER_PLIST" 2>/dev/null) || d_name=""
  d_exe=$(plutil -extract CFBundleExecutable raw -o - "$DRIVER_PLIST" 2>/dev/null) || d_exe=""
  if [ "$d_id" != "$DRIVER_BUNDLE_ID" ] || [ "$d_name" != "$DRIVER_CFBUNDLE_NAME" ] || [ "$d_exe" != "$DRIVER_EXECUTABLE" ]; then
    echo "ERROR: refusing driver bundle: $DRIVER" >&2
    echo "  CFBundleIdentifier=$d_id (want $DRIVER_BUNDLE_ID)" >&2
    echo "  CFBundleName=$d_name (want $DRIVER_CFBUNDLE_NAME)" >&2
    echo "  CFBundleExecutable=$d_exe (want $DRIVER_EXECUTABLE)" >&2
    echo "build the driver with ./packaging/build-driver.sh instead of DRIVER_SRC" >&2
    exit 1
  fi
}

# Local transcription helper: dist/r4/pcm2text (built by packaging/build-engine.sh;
# arm64-only Mach-O for macOS 14.0, ad-hoc signed) plus its runtime sidecars
# dist/r4/pcm2text-libs/{Cmlx.framework,libswiftCompatibilitySpan.dylib}, which
# are embedded verbatim as Contents/Resources/pcm2text-libs/. The sidecar set
# is closed: exactly these two entries, Cmlx.framework as a directory and the
# CompatibilitySpan dylib as a regular file.
PCM2TEXT="$ROOT/dist/r4/pcm2text"
PCM2TEXT_SOURCE="mlx-swift"
PCM2TEXT_MLX="mlx-swift 0.33.1 / mlx-audio-swift v0.2.2"
PCM2TEXT_CMLX_FRAMEWORK="Cmlx.framework"
PCM2TEXT_SPAN_DYLIB="libswiftCompatibilitySpan.dylib"
PCM2TEXT_SIDECARS=(
  "$PCM2TEXT_CMLX_FRAMEWORK"
  "$PCM2TEXT_SPAN_DYLIB"
)

pcm2text_sidecar_is_dir() { # <name>
  [ "$1" = "$PCM2TEXT_CMLX_FRAMEWORK" ]
}

pcm2text_validate_sidecar_dir() { # <libs-dir> <context>; prints nothing, returns 1 with message
  local libs="$1" context="$2" entry base lib
  if [ ! -d "$libs" ] || [ -L "$libs" ]; then
    echo "$context: transcription helper sidecar directory missing: $libs" >&2
    return 1
  fi
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    base="$(basename "$entry")"
    case " ${PCM2TEXT_SIDECARS[*]} " in
      *" $base "*) ;;
      *)
        echo "$context: unexpected entry in $libs: $base" >&2
        return 1
        ;;
    esac
  done < <(find "$libs" -mindepth 1 -maxdepth 1 -print)
  for lib in "${PCM2TEXT_SIDECARS[@]}"; do
    if pcm2text_sidecar_is_dir "$lib"; then
      if [ ! -d "$libs/$lib" ] || [ -L "$libs/$lib" ]; then
        echo "$context: missing transcription helper sidecar directory: $libs/$lib" >&2
        return 1
      fi
    else
      if [ ! -f "$libs/$lib" ] || [ -L "$libs/$lib" ]; then
        echo "$context: missing transcription helper sidecar: $libs/$lib" >&2
        return 1
      fi
    fi
  done
  return 0
}

preflight_pcm2text_helper() {
  local libs_src
  if [ ! -f "$PCM2TEXT" ]; then
    echo "transcription helper not found: $PCM2TEXT" >&2
    echo "build it first with: ./packaging/build-engine.sh" >&2
    exit 1
  fi
  if [ ! -x "$PCM2TEXT" ]; then
    echo "transcription helper is not executable: $PCM2TEXT" >&2
    echo "rebuild it with: ./packaging/build-engine.sh" >&2
    exit 1
  fi
  libs_src="$(dirname "$PCM2TEXT")/pcm2text-libs"
  if ! pcm2text_validate_sidecar_dir "$libs_src" "transcription helper"; then
    echo "rebuild it with: ./packaging/build-engine.sh" >&2
    exit 1
  fi
  if [ ! -f "$libs_src/$PCM2TEXT_CMLX_FRAMEWORK/Versions/A/Cmlx" ] \
     && [ ! -f "$libs_src/$PCM2TEXT_CMLX_FRAMEWORK/Cmlx" ]; then
    echo "transcription helper $PCM2TEXT_CMLX_FRAMEWORK has no binary: $libs_src/$PCM2TEXT_CMLX_FRAMEWORK" >&2
    echo "rebuild it with: ./packaging/build-engine.sh" >&2
    exit 1
  fi
  if [ ! -s "$libs_src/$PCM2TEXT_CMLX_FRAMEWORK/Versions/A/Resources/default.metallib" ] \
     && [ ! -s "$libs_src/$PCM2TEXT_CMLX_FRAMEWORK/Resources/default.metallib" ]; then
    echo "transcription helper $PCM2TEXT_CMLX_FRAMEWORK is missing Resources/default.metallib" >&2
    echo "rebuild it with: ./packaging/build-engine.sh" >&2
    exit 1
  fi
}

# Ensure a helper file is ad-hoc signed. A binary that already verifies with
# an ad-hoc signature (build-engine.sh signs its outputs) is left byte-identical
# so the embedded copy stays comparable with dist/r4; anything unsigned or
# signed differently is re-signed ad hoc.
ensure_adhoc_signed() { # <path>
  local path="$1" sig
  if codesign --verify --strict "$path" >/dev/null 2>&1; then
    sig="$(codesign -dv --verbose=2 "$path" 2>&1 || true)"
    if grep -qF 'Signature=adhoc' <<< "$sig"; then
      return 0
    fi
  fi
  if ! codesign --force -s - "$path"; then
    echo "ad-hoc signing failed: $path" >&2
    return 1
  fi
  if ! codesign --verify --strict "$path" >/dev/null 2>&1; then
    echo "ad-hoc signature does not verify: $path" >&2
    return 1
  fi
  return 0
}

# Copy the local transcription helper and its runtime sidecars
# (Cmlx.framework + libswiftCompatibilitySpan.dylib) into the staged app. Every
# copied entry is compared with its source before signing; stale sidecars from
# an earlier build are removed. Fail closed: an app must never ship without the
# helper or its framework/runtime shim.
embed_pcm2text_helper() { # <app>
  local app="$1" helper libs_src libs_dst lib
  helper="$app/Contents/Resources/pcm2text"
  if [ ! -f "$PCM2TEXT" ]; then
    echo "transcription helper not found: $PCM2TEXT" >&2
    return 1
  fi
  if ! cp "$PCM2TEXT" "$helper"; then
    echo "cannot copy the transcription helper into $helper" >&2
    return 1
  fi
  chmod 0755 "$helper" || return 1
  if ! cmp -s "$PCM2TEXT" "$helper"; then
    echo "embedded transcription helper copy differs from $PCM2TEXT" >&2
    return 1
  fi
  ensure_adhoc_signed "$helper" || return 1
  libs_src="$(dirname "$PCM2TEXT")/pcm2text-libs"
  libs_dst="$app/Contents/Resources/pcm2text-libs"
  rm -rf "$libs_dst"
  pcm2text_validate_sidecar_dir "$libs_src" "embedded transcription helper source" || return 1
  mkdir -p "$libs_dst" || return 1
  for lib in "${PCM2TEXT_SIDECARS[@]}"; do
    if pcm2text_sidecar_is_dir "$lib"; then
      if ! ditto "$libs_src/$lib" "$libs_dst/$lib"; then
        echo "cannot copy transcription helper sidecar $lib" >&2
        return 1
      fi
      chmod -R a+rX "$libs_dst/$lib" || return 1
    else
      if ! cp "$libs_src/$lib" "$libs_dst/$lib"; then
        echo "cannot copy transcription helper sidecar $lib" >&2
        return 1
      fi
      chmod 0755 "$libs_dst/$lib" || return 1
    fi
    if ! pcm2text_libs_entry_matches "$libs_src/$lib" "$libs_dst/$lib"; then
      echo "embedded transcription helper sidecar differs: $lib" >&2
      return 1
    fi
    ensure_adhoc_signed "$libs_dst/$lib" || return 1
  done
  return 0
}

require_pcm2text_helper() { # <app> [label]
  local app="$1" where="${2:-$1}" helper marker
  helper="$app/Contents/Resources/pcm2text"
  if [ ! -f "$helper" ]; then
    echo "$where: embedded transcription helper not found: $helper" >&2
    return 1
  fi
  if [ ! -x "$helper" ]; then
    echo "$where: embedded transcription helper is not executable: $helper" >&2
    return 1
  fi
  if ! codesign --verify --strict "$helper" >/dev/null 2>&1; then
    echo "$where: embedded transcription helper signature does not verify" >&2
    return 1
  fi
  load_strings_once "$helper" || true
  # Swift MLX helper surface (engine/build-helper.sh HELPER_REQUIRED_MARKERS):
  # the clap-style usage banner, token stdin, the HTTP endpoints/auth, the
  # model-loaded field names (family/quant/source/context), error reasons and
  # the loopback-only bind. Short lifecycle marker names such as
  # "model-loaded" are small-string immediates in the Swift binary and do not
  # survive `strings -a`; build-helper/verify.sh check the same stable table.
  for marker in \
    'pcm2text - local transcription helper (loopback only)' \
    '--token-stdin' \
    '--max-seconds' \
    'X-D3200-Token' \
    '/health' \
    '/inference' \
    '/v1/audio/transcriptions' \
    '127.0.0.1' \
    '{"status":"loading model"}' \
    'unsupported-model-type' \
    'invalid language' \
    'expected 16 kHz WAV' \
    'normalize_punctuation' \
    'model load failed' \
    'family' \
    'quant' \
    'source' \
    'context'; do
    if ! printf '%s' "$LOADED_STRINGS" | grep -F -- "$marker" >/dev/null; then
      echo "$where: embedded transcription helper is missing '$marker' (rebuild it with packaging/build-engine.sh)" >&2
      return 1
    fi
  done
  if printf '%s' "$LOADED_STRINGS" | grep -F -- 'PCM2TEXT_STUB_' >/dev/null \
     || printf '%s' "$LOADED_STRINGS" | grep -F -- 'stub[' >/dev/null; then
    echo "$where: embedded transcription helper contains test-stub markers (never ship the stub helper)" >&2
    return 1
  fi
  return 0
}

require_pcm2text_sidecars() { # <app> [label]
  local app="$1" where="${2:-$1}" libs_src libs_dst lib sig cmlx_bin
  libs_src="$(dirname "$PCM2TEXT")/pcm2text-libs"
  libs_dst="$app/Contents/Resources/pcm2text-libs"
  pcm2text_validate_sidecar_dir "$libs_src" "$where: transcription helper source" || return 1
  if [ ! -d "$libs_dst" ] || [ -L "$libs_dst" ]; then
    echo "$where: embedded transcription sidecars not found: $libs_dst" >&2
    return 1
  fi
  pcm2text_validate_sidecar_dir "$libs_dst" "$where: embedded transcription sidecars" || return 1
  for lib in "${PCM2TEXT_SIDECARS[@]}"; do
    if ! pcm2text_libs_entry_matches "$libs_src/$lib" "$libs_dst/$lib"; then
      # embed_pcm2text_helper ad-hoc signs an unsigned (or non-ad-hoc) source
      # copy, so only a source that already verifies as ad-hoc must stay
      # byte-identical.
      sig=""
      if codesign --verify --strict "$libs_src/$lib" >/dev/null 2>&1; then
        sig="$(codesign -dv --verbose=2 "$libs_src/$lib" 2>&1 || true)"
      fi
      if grep -qF 'Signature=adhoc' <<< "$sig"; then
        echo "$where: embedded transcription sidecar differs from $libs_src/$lib" >&2
        return 1
      fi
    fi
    if ! codesign --verify --strict "$libs_dst/$lib" >/dev/null 2>&1; then
      echo "$where: embedded transcription sidecar signature does not verify: $libs_dst/$lib" >&2
      return 1
    fi
  done
  # Sidecar architecture contract: both Cmlx.framework and the thinned Swift
  # runtime shim libswiftCompatibilitySpan.dylib are arm64-only.
  cmlx_bin="$libs_dst/$PCM2TEXT_CMLX_FRAMEWORK/Versions/A/Cmlx"
  if [ ! -f "$cmlx_bin" ]; then
    cmlx_bin="$libs_dst/$PCM2TEXT_CMLX_FRAMEWORK/Cmlx"
  fi
  if [ ! -f "$cmlx_bin" ]; then
    echo "$where: embedded $PCM2TEXT_CMLX_FRAMEWORK has no Cmlx binary: $libs_dst/$PCM2TEXT_CMLX_FRAMEWORK" >&2
    return 1
  fi
  require_arm64_only_binary "$cmlx_bin" "$where: embedded $PCM2TEXT_CMLX_FRAMEWORK" || return 1
  require_arm64_only_binary "$libs_dst/$PCM2TEXT_SPAN_DYLIB" "$where: embedded $PCM2TEXT_SPAN_DYLIB" || return 1
  return 0
}

usage() {
  cat <<'USAGE'
Usage: ./packaging/build-installer.sh [--build-app]

  默认要求已有 Release App：
    soundcore-manager/build/macos/Build/Products/Release/D3200 Bridge.app
  可用 APP_SRC=/path/to/D3200\ Bridge.app 覆盖（相对路径按调用目录解析）。
  APP_SRC 与 --build-app 互斥：--build-app 总是构建默认位置的 Release App。
  复用前会检查 App.framework 是否含 helper parent-pid 绑定；不含（旧 App）就拒绝打包。

  --build-app   先做一次 Flutter release 构建，再打包（仅部署机需要）
  --help        显示本帮助

驱动来自 dist/r4/D3200Mic.driver，先运行 ./packaging/build-driver.sh；
可用 DRIVER_SRC=/path/to/D3200Mic.driver 覆盖。
本地转写 helper 来自 dist/r4/pcm2text 与
dist/r4/pcm2text-libs/{Cmlx.framework,libswiftCompatibilitySpan.dylib}：
每次打包前都会运行 ./packaging/build-engine.sh（命中缓存时很快），
sidecar 集合不一致时拒绝打包。
App 会用 soundcore-manager/macos/Runner/Release.entitlements 重签，
并断言安装包里没有 get-task-allow。
产物仅支持 arm64 与 macOS 14.0+；本脚本只构建，不安装、不需要 sudo。
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --build-app) BUILD_APP=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

# --build-app always rebuilds the default Release app with Flutter, so an
# explicitly pinned APP_SRC (any non-default path) would be silently ignored
# and whatever Flutter just produced would be packed instead. Refuse that
# combination before any state changes (notably before the manifest below is
# deleted). The if-form matters: a bare `[ ] && [ ] && exit` statement returns
# non-zero whenever the first test fails, which set -euo pipefail would treat
# as a script-killing error even for the valid combinations.
if [ "$BUILD_APP" -eq 1 ] && [ "$APP_SRC_IS_DEFAULT" -eq 0 ]; then
  echo "--build-app builds the default Release app; it cannot be combined with an explicit APP_SRC: $APP_SRC" >&2
  echo "either drop APP_SRC, or drop --build-app and reuse the existing app at that path" >&2
  exit 2
fi

# The driver identity gate is part of the preflight: it must fail before the
# manifest is deleted and before the Release app is required or built, so a
# wrong DRIVER_SRC can never look like a missing-app problem.
preflight_driver_identity

# The local transcription helper is mandatory. Always invoke build-engine.sh
# (its input fingerprint makes cache hits fast) before any state change so a
# stale dist/r4/pcm2text or mismatched sidecars can never be packaged; a failed
# build leaves the previous manifest/checksums untouched.
echo "==> building local transcription helper (cached when inputs are unchanged)"
if ! bash "$ROOT/packaging/build-engine.sh"; then
  echo "failed to build the local transcription helper with packaging/build-engine.sh" >&2
  echo "run ./packaging/build-engine.sh and rerun ./packaging/build-installer.sh" >&2
  exit 1
fi
preflight_pcm2text_helper

# Any rebuild invalidates the previous deployment fingerprint and checksum
# list. If this run does not reach (and pass) the deployable self-check, neither
# file may survive.
rm -f "$MANIFEST" "$SUMS"
DELIVERABLE=0
cleanup_on_exit() {
  if [ "$DELIVERABLE" -ne 1 ]; then
    rm -f "$MANIFEST" "$SUMS" || true
  fi
}
trap cleanup_on_exit EXIT

for f in \
  "$ROOT/packaging/driver-scripts/preinstall" \
  "$ROOT/packaging/driver-scripts/postinstall" \
  "$ROOT/packaging/install-notes.txt" \
  "$ROOT/packaging/uninstall.sh" \
  "$ROOT/packaging/checksums.sh" \
  "$ROOT/packaging/verify.sh" \
  "$ROOT/LICENSE" \
  "$ROOT/NOTICE" \
  "$ROOT/THIRD-PARTY.md" \
  "$ROOT/LICENSES" \
  "$RELEASE_ENT"; do
  if [ ! -e "$f" ]; then
    echo "missing required file: $f" >&2
    exit 1
  fi
done
# Installer only runs script files that carry the executable bit.
chmod +x "$ROOT/packaging/driver-scripts/preinstall" \
  "$ROOT/packaging/driver-scripts/postinstall"

echo "==> 1/5 Preparing release app"
if [ "$BUILD_APP" -eq 1 ]; then
  (cd "$ROOT/soundcore-manager" && flutter build macos --release)
fi
if [ ! -d "$APP_SRC" ]; then
  echo "release app not found: $APP_SRC" >&2
  echo "build it once with: ./packaging/build-installer.sh --build-app" >&2
  echo "(or set APP_SRC=/path/to/D3200 Bridge.app)" >&2
  exit 1
fi

# ---------------------------------------------------------- release-app checks
# A new helper embedded into an old Flutter app silently disables the
# parent-pid supervision the readback watchdog relies on, so the Dart AOT image
# must carry both bridge_service.dart literals.
stale_app_hint() {
  if [ "$BUILD_APP" -eq 0 ]; then
    echo "  rebuild with ./packaging/build-installer.sh --build-app" >&2
  else
    echo "  check soundcore-manager/lib/platform/bridge_service.dart and rebuild the Release app" >&2
  fi
}

aot_image() { # <app>; prints the Dart AOT image path when present
  local app="$1" f
  f="$app/Contents/Frameworks/App.framework/Versions/A/App"
  if [ ! -f "$f" ]; then
    f="$app/Contents/Frameworks/App.framework/App"
  fi
  if [ -f "$f" ]; then
    printf '%s\n' "$f"
  fi
  return 0
}

require_parent_pid_binding() { # <app> [label]
  local app="$1" where="${2:-$1}" aot
  if [ ! -d "$app" ]; then
    echo "$where: app bundle not found: $app" >&2
    return 1
  fi
  aot="$(aot_image "$app")"
  if [ -z "$aot" ]; then
    echo "$where: no App.framework/AOT image (a Release build is required)" >&2
    stale_app_hint
    return 1
  fi
  load_strings_once "$aot" || true
  if ! printf '%s' "$LOADED_STRINGS" | grep -F -- 'helper args parent-pid' >/dev/null; then
    echo "$where: App.framework has no 'helper args parent-pid' marker (stale Dart AOT)" >&2
    stale_app_hint
    return 1
  fi
  if ! printf '%s' "$LOADED_STRINGS" | grep -F -- '--parent-pid' >/dev/null; then
    echo "$where: App.framework does not pass --parent-pid to the helper" >&2
    stale_app_hint
    return 1
  fi
  return 0
}

require_helper_parent_pid() { # <app> [label]
  local app="$1" where="${2:-$1}" helper
  helper="$app/Contents/Resources/pcm2blackhole"
  if [ ! -f "$helper" ]; then
    echo "$where: embedded bridge not found: $helper" >&2
    return 1
  fi
  load_strings_once "$helper" || true
  if ! printf '%s' "$LOADED_STRINGS" | grep -F -- '--parent-pid' >/dev/null; then
    echo "$where: embedded bridge does not accept --parent-pid (was it rebuilt from bridge/main.swift?)" >&2
    return 1
  fi
  # App-side health maps `engine restart failed` to 异常 and only this helper
  # line can return it to 正常 without a respawn. An old helper would leave the
  # settings page stuck on 异常 after a recovered restart.
  if ! printf '%s' "$LOADED_STRINGS" | grep -F -- 'engine restart succeeded' >/dev/null; then
    echo "$where: embedded bridge has no 'engine restart succeeded' recovery log (rebuild with --build-app)" >&2
    return 1
  fi
  # The bridge selects the HAL devices by plug-in bundle ID and displays the
  # virtual microphone name. A helper built before the rename would still
  # target the old name/plugin; refuse it instead of shipping a silent
  # "device not found".
  if ! printf '%s' "$LOADED_STRINGS" | grep -F -- "$DRIVER_BUNDLE_ID" >/dev/null; then
    echo "$where: embedded bridge has no plug-in identifier $DRIVER_BUNDLE_ID (rebuild with --build-app)" >&2
    return 1
  fi
  if ! printf '%s' "$LOADED_STRINGS" | grep -F -- "$DEVICE_NAME" >/dev/null; then
    echo "$where: embedded bridge has no device name \"$DEVICE_NAME\" (rebuild with --build-app)" >&2
    return 1
  fi
  if printf '%s' "$LOADED_STRINGS" | grep -F -- 'Anker Mic' >/dev/null; then
    echo "$where: embedded bridge still contains the legacy name \"Anker Mic\" (rebuild with --build-app)" >&2
    return 1
  fi
  # The app appends --monitor-idle-sleep as its ninth helper argument by
  # default. An old helper rejects the unknown option and exits at startup.
  if ! printf '%s' "$LOADED_STRINGS" | grep -F -- '--monitor-idle-sleep' >/dev/null; then
    echo "$where: embedded bridge does not accept --monitor-idle-sleep (old helper exits when the app appends the flag; rebuild with --build-app)" >&2
    return 1
  fi
  return 0
}

no_get_task_allow() { # <app> [label]
  local app="$1" where="${2:-$1}" ents
  ents="$(codesign -d --entitlements - --xml "$app" 2>/dev/null || true)"
  if [ -z "$ents" ]; then
    echo "$where: cannot read entitlements (unsigned app?)" >&2
    return 1
  fi
  if printf '%s' "$ents" | grep -F 'com.apple.security.get-task-allow' >/dev/null; then
    echo "$where: entitlements still contain com.apple.security.get-task-allow (debug entitlement must never ship)" >&2
    return 1
  fi
  return 0
}

require_app_entitlements() { # <app> [label]
  local app="$1" where="${2:-$1}" ents key
  no_get_task_allow "$app" "$where" || return 1
  ents="$(codesign -d --entitlements - --xml "$app" 2>/dev/null || true)"
  for key in \
    com.apple.security.device.audio-input \
    com.apple.security.network.server; do
    if ! printf '%s' "$ents" | grep -F "$key" >/dev/null; then
      echo "$where: entitlements lack $key (readback watchdog / PCM tap would break)" >&2
      return 1
    fi
  done
  return 0
}

# The staged Release app must carry the same short version and build number as
# the installer/driver (both come from soundcore-manager/pubspec.yaml).
check_staged_app_version() { # <app-info-plist>
  local app_plist="$1" plist_app_short plist_app_build
  # Only a zero plutil exit yields a value (macOS 14/15 print extraction
  # errors to STDOUT, which `|| true` would capture as the version string).
  plist_app_short="$(plutil -extract CFBundleShortVersionString raw -o - "$app_plist" 2>/dev/null)" || plist_app_short=""
  if [ "$plist_app_short" != "$VERSION" ]; then
    echo "staged app CFBundleShortVersionString is '$plist_app_short', expected '$VERSION' (release app version drift)" >&2
    stale_app_hint
    return 1
  fi
  plist_app_build="$(plutil -extract CFBundleVersion raw -o - "$app_plist" 2>/dev/null)" || plist_app_build=""
  if [ "$plist_app_build" != "$BUILD_NUMBER" ]; then
    echo "staged app CFBundleVersion is '$plist_app_build', expected '$BUILD_NUMBER' (release app version drift)" >&2
    stale_app_hint
    return 1
  fi
  return 0
}

echo "    checking App.framework for the helper parent-pid binding"
if ! require_parent_pid_binding "$APP_SRC" "APP_SRC"; then
  echo "refusing to package a stale app: $APP_SRC" >&2
  exit 1
fi
echo "    App.framework carries 'helper args parent-pid' and '--parent-pid'"

# Compile the bridge helper for arm64 macOS 14.0 only (no x86_64 slice, no
# lipo step). The compiler output goes to its own log so a failure is reported
# with the log tail.
build_bridge() {
  local log="$WORK/swiftc-arm64.log" rc=0
  swiftc -O -swift-version 5 -target arm64-apple-macos14.0 \
    -o "$WORK/pcm2blackhole" "$BRIDGE_SRC" "$POLICY_SRC" "$SELFTEST_SRC" "$DSP_SRC" "$RESAMPLER_SRC" \
    -framework AVFoundation -framework CoreAudio >"$log" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "swiftc failed (arm64 rc=$rc)" >&2
    echo "--- $log ---" >&2
    sed -n '1,80p' "$log" 2>/dev/null || true
    return 1
  fi
  return 0
}

echo "==> 2/5 Building arm64 bridge"
BRIDGE_SRC="$ROOT/bridge/main.swift"
POLICY_SRC="$ROOT/bridge/BridgePolicy.swift"
SELFTEST_SRC="$ROOT/bridge/BridgeSelfTest.swift"
DSP_SRC="$ROOT/bridge/AudioProcessor.swift"
RESAMPLER_SRC="$ROOT/bridge/DriftResampler.swift"
rm -rf "$WORK"
mkdir -p "$WORK" "$DIST"
rm -f "$MANIFEST"
if ! build_bridge; then
  exit 1
fi

echo "==> 3/5 Embedding and signing"
rm -rf "$WORK/app" "$WORK/app-stage"
mkdir -p "$WORK/app-stage"
ditto "$APP_SRC" "$WORK/app-stage/$APP_NAME"
APP="$WORK/app-stage/$APP_NAME"
# The bundle is renamed on copy, so its Info.plist is the only proof that the
# source app was built with the D2 identity. Refuse a stale Release build whose
# internal bundle id/name still point at the old product; it would install an
# app whose container and URL identity disagree with the installer receipts.
app_plist="$APP/Contents/Info.plist"
plist_app_id="$(plutil -extract CFBundleIdentifier raw -o - "$app_plist" 2>/dev/null)" || plist_app_id=""
[ "$plist_app_id" = "$APP_BUNDLE_ID" ] || {
  echo "staged app CFBundleIdentifier is '$plist_app_id', expected '$APP_BUNDLE_ID' (rebuild with the updated AppInfo.xcconfig)" >&2
  exit 1
}
plist_app_name="$(plutil -extract CFBundleName raw -o - "$app_plist" 2>/dev/null)" || plist_app_name=""
[ "$plist_app_name" = "$APP_DISPLAY_NAME" ] || {
  echo "staged app CFBundleName is '$plist_app_name', expected '$APP_DISPLAY_NAME' (rebuild with the updated AppInfo.xcconfig)" >&2
  exit 1
}
if ! check_staged_app_version "$app_plist"; then
  exit 1
fi
if ! require_parent_pid_binding "$APP" "staged app"; then
  echo "refusing to sign an app whose AOT image lost the parent-pid binding" >&2
  exit 1
fi
# Architecture contract: the app main executable and App.framework AOT must be
# arm64-only; the prebuilt FlutterMacOS framework is universal and only needs
# an arm64 slice.
# Only a zero plutil exit yields a value: macOS 14/15 print extraction errors
# to STDOUT, so `|| true` would turn a missing key into a bogus executable name.
app_exe_name="$(plutil -extract CFBundleExecutable raw -o - "$app_plist" 2>/dev/null)" || app_exe_name=""
if [ -z "$app_exe_name" ]; then
  echo "staged app has no readable CFBundleExecutable" >&2
  exit 1
fi
require_arm64_only_binary "$APP/Contents/MacOS/$app_exe_name" "staged app main executable" || exit 1
APP_AOT="$(aot_image "$APP")"
if [ -z "$APP_AOT" ]; then
  echo "staged app has no App.framework/AOT image" >&2
  exit 1
fi
require_arm64_only_binary "$APP_AOT" "staged app App.framework AOT" || exit 1
FLUTTER_FW="$APP/Contents/Frameworks/FlutterMacOS.framework/Versions/A/FlutterMacOS"
if [ ! -f "$FLUTTER_FW" ]; then
  FLUTTER_FW="$APP/Contents/Frameworks/FlutterMacOS.framework/FlutterMacOS"
fi
require_arm64_slice_binary "$FLUTTER_FW" "staged app FlutterMacOS framework" || exit 1
cp "$WORK/pcm2blackhole" "$APP/Contents/Resources/pcm2blackhole"
HELPER="$APP/Contents/Resources/pcm2blackhole"
if ! cmp -s "$WORK/pcm2blackhole" "$HELPER"; then
  echo "embedded bridge copy differs from the freshly built arm64 helper" >&2
  exit 1
fi
codesign --force -s - "$HELPER"
# The local transcription helper (and its Cmlx.framework /
# libswiftCompatibilitySpan.dylib sidecars) must be inside the bundle before
# the app is signed so the seal covers it.
echo "    embedding the local transcription helper"
if ! embed_pcm2text_helper "$APP"; then
  echo "refusing to sign an app without a valid pcm2text transcription helper: $APP" >&2
  exit 1
fi
PCM2TEXT_HELPER="$APP/Contents/Resources/pcm2text"
# License/notice files must be inside the bundle before the app is signed,
# otherwise the seal would not cover them and codesign --verify would fail.
echo "    staging LICENSE/NOTICE/THIRD-PARTY.md/LICENSES into Contents/Resources"
stage_license_payload "$APP/Contents/Resources"
# Keep the shipped bundle world-readable even when the builder's umask is
# restrictive; the chmod runs before signing so the signature is computed over
# the final tree.
chmod -R a+rX "$APP"
# Always sign with the explicit release entitlements. Preserving the previous
# entitlements is exactly how get-task-allow used to reach the installer.
codesign --force -s - --entitlements "$RELEASE_ENT" "$APP"
codesign --verify --deep --strict "$APP"
if ! no_get_task_allow "$APP" "staged app"; then
  exit 1
fi
if ! require_app_entitlements "$APP" "staged app"; then
  exit 1
fi
if [ ! -x "$HELPER" ]; then
  echo "embedded bridge is missing or not executable: $HELPER" >&2
  exit 1
fi
if ! require_helper_parent_pid "$APP" "staged app"; then
  exit 1
fi
require_arm64_only_binary "$HELPER" "embedded bridge" || exit 1
if [ ! -x "$PCM2TEXT_HELPER" ]; then
  echo "embedded transcription helper is missing or not executable: $PCM2TEXT_HELPER" >&2
  exit 1
fi
if ! require_pcm2text_helper "$APP" "staged app"; then
  exit 1
fi
if ! require_pcm2text_sidecars "$APP" "staged app"; then
  exit 1
fi
require_arm64_only_binary "$PCM2TEXT_HELPER" "embedded transcription helper" || exit 1

echo "==> 4/5 Building driver pkg"
# Existence and identity were already enforced by preflight_driver_identity();
# this step only re-checks the parts that can only be judged on a built bundle
# (executable, architecture, signature and strings).
DRIVER_BIN="$DRIVER/Contents/MacOS/$d_exe"
if [ ! -x "$DRIVER_BIN" ]; then
  echo "driver executable missing or not executable: $DRIVER_BIN" >&2
  exit 1
fi
# The default package input is dist/r4. If the driver source changed after that
# bundle was built, packing it silently ships the old read path (the exact R7
# regression). Refuse instead of relying on the operator to remember
# build-driver.sh.
if [ "$DRIVER_FROM_R4" -eq 1 ]; then
  STALE_DRIVER_SRC=""
  for f in \
    "$ROOT/blackhole-src/BlackHole/BlackHole.c" \
    "$ROOT/blackhole-src/BlackHole/BlackHole.plist" \
    "$ROOT/blackhole-src/BlackHole/D3200Mic.icns" \
    "$ROOT/blackhole-src/BlackHole.xcodeproj/project.pbxproj" \
    "$ROOT/blackhole-src/NOTICE"; do
    [ -f "$f" ] || continue
    if [ "$f" -nt "$DRIVER_BIN" ]; then
      STALE_DRIVER_SRC="$f"
      break
    fi
  done
  if [ -n "$STALE_DRIVER_SRC" ]; then
    echo "refusing to package a stale driver: $DRIVER_BIN" >&2
    echo "  source is newer: $STALE_DRIVER_SRC" >&2
    echo "rebuild it first with: ./packaging/build-driver.sh" >&2
    exit 1
  fi
fi
d_macos_files=$(find "$DRIVER/Contents/MacOS" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')
d_macos_only=$(find "$DRIVER/Contents/MacOS" -mindepth 1 -maxdepth 1 -exec basename {} \; 2>/dev/null)
if [ "$d_macos_files" != "1" ] || [ "$d_macos_only" != "$d_exe" ]; then
  echo "driver Contents/MacOS holds $d_macos_files file(s) ($d_macos_only); expected only $d_exe" >&2
  exit 1
fi
require_arm64_only_binary "$DRIVER_BIN" "driver" || exit 1
d_strings=$(strings -a "$DRIVER_BIN")
if ! printf '%s' "$d_strings" | grep -F "$DEVICE_NAME" >/dev/null; then
  echo "driver binary does not contain \"$DEVICE_NAME\"" >&2
  exit 1
fi
if ! printf '%s' "$d_strings" | grep -F "$DRIVER_BUNDLE_ID" >/dev/null; then
  echo "driver binary does not contain the plug-in identifier $DRIVER_BUNDLE_ID" >&2
  exit 1
fi
if printf '%s' "$d_strings" | grep -F 'Anker Mic' >/dev/null; then
  echo "driver binary still contains the legacy name \"Anker Mic\"" >&2
  exit 1
fi
codesign --verify --deep --strict "$DRIVER"
DRIVER_SHA256="$(shasum -a 256 "$DRIVER_BIN" | awk '{print $1}')"
PCM2TEXT_SHA256="$(shasum -a 256 "$PCM2TEXT_HELPER" | awk '{print $1}')"
echo "    driver_source: $DRIVER_SOURCE"
echo "    driver_sha256: $DRIVER_SHA256"
echo "    pcm2text_source: $PCM2TEXT_SOURCE"
echo "    pcm2text_mlx: $PCM2TEXT_MLX"
echo "    pcm2text_sha256: $PCM2TEXT_SHA256"
rm -rf "$WORK/driver-root"
mkdir -p "$WORK/driver-root/Library/Audio/Plug-Ins/HAL"
ditto "$DRIVER" "$WORK/driver-root/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME"
STAGED_DRIVER_BIN="$WORK/driver-root/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME/Contents/MacOS/$d_exe"
if [ ! -f "$STAGED_DRIVER_BIN" ]; then
  echo "staged driver executable is missing: $STAGED_DRIVER_BIN" >&2
  exit 1
fi
if ! cmp -s "$DRIVER_BIN" "$STAGED_DRIVER_BIN"; then
  echo "staged driver binary differs from $DRIVER_SOURCE" >&2
  exit 1
fi
# Drop AppleDouble metadata (a copied-from-HAL bundle carries ._* entries;
# they must never reach the signed payload).
find "$WORK/driver-root" \( -name '._*' -o -name '.DS_Store' \) -delete
if [ -n "$(find "$WORK/driver-root" -name '._*' -print -quit)" ]; then
  echo "AppleDouble files still present under $WORK/driver-root" >&2
  exit 1
fi
# coreaudiod loads the HAL driver as root; a restrictive umask in the builder's
# shell must never leave the staged driver unreadable to it.
chmod -R a+rX "$WORK/driver-root"
write_component_plist "$WORK/driver-component.plist" \
  "Library/Audio/Plug-Ins/HAL/$DRIVER_NAME"
pkgbuild --root "$WORK/driver-root" \
  --identifier "$DRIVER_ID" \
  --version "$VERSION" \
  --component-plist "$WORK/driver-component.plist" \
  --scripts "$ROOT/packaging/driver-scripts" \
  --install-location "/" \
  "$WORK/driver.pkg"

echo "==> 5/5 Building app pkg + one-click installer"
write_component_plist "$WORK/app-component.plist" "$APP_NAME"
pkgbuild --root "$WORK/app-stage" \
  --install-location "/Applications" \
  --identifier "$APP_BUNDLE_ID" \
  --version "$VERSION" \
  --component-plist "$WORK/app-component.plist" \
  "$WORK/app.pkg"

# pkgutil --payload-files on the *product* archive only lists the first embedded
# component (the driver), so the app component must be inspected on its own.
if ! pkgutil --payload-files "$WORK/app.pkg" > "$WORK/payload-app.txt"; then
  echo "cannot read the payload of app.pkg" >&2
  exit 1
fi
if ! grep -qF "$APP_NAME/Contents/Resources/pcm2blackhole" "$WORK/payload-app.txt"; then
  echo "app.pkg payload is missing $APP_NAME/Contents/Resources/pcm2blackhole" >&2
  exit 1
fi
if ! grep -qF "$APP_NAME/Contents/Resources/pcm2text" "$WORK/payload-app.txt"; then
  echo "app.pkg payload is missing $APP_NAME/Contents/Resources/pcm2text" >&2
  exit 1
fi
if ! grep -qF "$APP_NAME/Contents/Resources/pcm2text-libs/Cmlx.framework/Versions/A/Cmlx" "$WORK/payload-app.txt"; then
  echo "app.pkg payload is missing $APP_NAME/Contents/Resources/pcm2text-libs/Cmlx.framework" >&2
  exit 1
fi
if ! grep -qF "$APP_NAME/Contents/Resources/pcm2text-libs/libswiftCompatibilitySpan.dylib" "$WORK/payload-app.txt"; then
  echo "app.pkg payload is missing $APP_NAME/Contents/Resources/pcm2text-libs/libswiftCompatibilitySpan.dylib" >&2
  exit 1
fi
if ! grep -qF "$APP_NAME/Contents/MacOS/" "$WORK/payload-app.txt"; then
  echo "app.pkg payload is missing the app executable" >&2
  exit 1
fi
rm -rf "$WORK/app-expand"
if ! pkgutil --expand "$WORK/app.pkg" "$WORK/app-expand"; then
  echo "cannot expand app.pkg" >&2
  exit 1
fi
if ! grep -qF "identifier=\"$APP_BUNDLE_ID\"" "$WORK/app-expand/PackageInfo"; then
  echo "app.pkg identifier is not $APP_BUNDLE_ID" >&2
  exit 1
fi

cat > "$WORK/distribution.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
  <title>$APP_DISPLAY_NAME</title>
  <organization>$APP_BUNDLE_ID</organization>
  <options customize="never" require-scripts="true" hostArchitectures="arm64"/>
  <allowed-os-versions>
    <os-version min="14.0"/>
  </allowed-os-versions>
  <choices-outline>
    <line choice="driver"/>
    <line choice="app"/>
  </choices-outline>
  <choice id="driver" title="虚拟麦克风 $DEVICE_NAME" description="安装 $DRIVER_NAME 并重载 CoreAudio">
    <pkg-ref id="$DRIVER_ID"/>
  </choice>
  <choice id="app" title="$APP_DISPLAY_NAME App" description="安装到 /Applications，内置音频桥接">
    <pkg-ref id="$APP_BUNDLE_ID"/>
  </choice>
  <pkg-ref id="$DRIVER_ID" version="$VERSION">driver.pkg</pkg-ref>
  <pkg-ref id="$APP_BUNDLE_ID" version="$VERSION">app.pkg</pkg-ref>
</installer-gui-script>
XML

cat > "$WORK/driver-distribution.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
  <title>虚拟麦克风 $DEVICE_NAME</title>
  <organization>$DRIVER_ID</organization>
  <options customize="never" require-scripts="true" hostArchitectures="arm64"/>
  <allowed-os-versions>
    <os-version min="14.0"/>
  </allowed-os-versions>
  <choices-outline>
    <line choice="driver"/>
  </choices-outline>
  <choice id="driver" title="虚拟麦克风 $DEVICE_NAME" description="安装 $DRIVER_NAME 并重载 CoreAudio">
    <pkg-ref id="$DRIVER_ID"/>
  </choice>
  <pkg-ref id="$DRIVER_ID" version="$VERSION">driver.pkg</pkg-ref>
</installer-gui-script>
XML

echo "    quarantining outputs from a previous product name"
quarantine_foreign_outputs

productbuild --distribution "$WORK/distribution.xml" \
  --package-path "$WORK" \
  "$DIST/$INSTALLER_NAME"

productbuild --distribution "$WORK/driver-distribution.xml" \
  --package-path "$WORK" \
  "$DIST/$DRIVER_PKG_NAME"
rm -rf "${DIST:?}/$APP_NAME"
ditto "$APP" "$DIST/$APP_NAME"
# Keep the release directory itself self-describing, next to the app copy.
stage_license_payload "$DIST"
# ditto preserves the source bundle's directory mtimes, so a freshly rebuilt app
# could still look old to anyone judging directory timestamps (the bundle root
# and Contents were both stale after an incremental Flutter build). Stamp every
# shipped directory; the authoritative freshness checks remain the
# AOT/helper/driver file mtimes and the manifest.
find "$DIST/$APP_NAME" -type d -exec touch {} +
echo "==> copying uninstaller to dist/uninstall.sh"
cp "$ROOT/packaging/uninstall.sh" "$DIST/uninstall.sh"
chmod +x "$DIST/uninstall.sh"
if [ ! -x "$DIST/uninstall.sh" ]; then
  echo "dist/uninstall.sh is not executable after copy" >&2
  exit 1
fi
if ! cmp -s "$ROOT/packaging/uninstall.sh" "$DIST/uninstall.sh"; then
  echo "dist/uninstall.sh differs from packaging/uninstall.sh" >&2
  exit 1
fi
cp "$ROOT/packaging/install-notes.txt" "$DIST/$NOTES_NAME"

echo "==> Self-check: one-click installer components"
INSTALLER="$DIST/$INSTALLER_NAME"
rm -rf "$WORK/product-expand"
if ! pkgutil --expand-full "$INSTALLER" "$WORK/product-expand"; then
  rm -f "$INSTALLER"
  fail_undeliverable "cannot expand $INSTALLER; removed incomplete installer"
  exit 1
fi
CHECK_FAIL=0
note_fail() { echo "$*" >&2; CHECK_FAIL=1; }

# The product archive must declare both components and embed both packages.
for id in "$DRIVER_ID" "$APP_BUNDLE_ID"; do
  grep -qF "pkg-ref id=\"$id\"" "$WORK/product-expand/Distribution" \
    || note_fail "installer Distribution does not reference $id"
done
if grep -qF 'hostArchitectures="arm64"' "$WORK/product-expand/Distribution" \
   && ! grep -qF 'x86_64' "$WORK/product-expand/Distribution"; then
  :
else
  note_fail "installer Distribution does not declare hostArchitectures=arm64 only"
fi
grep -qF '<os-version min="14.0"/>' "$WORK/product-expand/Distribution" \
  || note_fail "installer Distribution does not require macOS 14.0"
for c in driver app; do
  [ -d "$WORK/product-expand/$c.pkg" ] || note_fail "installer does not embed $c.pkg"
done

# Per-component payloads. `pkgutil --payload-files` on the product archive only
# lists the first embedded component, so read each expanded component's BOM.
component_files() { lsbom -f "$1/Bom" 2>/dev/null || true; }
DRIVER_FILES="$(component_files "$WORK/product-expand/driver.pkg")"
APP_FILES="$(component_files "$WORK/product-expand/app.pkg")"
printf '%s\n' "$DRIVER_FILES" | grep -F "HAL/$DRIVER_NAME" >/dev/null \
  || note_fail "driver component does not install Library/Audio/Plug-Ins/HAL/$DRIVER_NAME"
for legacy in $LEGACY_DRIVER_NAMES; do
  if printf '%s\n' "$DRIVER_FILES" | grep -F "$legacy" >/dev/null; then
    note_fail "driver component still installs the legacy $legacy"
  fi
done
if printf '%s\n' "$DRIVER_FILES" | grep -F 'BlackHole2ch' >/dev/null; then
  note_fail "driver component installs BlackHole2ch (must never ship)"
fi
printf '%s\n' "$APP_FILES" | grep -F "$APP_NAME/Contents/Resources/pcm2blackhole" >/dev/null \
  || note_fail "app component does not install the embedded bridge"
printf '%s\n' "$APP_FILES" | grep -F "$APP_NAME/Contents/Resources/pcm2text" >/dev/null \
  || note_fail "app component does not install the embedded transcription helper"
printf '%s\n' "$APP_FILES" | grep -F "$APP_NAME/Contents/Resources/pcm2text-libs/Cmlx.framework/Versions/A/Cmlx" >/dev/null \
  || note_fail "app component does not install the Cmlx.framework sidecar"
printf '%s\n' "$APP_FILES" | grep -F "$APP_NAME/Contents/Resources/pcm2text-libs/libswiftCompatibilitySpan.dylib" >/dev/null \
  || note_fail "app component does not install the libswiftCompatibilitySpan.dylib sidecar"
printf '%s\n' "$APP_FILES" | grep -F "$APP_NAME/Contents/MacOS/" >/dev/null \
  || note_fail "app component does not install the app executable"
for legacy in $LEGACY_DRIVER_IDS; do
  if grep -qF "identifier=\"$legacy\"" "$WORK/product-expand/driver.pkg/PackageInfo"; then
    note_fail "driver component carries the legacy driver identifier $legacy"
  fi
done

# H.6: the driver inside the one-click installer and the standalone
# dist/D3200Mic-Driver.pkg must be the same binary, and both must be the exact
# binary this build packaged (cmp, not just a shared identifier).
check_driver_payload_binary() { # <expanded component pkg> <label>
  local root="$1" label="$2" bin
  bin="$root/Payload/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME/Contents/MacOS/$d_exe"
  if [ ! -f "$bin" ]; then
    note_fail "$label payload has no driver executable (expected $d_exe)"
    return 0
  fi
  if ! cmp -s "$DRIVER_BIN" "$bin"; then
    note_fail "$label driver binary differs from $DRIVER_SOURCE"
    return 0
  fi
  echo "    ok: $label driver binary matches $DRIVER_SOURCE"
}
check_driver_payload_binary "$WORK/product-expand/driver.pkg" "one-click installer"
# The app component must carry the exact signed transcription helper and
# sidecars that this build embedded into the staged app.
PAYLOAD_PCM2TEXT="$WORK/product-expand/app.pkg/Payload/$APP_NAME/Contents/Resources/pcm2text"
if [ ! -f "$PAYLOAD_PCM2TEXT" ]; then
  note_fail "one-click installer app payload has no embedded transcription helper"
elif ! cmp -s "$PCM2TEXT_HELPER" "$PAYLOAD_PCM2TEXT"; then
  note_fail "one-click installer transcription helper differs from the staged app helper"
else
  echo "    ok: one-click installer transcription helper matches the staged app helper"
fi
for lib in "${PCM2TEXT_SIDECARS[@]}"; do
  PAYLOAD_LIB="$WORK/product-expand/app.pkg/Payload/$APP_NAME/Contents/Resources/pcm2text-libs/$lib"
  if [ ! -e "$PAYLOAD_LIB" ]; then
    note_fail "one-click installer app payload has no transcription sidecar: $lib"
  elif ! pcm2text_libs_entry_matches "$APP/Contents/Resources/pcm2text-libs/$lib" "$PAYLOAD_LIB"; then
    note_fail "one-click installer transcription sidecar differs from the staged app: $lib"
  fi
done

rm -rf "$WORK/top-driver-expand"
if ! pkgutil --expand-full "$DIST/$DRIVER_PKG_NAME" "$WORK/top-driver-expand"; then
  note_fail "cannot expand dist/$DRIVER_PKG_NAME"
else
  TOP_DRIVER_DIST="$WORK/top-driver-expand/Distribution"
  if [ ! -f "$TOP_DRIVER_DIST" ]; then
    note_fail "top-level $DRIVER_PKG_NAME lacks Distribution XML"
  else
    grep -qF "pkg-ref id=\"$DRIVER_ID\"" "$TOP_DRIVER_DIST" \
      || note_fail "top-level $DRIVER_PKG_NAME Distribution does not reference $DRIVER_ID"
    if grep -qF 'hostArchitectures="arm64"' "$TOP_DRIVER_DIST" \
       && ! grep -qF 'x86_64' "$TOP_DRIVER_DIST"; then
      :
    else
      note_fail "top-level $DRIVER_PKG_NAME Distribution does not declare hostArchitectures=arm64 only"
    fi
    grep -qF '<os-version min="14.0"/>' "$TOP_DRIVER_DIST" \
      || note_fail "top-level $DRIVER_PKG_NAME Distribution does not require macOS 14.0"
  fi
  if [ ! -d "$WORK/top-driver-expand/driver.pkg" ]; then
    note_fail "top-level $DRIVER_PKG_NAME does not embed driver.pkg"
  else
    check_driver_payload_binary "$WORK/top-driver-expand/driver.pkg" "top-level $DRIVER_PKG_NAME"
    ONE_CLICK_DRIVER_BIN="$WORK/product-expand/driver.pkg/Payload/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME/Contents/MacOS/$d_exe"
    TOP_DRIVER_BIN="$WORK/top-driver-expand/driver.pkg/Payload/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME/Contents/MacOS/$d_exe"
    if [ -f "$ONE_CLICK_DRIVER_BIN" ] && [ -f "$TOP_DRIVER_BIN" ] \
      && ! cmp -s "$ONE_CLICK_DRIVER_BIN" "$TOP_DRIVER_BIN"; then
      note_fail "top-level $DRIVER_PKG_NAME and the one-click installer use different driver binaries"
    elif [ -f "$ONE_CLICK_DRIVER_BIN" ] && [ -f "$TOP_DRIVER_BIN" ]; then
      echo "    ok: top-level driver pkg and one-click installer carry identical driver binaries"
    fi
  fi
fi

# Re-check the shipped app copies, not only the staging directory.
if require_parent_pid_binding "$DIST/$APP_NAME" "dist/$APP_NAME" \
  && require_helper_parent_pid "$DIST/$APP_NAME" "dist/$APP_NAME" \
  && require_arm64_only_binary "$DIST/$APP_NAME/Contents/Resources/pcm2blackhole" "dist/$APP_NAME embedded bridge" \
  && require_pcm2text_helper "$DIST/$APP_NAME" "dist/$APP_NAME" \
  && require_arm64_only_binary "$DIST/$APP_NAME/Contents/Resources/pcm2text" "dist/$APP_NAME embedded transcription helper" \
  && require_pcm2text_sidecars "$DIST/$APP_NAME" "dist/$APP_NAME" \
  && require_app_entitlements "$DIST/$APP_NAME" "dist/$APP_NAME" \
  && codesign --verify --deep --strict "$DIST/$APP_NAME"; then
  echo "    ok: dist/$APP_NAME keeps the parent-pid binding, helper markers, transcription helper and release entitlements"
else
  note_fail "dist/$APP_NAME failed the release-app checks"
fi

if [ "$CHECK_FAIL" -ne 0 ]; then
  rm -f "$INSTALLER"
  fail_undeliverable "removed incomplete installer: $INSTALLER"
  exit 1
fi

echo "==> Writing deployment manifest"
cat > "$MANIFEST" <<EOF
built_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
driver_sha256=$DRIVER_SHA256
driver_source=$DRIVER_SOURCE
pcm2text_sha256=$PCM2TEXT_SHA256
pcm2text_source=$PCM2TEXT_SOURCE
pcm2text_mlx=$PCM2TEXT_MLX
app_aot_marker=helper args parent-pid
app_name=$APP_NAME
EOF
echo "    wrote ${MANIFEST#"$ROOT"/}"

echo "==> Writing SHA256SUMS"
if ! bash "$ROOT/packaging/checksums.sh" write "$DIST"; then
  fail_undeliverable "cannot write dist/SHA256SUMS; dist is not deployable"
  exit 1
fi

echo "==> Verifying deployable dist"
if ! bash "$ROOT/packaging/verify.sh" --deployable; then
  fail_undeliverable "dist 未通过 --deployable：产物已留下但 manifest 与 SHA256SUMS 已删除，禁止安装"
  exit 1
fi
if [ "$DRIVER_FROM_R4" -ne 1 ]; then
  echo "WARN: driver_source=$DRIVER_SOURCE (dist/r4 is not this build's driver source)" >&2
fi
DELIVERABLE=1

echo
echo "Done:"
ls -lh "$DIST"
