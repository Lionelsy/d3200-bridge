#!/bin/bash
# Offline tests for the pcm2text transcription-helper packaging contract.
#
# Exercises the real functions lifted from packaging/build-installer.sh and
# packaging/verify-r4.sh against freshly compiled Mach-O fixtures in a mktemp
# directory (universal / single-slice, minos 12.0 / 13.0, ad-hoc signed /
# unsigned, system-only / non-system otool -L, full / missing / stub markers,
# sidecar dylibs). The repository is only read; nothing is installed, no
# binary in dist/ is modified and no network is used.
#
# Covered:
#   * build-installer.sh: embed_pcm2text_helper (copy, byte compare,
#     ad-hoc signing, sidecar embedding/removal, failure cases),
#     require_pcm2text_helper (markers, stub rejection, signature),
#     require_pcm2text_sidecars
#   * verify-r4.sh: check_pcm2text_binary, check_pcm2text_sidecars,
#     check_pcm2text_in_app (arch, signature, minos, otool -L, markers,
#     stub markers, payload severity)
#   * static wiring between both scripts and engine/tools/verify_artifact.py
#
# Final line: ENGINE HELPER TESTS: ALL PASS | FAILURES PRESENT

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BUILD_INSTALLER="$ROOT/packaging/build-installer.sh"
VERIFY_R4="$ROOT/packaging/verify-r4.sh"
VERIFY_ARTIFACT="$ROOT/engine/tools/verify_artifact.py"
for f in "$BUILD_INSTALLER" "$VERIFY_R4" "$VERIFY_ARTIFACT"; do
  [ -f "$f" ] || { echo "missing required file: $f" >&2; exit 2; }
done
for tool in clang lipo codesign strings otool vtool shasum; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing required command: $tool" >&2; exit 2; }
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/engine-helper-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

extract_func() { # <script> <name>
  awk -v fn="$2" '
    $0 ~ "^" fn "\\(\\) \\{" { flag=1 }
    flag { print }
    flag && /^\}$/ { exit }
  ' "$1"
}

extract_array() { # <script> <array-name>; handles one-line and multi-line arrays
  awk -v name="$2" '
    $0 ~ "^" name "=\\(" { flag = 1 }
    flag {
      print
      if ($0 ~ /\)[[:space:]]*$/) { exit }
    }
  ' "$1"
}

# ---- lift the real functions and constants -----------------------------------
BI_FUNCS="$WORK/bi-funcs.sh"
: > "$BI_FUNCS"
for fn in pcm2text_backend_mode load_strings_once ensure_adhoc_signed embed_pcm2text_helper \
          require_pcm2text_helper require_pcm2text_sidecars; do
  body="$(extract_func "$BUILD_INSTALLER" "$fn")"
  [ -n "$body" ] || { echo "cannot extract $fn from build-installer.sh" >&2; exit 2; }
  printf '%s\n\n' "$body" >> "$BI_FUNCS"
done
extract_array "$BUILD_INSTALLER" PCM2TEXT_SIDECARS >> "$BI_FUNCS"
printf '\n' >> "$BI_FUNCS"

R4_FUNCS="$WORK/r4-funcs.sh"
: > "$R4_FUNCS"
awk '
  /^PCM2TEXT_(MARKERS|FORBIDDEN_MARKERS)=\(/ {
    print
    if ($0 ~ /\)[[:space:]]*$/) { print ""; next }
    flag = 1
    next
  }
  flag {
    print
    if ($0 ~ /^\)[[:space:]]*$/) { flag = 0; print "" }
    next
  }
  /^PCM2TEXT_SIDECAR_(DUALS|METAL|ALL)=/ { print; print "" }
' "$VERIFY_R4" >> "$R4_FUNCS"
for fn in pcm2text_dist_backend_mode pcm2text_minos_pairs pcm2text_minos_le_12 pcm2text_check_minos \
          pcm2text_otool_deps pcm2text_check_otool pcm2text_check_strings \
          pcm2text_report_failure check_pcm2text_binary check_pcm2text_sidecars \
          check_pcm2text_in_app; do
  body="$(extract_func "$VERIFY_R4" "$fn")"
  [ -n "$body" ] || { echo "cannot extract $fn from verify-r4.sh" >&2; exit 2; }
  printf '%s\n\n' "$body" >> "$R4_FUNCS"
done

# shellcheck disable=SC1090
. "$R4_FUNCS"
[ "${#PCM2TEXT_MARKERS[@]}" -gt 0 ] || { echo "PCM2TEXT_MARKERS not extracted" >&2; exit 2; }
[ "${#PCM2TEXT_SIDECAR_ALL[@]}" -eq 5 ] || { echo "PCM2TEXT_SIDECAR_ALL not extracted" >&2; exit 2; }

# The build-installer sidecar list is also needed by the test assertions, not
# only by the lifted functions.
BI_SIDECAR_LIST="$WORK/bi-sidecars.sh"
extract_array "$BUILD_INSTALLER" PCM2TEXT_SIDECARS > "$BI_SIDECAR_LIST"
# shellcheck disable=SC1090
. "$BI_SIDECAR_LIST"
[ "${#PCM2TEXT_SIDECARS[@]}" -eq 5 ] || { echo "PCM2TEXT_SIDECARS not extracted" >&2; exit 2; }

# ---- fixture builders --------------------------------------------------------
MARKERS_SRC="$WORK/markers.c"
write_stub_source() { # <out.c> <marker>...
  local out="$1"; shift
  local m esc
  {
    echo '#include <stdio.h>'
    echo 'int main(void) {'
    for m in "$@"; do
      esc="$(printf '%s' "$m" | sed 's/\\/\\\\/g; s/"/\\"/g')"
      printf '  puts("%s");\n' "$esc"
    done
    echo '  return 0;'
    echo '}'
  } > "$out"
}

