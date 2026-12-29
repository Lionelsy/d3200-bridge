#!/bin/bash
# Builds the Swift MLX pcm2text helper for arm64 macOS 14 and assembles its
# runtime sidecars.
#
# Outputs (under --out, default dist/r4):
#   pcm2text                                    arm64 Mach-O executable
#   pcm2text-libs/Cmlx.framework                arm64 framework (prebuilt lib)
#   pcm2text-libs/libswiftCompatibilitySpan.dylib  arm64 Swift runtime shim
#
# The build uses pinned upstream checkouts and the official prebuilt
# Cmlx.xcframework archive. Shader compilation is never performed. The archive
# is downloaded directly (no proxy) into engine/.build, verified by SHA-256,
# and unpacked next to the patched checkouts; the mlx-swift manifest patch turns
# Cmlx into a local binaryTarget pointing at that directory. Every network
# input is pinned by commit or SHA-256 and every failure is fatal.
#
# This script never installs anything, never calls sudo, and never downloads
# model weights.
set -euo pipefail
umask 022

MLX_SWIFT_TAG="0.33.1"
MLX_SWIFT_COMMIT="4838dd67987ffb10bfa75005cdf5f8766171d3e8"
MLX_SWIFT_URL="https://github.com/ml-explore/mlx-swift.git"
MLX_SWIFT_PATCH_NAME="mlx-swift-0.33.1-prebuilt-cmlx.patch"
MLX_SWIFT_PATCH_MARKER='path: "../Cmlx.xcframework"'
MLX_SWIFT_REMOTE_CMLX_URL="https://github.com/ml-explore/mlx-swift/releases/download/0.33.1/Cmlx.xcframework.zip"

MLX_AUDIO_TAG="v0.2.2"
MLX_AUDIO_COMMIT="ea001a1087a813abd1d73d7267fb9f807bddb319"
MLX_AUDIO_URL="https://github.com/Neywa-Labs/mlx-audio-swift.git"
MLX_AUDIO_PATCH_NAME="mlx-audio-swift-v0.2.2-local-mlx-swift.patch"
MLX_AUDIO_PATCH_MARKER='.package(path: "../mlx-swift")'

CMLX_VERSION="0.33.1"
CMLX_ZIP_NAME="Cmlx.xcframework.zip"
CMLX_URL="$MLX_SWIFT_REMOTE_CMLX_URL"
CMLX_SHA256="096f91a34e760cf1b255a9c9bcad4131f9a6b856bb2ea0b460ce353d4610531d"

HELPER_IDENTIFIER="io.github.lionelsy.d3200bridge.pcm2text"
HELPER_MIN_MACOS="14.0"
HELPER_RPATH="@executable_path/pcm2text-libs"
HELPER_SIDECAR_DIR="pcm2text-libs"
CMLX_FRAMEWORK_NAME="Cmlx.framework"
SPAN_DYLIB_NAME="libswiftCompatibilitySpan.dylib"
CMLX_INSTALL_NAME="@rpath/Cmlx.framework/Versions/A/Cmlx"
HELPER_XKCP_SYMBOL_PATTERN='XKCP|Keccak|Kangaroo|FIPS202'

HELPER_REQUIRED_MARKERS=(
  'pcm2text - local transcription helper (loopback only)'
  '--token-stdin'
  '--max-seconds'
  'X-D3200-Token'
  '/health'
  '/inference'
  '/v1/audio/transcriptions'
  '127.0.0.1'
  '{"status":"loading model"}'
  'unsupported-model-type'
  'invalid language'
  'expected 16 kHz WAV'
  'normalize_punctuation'
  'model load failed'
  'family'
  'quant'
  'source'
  'context'
)
HELPER_FORBIDDEN_MARKERS=(
  'PCM2TEXT_STUB_'
  'stub['
  'transcribe.cpp'
  'transcribe_abi'
  'libtranscribe.dylib'
  'libggml'
  'silero_vad'
  'prebuilt-dlopen'
)

STAGE_DIR=""
cleanup_stage() {
  if [ -n "${STAGE_DIR:-}" ]; then
    rm -rf "$STAGE_DIR"
  fi
}

fail() { echo "ERROR: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

usage() {
  cat <<'EOF'
Usage: engine/build-helper.sh [--out <dir>] [--verify-only <dir>]

Builds the Swift MLX pcm2text helper (arm64, macOS 14) from pinned sources and
the official prebuilt Cmlx.xcframework, then assembles, signs and verifies:
  <out>/pcm2text
  <out>/pcm2text-libs/Cmlx.framework
  <out>/pcm2text-libs/libswiftCompatibilitySpan.dylib

  --out <dir>         output directory (default: dist/r4)
  --verify-only <dir> verify existing outputs without building
  -h, --help          show this help and exit
EOF
}

helper_version_ge() { # <version> <major> <minor>
  local version="$1" want_major="$2" want_minor="$3" major minor
  case "$version" in
    *.*) ;;
    *) return 1 ;;
  esac
  major="${version%%.*}"
  minor="${version#*.}"
  minor="${minor%%.*}"
  case "${major}${minor}" in
    ''|*[!0-9]*) return 1 ;;
  esac
  if [ "$major" -gt "$want_major" ]; then
    return 0
  fi
  if [ "$major" -eq "$want_major" ] && [ "$minor" -ge "$want_minor" ]; then
    return 0
  fi
  return 1
}

swift_version_ok() {
  local line version
  line="$(swift --version 2>&1 | head -n 1)"
  version="$(printf '%s\n' "$line" | sed -n 's/.*Swift version \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p')"
  [ -n "$version" ] || return 1
  helper_version_ge "$version" 6 3
}

checkout_git() { # <tmp-dir> <checkout-dir> <git-args...>
  local tmp="$1" dir="$2"
  shift 2
  GIT_OBJECT_DIRECTORY="$tmp/objects" \
  GIT_ALTERNATE_OBJECT_DIRECTORIES="$dir/.git/objects" \
  GIT_INDEX_FILE="$tmp/index" \
  GIT_OPTIONAL_LOCKS=0 \
  git -C "$dir" "$@"
}

checkout_expected_tree() { # <dir> <patch>
  local dir="$1" patch="$2" tmp top real tree rc
  [ -e "$dir/.git" ] || return 1
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/checkout-expected-tree.XXXXXX")" || return 1
  if ! mkdir -p "$tmp/objects"; then
    rm -rf "$tmp"
    return 1
  fi
  top="$(checkout_git "$tmp" "$dir" rev-parse --show-toplevel 2>/dev/null)" || top=""
  real="$(cd "$dir" && pwd -P)" || real=""
  if [ -z "$top" ] || [ -z "$real" ] || [ "$(cd "$top" && pwd -P)" != "$real" ]; then
    rm -rf "$tmp"
    return 1
  fi
  rc=0
  checkout_git "$tmp" "$dir" read-tree HEAD >/dev/null 2>&1 || rc=1
  if [ "$rc" -eq 0 ]; then
    checkout_git "$tmp" "$dir" apply --cached "$patch" >/dev/null 2>&1 || rc=1
  fi
  tree=""
  if [ "$rc" -eq 0 ]; then
    tree="$(checkout_git "$tmp" "$dir" write-tree 2>/dev/null)" || rc=1
  fi
  rm -rf "$tmp"
  if [ "$rc" -ne 0 ] || [ -z "$tree" ]; then
    return 1
  fi
  printf '%s\n' "$tree"
  return 0
}

