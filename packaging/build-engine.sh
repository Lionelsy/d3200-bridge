#!/bin/bash
# Builds the universal pcm2text local transcription helper (C++17).
#
# Output (build products only, never committed; dist/ and build-packaging/ are
# ignored):
#   dist/r4/pcm2text                    universal arm64 + x86_64 executable
#   dist/r4/pcm2text-libs/*.dylib       sidecars for the precompiled dlopen mode
#   dist/r4/backend-mode                explicit marker: prebuilt-dlopen | static
#
# Two build paths are supported:
#   --from-source (--cmake)  build transcribe.cpp v0.6.0 from the pinned tag
#                            and commit with CMake, statically link pcm2text
#   --precompiled            use the pinned v0.6.0 precompiled universal
#                            libraries; pcm2text loads libtranscribe.dylib
#                            through dlopen so its otool -L stays system-only
#   --auto (default)         --from-source when a usable cmake is found,
#                            otherwise --precompiled
#
# Pinned inputs are verified by SHA-256 before use (or by git commit for the
# source checkout). Build inputs are fingerprinted; an unchanged cache is
# reused only after every artifact invariant is re-verified. This script never
# installs anything, never calls sudo, and never downloads model weights.
set -euo pipefail
umask 022

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
OUT="$DIST/r4"
CACHE="${PCM2TEXT_CACHE_DIR:-$ROOT/build-packaging/engine-cache}"
ENGINE_DIR="$ROOT/engine"
VERIFY_TOOL="$ENGINE_DIR/tools/verify_artifact.py"

TRANSCRIBE_VERSION_TAG="v0.6.0"
TRANSCRIBE_COMMIT="fcdf11ce393741db1bf7a84c9d3b6d74c6684866"
SOURCE_GIT_URL="https://github.com/handy-computer/transcribe.cpp.git"

HEADER_URL="https://raw.githubusercontent.com/handy-computer/transcribe.cpp/v0.6.0/include/transcribe.h"
HEADER_SHA256="0805c6208f32446bb9fea011861062c6557ca035c9d939146dd42b0c0a5b7312"
ABIHASH_URL="https://raw.githubusercontent.com/handy-computer/transcribe.cpp/v0.6.0/include/transcribe.abihash"
ABIHASH_CONTENT="bbf5386cbd965136"
ABIHASH_SHA256="c39be0b65b0e2fb2d09fa824aa884f7c1999ea0d04b2e9836c62ea56f385b468"

ARM64_TGZ_NAME="transcribe-native-0.6.0-macos-arm64-metal.tar.gz"
ARM64_TGZ_URL="https://github.com/handy-computer/transcribe.cpp/releases/download/v0.6.0/$ARM64_TGZ_NAME"
ARM64_TGZ_SHA256="fd0449374270bf29e38669dbb503d9ab646b0ee6f04a6fff208f2e76c41bde2a"
ARM64_TGZ_BYTES=2823711

X86_TGZ_NAME="transcribe-native-0.6.0-macos-x86_64-cpu.tar.gz"
X86_TGZ_URL="https://github.com/handy-computer/transcribe.cpp/releases/download/v0.6.0/$X86_TGZ_NAME"
X86_TGZ_SHA256="0b5382a82b973c6d2bed58a6fb309af0eb863fc3296a220d5f548dc2c7c3967f"
X86_TGZ_BYTES=1913238

CURL=/usr/bin/curl
SHASUM=/usr/bin/shasum
TAR=/usr/bin/tar
LIPO=/usr/bin/lipo
CODESIGN=/usr/bin/codesign
XC_RUN=/usr/bin/xcrun

fail() { echo "ERROR: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

usage() {
  cat <<'EOF'
Usage: packaging/build-engine.sh [--auto | --from-source | --precompiled] [--rebuild]

  --auto         use --from-source when cmake >= 3.19 is available, else
                 --precompiled (default)
  --from-source  build transcribe.cpp v0.6.0 from the pinned tag/commit with
                 CMake and statically link pcm2text (needs cmake + git)
  --cmake        alias for --from-source
  --precompiled  use the pinned v0.6.0 precompiled universal libraries with
                 the dlopen backend (also writes dist/r4/pcm2text-libs/)
  --rebuild      ignore cached outputs and build again
  -h, --help     show this help and exit
EOF
}

MODE=auto
REBUILD=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --from-source|--cmake)
      MODE=source
      ;;
    --precompiled|--prebuilt)
      MODE=precompiled
      ;;
    --auto)
      MODE=auto
      ;;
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