build_universal_stub() { # <out> <minos> <source>
  local out="$1" minos="$2" src="$3"
  clang -target "arm64-apple-macos$minos" -x c -o "$out.arm64" "$src" >/dev/null 2>&1 || return 1
  clang -target "x86_64-apple-macos$minos" -x c -o "$out.x86_64" "$src" >/dev/null 2>&1 || return 1
  lipo -create "$out.arm64" "$out.x86_64" -output "$out" >/dev/null 2>&1 || return 1
  rm -f "$out.arm64" "$out.x86_64"
  codesign --force -s - "$out" >/dev/null 2>&1 || return 1
}

build_arm64_stub() { # <out> <minos> <source>
  local out="$1" minos="$2" src="$3"
  clang -target "arm64-apple-macos$minos" -x c -o "$out" "$src" >/dev/null 2>&1 || return 1
  codesign --force -s - "$out" >/dev/null 2>&1 || return 1
}

build_sidecar() { # <out> <dual|arm64> <minos>
  local out="$1" mode="$2" minos="$3" base src
  base="$(basename "$out")"
  src="$WORK/dylib.c"
  [ -f "$src" ] || printf 'int pcm2text_fixture_symbol(void) { return 0; }\n' > "$src"
  if [ "$mode" = "dual" ]; then
    clang -dynamiclib -target "arm64-apple-macos$minos" -install_name "@rpath/$base" \
      -o "$out.arm64" "$src" >/dev/null 2>&1 || return 1
    clang -dynamiclib -target "x86_64-apple-macos$minos" -install_name "@rpath/$base" \
      -o "$out.x86_64" "$src" >/dev/null 2>&1 || return 1
    lipo -create "$out.arm64" "$out.x86_64" -output "$out" >/dev/null 2>&1 || return 1
    rm -f "$out.arm64" "$out.x86_64"
  else
    clang -dynamiclib -target "arm64-apple-macos$minos" -install_name "@rpath/$base" \
      -o "$out" "$src" >/dev/null 2>&1 || return 1
  fi
  codesign --force -s - "$out" >/dev/null 2>&1 || return 1
}

echo "==> building fixture binaries"
write_stub_source "$MARKERS_SRC" "${PCM2TEXT_MARKERS[@]}"
GOOD_STUB="$WORK/pcm2text-good"
if ! build_universal_stub "$GOOD_STUB" 12.0 "$MARKERS_SRC"; then
  echo "cannot build the universal fixture stub" >&2
  exit 2
fi
codesign --verify --strict "$GOOD_STUB" >/dev/null 2>&1 || { echo "fixture stub signature broken" >&2; exit 2; }

MISSING_MARKER_SRC="$WORK/missing-marker.c"
write_stub_source "$MISSING_MARKER_SRC" "${PCM2TEXT_MARKERS[@]:1}"
MISSING_MARKER_STUB="$WORK/pcm2text-missing-marker"
build_universal_stub "$MISSING_MARKER_STUB" 12.0 "$MISSING_MARKER_SRC" || { echo "fixture compile failed" >&2; exit 2; }

STUB_MARKER_SRC="$WORK/stub-marker.c"
write_stub_source "$STUB_MARKER_SRC" "${PCM2TEXT_MARKERS[@]}" 'PCM2TEXT_STUB_LOAD_FAIL=1'
STUB_MARKER_BIN="$WORK/pcm2text-stub-marker"
build_universal_stub "$STUB_MARKER_BIN" 12.0 "$STUB_MARKER_SRC" || { echo "fixture compile failed" >&2; exit 2; }

SINGLE_ARCH="$WORK/pcm2text-arm64-only"
build_arm64_stub "$SINGLE_ARCH" 12.0 "$MARKERS_SRC" || { echo "fixture compile failed" >&2; exit 2; }

MINOS13="$WORK/pcm2text-minos13"
build_universal_stub "$MINOS13" 13.0 "$MARKERS_SRC" || { echo "fixture compile failed" >&2; exit 2; }

UNSIGNED="$WORK/pcm2text-unsigned"
cp "$GOOD_STUB" "$UNSIGNED"
codesign --remove-signature "$UNSIGNED" >/dev/null 2>&1 || { echo "cannot strip fixture signature" >&2; exit 2; }

# A stub linked against a non-system dylib (otool -L must reject it).
printf 'int fake_dep(void) { return 0; }\n' > "$WORK/dep.c"
printf 'extern int fake_dep(void);\nint main(void) { return fake_dep(); }\n' > "$WORK/dep_stub.c"
clang -dynamiclib -target arm64-apple-macos12.0 -install_name @rpath/libfake.dylib \
  -o "$WORK/libfake.arm64.dylib" "$WORK/dep.c" >/dev/null 2>&1 || { echo "fixture dylib failed" >&2; exit 2; }
clang -dynamiclib -target x86_64-apple-macos12.0 -install_name @rpath/libfake.dylib \
  -o "$WORK/libfake.x86_64.dylib" "$WORK/dep.c" >/dev/null 2>&1 || { echo "fixture dylib failed" >&2; exit 2; }
lipo -create "$WORK/libfake.arm64.dylib" "$WORK/libfake.x86_64.dylib" \
  -output "$WORK/libfake.dylib" >/dev/null 2>&1 || { echo "fixture lipo failed" >&2; exit 2; }