checkout_is_exact() { # <dir> <commit> <patch>
  local dir="$1" commit="$2" patch="$3" tmp top real head tree rc others
  [ -e "$dir/.git" ] || return 1
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/checkout-exact.XXXXXX")" || return 1
  if ! mkdir -p "$tmp/objects"; then
    rm -rf "$tmp"
    return 1
  fi
  top="$(checkout_git "$tmp" "$dir" rev-parse --show-toplevel 2>/dev/null)" || top=""
  real="$(cd "$dir" && pwd -P)" || real=""
  if [ -z "$top" ] || [ -z "$real" ] || [ "$(cd "$top" && pwd -P)" != "$real" ]; then
    rm -rf "$tmp"
    return 1
  fi
  head="$(checkout_git "$tmp" "$dir" rev-parse HEAD 2>/dev/null)" || head=""
  if [ "$head" != "$commit" ]; then
    rm -rf "$tmp"
    return 1
  fi
  rc=0
  checkout_git "$tmp" "$dir" read-tree HEAD >/dev/null 2>&1 || rc=1
  if [ "$rc" -eq 0 ]; then
    checkout_git "$tmp" "$dir" apply --cached "$patch" >/dev/null 2>&1 || rc=1
  fi
  tree=""
  if [ "$rc" -eq 0 ]; then
    tree="$(checkout_git "$tmp" "$dir" write-tree 2>/dev/null)" || rc=1
  fi
  if [ "$rc" -eq 0 ]; then
    checkout_git "$tmp" "$dir" diff --quiet --no-ext-diff --no-textconv "$tree" -- >/dev/null 2>&1 || rc=1
  fi
  if [ "$rc" -eq 0 ]; then
    others="$(checkout_git "$tmp" "$dir" ls-files --others 2>/dev/null)" || rc=1
    if [ -n "$others" ]; then
      rc=1
    fi
  fi
  rm -rf "$tmp"
  return "$rc"
}

checkout_is_pristine() { # <dir> <commit> <patch>
  local dir="$1" commit="$2" patch="$3" head others top real
  [ -e "$dir/.git" ] || return 1
  head="$(GIT_OPTIONAL_LOCKS=0 git -C "$dir" rev-parse HEAD 2>/dev/null)" || return 1
  [ "$head" = "$commit" ] || return 1
  top="$(GIT_OPTIONAL_LOCKS=0 git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" || return 1
  real="$(cd "$dir" && pwd -P)" || return 1
  [ "$(cd "$top" && pwd -P)" = "$real" ] || return 1
  GIT_OPTIONAL_LOCKS=0 git -C "$dir" diff --quiet HEAD -- || return 1
  others="$(GIT_OPTIONAL_LOCKS=0 git -C "$dir" ls-files --others 2>/dev/null)" || return 1
  [ -z "$others" ] || return 1
  GIT_OPTIONAL_LOCKS=0 git -C "$dir" apply --check "$patch" >/dev/null 2>&1 || return 1
  return 0
}

clone_pinned_checkout() { # <dir> <url> <tag> <commit> <patch> <marker>
  local dir="$1" url="$2" tag="$3" commit="$4" patch="$5" marker="$6" head
  mkdir -p "$(dirname "$dir")" || return 1
  if ! env -u http_proxy -u https_proxy -u all_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY \
      GIT_CONFIG_COUNT=2 \
      GIT_CONFIG_KEY_0=http.proxy GIT_CONFIG_VALUE_0= \
      GIT_CONFIG_KEY_1=https.proxy GIT_CONFIG_VALUE_1= \
      git clone --quiet --depth 1 --branch "$tag" "$url" "$dir"; then
    rm -rf "$dir"
    echo "git clone failed: $url (tag $tag)" >&2
    return 1
  fi
  head="$(GIT_OPTIONAL_LOCKS=0 git -C "$dir" rev-parse HEAD 2>/dev/null || true)"
  if [ "$head" != "$commit" ]; then
    rm -rf "$dir"
    echo "pinned commit mismatch for $dir: got ${head:-<none>} expected $commit" >&2
    return 1
  fi
  if ! ( cd "$dir" && git apply "$patch" ); then
    rm -rf "$dir"
    echo "failed to apply patch $patch to $dir" >&2
    return 1
  fi
  if ! grep -qF -- "$marker" "$dir/Package.swift"; then
    rm -rf "$dir"
    echo "patch marker '$marker' missing after applying $patch to $dir" >&2
    return 1
  fi
  if ! checkout_is_exact "$dir" "$commit" "$patch"; then
    rm -rf "$dir"
    echo "checkout $dir still differs from the expected tree after applying $patch" >&2
    return 1
  fi
  return 0
}

ensure_pinned_checkout() { # <dir> <url> <tag> <commit> <patch> <applied-marker>
  local dir="$1" url="$2" tag="$3" commit="$4" patch="$5" marker="$6" clean_root
  [ -f "$patch" ] || { echo "missing patch file: $patch" >&2; return 1; }
  CHECKOUT_DRIFTED=0
  CHECKOUT_USED_DIR="$dir"
  if [ ! -e "$dir" ] && [ ! -L "$dir" ]; then
    if ! clone_pinned_checkout "$dir" "$url" "$tag" "$commit" "$patch" "$marker"; then
      rm -rf "$dir"
      return 1
    fi
    CHECKOUT_DRIFTED=0
    CHECKOUT_USED_DIR="$dir"
    return 0
  fi
  if checkout_is_exact "$dir" "$commit" "$patch"; then
    CHECKOUT_DRIFTED=0
    CHECKOUT_USED_DIR="$dir"
    return 0
  fi
  if checkout_is_pristine "$dir" "$commit" "$patch"; then
    if grep -qF -- "$marker" "$dir/Package.swift" 2>/dev/null; then
      echo "patch marker '$marker' is already present in $dir before applying $patch" >&2
      return 1
    fi
    if ! ( cd "$dir" && git apply "$patch" ); then
      echo "failed to apply patch $patch to $dir" >&2
      return 1
    fi
    if ! grep -qF -- "$marker" "$dir/Package.swift"; then
      echo "patch marker '$marker' missing after applying $patch to $dir" >&2
      return 1
    fi
    if ! checkout_is_exact "$dir" "$commit" "$patch"; then
      echo "checkout $dir still differs from the expected tree after applying $patch" >&2
      return 1
    fi
    CHECKOUT_DRIFTED=0
    CHECKOUT_USED_DIR="$dir"
    return 0
  fi
  clean_root="$(dirname "$dir")/clean/pkg/.build/$(basename "$dir")"
  rm -rf "$clean_root"
  if ! clone_pinned_checkout "$clean_root" "$url" "$tag" "$commit" "$patch" "$marker"; then
    rm -rf "$clean_root"
    return 1
  fi
  echo "cached checkout $dir does not match the pinned commit and patch; keeping it and using clean checkout $clean_root" >&2
  CHECKOUT_DRIFTED=1
  CHECKOUT_USED_DIR="$clean_root"
  return 0
}