for tool in "$CURL" "$SHASUM" "$TAR" "$LIPO" "$CODESIGN"; do
  [ -x "$tool" ] || fail "required tool not found: $tool"
done

CXX="${CXX:-}"
if [ -z "$CXX" ]; then
  if [ -x /usr/bin/clang++ ]; then
    CXX=/usr/bin/clang++
  elif command -v clang++ >/dev/null 2>&1; then
    CXX="$(command -v clang++)"
  else
    fail "clang++ not found"
  fi
fi
[ -x "$CXX" ] || fail "CXX is not executable: $CXX"

PYTHON="${PYTHON:-}"
if [ -z "$PYTHON" ]; then
  PYTHON="$(command -v python3 2>/dev/null || true)"
  if [ -z "$PYTHON" ] && [ -x /usr/bin/python3 ]; then
    PYTHON=/usr/bin/python3
  fi
fi
[ -n "$PYTHON" ] || fail "python3 not found (required for manifest/artifact verification)"
[ -f "$VERIFY_TOOL" ] || fail "missing verification helper: $VERIFY_TOOL"

CMAKE_BIN=""
if command -v cmake >/dev/null 2>&1; then
  CMAKE_BIN="$(command -v cmake)"
fi

cmake_usable() {
  local line rest major minor
  [ -n "$CMAKE_BIN" ] || return 1
  line="$("$CMAKE_BIN" --version 2>/dev/null | head -n 1 || true)"
  case "$line" in
    cmake\ version\ *) rest="${line#cmake version }" ;;
    *) return 1 ;;
  esac
  major="${rest%%.*}"
  minor="${rest#*.}"
  minor="${minor%%.*}"
  case "${major}${minor}" in
    ''|*[!0-9]*) return 1 ;;
  esac
  if [ "$major" -gt 3 ]; then
    return 0
  fi
  if [ "$major" -eq 3 ] && [ "$minor" -ge 19 ]; then
    return 0
  fi
  return 1
}

CXX_VERSION="$("$CXX" --version 2>/dev/null | head -n 1 || true)"
SDK_VERSION=""
if [ -x "$XC_RUN" ]; then
  SDK_VERSION="$("$XC_RUN" --sdk macosx --show-sdk-version 2>/dev/null || true)"
fi
if [ -z "$SDK_VERSION" ]; then
  SDK_VERSION="unknown"
fi

case "$MODE" in
  auto)
    if cmake_usable; then
      MODE=source
      echo "auto: using source build with $("$CMAKE_BIN" --version | head -n 1)"
    else
      MODE=precompiled
      echo "auto: cmake >= 3.19 not available; using pinned precompiled libraries (dlopen backend)"
    fi
    ;;
  source)
    cmake_usable || fail "--from-source/--cmake requires cmake >= 3.19 on PATH"
    ;;
  precompiled)
    ;;
esac

if [ "$MODE" = "source" ]; then
  command -v git >/dev/null 2>&1 || fail "--from-source requires git on PATH"
  [ -x "$XC_RUN" ] || fail "--from-source requires xcrun (Xcode command line tools)"
fi

CACHE_OUT="$CACHE/out"
CACHE_BIN="$CACHE_OUT/pcm2text"
CACHE_LIBS="$CACHE_OUT/pcm2text-libs"
CACHE_MODE_FILE="$CACHE_OUT/backend-mode"

backend_mode_marker() {
  if [ "$MODE" = "precompiled" ]; then
    printf 'prebuilt-dlopen\n'
  else
    printf 'static\n'
  fi
}
CACHE_FINGERPRINT="$CACHE/engine-inputs.sha256"

mkdir -p "$CACHE" "$OUT"