clang -target arm64-apple-macos12.0 -L"$WORK" -lfake -o "$WORK/depstub.arm64" "$WORK/dep_stub.c" >/dev/null 2>&1 || { echo "fixture link failed" >&2; exit 2; }
clang -target x86_64-apple-macos12.0 -L"$WORK" -lfake -o "$WORK/depstub.x86_64" "$WORK/dep_stub.c" >/dev/null 2>&1 || { echo "fixture link failed" >&2; exit 2; }
FOREIGN_DEP="$WORK/pcm2text-foreign-dep"
lipo -create "$WORK/depstub.arm64" "$WORK/depstub.x86_64" -output "$FOREIGN_DEP" >/dev/null 2>&1 || { echo "fixture lipo failed" >&2; exit 2; }
codesign --force -s - "$FOREIGN_DEP" >/dev/null 2>&1 || { echo "fixture sign failed" >&2; exit 2; }

GOOD_LIBS="$WORK/good-libs"
mkdir -p "$GOOD_LIBS"
for lib in libtranscribe.dylib libggml.dylib libggml-base.dylib libggml-cpu.dylib; do
  build_sidecar "$GOOD_LIBS/$lib" dual 12.0 || { echo "sidecar fixture $lib failed" >&2; exit 2; }
done
build_sidecar "$GOOD_LIBS/libggml-metal.dylib" arm64 12.0 || { echo "sidecar fixture metal failed" >&2; exit 2; }

# ---- verify-r4 checks: run_r4 ------------------------------------------------
R4_OUT="$WORK/r4.out"
R4_RC=0
R4_TEST_OUT="$WORK/empty-out"
mkdir -p "$R4_TEST_OUT"
printf 'static\n' > "$R4_TEST_OUT/backend-mode"
run_r4() { # <function> [args...]
  : > "$R4_OUT"
  (
    set -uo pipefail
    # shellcheck disable=SC1090
    . "$R4_FUNCS"
    # shellcheck disable=SC2034
    OUT="${R4_TEST_OUT:-$WORK/empty-out}"
    ok()   { printf 'ok    %s\n' "$*" >> "$R4_OUT"; }
    bad()  { printf 'BAD   %s\n' "$*" >> "$R4_OUT"; }
    gate() { printf 'gate%s %s | %s\n' "$1" "$2" "${3:-}" >> "$R4_OUT"; }
    "$@"
  ) > "$WORK/r4-sub.out" 2>&1
  R4_RC=$?
}

expect_r4_pass() { # <desc>
  CASES=$((CASES + 1))
  if [ "$R4_RC" -eq 0 ] && grep -q '^ok    ' "$R4_OUT" && ! grep -qE '^(BAD|gate)' "$R4_OUT"; then
    ok "$1"
  else
    bad "$1 (rc=$R4_RC)"
    sed 's/^/      /' "$R4_OUT"
    sed 's/^/      /' "$WORK/r4-sub.out"
  fi
}

expect_r4_fail() { # <desc> <needle> [kind: BAD|gate2]
  CASES=$((CASES + 1))
  local desc="$1" needle="$2" kind="${3:-BAD}" pattern
  if [ "$kind" = "gate2" ]; then pattern='^gate2 '; else pattern='^BAD   '; fi
  if [ "$R4_RC" -eq 0 ] && grep -qE "$pattern" "$R4_OUT" && grep -qF -- "$needle" "$R4_OUT"; then
    ok "$desc"
  else
    bad "$desc (rc=$R4_RC, need '$needle')"
    sed 's/^/      /' "$R4_OUT"
    sed 's/^/      /' "$WORK/r4-sub.out"
  fi
}

echo "==> verify-r4 check_pcm2text_binary"
run_r4 check_pcm2text_binary "$GOOD_STUB" "fixture helper" dist
expect_r4_pass "universal ad-hoc signed minos-12 system-only helper passes"

run_r4 check_pcm2text_binary "$SINGLE_ARCH" "fixture helper" dist
expect_r4_fail "single-arch helper is rejected" "has no x86_64 slice"

run_r4 check_pcm2text_binary "$MINOS13" "fixture helper" dist
expect_r4_fail "minos 13.0 helper is rejected" "minos exceeds 12.0"

run_r4 check_pcm2text_binary "$MISSING_MARKER_STUB" "fixture helper" dist
expect_r4_fail "helper missing X-D3200-Token is rejected" "missing marker 'X-D3200-Token'"

run_r4 check_pcm2text_binary "$STUB_MARKER_BIN" "fixture helper" dist
expect_r4_fail "helper carrying stub markers is rejected" "forbidden test-stub marker"

run_r4 check_pcm2text_binary "$UNSIGNED" "fixture helper" dist
expect_r4_fail "unsigned helper is rejected" "fails codesign --verify --strict"

run_r4 check_pcm2text_binary "$FOREIGN_DEP" "fixture helper" dist
expect_r4_fail "helper linked to a non-system dylib is rejected" "non-system dependencies"

chmod +x "$GOOD_STUB" 2>/dev/null || true
NOEXEC="$WORK/pcm2text-noexec"
cp "$GOOD_STUB" "$NOEXEC"
chmod -x "$NOEXEC"
run_r4 check_pcm2text_binary "$NOEXEC" "fixture helper" dist
expect_r4_fail "non-executable helper is rejected" "is not executable"

run_r4 check_pcm2text_binary "$WORK/does-not-exist" "fixture helper" dist
expect_r4_fail "missing helper is rejected" "is missing"

# payload severity maps every failure to gate2 and missing to gate2 too.
run_r4 check_pcm2text_binary "$WORK/does-not-exist" "payload helper" payload
expect_r4_fail "payload severity reports a missing helper through gate 2" "payload helper is missing" gate2