prepare_clean_package_mirror() { # <work> <package-source-dir> <name> <commit> <patch> [...]
  local work="$1" pkg_src="$2"
  shift 2
  local root mirror cache name commit patch
  if [ $(( $# % 3 )) -ne 0 ]; then
    echo "clean package mirror: package arguments must be name/commit/patch triples" >&2
    return 1
  fi
  root="$work/clean/pkg"
  if ! mkdir -p "$root/.build"; then
    echo "clean package mirror: cannot create $root/.build" >&2
    return 1
  fi
  while [ "$#" -gt 0 ]; do
    if [ "$#" -lt 3 ]; then
      echo "clean package mirror: incomplete package arguments" >&2
      return 1
    fi
    name="$1"
    commit="$2"
    patch="$3"
    shift 3
    cache="$work/$name"
    mirror="$root/.build/$name"
    if [ -e "$mirror" ] || [ -L "$mirror" ]; then
      if checkout_is_exact "$mirror" "$commit" "$patch"; then
        echo "clean package mirror: keeping exact clean checkout $mirror" >&2
        continue
      fi
      if ! rm -rf "$mirror"; then
        echo "clean package mirror: cannot remove stale clean checkout $mirror" >&2
        return 1
      fi
      echo "clean package mirror: replaced stale clean checkout $mirror" >&2
    fi
    if [ ! -e "$cache/.git" ] || ! checkout_is_exact "$cache" "$commit" "$patch"; then
      echo "clean package mirror: source checkout $cache is not exact for $name" >&2
      return 1
    fi
    if ! cp -R "$cache" "$mirror"; then
      echo "clean package mirror: cannot copy $cache to $mirror" >&2
      return 1
    fi
    if ! checkout_is_exact "$mirror" "$commit" "$patch"; then
      echo "clean package mirror: copied checkout $mirror is not exact" >&2
      return 1
    fi
  done
  if ! cp "$pkg_src/Package.swift" "$root/Package.swift"; then
    echo "clean package mirror: cannot copy $pkg_src/Package.swift" >&2
    return 1
  fi
  if [ -f "$pkg_src/Package.resolved" ]; then
    if ! cp "$pkg_src/Package.resolved" "$root/Package.resolved"; then
      echo "clean package mirror: cannot copy $pkg_src/Package.resolved" >&2
      return 1
    fi
  fi
  if ! rm -rf "$root/Sources"; then
    echo "clean package mirror: cannot remove $root/Sources" >&2
    return 1
  fi
  if ! cp -R "$pkg_src/Sources" "$root/Sources"; then
    echo "clean package mirror: cannot copy $pkg_src/Sources" >&2
    return 1
  fi
  if [ -e "$root/.build/Cmlx.xcframework" ] || [ -L "$root/.build/Cmlx.xcframework" ]; then
    if ! rm -rf "$root/.build/Cmlx.xcframework"; then
      echo "clean package mirror: cannot remove stale $root/.build/Cmlx.xcframework" >&2
      return 1
    fi
  fi
  if ! ln -s ../../../Cmlx.xcframework "$root/.build/Cmlx.xcframework"; then
    echo "clean package mirror: cannot link $root/.build/Cmlx.xcframework" >&2
    return 1
  fi
  printf '%s\n' "$root"
  return 0
}

fetch_cmlx_archive() { # <url> <dest> <sha256>
  local url="$1" dest="$2" expected="$3" actual tmp
  if [ -f "$dest" ]; then
    actual="$(shasum -a 256 "$dest" | awk '{print $1}')"
    if [ "$actual" = "$expected" ]; then
      return 0
    fi
    echo "cached Cmlx archive failed SHA-256 verification: $dest" >&2
    rm -f "$dest"
  fi
  mkdir -p "$(dirname "$dest")" || return 1
  tmp="$dest.part.$$"
  rm -f "$tmp"
  if ! curl --noproxy '*' --proto '=https' -fsSL --retry 2 --connect-timeout 20 --max-time 1800 -o "$tmp" "$url"; then
    rm -f "$tmp"
    echo "download failed: $url" >&2
    return 1
  fi
  actual="$(shasum -a 256 "$tmp" | awk '{print $1}')"
  if [ "$actual" != "$expected" ]; then
    rm -f "$tmp"
    echo "sha256 mismatch for $url: got $actual expected $expected" >&2
    return 1
  fi
  mv -f "$tmp" "$dest" || { rm -f "$tmp"; return 1; }
  return 0
}

cmlx_tree_hash() { # <extracted-dir>
  local dir="$1" file rel
  [ -d "$dir" ] || return 1
  find "$dir" \( -type f -o -type l \) -print 2>/dev/null | LC_ALL=C sort | while IFS= read -r file; do
    rel="${file#"$dir"/}"
    if [ -L "$file" ]; then
      printf 'L %s %s\n' "$rel" "$(readlink "$file")"
    elif [ -f "$file" ]; then
      printf 'F %s %s\n' "$rel" "$(shasum -a 256 "$file" | awk '{print $1}')"
    fi
  done | shasum -a 256 | awk '{print $1}'
}

extract_cmlx_xcframework() { # <zip> <dest-dir>
  local zip="$1" dest="$2" tmp found
  [ -f "$zip" ] || { echo "missing Cmlx archive: $zip" >&2; return 1; }
  tmp="${dest}.extract.$$"
  rm -rf "$tmp"
  mkdir -p "$tmp" || return 1
  if ! unzip -q "$zip" -d "$tmp"; then
    rm -rf "$tmp"
    echo "failed to extract Cmlx archive: $zip" >&2
    return 1
  fi
  found="$tmp/Cmlx.xcframework"
  if [ ! -d "$found" ] || [ ! -f "$found/Info.plist" ]; then
    rm -rf "$tmp"
    echo "Cmlx archive does not contain Cmlx.xcframework/Info.plist: $zip" >&2
    return 1
  fi
  rm -rf "$dest"
  mv "$found" "$dest" || { rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
  return 0
}

prepare_cmlx_xcframework() { # <work-dir> <url> <sha256>
  local work="$1" url="$2" sha="$3" zip dest marker tree_marker stored stored_tree actual_tree
  zip="$work/Cmlx.xcframework.zip"
  dest="$work/Cmlx.xcframework"
  marker="$work/Cmlx.xcframework.sha256"
  tree_marker="$work/Cmlx.xcframework.tree.sha256"
  fetch_cmlx_archive "$url" "$zip" "$sha" || return 1
  stored=""
  if [ -f "$marker" ]; then
    stored="$(tr -d '[:space:]' < "$marker" 2>/dev/null || true)"
  fi
  stored_tree=""
  if [ -f "$tree_marker" ]; then
    stored_tree="$(tr -d '[:space:]' < "$tree_marker" 2>/dev/null || true)"
  fi
  if [ "$stored" = "$sha" ] && [ -n "$stored_tree" ] && [ -d "$dest" ] && [ -f "$dest/Info.plist" ]; then
    actual_tree="$(cmlx_tree_hash "$dest" 2>/dev/null || true)"
    if [ -n "$actual_tree" ] && [ "$actual_tree" = "$stored_tree" ]; then
      return 0
    fi
  fi
  rm -rf "$dest"
  extract_cmlx_xcframework "$zip" "$dest" || return 1
  if [ -z "$(find "$dest" -type f -path '*/Cmlx.framework/Versions/A/Cmlx' -print -quit 2>/dev/null)" ]; then
    echo "extracted Cmlx.xcframework has no macOS Cmlx.framework binary" >&2
    return 1
  fi
  actual_tree="$(cmlx_tree_hash "$dest")" || {
    echo "failed to hash extracted Cmlx.xcframework" >&2
    return 1
  }
  [ -n "$actual_tree" ] || { echo "empty Cmlx.xcframework tree hash" >&2; return 1; }
  printf '%s\n' "$sha" > "$marker"
  printf '%s\n' "$actual_tree" > "$tree_marker"
  return 0
}

swift_toolchain_usr() {
  local swift_bin usr
  swift_bin="$(xcrun --find swift 2>/dev/null || true)"
  if [ -z "$swift_bin" ]; then
    swift_bin="$(command -v swift 2>/dev/null || true)"
  fi
  [ -n "$swift_bin" ] || return 1
  usr="$(dirname "$(dirname "$swift_bin")")"
  [ -d "$usr/lib" ] || return 1
  printf '%s\n' "$usr"
}

locate_swift_compat_span() {
  local usr span
  usr="$(swift_toolchain_usr)" || return 1
  span="$(find "$usr/lib" -maxdepth 3 -type f -path '*/swift-*/macosx/libswiftCompatibilitySpan.dylib' 2>/dev/null | LC_ALL=C sort -r | head -n 1)"
  if [ -z "$span" ] || [ ! -f "$span" ]; then
    echo "libswiftCompatibilitySpan.dylib not found under $usr/lib" >&2
    return 1
  fi
  printf '%s\n' "$span"
  return 0
}

cmlx_framework_binary() { # <framework-dir>
  local fw="$1"
  if [ -f "$fw/Versions/A/Cmlx" ]; then
    printf '%s\n' "$fw/Versions/A/Cmlx"
    return 0
  fi
  if [ -f "$fw/Cmlx" ]; then
    printf '%s\n' "$fw/Cmlx"
    return 0
  fi
  return 1
}

cmlx_framework_metallib() { # <framework-dir>
  local fw="$1"
  if [ -s "$fw/Versions/A/Resources/default.metallib" ]; then
    printf '%s\n' "$fw/Versions/A/Resources/default.metallib"
    return 0
  fi
  if [ -s "$fw/Resources/default.metallib" ]; then
    printf '%s\n' "$fw/Resources/default.metallib"
    return 0
  fi
  return 1
}

thin_cmlx_framework() { # <built-framework> <staged-framework>
  local src="$1" dst="$2" src_real bin archs tmp p norm
  [ -d "$src" ] || { echo "missing built Cmlx.framework: $src" >&2; return 1; }
  src_real="$(cd "$src" && pwd -P)" || return 1
  rm -rf "$dst"
  mkdir -p "$(dirname "$dst")" || return 1
  cp -R "$src_real" "$dst" || { echo "failed to copy Cmlx.framework" >&2; return 1; }
  bin="$(cmlx_framework_binary "$dst")" || { echo "Cmlx.framework has no binary" >&2; return 1; }
  archs="$(lipo -archs "$bin" 2>&1)" || { echo "lipo -archs failed for Cmlx: $archs" >&2; return 1; }
  case " $archs " in
    *" x86_64 "*)
      tmp="$bin.arm64.$$"
      rm -f "$tmp"
      if ! lipo "$bin" -thin arm64 -output "$tmp"; then
        echo "failed to thin Cmlx.framework to arm64" >&2
        rm -f "$tmp"
        return 1
      fi
      chmod 0755 "$tmp" || { rm -f "$tmp"; return 1; }
      mv -f "$tmp" "$bin" || { rm -f "$tmp"; return 1; }
      ;;
  esac
  archs="$(lipo -archs "$bin" 2>&1)" || { echo "lipo -archs failed for Cmlx: $archs" >&2; return 1; }
  norm="$(printf '%s' "$archs" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')"
  if [ "$norm" != "arm64" ]; then
    echo "Cmlx.framework is not arm64-only after thinning: ${norm:-<empty>}" >&2
    return 1
  fi
  for p in Headers Modules PrivateHeaders _CodeSignature; do
    rm -rf "${dst:?}/$p" "${dst:?}/Versions/A/$p"
  done
  if [ ! -f "$dst/Info.plist" ] && [ ! -f "$dst/Versions/A/Resources/Info.plist" ]; then
    echo "Cmlx.framework is missing Info.plist" >&2
    return 1
  fi
  if ! cmlx_framework_metallib "$dst" >/dev/null; then
    echo "Cmlx.framework is missing Resources/default.metallib" >&2
    return 1
  fi
  return 0
}

thin_span_dylib() { # <toolchain-dylib> <staged-dylib>
  local src="$1" dst="$2" tmp archs norm
  if [ ! -f "$src" ] || [ -L "$src" ]; then
    echo "missing $SPAN_DYLIB_NAME in the active Swift toolchain: $src" >&2
    return 1
  fi
  archs="$(lipo -archs "$src" 2>&1)" || { echo "lipo -archs failed for $SPAN_DYLIB_NAME: $archs" >&2; return 1; }
  norm="$(normalize_arch_list "$archs")"
  case " $norm " in
    *" arm64 "*) ;;
    *)
      echo "$SPAN_DYLIB_NAME has no arm64 slice: ${norm:-<empty>}" >&2
      return 1
      ;;
  esac
  mkdir -p "$(dirname "$dst")" || return 1
  tmp="$dst.arm64.$$"
  rm -f "$tmp"
  if [ "$norm" = "arm64" ]; then
    cp "$src" "$tmp" || { rm -f "$tmp"; return 1; }
  else
    if ! lipo "$src" -thin arm64 -output "$tmp"; then
      echo "failed to thin $SPAN_DYLIB_NAME to arm64" >&2
      rm -f "$tmp"
      return 1
    fi
  fi
  chmod 0755 "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$dst" || { rm -f "$tmp"; return 1; }
  if ! check_arch_arm64_only "$dst"; then
    echo "$SPAN_DYLIB_NAME is not arm64-only after thinning" >&2
    return 1
  fi
  return 0
}

binary_rpaths() { # <binary>
  otool -l "$1" 2>/dev/null | awk '/LC_RPATH/{f=1;next} f&&/ path /{print $2;f=0}'
}

normalize_helper_rpaths() { # <binary> <desired-rpath>
  local bin="$1" desired="$2" rpaths p
  rpaths="$(binary_rpaths "$bin")"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if ! install_name_tool -delete_rpath "$p" "$bin"; then
      echo "failed to delete rpath $p from $bin" >&2
      return 1
    fi
  done < <(printf '%s\n' "$rpaths" | awk 'NF && !seen[$0]++')
  if ! install_name_tool -add_rpath "$desired" "$bin"; then
    echo "failed to add rpath $desired to $bin" >&2
    return 1
  fi
  return 0
}

strip_absolute_rpaths() { # <binary>
  local bin="$1" rpaths p
  rpaths="$(binary_rpaths "$bin")"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    case "$p" in
      /*)
        if ! install_name_tool -delete_rpath "$p" "$bin"; then
          echo "failed to delete absolute rpath $p from $bin" >&2
          return 1
        fi
        ;;
    esac
  done < <(printf '%s\n' "$rpaths" | awk 'NF && !seen[$0]++')
  return 0
}

sign_ad_hoc() { # <path> [identifier]
  local path="$1" identifier="${2:-}"
  if [ -n "$identifier" ]; then
    if ! codesign --force --sign - --identifier "$identifier" "$path"; then
      echo "ad-hoc signing failed: $path" >&2
      return 1
    fi
  else
    if ! codesign --force --sign - "$path"; then
      echo "ad-hoc signing failed: $path" >&2
      return 1
    fi
  fi
  if ! codesign --verify --strict "$path" >/dev/null 2>&1; then
    echo "ad-hoc signature verification failed: $path" >&2
    return 1
  fi
  return 0
}

binary_minos_pairs() { # <binary>; prints "<arch> <minos>" per macOS slice ("default" for single-arch)
  vtool -show-build "$1" 2>/dev/null | awk '
    /\(architecture [^)]+\):/ {
      line = $0
      sub(/.*\(architecture /, "", line)
      sub(/\):.*/, "", line)
      arch = line
      next
    }
    /platform[[:space:]]+MACOS/ && /minos[[:space:]]+/ {
      line = $0
      sub(/.*minos[[:space:]]+/, "", line)
      sub(/[;[:space:]].*/, "", line)
      if (line != "") {
        print (arch == "" ? "default" : arch), line
        arch = ""
      }
      in_macos = 0
      next
    }
    $1 == "platform" {
      in_macos = ($2 == "MACOS")
      next
    }
    $1 == "minos" && in_macos {
      print (arch == "" ? "default" : arch), $2
      in_macos = 0
    }
  '
}