list_engine_inputs() {
  {
    find "$ENGINE_DIR/src" -type f 2>/dev/null || true
    printf '%s\n' \
      "$ENGINE_DIR/CMakeLists.txt" \
      "$ENGINE_DIR/tools/verify_artifact.py" \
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
    hash_line="$("$SHASUM" -a 256 "$file" | awk '{print $1}')"
    manifest="${manifest}${hash_line}  ${rel}"$'\n'
  done < <(list_engine_inputs)
  manifest="${manifest}schema=2"$'\n'
  manifest="${manifest}mode=${MODE}"$'\n'
  manifest="${manifest}transcribe_version=${TRANSCRIBE_VERSION_TAG}"$'\n'
  manifest="${manifest}transcribe_commit=${TRANSCRIBE_COMMIT}"$'\n'
  manifest="${manifest}header_sha256=${HEADER_SHA256}"$'\n'
  manifest="${manifest}abihash=${ABIHASH_CONTENT}"$'\n'
  manifest="${manifest}arm64_tgz_sha256=${ARM64_TGZ_SHA256}"$'\n'
  manifest="${manifest}arm64_tgz_bytes=${ARM64_TGZ_BYTES}"$'\n'
  manifest="${manifest}x86_tgz_sha256=${X86_TGZ_SHA256}"$'\n'
  manifest="${manifest}x86_tgz_bytes=${X86_TGZ_BYTES}"$'\n'
  manifest="${manifest}cxx=${CXX} ${CXX_VERSION}"$'\n'
  manifest="${manifest}sdk=${SDK_VERSION}"$'\n'
  if [ "$MODE" = "source" ]; then
    manifest="${manifest}cmake=$("$CMAKE_BIN" --version 2>/dev/null | head -n 1)"$'\n'
  fi
  printf '%s' "$manifest" | "$SHASUM" -a 256 | awk '{print $1}'
}

source_lib_hash() {
  local manifest=""
  manifest="schema=1"$'\n'
  manifest="${manifest}commit=${TRANSCRIBE_COMMIT}"$'\n'
  manifest="${manifest}header_sha256=${HEADER_SHA256}"$'\n'
  manifest="${manifest}abihash=${ABIHASH_CONTENT}"$'\n'
  manifest="${manifest}arm64_flags=TRANSCRIBE_METAL=ON;GGML_METAL=ON;GGML_METAL_EMBED_LIBRARY=ON;GGML_NATIVE=OFF"$'\n'
  manifest="${manifest}x86_64_flags=TRANSCRIBE_METAL=OFF;GGML_METAL=OFF;TRANSCRIBE_X86_CONSERVATIVE=ON"$'\n'
  manifest="${manifest}cmake=$("$CMAKE_BIN" --version 2>/dev/null | head -n 1)"$'\n'
  manifest="${manifest}cxx=${CXX_VERSION}"$'\n'
  manifest="${manifest}sdk=${SDK_VERSION}"$'\n'
  manifest="${manifest}script_sha256=$("$SHASUM" -a 256 "$ROOT/packaging/build-engine.sh" | awk '{print $1}')"$'\n'
  printf '%s' "$manifest" | "$SHASUM" -a 256 | awk '{print $1}'
}

verify_binary() {
  "$PYTHON" -I "$VERIFY_TOOL" binary "$1"
}

verify_sidecars() {
  "$PYTHON" -I "$VERIFY_TOOL" sidecars "$1"
}

engine_cache_valid() {
  local stored actual stored_mode
  [ "$REBUILD" -eq 0 ] || return 1
  [ -f "$CACHE_FINGERPRINT" ] || return 1
  stored="$(tr -d '[:space:]' < "$CACHE_FINGERPRINT" 2>/dev/null || true)"
  actual="$(engine_inputs_hash 2>/dev/null || true)"
  [ -n "$stored" ] || return 1
  [ "$stored" = "$actual" ] || return 1
  [ -f "$CACHE_MODE_FILE" ] || return 1
  stored_mode="$(tr -d '[:space:]' < "$CACHE_MODE_FILE" 2>/dev/null || true)"
  [ "$stored_mode" = "$(backend_mode_marker)" ] || return 1
  [ -f "$CACHE_BIN" ] || return 1
  verify_binary "$CACHE_BIN" >/dev/null 2>&1 || return 1
  if [ "$MODE" = "precompiled" ]; then
    verify_sidecars "$CACHE_LIBS" >/dev/null 2>&1 || return 1
  fi
  return 0
}

install_outputs() {
  local tmp
  mkdir -p "$OUT"
  tmp="$OUT/.pcm2text.tmp.$$"
  cp "$CACHE_BIN" "$tmp"
  chmod 0755 "$tmp"
  mv -f "$tmp" "$OUT/pcm2text"
  if [ "$MODE" = "precompiled" ]; then
    tmp="$OUT/.pcm2text-libs.tmp.$$"
    rm -rf "$tmp"
    cp -R "$CACHE_LIBS" "$tmp"
    rm -rf "$OUT/pcm2text-libs"
    mv "$tmp" "$OUT/pcm2text-libs"
  else
    rm -rf "$OUT/pcm2text-libs"
  fi
  tmp="$OUT/.backend-mode.tmp.$$"
  backend_mode_marker > "$tmp"
  mv -f "$tmp" "$OUT/backend-mode"
}

fetch_pinned() { # <url> <dest> <sha256> [expected_bytes]
  local url="$1" dest="$2" expected_sha="$3" expected_bytes="${4:-}"
  local tmp actual_sha actual_bytes
  if [ -f "$dest" ]; then
    actual_sha="$("$SHASUM" -a 256 "$dest" | awk '{print $1}')"
    if [ "$actual_sha" = "$expected_sha" ]; then
      if [ -z "$expected_bytes" ]; then
        return 0
      fi
      actual_bytes="$(wc -c < "$dest" | tr -d '[:space:]')"
      if [ "$actual_bytes" = "$expected_bytes" ]; then
        return 0
      fi
    fi
    rm -f "$dest"
  fi
  mkdir -p "$(dirname "$dest")"
  tmp="$dest.part.$$"
  rm -f "$tmp"
  if ! "$CURL" --noproxy '*' --proto '=https' -fsSL --retry 2 --connect-timeout 20 --max-time 900 -o "$tmp" "$url"; then
    rm -f "$tmp"
    echo "download failed: $url" >&2
    return 1
  fi
  actual_sha="$("$SHASUM" -a 256 "$tmp" | awk '{print $1}')"
  if [ "$actual_sha" != "$expected_sha" ]; then
    rm -f "$tmp"
    echo "sha256 mismatch for $url: got $actual_sha expected $expected_sha" >&2
    return 1
  fi
  if [ -n "$expected_bytes" ]; then
    actual_bytes="$(wc -c < "$tmp" | tr -d '[:space:]')"
    if [ "$actual_bytes" != "$expected_bytes" ]; then
      rm -f "$tmp"
      echo "size mismatch for $url: got $actual_bytes expected $expected_bytes" >&2
      return 1
    fi
  fi
  mv -f "$tmp" "$dest"
  return 0
}

ensure_precompiled_downloads() {
  local downloads content
  downloads="$CACHE/downloads"
  mkdir -p "$downloads"
  fetch_pinned "$ARM64_TGZ_URL" "$downloads/$ARM64_TGZ_NAME" "$ARM64_TGZ_SHA256" "$ARM64_TGZ_BYTES" || return 1
  fetch_pinned "$X86_TGZ_URL" "$downloads/$X86_TGZ_NAME" "$X86_TGZ_SHA256" "$X86_TGZ_BYTES" || return 1
  fetch_pinned "$HEADER_URL" "$downloads/transcribe.h" "$HEADER_SHA256" "" || return 1
  fetch_pinned "$ABIHASH_URL" "$downloads/transcribe.abihash" "$ABIHASH_SHA256" "" || return 1
  content="$(tr -d '[:space:]' < "$downloads/transcribe.abihash")"
  [ "$content" = "$ABIHASH_CONTENT" ] || {
    echo "abihash content mismatch: $content" >&2
    return 1
  }
  return 0
}

build_precompiled() {
  local downloads extract arm_dir x86_dir universal_dir work header_dir
  local file log
  local sources
  step "Fetching pinned transcribe.cpp v0.6.0 precompiled packages and header"
  ensure_precompiled_downloads || fail "could not fetch or verify the pinned transcribe.cpp assets"
  downloads="$CACHE/downloads"
  extract="$CACHE/precompiled/extract"
  universal_dir="$CACHE/precompiled/universal-libs"
  work="$CACHE/work/precompiled"
  header_dir="$CACHE/header"
  rm -rf "$extract" "$work" "$universal_dir" "$header_dir"
  mkdir -p "$extract/arm64" "$extract/x86_64" "$work" "$universal_dir" "$header_dir"
  "$TAR" -xzf "$downloads/$ARM64_TGZ_NAME" -C "$extract/arm64" || fail "failed to extract $ARM64_TGZ_NAME"
  "$TAR" -xzf "$downloads/$X86_TGZ_NAME" -C "$extract/x86_64" || fail "failed to extract $X86_TGZ_NAME"
  arm_dir="$extract/arm64/transcribe-native-macos-arm64-metal"
  x86_dir="$extract/x86_64/transcribe-native-macos-x86_64-cpu"
  [ -d "$arm_dir" ] || fail "unexpected arm64 package layout under $extract/arm64"
  [ -d "$x86_dir" ] || fail "unexpected x86_64 package layout under $extract/x86_64"

  step "Validating package contracts, lane architectures, minos and dependencies"
  "$PYTHON" -I "$VERIFY_TOOL" precompiled-contract \
    "$arm_dir/contract.json" "$x86_dir/contract.json" || fail "contract validation failed"
  "$PYTHON" -I "$VERIFY_TOOL" precompiled-lane "$arm_dir" arm64 || fail "arm64 lane validation failed"
  "$PYTHON" -I "$VERIFY_TOOL" precompiled-lane "$x86_dir" x86_64 || fail "x86_64 lane validation failed"

  step "Building universal sidecar dylibs (arm64 + x86_64)"
  for file in libggml-base.dylib libggml-cpu.dylib libggml.dylib libtranscribe.dylib; do
    "$LIPO" -create "$arm_dir/$file" "$x86_dir/$file" -output "$universal_dir/$file" \
      || fail "lipo failed for $file"
  done
  cp "$arm_dir/libggml-metal.dylib" "$universal_dir/libggml-metal.dylib" \
    || fail "missing arm64-only libggml-metal.dylib"
  for file in "$universal_dir"/*.dylib; do
    "$CODESIGN" --force -s - "$file" >/dev/null 2>&1 || fail "ad-hoc signing failed for $file"
  done
  "$PYTHON" -I "$VERIFY_TOOL" sidecars "$universal_dir" || fail "universal sidecar verification failed"

  step "Compiling pcm2text universal binary (arm64 + x86_64, dlopen backend)"
  cp "$downloads/transcribe.h" "$header_dir/transcribe.h"
  sources=(
    "$ENGINE_DIR/src/args.cpp"
    "$ENGINE_DIR/src/log.cpp"
    "$ENGINE_DIR/src/wav.cpp"
    "$ENGINE_DIR/src/vad.cpp"
    "$ENGINE_DIR/src/multipart.cpp"
    "$ENGINE_DIR/src/http.cpp"
    "$ENGINE_DIR/src/server.cpp"
    "$ENGINE_DIR/src/backend_transcribe.cpp"
    "$ENGINE_DIR/src/main.cpp"
  )
  log="$work/compile-arm64.log"
  if ! "$CXX" -std=c++17 -O2 -Wall -Wextra -Wpedantic \
      -target arm64-apple-macos12.0 \
      -DPCM2TEXT_BACKEND_TRANSCRIBE=1 -DPCM2TEXT_TRANSCRIBE_DLOPEN=1 \
      -I "$header_dir" -I "$ENGINE_DIR/src" \
      "${sources[@]}" -o "$work/pcm2text-arm64" >"$log" 2>&1; then
    cat "$log" >&2
    fail "arm64 compile failed"
  fi
  if [ -s "$log" ]; then
    cat "$log" >&2
    fail "arm64 compile produced warnings"
  fi
  log="$work/compile-x86_64.log"
  if ! "$CXX" -std=c++17 -O2 -Wall -Wextra -Wpedantic \
      -target x86_64-apple-macos12.0 \
      -DPCM2TEXT_BACKEND_TRANSCRIBE=1 -DPCM2TEXT_TRANSCRIBE_DLOPEN=1 \
      -I "$header_dir" -I "$ENGINE_DIR/src" \
      "${sources[@]}" -o "$work/pcm2text-x86_64" >"$log" 2>&1; then
    cat "$log" >&2
    fail "x86_64 compile failed"
  fi
  if [ -s "$log" ]; then
    cat "$log" >&2
    fail "x86_64 compile produced warnings"
  fi

  "$LIPO" -create "$work/pcm2text-arm64" "$work/pcm2text-x86_64" -output "$work/pcm2text" \
    || fail "lipo failed for pcm2text"
  "$CODESIGN" --force -s - "$work/pcm2text" >/dev/null 2>&1 || fail "ad-hoc signing failed for pcm2text"
  step "Verifying universal binary (arch, minos <= 12.0, system-only otool -L, signature, markers)"
  "$PYTHON" -I "$VERIFY_TOOL" binary "$work/pcm2text" || fail "binary verification failed"
  "$work/pcm2text" --help >/dev/null || fail "built universal binary failed --help smoke test"

  rm -rf "$CACHE_OUT"
  mkdir -p "$CACHE_OUT"
  cp "$work/pcm2text" "$CACHE_BIN"
  cp -R "$universal_dir" "$CACHE_LIBS"
  printf 'prebuilt-dlopen\n' > "$CACHE_MODE_FILE"
}

build_transcribe_lib() { # <arch> <src-dir> <sdk-path>
  local arch="$1" src_dir="$2" sdk_path="$3"
  local build_dir install_dir
  local configure_flags
  build_dir="$CACHE/source/build-$arch"
  install_dir="$CACHE/source/install-$arch"
  rm -rf "$build_dir" "$install_dir"
  configure_flags=(
    -S "$src_dir"
    -B "$build_dir"
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_OSX_ARCHITECTURES="$arch"
    -DCMAKE_OSX_DEPLOYMENT_TARGET=12.0
    -DCMAKE_OSX_SYSROOT="$sdk_path"
    -DTRANSCRIBE_BUILD_SHARED=OFF
    -DTRANSCRIBE_BUILD_TESTS=OFF
    -DTRANSCRIBE_BUILD_EXAMPLES=OFF
    -DTRANSCRIBE_BUILD_TOOLS=OFF
    -DTRANSCRIBE_INSTALL=ON
    -DTRANSCRIBE_USE_OPENMP=OFF
    -DGGML_OPENMP=OFF
  )
  if [ "$arch" = "arm64" ]; then
    configure_flags+=(
      -DTRANSCRIBE_METAL=ON
      -DGGML_METAL=ON
      -DGGML_METAL_EMBED_LIBRARY=ON
      -DGGML_NATIVE=OFF
    )
  else
    configure_flags+=(
      -DTRANSCRIBE_METAL=OFF
      -DGGML_METAL=OFF
      -DTRANSCRIBE_X86_CONSERVATIVE=ON
    )
  fi
  echo "    configuring transcribe.cpp for $arch"
  if command -v ninja >/dev/null 2>&1; then
    "$CMAKE_BIN" -G Ninja "${configure_flags[@]}" || return 1
  else
    "$CMAKE_BIN" "${configure_flags[@]}" || return 1
  fi
  echo "    building transcribe target for $arch"
  "$CMAKE_BIN" --build "$build_dir" --target transcribe --config Release --parallel || return 1
  echo "    installing transcribe.cpp for $arch"
  "$CMAKE_BIN" --install "$build_dir" --prefix "$install_dir" || return 1
  return 0
}

build_from_source() {
  local git_bin src_dir lib_fp_file stored_lib_fp actual_lib_fp
  local header_sha abihash_content head sdk_path
  local work arch install_dir link_json link_args_output arg log
  local link_args sources
  git_bin="$(command -v git 2>/dev/null || true)"
  [ -n "$git_bin" ] || fail "git not found"
  src_dir="$CACHE/source/transcribe-src"
  lib_fp_file="$CACHE/source/lib-inputs.sha256"
  work="$CACHE/work/source"

  step "Fetching transcribe.cpp $TRANSCRIBE_VERSION_TAG source (pinned commit $TRANSCRIBE_COMMIT)"
  if [ -d "$src_dir/.git" ] && [ "$("$git_bin" -C "$src_dir" rev-parse HEAD 2>/dev/null || true)" = "$TRANSCRIBE_COMMIT" ]; then
    echo "    reusing cached source checkout"
  else
    rm -rf "$src_dir"
    mkdir -p "$(dirname "$src_dir")"
    "$git_bin" init -q "$src_dir" || fail "git init failed"
    "$git_bin" -C "$src_dir" remote add origin "$SOURCE_GIT_URL" || fail "git remote add failed"
    if ! env -u http_proxy -u https_proxy -u all_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY \
        "$git_bin" -C "$src_dir" fetch --depth 1 origin "refs/tags/$TRANSCRIBE_VERSION_TAG" >/dev/null 2>&1; then
      fail "git fetch failed for $SOURCE_GIT_URL tag $TRANSCRIBE_VERSION_TAG"
    fi
    "$git_bin" -C "$src_dir" checkout -q --detach FETCH_HEAD || fail "git checkout failed"
    head="$("$git_bin" -C "$src_dir" rev-parse HEAD)"
    [ "$head" = "$TRANSCRIBE_COMMIT" ] || fail "source commit $head != pinned $TRANSCRIBE_COMMIT"
  fi
  header_sha="$("$SHASUM" -a 256 "$src_dir/include/transcribe.h" | awk '{print $1}')"
  [ "$header_sha" = "$HEADER_SHA256" ] || fail "source include/transcribe.h sha256 mismatch: $header_sha"
  abihash_content="$(tr -d '[:space:]' < "$src_dir/include/transcribe.abihash")"
  [ "$abihash_content" = "$ABIHASH_CONTENT" ] || fail "source include/transcribe.abihash mismatch: $abihash_content"

  actual_lib_fp="$(source_lib_hash)"
  if [ "$REBUILD" -eq 1 ]; then
    rm -f "$lib_fp_file"
  fi
  if [ "$REBUILD" -eq 0 ] && [ -f "$lib_fp_file" ]; then
    stored_lib_fp="$(tr -d '[:space:]' < "$lib_fp_file" 2>/dev/null || true)"
    if [ "$stored_lib_fp" = "$actual_lib_fp" ] \
       && "$PYTHON" -I "$VERIFY_TOOL" source-manifest "$CACHE/source/install-arm64/lib/transcribe-link.json" arm64 >/dev/null 2>&1 \
       && "$PYTHON" -I "$VERIFY_TOOL" source-manifest "$CACHE/source/install-x86_64/lib/transcribe-link.json" x86_64 >/dev/null 2>&1; then
      echo "    reusing cached static transcribe libraries"
    else
      echo "    cached static libraries invalid; rebuilding"
      rm -f "$lib_fp_file"
    fi
  fi
  if [ ! -f "$lib_fp_file" ]; then
    step "Building static transcribe.cpp libraries with CMake (arm64 metal, x86_64 cpu conservative)"
    sdk_path="$("$XC_RUN" --sdk macosx --show-sdk-path 2>/dev/null || true)"
    [ -n "$sdk_path" ] || fail "xcrun could not locate the macOS SDK"
    build_transcribe_lib arm64 "$src_dir" "$sdk_path" || fail "arm64 transcribe.cpp build failed"
    build_transcribe_lib x86_64 "$src_dir" "$sdk_path" || fail "x86_64 transcribe.cpp build failed"
    "$PYTHON" -I "$VERIFY_TOOL" source-manifest "$CACHE/source/install-arm64/lib/transcribe-link.json" arm64 \
      || fail "arm64 transcribe-link.json verification failed"
    "$PYTHON" -I "$VERIFY_TOOL" source-manifest "$CACHE/source/install-x86_64/lib/transcribe-link.json" x86_64 \
      || fail "x86_64 transcribe-link.json verification failed"
    printf '%s\n' "$actual_lib_fp" > "$lib_fp_file"
  fi

  step "Compiling pcm2text universal binary (arm64 + x86_64, static backend)"
  rm -rf "$work"
  mkdir -p "$work"
  sources=(
    "$ENGINE_DIR/src/args.cpp"
    "$ENGINE_DIR/src/log.cpp"
    "$ENGINE_DIR/src/wav.cpp"
    "$ENGINE_DIR/src/vad.cpp"
    "$ENGINE_DIR/src/multipart.cpp"
    "$ENGINE_DIR/src/http.cpp"
    "$ENGINE_DIR/src/server.cpp"
    "$ENGINE_DIR/src/backend_transcribe.cpp"
    "$ENGINE_DIR/src/main.cpp"
  )
  for arch in arm64 x86_64; do
    install_dir="$CACHE/source/install-$arch"
    link_json="$install_dir/lib/transcribe-link.json"
    link_args_output="$("$PYTHON" -I "$VERIFY_TOOL" source-link-args "$link_json" "$arch")" \
      || fail "could not read link arguments from $link_json"
    link_args=()
    while IFS= read -r arg; do
      [ -n "$arg" ] || continue
      link_args+=("$arg")
    done <<EOF
$link_args_output
EOF
    log="$work/compile-$arch.log"
    if ! "$CXX" -std=c++17 -O2 -Wall -Wextra -Wpedantic \
        -target "$arch-apple-macos12.0" \
        -DPCM2TEXT_BACKEND_TRANSCRIBE=1 \
        -I "$install_dir/include" -I "$ENGINE_DIR/src" \
        "${sources[@]}" \
        -L "$install_dir/lib" "${link_args[@]}" \
        -o "$work/pcm2text-$arch" >"$log" 2>&1; then
      cat "$log" >&2
      fail "$arch source compile/link failed"
    fi
    if [ -s "$log" ]; then
      cat "$log" >&2
      fail "$arch source compile produced warnings"
    fi
  done
  "$LIPO" -create "$work/pcm2text-arm64" "$work/pcm2text-x86_64" -output "$work/pcm2text" \
    || fail "lipo failed for pcm2text"
  "$CODESIGN" --force -s - "$work/pcm2text" >/dev/null 2>&1 || fail "ad-hoc signing failed for pcm2text"
  step "Verifying universal binary (arch, minos <= 12.0, system-only otool -L, signature, markers)"
  "$PYTHON" -I "$VERIFY_TOOL" binary "$work/pcm2text" || fail "binary verification failed"
  "$work/pcm2text" --help >/dev/null || fail "built universal binary failed --help smoke test"

  rm -rf "$CACHE_OUT"
  mkdir -p "$CACHE_OUT"
  cp "$work/pcm2text" "$CACHE_BIN"
  printf 'static\n' > "$CACHE_MODE_FILE"
}

step "pcm2text engine build (mode=$MODE, cache=${CACHE#"$ROOT"/})"
if engine_cache_valid; then
  step "Reusing cached universal binary (inputs unchanged; sha256=$(cat "$CACHE_FINGERPRINT"))"
  install_outputs
else
  if [ "$MODE" = "precompiled" ]; then
    build_precompiled
  else
    build_from_source
  fi
  verify_binary "$CACHE_BIN" || fail "cached binary verification failed"
  if [ "$MODE" = "precompiled" ]; then
    verify_sidecars "$CACHE_LIBS" || fail "cached sidecar verification failed"
  fi
  install_outputs
  NEW_FINGERPRINT="$(engine_inputs_hash)" || fail "cannot compute engine inputs hash"
  [ -n "$NEW_FINGERPRINT" ] || fail "engine inputs hash is empty"
  FP_TMP="$CACHE/.engine-inputs.sha256.$$"
  printf '%s\n' "$NEW_FINGERPRINT" > "$FP_TMP"
  mv -f "$FP_TMP" "$CACHE_FINGERPRINT"
fi

step "Verifying installed artifacts"
verify_binary "$OUT/pcm2text" || fail "installed binary verification failed"
if [ "$MODE" = "precompiled" ]; then
  verify_sidecars "$OUT/pcm2text-libs" || fail "installed sidecar verification failed"
fi
[ -f "$OUT/backend-mode" ] || fail "installed backend-mode marker is missing"
[ "$(tr -d '[:space:]' < "$OUT/backend-mode")" = "$(backend_mode_marker)" ] || fail "installed backend-mode marker mismatch"

echo
echo "Done (nothing was installed system-wide):"
ls -lh "$OUT/pcm2text"
if [ "$MODE" = "precompiled" ]; then
  ls -lh "$OUT/pcm2text-libs"
fi
echo "mode: $MODE"
echo "backend-mode: $(backend_mode_marker)"
echo "cache fingerprint: $(cat "$CACHE_FINGERPRINT")"
