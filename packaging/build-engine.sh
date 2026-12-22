#!/bin/bash
# Builds the Swift MLX pcm2text local transcription helper (arm64, macOS 14)
# through engine/build-helper.sh.
#
# Output (build products only, never committed; dist/ and build-packaging/ are
# ignored):
#   dist/r4/pcm2text
#   dist/r4/pcm2text-libs/Cmlx.framework
#   dist/r4/pcm2text-libs/libswiftCompatibilitySpan.dylib
#
# engine/build-helper.sh fetches and verifies the pinned upstream checkouts and
# the official prebuilt Cmlx.xcframework archive into engine/.build, builds with
# SwiftPM, strips build-machine rpaths, ad-hoc signs every artifact and
# verifies the architecture, minos, dependency, rpath, symbol and marker
# contracts. This wrapper adds an input fingerprint cache under
# build-packaging/engine-cache and never reuses cached outputs unless the
# helper verification passes.
#
# This script never installs anything, never calls sudo, and never downloads
# model weights.
set -euo pipefail
umask 022

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
OUT="$DIST/r4"
CACHE="${PCM2TEXT_CACHE_DIR:-$ROOT/build-packaging/engine-cache}"
ENGINE_DIR="$ROOT/engine"
HELPER="$ENGINE_DIR/build-helper.sh"

fail() { echo "ERROR: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

usage() {
  cat <<'EOF'
Usage: packaging/build-engine.sh [--rebuild]

Builds the Swift MLX pcm2text helper (arm64, macOS 14) with engine/build-helper.sh.

Outputs:
  dist/r4/pcm2text
  dist/r4/pcm2text-libs/Cmlx.framework
  dist/r4/pcm2text-libs/libswiftCompatibilitySpan.dylib

  --rebuild      ignore cached outputs and build again
  -h, --help     show this help and exit
EOF
}

REBUILD=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --rebuild|--no-cache)
      REBUILD=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

[ -f "$HELPER" ] || fail "missing helper build script: $HELPER"
[ -f "$ENGINE_DIR/Package.swift" ] || fail "missing $ENGINE_DIR/Package.swift"
[ -f "$ENGINE_DIR/Package.resolved" ] || fail "missing $ENGINE_DIR/Package.resolved"

CACHE_OUT="$CACHE/out"
CACHE_FINGERPRINT="$CACHE/engine-inputs.sha256"

list_engine_inputs() {
  {
    find "$ENGINE_DIR/Sources" -type f 2>/dev/null || true
    find "$ENGINE_DIR/patches" -type f 2>/dev/null || true
    printf '%s\n' \
      "$ENGINE_DIR/Package.swift" \
      "$ENGINE_DIR/Package.resolved" \
      "$ENGINE_DIR/build-helper.sh" \
      "$ROOT/packaging/build-engine.sh"
  } | while IFS= read -r file; do
        printf '%s\n' "${file#"$ROOT"/}"
      done | LC_ALL=C sort -u
}

engine_inputs_hash() {
  local rel file hash_line manifest=""
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    file="$ROOT/$rel"
    [ -f "$file" ] || { echo "missing engine input: $rel" >&2; return 1; }
    hash_line="$(shasum -a 256 "$file" | awk '{print $1}')" || return 1
    manifest="${manifest}${hash_line}  ${rel}"$'\n'
  done < <(list_engine_inputs)
  manifest="${manifest}schema=3"$'\n'
  manifest="${manifest}mlx_swift=0.33.1@4838dd67987ffb10bfa75005cdf5f8766171d3e8"$'\n'
  manifest="${manifest}mlx_audio_swift=v0.2.2@ea001a1087a813abd1d73d7267fb9f807bddb319"$'\n'
  manifest="${manifest}cmlx_sha256=096f91a34e760cf1b255a9c9bcad4131f9a6b856bb2ea0b460ce353d4610531d"$'\n'
  manifest="${manifest}swift=$(swift --version 2>/dev/null | head -n 1 || true)"$'\n'
  manifest="${manifest}sdk=$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || true)"$'\n'
  manifest="${manifest}host_arch=$(uname -m)"$'\n'
  printf '%s' "$manifest" | shasum -a 256 | awk '{print $1}'
}

engine_cache_valid() {
  local stored actual
  [ "$REBUILD" -eq 0 ] || return 1
  [ -f "$CACHE_FINGERPRINT" ] || return 1
  stored="$(tr -d '[:space:]' < "$CACHE_FINGERPRINT" 2>/dev/null || true)"
  actual="$(engine_inputs_hash 2>/dev/null || true)"
  [ -n "$stored" ] || return 1
  [ "$stored" = "$actual" ] || return 1
  [ -f "$CACHE_OUT/pcm2text" ] || return 1
  [ -d "$CACHE_OUT/pcm2text-libs" ] || return 1
  bash "$HELPER" --verify-only "$CACHE_OUT" >/dev/null 2>&1 || return 1
  return 0
}

install_outputs() {
  local tmp
  mkdir -p "$OUT" || return 1
  tmp="$OUT/.pcm2text.tmp.$$"
  rm -f "$tmp"
  cp "$CACHE_OUT/pcm2text" "$tmp" || { rm -f "$tmp"; return 1; }
  chmod 0755 "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$OUT/pcm2text" || { rm -f "$tmp"; return 1; }
  tmp="$OUT/.pcm2text-libs.tmp.$$"
  rm -rf "$tmp"
  cp -R "$CACHE_OUT/pcm2text-libs" "$tmp" || { rm -rf "$tmp"; return 1; }
  rm -rf "$OUT/pcm2text-libs"
  mv "$tmp" "$OUT/pcm2text-libs" || { rm -rf "$tmp"; return 1; }
  # The previous engine wrote this marker; it is no longer part of the contract.
  rm -f "$OUT/backend-mode"
  return 0
}

step "pcm2text engine build (Swift MLX helper, cache=${CACHE#"$ROOT"/})"
if engine_cache_valid; then
  step "Reusing cached helper (inputs unchanged; sha256=$(cat "$CACHE_FINGERPRINT"))"
  install_outputs || fail "failed to install cached helper outputs"
else
  rm -rf "$CACHE_OUT"
  mkdir -p "$CACHE" || fail "cannot create cache directory: $CACHE"
  bash "$HELPER" --out "$CACHE_OUT" || fail "engine/build-helper.sh failed"
  bash "$HELPER" --verify-only "$CACHE_OUT" >/dev/null || fail "cached helper verification failed"
  install_outputs || fail "failed to install built helper outputs"
  NEW_FINGERPRINT="$(engine_inputs_hash)" || fail "cannot compute engine inputs hash"
  [ -n "$NEW_FINGERPRINT" ] || fail "engine inputs hash is empty"
  FP_TMP="$CACHE/.engine-inputs.sha256.$$"
  printf '%s\n' "$NEW_FINGERPRINT" > "$FP_TMP" || fail "cannot write fingerprint temp file"
  mv -f "$FP_TMP" "$CACHE_FINGERPRINT" || fail "cannot write cache fingerprint"
fi

step "Verifying installed artifacts"
bash "$HELPER" --verify-only "$OUT" || fail "installed helper verification failed"
[ ! -e "$OUT/backend-mode" ] || fail "legacy dist/r4/backend-mode marker is still present"

echo
echo "Done (nothing was installed system-wide):"
ls -lh "$OUT/pcm2text"
ls -ld "$OUT/pcm2text-libs/Cmlx.framework"
ls -lh "$OUT/pcm2text-libs/libswiftCompatibilitySpan.dylib"
echo "cache fingerprint: $(cat "$CACHE_FINGERPRINT")"