run_r4 check_pcm2text_binary "$MINOS13" "payload helper" payload
expect_r4_fail "payload severity reports minos through gate 2" "minos exceeds 12.0" gate2

echo "==> verify-r4 check_pcm2text_sidecars"
run_r4 check_pcm2text_sidecars "$GOOD_LIBS" "fixture sidecars" dist
expect_r4_pass "five signed sidecars pass"

mkdir -p "$WORK/libs-missing-metal"
cp "$GOOD_LIBS"/*.dylib "$WORK/libs-missing-metal/"
rm -f "$WORK/libs-missing-metal/libggml-metal.dylib"
run_r4 check_pcm2text_sidecars "$WORK/libs-missing-metal" "fixture sidecars" dist
expect_r4_fail "missing sidecar is rejected" "missing:libggml-metal.dylib"

mkdir -p "$WORK/libs-extra"
cp "$GOOD_LIBS"/*.dylib "$WORK/libs-extra/"
printf 'extra\n' > "$WORK/libs-extra/extra.txt"
run_r4 check_pcm2text_sidecars "$WORK/libs-extra" "fixture sidecars" dist
expect_r4_fail "unexpected sidecar entry is rejected" "unexpected-entry:extra.txt"

mkdir -p "$WORK/libs-metal-universal"
cp "$GOOD_LIBS"/*.dylib "$WORK/libs-metal-universal/"
build_sidecar "$WORK/libs-metal-universal/libggml-metal.dylib" dual 12.0 \
  || { echo "fixture metal dual failed" >&2; exit 2; }
run_r4 check_pcm2text_sidecars "$WORK/libs-metal-universal" "fixture sidecars" dist
expect_r4_fail "universal libggml-metal.dylib is rejected (must be arm64-only)" "arch:libggml-metal.dylib"

mkdir -p "$WORK/libs-unsigned"
cp "$GOOD_LIBS"/*.dylib "$WORK/libs-unsigned/"
codesign --remove-signature "$WORK/libs-unsigned/libggml.dylib" >/dev/null 2>&1 || true
run_r4 check_pcm2text_sidecars "$WORK/libs-unsigned" "fixture sidecars" dist
expect_r4_fail "unsigned sidecar is rejected" "unsigned:libggml.dylib"

mkdir -p "$WORK/libs-minos13"
cp "$GOOD_LIBS"/*.dylib "$WORK/libs-minos13/"
build_sidecar "$WORK/libs-minos13/libggml-metal.dylib" arm64 13.0 \
  || { echo "fixture metal minos13 failed" >&2; exit 2; }
run_r4 check_pcm2text_sidecars "$WORK/libs-minos13" "fixture sidecars" dist
expect_r4_fail "sidecar with minos 13.0 is rejected" "minos:libggml-metal.dylib"

run_r4 check_pcm2text_sidecars "$WORK/no-such-dir" "fixture sidecars" payload
expect_r4_fail "missing sidecar directory reports gate2 for payload severity" "sidecar directory is missing" gate2

echo "==> verify-r4 check_pcm2text_in_app"
make_test_app() { # <app>
  rm -rf "$1"
  mkdir -p "$1/Contents/Resources"
}

APP="$WORK/app-good-static"
make_test_app "$APP"
cp "$GOOD_STUB" "$APP/Contents/Resources/pcm2text"
R4_TEST_OUT="$WORK/empty-out"
run_r4 check_pcm2text_in_app "$APP" "fixture app" payload
expect_r4_pass "app with a valid static helper passes"

APP="$WORK/app-good-dlopen"
make_test_app "$APP"
cp "$GOOD_STUB" "$APP/Contents/Resources/pcm2text"
mkdir -p "$APP/Contents/Resources/pcm2text-libs"
cp "$GOOD_LIBS"/*.dylib "$APP/Contents/Resources/pcm2text-libs/"
R4_TEST_OUT="$WORK/out-with-libs"
rm -rf "$R4_TEST_OUT"
mkdir -p "$R4_TEST_OUT/pcm2text-libs"
printf 'prebuilt-dlopen\n' > "$R4_TEST_OUT/backend-mode"
cp "$GOOD_LIBS"/*.dylib "$R4_TEST_OUT/pcm2text-libs/"
run_r4 check_pcm2text_in_app "$APP" "fixture app" payload
expect_r4_pass "app with a valid helper and sidecars passes"

R4_TEST_OUT="$WORK/out-with-libs"
APP="$WORK/app-no-sidecars"
make_test_app "$APP"
cp "$GOOD_STUB" "$APP/Contents/Resources/pcm2text"
run_r4 check_pcm2text_in_app "$APP" "fixture app" payload
expect_r4_fail "app missing sidecars required by the dist lane is rejected" "sidecar directory is missing" gate2

R4_TEST_OUT="$WORK/empty-out"
APP="$WORK/app-stale-sidecars"
make_test_app "$APP"
cp "$GOOD_STUB" "$APP/Contents/Resources/pcm2text"
mkdir -p "$APP/Contents/Resources/pcm2text-libs"
cp "$GOOD_LIBS"/*.dylib "$APP/Contents/Resources/pcm2text-libs/"
run_r4 check_pcm2text_in_app "$APP" "fixture app" payload
expect_r4_fail "app with sidecars for a static helper is rejected" "unexpected transcription sidecars" gate2

R4_TEST_OUT="$WORK/empty-out"
APP="$WORK/app-empty"
make_test_app "$APP"
run_r4 check_pcm2text_in_app "$APP" "fixture app" payload
expect_r4_fail "app without the helper reports gate2" "transcription helper is missing" gate2

APP="$WORK/app-bad-mode"
make_test_app "$APP"
cp "$GOOD_STUB" "$APP/Contents/Resources/pcm2text"
mkdir -p "$WORK/out-bad-mode"
printf 'bogus\n' > "$WORK/out-bad-mode/backend-mode"
R4_TEST_OUT="$WORK/out-bad-mode"
run_r4 check_pcm2text_in_app "$APP" "fixture app" payload
expect_r4_fail "invalid dist backend-mode marker is rejected" "backend-mode marker is missing or invalid" gate2
R4_TEST_OUT="$WORK/empty-out"

# ---- build-installer.sh functions -------------------------------------------
echo "==> build-installer require_pcm2text_helper"
BI_PCM2TEXT=""
run_bi() { # <function> [args...]
  (
    set -uo pipefail
    # shellcheck disable=SC1090
    . "$BI_FUNCS"
    # shellcheck disable=SC2034
    PCM2TEXT="$BI_PCM2TEXT"
    # shellcheck disable=SC2034
    LOADED_STRINGS_KEY=""
    # shellcheck disable=SC2034
    LOADED_STRINGS=""
    "$@"
  ) > "$WORK/bi.out" 2>&1
  BI_RC=$?
}

make_test_app() { # <app>
  rm -rf "$1"
  mkdir -p "$1/Contents/Resources"
}

expect_bi_ok() { # <desc>
  CASES=$((CASES + 1))
  if [ "$BI_RC" -eq 0 ] && [ ! -s "$WORK/bi.out" ]; then
    ok "$1"
  else
    bad "$1 (rc=$BI_RC)"
    sed 's/^/      /' "$WORK/bi.out"
  fi
}

expect_bi_fail() { # <desc> <needle> [needle2]
  CASES=$((CASES + 1))
  if [ "$BI_RC" -ne 0 ] && grep -qF -- "$2" "$WORK/bi.out" \
     && { [ -z "${3:-}" ] || grep -qF -- "$3" "$WORK/bi.out"; }; then
    ok "$1"
  else
    if [ -n "${3:-}" ]; then
      bad "$1 (rc=$BI_RC, need '$2' and '$3')"
    else
      bad "$1 (rc=$BI_RC, need '$2')"
    fi
    sed 's/^/      /' "$WORK/bi.out"
  fi
}

APP="$WORK/bi-good"
make_test_app "$APP"
cp "$GOOD_STUB" "$APP/Contents/Resources/pcm2text"
BI_PCM2TEXT="$GOOD_STUB"
run_bi require_pcm2text_helper "$APP" "staged app"
expect_bi_ok "require_pcm2text_helper accepts a complete signed helper"

APP="$WORK/bi-missing-marker"
make_test_app "$APP"
cp "$MISSING_MARKER_STUB" "$APP/Contents/Resources/pcm2text"
run_bi require_pcm2text_helper "$APP" "staged app"
expect_bi_fail "require_pcm2text_helper rejects a helper missing X-D3200-Token" "is missing 'X-D3200-Token'"

APP="$WORK/bi-stub-marker"
make_test_app "$APP"
cp "$STUB_MARKER_BIN" "$APP/Contents/Resources/pcm2text"
run_bi require_pcm2text_helper "$APP" "staged app"
expect_bi_fail "require_pcm2text_helper rejects a helper carrying stub markers" "contains test-stub markers"

APP="$WORK/bi-unsigned"
make_test_app "$APP"
cp "$UNSIGNED" "$APP/Contents/Resources/pcm2text"
run_bi require_pcm2text_helper "$APP" "staged app"
expect_bi_fail "require_pcm2text_helper rejects an unsigned helper" "signature does not verify"

APP="$WORK/bi-noexec"
make_test_app "$APP"
cp "$GOOD_STUB" "$APP/Contents/Resources/pcm2text"
chmod -x "$APP/Contents/Resources/pcm2text"
run_bi require_pcm2text_helper "$APP" "staged app"
expect_bi_fail "require_pcm2text_helper rejects a non-executable helper" "not executable"

APP="$WORK/bi-nohelper"
make_test_app "$APP"
run_bi require_pcm2text_helper "$APP" "staged app"
expect_bi_fail "require_pcm2text_helper rejects a missing helper" "embedded transcription helper not found"

echo "==> build-installer embed_pcm2text_helper"
STATIC_SRC="$WORK/static-src"
rm -rf "$STATIC_SRC"
mkdir -p "$STATIC_SRC"
cp "$GOOD_STUB" "$STATIC_SRC/pcm2text"
printf 'static\n' > "$STATIC_SRC/backend-mode"
DLOPEN_SRC="$WORK/dlopen-src"
rm -rf "$DLOPEN_SRC"
mkdir -p "$DLOPEN_SRC/pcm2text-libs"
printf 'prebuilt-dlopen\n' > "$DLOPEN_SRC/backend-mode"
cp "$GOOD_STUB" "$DLOPEN_SRC/pcm2text"
cp "$GOOD_LIBS"/*.dylib "$DLOPEN_SRC/pcm2text-libs/"

# 1. static helper: copy, verify bytes, sign; no sidecar directory created.
APP="$WORK/embed-static"
make_test_app "$APP"
BI_PCM2TEXT="$STATIC_SRC/pcm2text"
run_bi embed_pcm2text_helper "$APP"
CASES=$((CASES + 1))
if [ "$BI_RC" -eq 0 ] \
   && [ -x "$APP/Contents/Resources/pcm2text" ] \
   && cmp -s "$STATIC_SRC/pcm2text" "$APP/Contents/Resources/pcm2text" \
   && codesign --verify --strict "$APP/Contents/Resources/pcm2text" >/dev/null 2>&1 \
   && [ ! -d "$APP/Contents/Resources/pcm2text-libs" ]; then
  ok "embed_pcm2text_helper embeds a signed byte-identical static helper without sidecars"
else
  bad "embed_pcm2text_helper static embed failed (rc=$BI_RC)"
  sed 's/^/      /' "$WORK/bi.out"
fi

# 2. stale sidecars are removed when the source has none.
mkdir -p "$APP/Contents/Resources/pcm2text-libs"
printf 'stale\n' > "$APP/Contents/Resources/pcm2text-libs/old.dylib"
run_bi embed_pcm2text_helper "$APP"
CASES=$((CASES + 1))
if [ "$BI_RC" -eq 0 ] && [ ! -d "$APP/Contents/Resources/pcm2text-libs" ]; then
  ok "embed_pcm2text_helper removes stale sidecars for a static helper"
else
  bad "embed_pcm2text_helper left stale sidecars (rc=$BI_RC)"
  sed 's/^/      /' "$WORK/bi.out"
fi

# 3. dlopen helper: helper + five sidecars copied byte-identical and signed.
APP="$WORK/embed-dlopen"
make_test_app "$APP"
BI_PCM2TEXT="$DLOPEN_SRC/pcm2text"
run_bi embed_pcm2text_helper "$APP"
sidecar_state="ok"
for lib in "${PCM2TEXT_SIDECARS[@]}"; do
  if [ ! -f "$APP/Contents/Resources/pcm2text-libs/$lib" ] \
     || ! cmp -s "$DLOPEN_SRC/pcm2text-libs/$lib" "$APP/Contents/Resources/pcm2text-libs/$lib" \
     || ! codesign --verify --strict "$APP/Contents/Resources/pcm2text-libs/$lib" >/dev/null 2>&1; then
    sidecar_state="broken:$lib"
  fi
done
CASES=$((CASES + 1))
if [ "$BI_RC" -eq 0 ] && [ "$sidecar_state" = "ok" ] \
   && cmp -s "$DLOPEN_SRC/pcm2text" "$APP/Contents/Resources/pcm2text" \
   && codesign --verify --strict "$APP/Contents/Resources/pcm2text" >/dev/null 2>&1; then
  ok "embed_pcm2text_helper embeds the helper and all five signed sidecars"
else
  bad "embed_pcm2text_helper dlopen embed failed (rc=$BI_RC, $sidecar_state)"
  sed 's/^/      /' "$WORK/bi.out"
fi

# 4. an unsigned source helper is ad-hoc signed by the embed step.
UNSIGNED_SRC="$WORK/unsigned-src"
rm -rf "$UNSIGNED_SRC"
mkdir -p "$UNSIGNED_SRC"
printf 'static\n' > "$UNSIGNED_SRC/backend-mode"
cp "$UNSIGNED" "$UNSIGNED_SRC/pcm2text"
APP="$WORK/embed-unsigned"
make_test_app "$APP"
BI_PCM2TEXT="$UNSIGNED_SRC/pcm2text"
run_bi embed_pcm2text_helper "$APP"
CASES=$((CASES + 1))
if [ "$BI_RC" -eq 0 ] \
   && ! codesign --verify --strict "$UNSIGNED_SRC/pcm2text" >/dev/null 2>&1 \
   && codesign --verify --strict "$APP/Contents/Resources/pcm2text" >/dev/null 2>&1; then
  ok "embed_pcm2text_helper ad-hoc signs an unsigned source helper"
else
  bad "embed_pcm2text_helper did not sign the unsigned source helper (rc=$BI_RC)"
  sed 's/^/      /' "$WORK/bi.out"
fi

# 4b. unsigned source sidecars are ad-hoc signed by the embed step and the
# verify function accepts the signed copies.
UNSIGNED_LIBS_SRC="$WORK/unsigned-libs-src"
rm -rf "$UNSIGNED_LIBS_SRC"
mkdir -p "$UNSIGNED_LIBS_SRC/pcm2text-libs"
printf 'prebuilt-dlopen\n' > "$UNSIGNED_LIBS_SRC/backend-mode"
cp "$GOOD_STUB" "$UNSIGNED_LIBS_SRC/pcm2text"
cp "$GOOD_LIBS"/*.dylib "$UNSIGNED_LIBS_SRC/pcm2text-libs/"
for lib in "${PCM2TEXT_SIDECARS[@]}"; do
  codesign --remove-signature "$UNSIGNED_LIBS_SRC/pcm2text-libs/$lib" >/dev/null 2>&1 || true
done
APP="$WORK/embed-unsigned-libs"
make_test_app "$APP"
BI_PCM2TEXT="$UNSIGNED_LIBS_SRC/pcm2text"
run_bi embed_pcm2text_helper "$APP"
unsigned_libs_state="ok"
for lib in "${PCM2TEXT_SIDECARS[@]}"; do
  if codesign --verify --strict "$UNSIGNED_LIBS_SRC/pcm2text-libs/$lib" >/dev/null 2>&1; then
    unsigned_libs_state="source-still-signed:$lib"
  fi
  if ! codesign --verify --strict "$APP/Contents/Resources/pcm2text-libs/$lib" >/dev/null 2>&1; then
    unsigned_libs_state="embedded-unsigned:$lib"
  fi
done
CASES=$((CASES + 1))
if [ "$BI_RC" -eq 0 ] && [ "$unsigned_libs_state" = "ok" ]; then
  ok "embed_pcm2text_helper ad-hoc signs unsigned source sidecars"
else
  bad "embed_pcm2text_helper did not sign unsigned source sidecars (rc=$BI_RC, $unsigned_libs_state)"
  sed 's/^/      /' "$WORK/bi.out"
fi
run_bi require_pcm2text_sidecars "$APP" "staged app"
expect_bi_ok "require_pcm2text_sidecars accepts sidecars the embed step ad-hoc signed"

# 5. dlopen source with a missing sidecar fails closed.
MISSING_SIDECAR_SRC="$WORK/missing-sidecar-src"
rm -rf "$MISSING_SIDECAR_SRC"
mkdir -p "$MISSING_SIDECAR_SRC/pcm2text-libs"
printf 'prebuilt-dlopen\n' > "$MISSING_SIDECAR_SRC/backend-mode"
cp "$GOOD_STUB" "$MISSING_SIDECAR_SRC/pcm2text"
cp "$GOOD_LIBS"/*.dylib "$MISSING_SIDECAR_SRC/pcm2text-libs/"
rm -f "$MISSING_SIDECAR_SRC/pcm2text-libs/libggml-metal.dylib"
APP="$WORK/embed-missing-sidecar"
make_test_app "$APP"
BI_PCM2TEXT="$MISSING_SIDECAR_SRC/pcm2text"
run_bi embed_pcm2text_helper "$APP"
expect_bi_fail "embed_pcm2text_helper rejects a missing sidecar" "missing transcription helper sidecar:" "libggml-metal.dylib"

# 6. unexpected sidecar entries fail closed.
EXTRA_SIDECAR_SRC="$WORK/extra-sidecar-src"
rm -rf "$EXTRA_SIDECAR_SRC"
mkdir -p "$EXTRA_SIDECAR_SRC/pcm2text-libs"
printf 'prebuilt-dlopen\n' > "$EXTRA_SIDECAR_SRC/backend-mode"
cp "$GOOD_STUB" "$EXTRA_SIDECAR_SRC/pcm2text"
cp "$GOOD_LIBS"/*.dylib "$EXTRA_SIDECAR_SRC/pcm2text-libs/"
printf 'unexpected\n' > "$EXTRA_SIDECAR_SRC/pcm2text-libs/extra.txt"
APP="$WORK/embed-extra-sidecar"
make_test_app "$APP"
BI_PCM2TEXT="$EXTRA_SIDECAR_SRC/pcm2text"
run_bi embed_pcm2text_helper "$APP"
expect_bi_fail "embed_pcm2text_helper rejects unexpected sidecar entries" "unexpected entry in"

# 7. missing source helper fails closed.
APP="$WORK/embed-no-source"
make_test_app "$APP"
BI_PCM2TEXT="$WORK/no-such-pcm2text"
run_bi embed_pcm2text_helper "$APP"
expect_bi_fail "embed_pcm2text_helper rejects a missing source helper" "transcription helper not found"

APP="$WORK/embed-no-mode"
make_test_app "$APP"
BI_PCM2TEXT="$STATIC_SRC/pcm2text"
rm -f "$STATIC_SRC/backend-mode"
run_bi embed_pcm2text_helper "$APP"
expect_bi_fail "embed_pcm2text_helper rejects a missing backend-mode marker" "backend-mode marker is missing or invalid"
printf 'static\n' > "$STATIC_SRC/backend-mode"

echo "==> build-installer require_pcm2text_sidecars"
APP="$WORK/sidecar-good"
make_test_app "$APP"
cp "$GOOD_STUB" "$APP/Contents/Resources/pcm2text"
mkdir -p "$APP/Contents/Resources/pcm2text-libs"
cp "$GOOD_LIBS"/*.dylib "$APP/Contents/Resources/pcm2text-libs/"
BI_PCM2TEXT="$DLOPEN_SRC/pcm2text"
run_bi require_pcm2text_sidecars "$APP" "staged app"
expect_bi_ok "require_pcm2text_sidecars accepts matching signed sidecars"

BI_PCM2TEXT="$STATIC_SRC/pcm2text"
run_bi require_pcm2text_sidecars "$APP" "staged app"
expect_bi_fail "require_pcm2text_sidecars rejects sidecars for a static helper" "sidecars present for a static helper"

APP="$WORK/sidecar-static-good"
make_test_app "$APP"
BI_PCM2TEXT="$STATIC_SRC/pcm2text"
run_bi require_pcm2text_sidecars "$APP" "staged app"
expect_bi_ok "require_pcm2text_sidecars accepts a static helper without sidecars"

APP="$WORK/sidecar-missing"
make_test_app "$APP"
BI_PCM2TEXT="$DLOPEN_SRC/pcm2text"
run_bi require_pcm2text_sidecars "$APP" "staged app"
expect_bi_fail "require_pcm2text_sidecars rejects missing embedded sidecars" "sidecars not found"

MISSING_LIBS_SRC="$WORK/missing-libs-src"
rm -rf "$MISSING_LIBS_SRC"
mkdir -p "$MISSING_LIBS_SRC"
printf 'prebuilt-dlopen\n' > "$MISSING_LIBS_SRC/backend-mode"
cp "$GOOD_STUB" "$MISSING_LIBS_SRC/pcm2text"
APP="$WORK/sidecar-no-source-libs"
make_test_app "$APP"
BI_PCM2TEXT="$MISSING_LIBS_SRC/pcm2text"
run_bi require_pcm2text_sidecars "$APP" "staged app"
expect_bi_fail "require_pcm2text_sidecars fails closed when prebuilt-dlopen source sidecars are missing" "sidecar directory missing for prebuilt-dlopen helper"

APP="$WORK/sidecar-diff"
make_test_app "$APP"
mkdir -p "$APP/Contents/Resources/pcm2text-libs"
cp "$GOOD_LIBS"/*.dylib "$APP/Contents/Resources/pcm2text-libs/"
printf 'tampered\n' > "$APP/Contents/Resources/pcm2text-libs/libggml.dylib"
BI_PCM2TEXT="$DLOPEN_SRC/pcm2text"
run_bi require_pcm2text_sidecars "$APP" "staged app"
expect_bi_fail "require_pcm2text_sidecars rejects a differing sidecar" "sidecar differs"

echo "==> static contract wiring"
CASES=$((CASES + 1))
missing_wiring=""
for marker in "${PCM2TEXT_MARKERS[@]}" "${PCM2TEXT_FORBIDDEN_MARKERS[@]}"; do
  grep -qF -- "$marker" "$BUILD_INSTALLER" || missing_wiring="$missing_wiring marker:$marker"
done
grep -qF 'bash "$ROOT/packaging/build-engine.sh"' "$BUILD_INSTALLER" || missing_wiring="$missing_wiring build-engine-invocation"
grep -qF 'PCM2TEXT_ENGINE_MODE' "$BUILD_INSTALLER" || missing_wiring="$missing_wiring pcm2text-engine-mode"
grep -qF 'pcm2text_sha256=' "$BUILD_INSTALLER" || missing_wiring="$missing_wiring manifest-sha"
grep -qF 'prebuilt-dlopen' "$BUILD_INSTALLER" || missing_wiring="$missing_wiring backend-mode-failclosed"
grep -qF 'backend-mode' "$VERIFY_R4" || missing_wiring="$missing_wiring verify-backend-mode"
grep -qF 'Contents/Resources/pcm2text' "$BUILD_INSTALLER" || missing_wiring="$missing_wiring payload-path"
grep -qF 'check_pcm2text_in_app "$DIST_APP" "dist/$APP_NAME" payload' "$VERIFY_R4" || missing_wiring="$missing_wiring verify-dist-app"
grep -qF 'check_pcm2text_in_app "$PAYLOAD_APP" "installer app payload" payload' "$VERIFY_R4" || missing_wiring="$missing_wiring verify-payload"
grep -qF 'manifest_field pcm2text_sha256' "$VERIFY_R4" || missing_wiring="$missing_wiring verify-manifest"
if [ -z "$missing_wiring" ]; then
  ok "build-installer and verify-r4 wire the pcm2text markers, build-engine, manifest and payload checks"
else
  bad "pcm2text packaging wiring is missing:$missing_wiring"
fi

CASES=$((CASES + 1))
req_body="$(extract_func "$BUILD_INSTALLER" require_pcm2text_helper)"
if [ "$(printf '%s\n' "$req_body" | grep -cF 'strings -a')" -eq 0 ] \
   && printf '%s\n' "$req_body" | grep -qF 'load_strings_once "$helper"'; then
  ok "require_pcm2text_helper reads markers through load_strings_once"
else
  bad "require_pcm2text_helper bypasses load_strings_once"
fi

CASES=$((CASES + 1))
python_sidecars="$(sed -n '/^SIDECAR_DUALS = /,/^SIDECAR_METAL = /p' "$VERIFY_ARTIFACT" \
  | grep -oE 'lib[a-z0-9_-]+\.dylib' | LC_ALL=C sort -u)"
bi_sidecars="$(extract_array "$BUILD_INSTALLER" PCM2TEXT_SIDECARS | grep -oE 'lib[a-z0-9_-]+\.dylib' | LC_ALL=C sort -u)"
r4_sidecar_all="$(extract_array "$VERIFY_R4" PCM2TEXT_SIDECAR_ALL | grep -oE 'lib[a-z0-9_-]+\.dylib' | LC_ALL=C sort -u)"
if [ -n "$python_sidecars" ] && [ "$python_sidecars" = "$bi_sidecars" ] && [ "$python_sidecars" = "$r4_sidecar_all" ]; then
  ok "sidecar lists in build-installer, verify-r4 and verify_artifact.py agree ($(printf '%s' "$python_sidecars" | tr '\n' ' '))"
else
  bad "sidecar lists disagree (verify_artifact.py vs build-installer vs verify-r4)"
  printf '  python: %s\n  bi:     %s\n  r4:     %s\n' \
    "$(printf '%s' "$python_sidecars" | tr '\n' ' ')" \
    "$(printf '%s' "$bi_sidecars" | tr '\n' ' ')" \
    "$(printf '%s' "$r4_sidecar_all" | tr '\n' ' ')"
fi

# Acceptance: the checked-in build output in dist/r4 (ignored, not committed)
# must pass the same checks when it is present on this machine.
if [ -f "$ROOT/dist/r4/pcm2text" ]; then
  run_r4 check_pcm2text_binary "$ROOT/dist/r4/pcm2text" "pcm2text" dist
  expect_r4_pass "current dist/r4/pcm2text passes the verify-r4 checker"
else
  echo "SKIP  dist/r4/pcm2text not built (run ./packaging/build-engine.sh to exercise the acceptance case)"
fi
if [ -d "$ROOT/dist/r4/pcm2text-libs" ]; then
  run_r4 check_pcm2text_sidecars "$ROOT/dist/r4/pcm2text-libs" "dist/r4/pcm2text-libs" dist
  expect_r4_pass "current dist/r4/pcm2text-libs passes the verify-r4 sidecar checker"
else
  echo "SKIP  dist/r4/pcm2text-libs not present (static build or engine not built)"
fi

if [ "$FAIL" -eq 0 ]; then
  echo "ENGINE HELPER TESTS: ALL PASS ($CASES checks, lifted functions, temp Mach-O fixtures)"
else
  echo "ENGINE HELPER TESTS: FAILURES PRESENT" >&2
  exit 1
fi