binary_arch_minos() { # <binary> <arch>
  local bin="$1" arch="$2" pairs value
  pairs="$(binary_minos_pairs "$bin")"
  value="$(printf '%s\n' "$pairs" | awk -v a="$arch" '$1 == a { print $2; exit }')"
  if [ -z "$value" ]; then
    value="$(printf '%s\n' "$pairs" | awk '$1 == "default" { print $2; exit }')"
  fi
  [ -n "$value" ] || return 1
  printf '%s\n' "$value"
  return 0
}

version_le() { # <version> <max-version>
  awk -v a="$1" -v b="$2" 'BEGIN {
    if (a == "" || b == "") exit 1
    n = split(a, x, ".")
    m = split(b, y, ".")
    for (i = 1; i <= 3; i++) {
      xv = (i <= n) ? x[i] + 0 : 0
      yv = (i <= m) ? y[i] + 0 : 0
      if (xv < yv) exit 0
      if (xv > yv) exit 1
    }
    exit 0
  }'
}

normalize_arch_list() {
  printf '%s' "$1" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'
}

check_arch_arm64_only() { # <binary>
  local bin="$1" raw norm
  if ! raw="$(lipo -archs "$bin" 2>&1)"; then
    printf 'lipo -archs failed: %s\n' "$raw"
    return 1
  fi
  norm="$(normalize_arch_list "$raw")"
  case " $norm " in
    *" x86_64 "*)
      printf 'x86_64 slice present (must be arm64-only): %s\n' "${norm:-<empty>}"
      return 1
      ;;
  esac
  if [ "$norm" != "arm64" ]; then
    printf 'expected only arm64 slice (lipo -archs: %s)\n' "${norm:-<empty>}"
    return 1
  fi
  return 0
}

check_has_arm64_slice() { # <binary>
  local bin="$1" raw norm
  if ! raw="$(lipo -archs "$bin" 2>&1)"; then
    printf 'lipo -archs failed: %s\n' "$raw"
    return 1
  fi
  norm="$(normalize_arch_list "$raw")"
  case " $norm " in
    *" arm64 "*) return 0 ;;
  esac
  printf 'arm64 slice missing (lipo -archs: %s)\n' "${norm:-<empty>}"
  return 1
}

binary_deps() { # <binary>
  otool -L "$1" 2>/dev/null | awk '
    /^[[:space:]]+/ {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      sub(/ \(compatibility version .*$/, "", line)
      sub(/ \(current version .*$/, "", line)
      if (line != "") print line
    }
  '
}

check_deps_contract() { # <binary> <main|system-only> [allowed-self-install-name]
  local bin="$1" mode="$2" allowed_self="${3:-}" deps dep bad="" count=0 seen_cmlx=0 seen_span=0 missing=""
  deps="$(binary_deps "$bin")"
  if [ -z "$deps" ]; then
    printf 'otool -L listed no dependencies\n'
    return 1
  fi
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    count=$((count + 1))
    case "$dep" in
      /usr/lib/*|/System/Library/Frameworks/*|/System/Library/PrivateFrameworks/*) continue ;;
    esac
    if [ -n "$allowed_self" ] && [ "$dep" = "$allowed_self" ]; then
      continue
    fi
    if [ "$mode" = "main" ]; then
      case "$dep" in
        @rpath/Cmlx.framework/Versions/A/Cmlx|@executable_path/pcm2text-libs/Cmlx.framework/Versions/A/Cmlx)
          seen_cmlx=1
          continue
          ;;
        @rpath/libswiftCompatibilitySpan.dylib|@executable_path/pcm2text-libs/libswiftCompatibilitySpan.dylib)
          seen_span=1
          continue
          ;;
      esac
    fi
    bad="$bad $dep"
  done <<< "$deps"
  if [ "$count" -eq 0 ]; then
    printf 'otool -L listed no dependencies\n'
    return 1
  fi
  if [ -n "$bad" ]; then
    printf 'non-system dependencies not allowed:%s\n' "$bad"
    return 1
  fi
  if [ "$mode" = "main" ]; then
    [ "$seen_cmlx" -eq 1 ] || missing="$missing Cmlx.framework/Versions/A/Cmlx"
    [ "$seen_span" -eq 1 ] || missing="$missing libswiftCompatibilitySpan.dylib"
    if [ -n "$missing" ]; then
      printf 'missing required dependency:%s\n' "$missing"
      return 1
    fi
  fi
  return 0
}

check_rpaths_contract() { # <binary> <main|sidecar>
  local bin="$1" mode="$2" rpaths p bad="" count=0
  rpaths="$(binary_rpaths "$bin")"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    count=$((count + 1))
    if [ "$mode" = "main" ]; then
      if [ "$p" != "$HELPER_RPATH" ]; then
        bad="$bad $p"
      fi
    else
      case "$p" in
        /*) bad="$bad $p" ;;
      esac
    fi
  done <<< "$rpaths"
  if [ "$mode" = "main" ]; then
    if [ "$count" -eq 0 ]; then
      printf 'missing rpath %s\n' "$HELPER_RPATH"
      return 1
    fi
    if [ -n "$bad" ]; then
      printf 'unexpected rpath(s):%s\n' "$bad"
      return 1
    fi
    if [ "$count" -ne 1 ]; then
      printf 'duplicate rpath %s\n' "$HELPER_RPATH"
      return 1
    fi
  elif [ -n "$bad" ]; then
    printf 'build-machine rpath(s):%s\n' "$bad"
    return 1
  fi
  return 0
}

check_install_name() { # <binary> <expected>
  local id
  id="$(otool -D "$1" 2>/dev/null | sed -n '2p')"
  if [ "$id" != "$2" ]; then
    printf 'install name %s != %s\n' "${id:-<empty>}" "$2"
    return 1
  fi
  return 0
}

check_symbols_xkcp() { # <binary>
  local bin="$1" all hits
  if ! all="$(nm -a "$bin" 2>&1)"; then
    printf 'nm failed: %s\n' "$(printf '%s' "$all" | head -n 1)"
    return 1
  fi
  if [ -z "$all" ] || grep -q 'no symbols' <<< "$all"; then
    printf 'nm reported no symbols\n'
    return 1
  fi
  hits="$(printf '%s\n' "$all" | grep -Ei "$HELPER_XKCP_SYMBOL_PATTERN" | head -n 3 || true)"
  if [ -n "$hits" ]; then
    printf 'forbidden XKCP/Keccak/Kangaroo/FIPS202 symbol(s): %s\n' "$(printf '%s' "$hits" | tr '\n' ' ')"
    return 1
  fi
  return 0
}

check_no_build_paths() { # <binary>
  local bin="$1" all hits
  if ! all="$(nm -a "$bin" 2>&1)"; then
    printf 'nm failed: %s\n' "$(printf '%s' "$all" | head -n 1)"
    return 1
  fi
  hits="$(printf '%s\n' "$all" | awk -v home="${HOME:-}" -v pwd="${PWD:-}" '
    (home != "" && index($0, home "/") > 0) ||
    (pwd != "" && index($0, pwd "/") > 0) ||
    $0 ~ / (SO|OSO) \// { print }
  ' | head -n 3)"
  if [ -n "$hits" ]; then
    printf 'build-host absolute path(s) in symbols: %s\n' "$(printf '%s' "$hits" | tr '\n' ' ')"
    return 1
  fi
  return 0
}

check_strings_markers() { # <binary>
  local bin="$1" all marker
  all="$(strings -a "$bin" 2>/dev/null || true)"
  for marker in "${HELPER_REQUIRED_MARKERS[@]}"; do
    if ! printf '%s' "$all" | grep -F -- "$marker" >/dev/null; then
      printf "missing marker '%s'\n" "$marker"
      return 1
    fi
  done
  for marker in "${HELPER_FORBIDDEN_MARKERS[@]}"; do
    if printf '%s' "$all" | grep -F -- "$marker" >/dev/null; then
      printf "contains forbidden marker '%s'\n" "$marker"
      return 1
    fi
  done
  return 0
}

check_framework_layout() { # <framework-dir>
  local fw="$1" p problems=""
  [ -d "$fw" ] || { printf 'framework directory missing\n'; return 1; }
  if [ ! -f "$fw/Info.plist" ] && [ ! -f "$fw/Versions/A/Resources/Info.plist" ]; then
    problems="$problems missing:Info.plist"
  fi
  if ! cmlx_framework_metallib "$fw" >/dev/null; then
    problems="$problems missing:Resources/default.metallib"
  fi
  for p in Headers Modules PrivateHeaders; do
    if [ -e "$fw/$p" ] || [ -e "$fw/Versions/A/$p" ]; then
      problems="$problems present:$p"
    fi
  done
  if [ -n "$problems" ]; then
    printf 'framework layout problems:%s\n' "$problems"
    return 1
  fi
  return 0
}

verify_helper_binary() { # <binary>
  local bin="$1" minos sig
  [ -f "$bin" ] || { echo "helper missing: $bin" >&2; return 1; }
  [ -x "$bin" ] || { echo "helper is not executable: $bin" >&2; return 1; }
  check_arch_arm64_only "$bin" || return 1
  if ! minos="$(binary_arch_minos "$bin" arm64)"; then
    echo "helper minos missing for arm64" >&2
    return 1
  fi
  if [ "$minos" != "$HELPER_MIN_MACOS" ]; then
    echo "helper minos is $minos, expected $HELPER_MIN_MACOS" >&2
    return 1
  fi
  check_rpaths_contract "$bin" main || return 1
  check_deps_contract "$bin" main || return 1
  check_symbols_xkcp "$bin" || return 1
  check_no_build_paths "$bin" || return 1
  check_strings_markers "$bin" || return 1
  if ! codesign --verify --strict "$bin" >/dev/null 2>&1; then
    echo "helper signature verification failed" >&2
    return 1
  fi
  sig="$(codesign -dv --verbose=2 "$bin" 2>&1 || true)"
  if ! grep -qF 'Signature=adhoc' <<< "$sig"; then
    echo "helper is not ad-hoc signed" >&2
    return 1
  fi
  return 0
}

verify_cmlx_framework() { # <framework-dir>
  local fw="$1" bin minos problem sig
  [ -d "$fw" ] || { echo "Cmlx.framework missing: $fw" >&2; return 1; }
  if ! problem="$(check_framework_layout "$fw")"; then
    echo "Cmlx.framework $problem" >&2
    return 1
  fi
  bin="$(cmlx_framework_binary "$fw")" || { echo "Cmlx.framework has no binary" >&2; return 1; }
  check_arch_arm64_only "$bin" || return 1
  if ! minos="$(binary_arch_minos "$bin" arm64)"; then
    echo "Cmlx.framework minos missing for arm64" >&2
    return 1
  fi
  if [ "$minos" != "$HELPER_MIN_MACOS" ]; then
    echo "Cmlx.framework minos is $minos, expected $HELPER_MIN_MACOS" >&2
    return 1
  fi
  check_install_name "$bin" "$CMLX_INSTALL_NAME" || return 1
  check_deps_contract "$bin" system-only "$CMLX_INSTALL_NAME" || return 1
  check_rpaths_contract "$bin" sidecar || return 1
  check_symbols_xkcp "$bin" || return 1
  if ! codesign --verify --strict "$fw" >/dev/null 2>&1; then
    echo "Cmlx.framework signature verification failed" >&2
    return 1
  fi
  sig="$(codesign -dv --verbose=2 "$fw" 2>&1 || true)"
  if ! grep -qF 'Signature=adhoc' <<< "$sig"; then
    echo "Cmlx.framework is not ad-hoc signed" >&2
    return 1
  fi
  return 0
}

verify_span_dylib() { # <dylib>
  local dylib="$1" minos sig
  if [ ! -f "$dylib" ] || [ -L "$dylib" ]; then
    echo "libswiftCompatibilitySpan.dylib missing: $dylib" >&2
    return 1
  fi
  check_arch_arm64_only "$dylib" || return 1
  if ! minos="$(binary_arch_minos "$dylib" arm64)"; then
    echo "libswiftCompatibilitySpan.dylib minos missing for arm64" >&2
    return 1
  fi
  if ! version_le "$minos" "$HELPER_MIN_MACOS"; then
    echo "libswiftCompatibilitySpan.dylib minos $minos exceeds $HELPER_MIN_MACOS" >&2
    return 1
  fi
  check_deps_contract "$dylib" system-only "@rpath/libswiftCompatibilitySpan.dylib" || return 1
  check_rpaths_contract "$dylib" sidecar || return 1
  check_symbols_xkcp "$dylib" || return 1
  if ! codesign --verify --strict "$dylib" >/dev/null 2>&1; then
    echo "libswiftCompatibilitySpan.dylib signature verification failed" >&2
    return 1
  fi
  sig="$(codesign -dv --verbose=2 "$dylib" 2>&1 || true)"
  if ! grep -qF 'Signature=adhoc' <<< "$sig"; then
    echo "libswiftCompatibilitySpan.dylib is not ad-hoc signed" >&2
    return 1
  fi
  return 0
}

verify_outputs() { # <output-dir>
  local dir="$1" entry base libs
  if [ -e "$dir/backend-mode" ] || [ -L "$dir/backend-mode" ]; then
    echo "legacy backend-mode marker present in $dir" >&2
    return 1
  fi
  verify_helper_binary "$dir/pcm2text" || return 1
  libs="$dir/$HELPER_SIDECAR_DIR"
  if [ ! -d "$libs" ]; then
    echo "missing helper sidecar directory: $libs" >&2
    return 1
  fi
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    base="$(basename "$entry")"
    case "$base" in
      "$CMLX_FRAMEWORK_NAME"|"$SPAN_DYLIB_NAME") ;;
      *)
        echo "unexpected helper sidecar entry: $base" >&2
        return 1
        ;;
    esac
  done < <(find "$libs" -mindepth 1 -maxdepth 1 -print 2>/dev/null)
  verify_cmlx_framework "$libs/$CMLX_FRAMEWORK_NAME" || return 1
  verify_span_dylib "$libs/$SPAN_DYLIB_NAME" || return 1
  return 0
}

install_staged_outputs() { # <stage-dir> <out-dir>
  local stage="$1" out="$2" tmp
  mkdir -p "$out" || return 1
  tmp="$out/.pcm2text.tmp.$$"
  rm -f "$tmp"
  cp "$stage/pcm2text" "$tmp" || { rm -f "$tmp"; return 1; }
  chmod 0755 "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$out/pcm2text" || { rm -f "$tmp"; return 1; }
  tmp="$out/.pcm2text-libs.tmp.$$"
  rm -rf "$tmp"
  cp -R "$stage/$HELPER_SIDECAR_DIR" "$tmp" || { rm -rf "$tmp"; return 1; }
  rm -rf "${out:?}/$HELPER_SIDECAR_DIR"
  mv "$tmp" "$out/$HELPER_SIDECAR_DIR" || { rm -rf "$tmp"; return 1; }
  rm -f "$out/backend-mode"
  return 0
}

main() {
  local out_dir="" verify_dir="" mode="build"
  local root engine work patches_dir mlx_patch audio_patch bin_dir bin_src fw_src span fw_bin
  local mlx_dir drifted pkg
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --out)
        [ "$#" -ge 2 ] || { echo "missing value for --out" >&2; exit 2; }
        out_dir="$2"
        shift
        ;;
      --out=*)
        out_dir="${1#--out=}"
        ;;
      --verify-only)
        [ "$#" -ge 2 ] || { echo "missing value for --verify-only" >&2; exit 2; }
        verify_dir="$2"
        mode="verify"
        shift
        ;;
      --verify-only=*)
        verify_dir="${1#--verify-only=}"
        mode="verify"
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

  if [ "$mode" = "verify" ]; then
    [ -n "$verify_dir" ] || { echo "missing --verify-only directory" >&2; exit 2; }
    if verify_outputs "$verify_dir"; then
      echo "ok: helper outputs verified: $verify_dir"
      exit 0
    fi
    echo "FAIL: helper outputs failed verification: $verify_dir" >&2
    exit 1
  fi

  root="$(cd "$(dirname "$0")/.." && pwd)"
  engine="$root/engine"
  work="$engine/.build"
  if [ -z "$out_dir" ]; then
    out_dir="$root/dist/r4"
  fi
  patches_dir="$engine/patches"
  mlx_patch="$patches_dir/$MLX_SWIFT_PATCH_NAME"
  audio_patch="$patches_dir/$MLX_AUDIO_PATCH_NAME"

  for tool in swift git curl shasum unzip lipo vtool otool nm codesign install_name_tool strings strip xcrun; do
    command -v "$tool" >/dev/null 2>&1 || fail "required tool not found: $tool"
  done
  [ -f "$engine/Package.swift" ] || fail "missing $engine/Package.swift"
  [ -f "$engine/Package.resolved" ] || fail "missing $engine/Package.resolved"
  [ -f "$mlx_patch" ] || fail "missing patch file: $mlx_patch"
  [ -f "$audio_patch" ] || fail "missing patch file: $audio_patch"

  step "Checking Swift toolchain (>= 6.3)"
  if ! swift_version_ok; then
    fail "Swift 6.3+ is required to build pcm2text (got: $(swift --version 2>&1 | head -n 1))"
  fi

  step "Preparing pinned SwiftPM checkouts in ${work#"$root"/}"
  ensure_pinned_checkout "$work/mlx-swift" "$MLX_SWIFT_URL" "$MLX_SWIFT_TAG" \
    "$MLX_SWIFT_COMMIT" "$mlx_patch" "$MLX_SWIFT_PATCH_MARKER" \
    || fail "could not prepare pinned mlx-swift $MLX_SWIFT_TAG ($MLX_SWIFT_COMMIT)"
  mlx_dir="$CHECKOUT_USED_DIR"
  drifted="$CHECKOUT_DRIFTED"
  grep -qF "$CMLX_SHA256" "$mlx_dir/Package.swift" \
    || fail "patched mlx-swift manifest does not record the pinned Cmlx checksum"
  grep -qF 'Target.binaryTarget(' "$mlx_dir/Package.swift" \
    || fail "patched mlx-swift manifest does not define Cmlx as a binaryTarget"
  if grep -qF "$MLX_SWIFT_REMOTE_CMLX_URL" "$mlx_dir/Package.swift"; then
    fail "patched mlx-swift manifest still references the remote Cmlx archive"
  fi
  ensure_pinned_checkout "$work/mlx-audio-swift" "$MLX_AUDIO_URL" "$MLX_AUDIO_TAG" \
    "$MLX_AUDIO_COMMIT" "$audio_patch" "$MLX_AUDIO_PATCH_MARKER" \
    || fail "could not prepare pinned mlx-audio-swift $MLX_AUDIO_TAG ($MLX_AUDIO_COMMIT)"
  if [ "$CHECKOUT_DRIFTED" = "1" ]; then
    drifted=1
  fi

  step "Fetching and verifying official prebuilt $CMLX_ZIP_NAME ($CMLX_VERSION)"
  prepare_cmlx_xcframework "$work" "$CMLX_URL" "$CMLX_SHA256" \
    || fail "could not fetch, verify or extract $CMLX_ZIP_NAME"

  pkg="$engine"
  if [ "$drifted" = "1" ]; then
    pkg="$(prepare_clean_package_mirror "$work" "$engine" \
      mlx-swift "$MLX_SWIFT_COMMIT" "$mlx_patch" \
      mlx-audio-swift "$MLX_AUDIO_COMMIT" "$audio_patch")" \
      || fail "could not prepare clean package mirror in ${work#"$root"/}/clean/pkg"
  fi

  step "Building pcm2text (release, resolved lockfile)"
  swift build -c release --package-path "$pkg" --scratch-path "$work/spm" \
    --force-resolved-versions || fail "swift build failed"
  bin_dir="$(swift build -c release --package-path "$pkg" --scratch-path "$work/spm" --show-bin-path)" \
    || fail "swift build --show-bin-path failed"
  [ -n "$bin_dir" ] || fail "swift build --show-bin-path returned an empty path"
  bin_src="$bin_dir/pcm2text"
  fw_src="$bin_dir/$CMLX_FRAMEWORK_NAME"
  [ -f "$bin_src" ] || fail "swift build did not produce $bin_src"
  [ -d "$fw_src" ] || fail "swift build did not produce $fw_src"

  step "Assembling helper and runtime sidecars"
  STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pcm2text-build-helper.XXXXXX")" || fail "mktemp failed"
  trap cleanup_stage EXIT
  mkdir -p "$STAGE_DIR/$HELPER_SIDECAR_DIR" || fail "cannot create staging sidecar directory"
  cp "$bin_src" "$STAGE_DIR/pcm2text" || fail "cannot copy built helper"
  chmod 0755 "$STAGE_DIR/pcm2text" || fail "cannot chmod staged helper"
  thin_cmlx_framework "$fw_src" "$STAGE_DIR/$HELPER_SIDECAR_DIR/$CMLX_FRAMEWORK_NAME" \
    || fail "failed to assemble $CMLX_FRAMEWORK_NAME"
  span="$(locate_swift_compat_span)" \
    || fail "could not locate $SPAN_DYLIB_NAME in the active Swift toolchain"
  thin_span_dylib "$span" "$STAGE_DIR/$HELPER_SIDECAR_DIR/$SPAN_DYLIB_NAME" \
    || fail "failed to thin $SPAN_DYLIB_NAME to arm64"
  fw_bin="$(cmlx_framework_binary "$STAGE_DIR/$HELPER_SIDECAR_DIR/$CMLX_FRAMEWORK_NAME")" \
    || fail "staged $CMLX_FRAMEWORK_NAME has no binary"
  strip_absolute_rpaths "$fw_bin" || fail "failed to clean $CMLX_FRAMEWORK_NAME rpaths"
  strip_absolute_rpaths "$STAGE_DIR/$HELPER_SIDECAR_DIR/$SPAN_DYLIB_NAME" \
    || fail "failed to clean $SPAN_DYLIB_NAME rpaths"
  normalize_helper_rpaths "$STAGE_DIR/pcm2text" "$HELPER_RPATH" \
    || fail "failed to normalize helper rpaths"
  strip -x "$STAGE_DIR/pcm2text" || fail "failed to strip helper debug symbols"
  sign_ad_hoc "$STAGE_DIR/pcm2text" "$HELPER_IDENTIFIER" || fail "failed to sign helper"
  sign_ad_hoc "$STAGE_DIR/$HELPER_SIDECAR_DIR/$CMLX_FRAMEWORK_NAME" \
    || fail "failed to sign $CMLX_FRAMEWORK_NAME"
  sign_ad_hoc "$STAGE_DIR/$HELPER_SIDECAR_DIR/$SPAN_DYLIB_NAME" \
    || fail "failed to sign $SPAN_DYLIB_NAME"

  step "Verifying assembled outputs"
  verify_outputs "$STAGE_DIR" || fail "assembled helper outputs failed verification"

  step "Installing outputs into $out_dir"
  install_staged_outputs "$STAGE_DIR" "$out_dir" \
    || fail "failed to install helper outputs into $out_dir"
  verify_outputs "$out_dir" || fail "installed helper outputs failed verification"
  if [ -f "$root/packaging/ci/check-helper-arch.sh" ]; then
    bash "$root/packaging/ci/check-helper-arch.sh" "$out_dir/pcm2text" \
      || fail "packaging/ci/check-helper-arch.sh rejected the built helper"
  fi

  echo
  echo "Done (nothing was installed system-wide):"
  ls -lh "$out_dir/pcm2text"
  ls -ld "$out_dir/$HELPER_SIDECAR_DIR/$CMLX_FRAMEWORK_NAME"
  ls -lh "$out_dir/$HELPER_SIDECAR_DIR/$SPAN_DYLIB_NAME"
}

if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  main "$@"
fi
