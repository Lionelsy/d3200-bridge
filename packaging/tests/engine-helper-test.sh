#!/bin/bash
# Offline tests for the Swift MLX pcm2text helper packaging contract.
#
# Exercises the real check functions and constants lifted from
# packaging/verify-r4.sh plus engine/build-helper.sh --verify-only against
# freshly compiled Mach-O fixtures in a mktemp directory: arm64-only vs
# universal/x86_64/arm64e slices, minos 14.0 vs 13.0/15.0, ad-hoc signed vs
# unsigned, rpath variants, system-only vs foreign dependencies,
# Cmlx.framework layout/install name/metallib, libswiftCompatibilitySpan.dylib,
# required and forbidden markers, XKCP/Keccak/Kangaroo/FIPS202 symbols,
# sidecar directory membership, payload gate 2 severity, app layout, and static
# agreement between verify-r4.sh, engine/build-helper.sh,
# packaging/build-engine.sh, packaging/ci/check-helper-arch.sh and the CI /
# release workflows. The repository is only read; nothing is installed, no
# binary in dist/ is modified and no network is used.
#
# Final line: ENGINE HELPER TESTS: ALL PASS | FAILURES PRESENT

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
VERIFY_R4="$ROOT/packaging/verify-r4.sh"
BUILD_HELPER="$ROOT/engine/build-helper.sh"
BUILD_ENGINE="$ROOT/packaging/build-engine.sh"
CHECK_ARCH="$ROOT/packaging/ci/check-helper-arch.sh"
VERIFY_OFFLINE="$ROOT/packaging/verify-offline.sh"
RUN_SHELLCHECK="$ROOT/packaging/ci/run-shellcheck.sh"
CI_YML="$ROOT/.github/workflows/ci.yml"
RELEASE_YML="$ROOT/.github/workflows/release-build.yml"

for f in "$VERIFY_R4" "$BUILD_HELPER" "$BUILD_ENGINE" "$CHECK_ARCH" \
         "$VERIFY_OFFLINE" "$RUN_SHELLCHECK" "$CI_YML" "$RELEASE_YML"; do
  [ -f "$f" ] || { echo "missing required file: $f" >&2; exit 2; }
done

if [ -x /usr/bin/clang ]; then
  CC=/usr/bin/clang
elif command -v clang >/dev/null 2>&1; then
  CC="$(command -v clang)"
else
  echo "missing required command: clang" >&2
  exit 2
fi
if [ -x /usr/bin/lipo ]; then
  REAL_LIPO=/usr/bin/lipo
elif command -v lipo >/dev/null 2>&1; then
  REAL_LIPO="$(command -v lipo)"
else
  echo "missing required command: lipo" >&2
  exit 2
fi
for tool in clang lipo codesign strings otool vtool nm install_name_tool diff cmp; do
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

# ---- lift verify-r4.sh constants and check functions -------------------------
R4_CONSTS="$WORK/r4-consts.sh"
R4_FUNCS="$WORK/r4-funcs.sh"
: > "$R4_CONSTS"
for array_name in PCM2TEXT_MARKERS PCM2TEXT_FORBIDDEN_MARKERS PCM2TEXT_SIDECAR_ALL; do
  body="$(extract_array "$VERIFY_R4" "$array_name")"
  [ -n "$body" ] || { echo "cannot extract $array_name from verify-r4.sh" >&2; exit 2; }
  printf '%s\n\n' "$body" >> "$R4_CONSTS"
done
for variable_name in PCM2TEXT_CMLX_FRAMEWORK PCM2TEXT_SPAN_DYLIB PCM2TEXT_CMLX_INSTALL_NAME \
                     PCM2TEXT_HELPER_RPATH PCM2TEXT_SYMBOL_PATTERN; do
  line="$(grep -m 1 -E "^${variable_name}=" "$VERIFY_R4" || true)"
  [ -n "$line" ] || { echo "cannot extract $variable_name from verify-r4.sh" >&2; exit 2; }
  printf '%s\n' "$line" >> "$R4_CONSTS"
done
printf '\n' >> "$R4_CONSTS"

R4_FUNCTION_NAMES="
pcm2text_minos_pairs
pcm2text_arch_minos
pcm2text_version_le
pcm2text_check_minos
pcm2text_check_span_minos
pcm2text_normalize_archs
pcm2text_check_arm64_only
pcm2text_check_has_arm64
pcm2text_rpaths
pcm2text_check_rpaths
pcm2text_otool_deps
pcm2text_check_otool
pcm2text_check_install_name
pcm2text_check_symbols
pcm2text_check_build_paths
pcm2text_check_strings
pcm2text_framework_binary
pcm2text_framework_metallib
pcm2text_check_framework_layout
pcm2text_libs_entry_matches
pcm2text_report_failure
check_pcm2text_binary
check_pcm2text_framework
check_pcm2text_span_dylib
check_pcm2text_libs
check_pcm2text_in_app
check_universal_app_binary
check_app_binary_minos_14
check_release_app_minos
"
cat "$R4_CONSTS" > "$R4_FUNCS"
for fn in $R4_FUNCTION_NAMES; do
  body="$(extract_func "$VERIFY_R4" "$fn")"
  [ -n "$body" ] || { echo "cannot extract $fn from verify-r4.sh" >&2; exit 2; }
  printf '%s\n\n' "$body" >> "$R4_FUNCS"
done

# shellcheck disable=SC1090
. "$R4_FUNCS"
[ "${#PCM2TEXT_MARKERS[@]}" -gt 0 ] || { echo "PCM2TEXT_MARKERS not extracted" >&2; exit 2; }
[ "${#PCM2TEXT_FORBIDDEN_MARKERS[@]}" -gt 0 ] || { echo "PCM2TEXT_FORBIDDEN_MARKERS not extracted" >&2; exit 2; }
[ "${#PCM2TEXT_SIDECAR_ALL[@]}" -gt 0 ] || { echo "PCM2TEXT_SIDECAR_ALL not extracted" >&2; exit 2; }

SPAN_INSTALL='@rpath/libswiftCompatibilitySpan.dylib'
LEGACY_RPATH='/opt/build-toolchain/lib'

# ---- run_r4 harness ----------------------------------------------------------
R4_OUT="$WORK/r4.out"
R4_SUB="$WORK/r4-sub.out"
R4_RC=0
R4_STDOUT=""
# Optional directory put in front of PATH inside the run_r4 subshell, so a
# fake tool (see make_stdout_error_plutil) can shadow the real one.
R4_PREPEND_PATH=""
run_r4() { # <function> [args...]
  : > "$R4_OUT"
  (
    set -uo pipefail
    if [ -n "$R4_PREPEND_PATH" ]; then
      PATH="$R4_PREPEND_PATH:$PATH"
    fi
    # shellcheck disable=SC1090
    . "$R4_FUNCS"
    ok()   { printf 'ok    %s\n' "$*" >> "$R4_OUT"; }
    bad()  { printf 'BAD   %s\n' "$*" >> "$R4_OUT"; }
    gate() { printf 'gate%s %s | %s\n' "$1" "$2" "${3:-}" >> "$R4_OUT"; }
    "$@"
  ) > "$R4_SUB" 2>&1
  R4_RC=$?
  R4_STDOUT="$(cat "$R4_SUB")"
}

expect_r4_pass() { # <desc>
  CASES=$((CASES + 1))
  if [ "$R4_RC" -eq 0 ] && grep -q '^ok    ' "$R4_OUT" && ! grep -qE '^(BAD|gate)' "$R4_OUT"; then
    ok "$1"
  else
    bad "$1 (rc=$R4_RC)"
    sed 's/^/      /' "$R4_OUT"
    sed 's/^/      /' "$R4_SUB"
  fi
}

expect_r4_fail() { # <desc> <needle> [kind: BAD|gate2] [extra-needle]
  CASES=$((CASES + 1))
  local desc="$1" needle="$2" kind="${3:-BAD}" extra="${4:-}" pattern
  if [ "$kind" = "gate2" ]; then pattern='^gate2 '; else pattern='^BAD   '; fi
  if [ "$R4_RC" -eq 0 ] && grep -qE "$pattern" "$R4_OUT" && grep -qF -- "$needle" "$R4_OUT" \
     && { [ -z "$extra" ] || grep -qF -- "$extra" "$R4_OUT"; }; then
    ok "$desc"
  else
    bad "$desc (rc=$R4_RC, need '$needle'${extra:+, '$extra'} in $kind)"
    sed 's/^/      /' "$R4_OUT"
    sed 's/^/      /' "$R4_SUB"
  fi
}

expect_check_pass() { # <desc>
  CASES=$((CASES + 1))
  if [ "$R4_RC" -eq 0 ]; then
    ok "$1"
  else
    bad "$1 (rc=$R4_RC)"
    sed 's/^/      /' "$R4_SUB"
  fi
}

expect_check_fail() { # <desc> <needle>
  CASES=$((CASES + 1))
  if [ "$R4_RC" -ne 0 ] && { [ -z "$2" ] || grep -qF -- "$2" "$R4_SUB"; }; then
    ok "$1"
  else
    bad "$1 (rc=$R4_RC, need '$2')"
    sed 's/^/      /' "$R4_SUB"
  fi
}

expect_equal() { # <desc> <actual> <expected>
  CASES=$((CASES + 1))
  if [ "$2" = "$3" ]; then
    ok "$1"
  else
    bad "$1 (got '$2', expected '$3')"
  fi
}

# ---- fixture builders --------------------------------------------------------
INFO_PLIST="$WORK/Info.plist"
cat > "$INFO_PLIST" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>io.github.lionelsy.d3200bridge.cmlx.fixture</string>
<key>CFBundleName</key><string>Cmlx</string>
<key>CFBundleExecutable</key><string>Cmlx</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleVersion</key><string>0.33.1</string>
</dict></plist>
PLIST

sign_path() { # <path>
  codesign --force --sign - "$1" >/dev/null 2>&1
}

write_marker_source() { # <out.c> <omit-index|-1> <both|cmlx|span|foreign> [extra strings...]
  local out="$1" omit="$2" mode="$3"; shift 3
  local i=0 m esc
  {
    echo '#include <stdio.h>'
    case "$mode" in
      both|foreign|cmlx) echo 'extern int cmlx_fixture(void);' ;;
    esac
    case "$mode" in
      both|foreign|span) echo 'extern int span_fixture(void);' ;;
    esac
    if [ "$mode" = "foreign" ]; then
      echo 'extern int fake_fixture(void);'
    fi
    echo 'int main(void) {'
    for m in "${PCM2TEXT_MARKERS[@]}"; do
      if [ "$i" -ne "$omit" ]; then
        esc="$(printf '%s' "$m" | sed 's/\\/\\\\/g; s/"/\\"/g')"
        printf '  puts("%s");\n' "$esc"
      fi
      i=$((i + 1))
    done
    for m in "$@"; do
      esc="$(printf '%s' "$m" | sed 's/\\/\\\\/g; s/"/\\"/g')"
      printf '  puts("%s");\n' "$esc"
    done
    case "$mode" in
      both) echo '  return (cmlx_fixture() + span_fixture()) == 10 ? 0 : 1;' ;;
      cmlx) echo '  return cmlx_fixture() == 7 ? 0 : 1;' ;;
      span) echo '  return span_fixture() == 3 ? 0 : 1;' ;;
      foreign) echo '  return (cmlx_fixture() + span_fixture() + fake_fixture()) == 21 ? 0 : 1;' ;;
    esac
    echo '}'
  } > "$out"
}

finish_framework_files() { # <framework-dir>
  local fw="$1"
  mkdir -p "$fw/Versions/A/Resources" || return 1
  cp "$INFO_PLIST" "$fw/Versions/A/Resources/Info.plist" || return 1
  printf 'MTLB fixture\n' > "$fw/Versions/A/Resources/default.metallib" || return 1
  ln -sfn A "$fw/Versions/Current" || return 1
  ln -sfn Versions/Current/Cmlx "$fw/Cmlx" || return 1
  ln -sfn Versions/Current/Resources "$fw/Resources" || return 1
  return 0
}

build_framework() { # <fw-dir> <minos> <install-name> <source> [extra clang args...]
  local fw="$1" minos="$2" id="$3" src="$4"
  shift 4
  mkdir -p "$fw/Versions/A" || return 1
  "$CC" -dynamiclib -target "arm64-apple-macos$minos" -install_name "$id" \
    -o "$fw/Versions/A/Cmlx" "$src" "$@" >/dev/null 2>&1 || return 1
  finish_framework_files "$fw" || return 1
  sign_path "$fw"
}

build_span_source() { # <out> <source> <minos> [extra clang args...]
  local out="$1" src="$2" minos="$3"
  shift 3
  "$CC" -dynamiclib -target "arm64-apple-macos$minos" -install_name "$SPAN_INSTALL" \
    -o "$out" "$src" "$@" >/dev/null 2>&1 || return 1
  sign_path "$out"
}

build_helper() { # <out> <source> <minos> <both|cmlx|span|foreign> [extra clang args...]
  local out="$1" src="$2" minos="$3" mode="$4"
  shift 4
  local link_args=()
  case "$mode" in
    both)
      link_args=(-F "$LIBS" -framework Cmlx -L "$LIBS" -lswiftCompatibilitySpan)
      ;;
    cmlx)
      link_args=(-F "$LIBS" -framework Cmlx)
      ;;
    span)
      link_args=(-L "$LIBS" -lswiftCompatibilitySpan)
      ;;
    foreign)
      link_args=(-F "$LIBS" -framework Cmlx -L "$LIBS" -lswiftCompatibilitySpan
        -L "$FAKE_LIBS" -lfake)
      ;;
    *)
      echo "unknown helper link mode: $mode" >&2
      return 1
      ;;
  esac
  "$CC" -target "arm64-apple-macos$minos" -o "$out" "$src" \
    "${link_args[@]}" "$@" >/dev/null 2>&1 || return 1
  sign_path "$out"
}

echo "==> building fixtures"
LIBS="$WORK/good-libs"
FW="$LIBS/Cmlx.framework"
SPAN="$LIBS/libswiftCompatibilitySpan.dylib"
FAKE_LIBS="$WORK/fake-libs"
mkdir -p "$LIBS" "$FAKE_LIBS"

cat > "$WORK/cmlx.c" <<'C'
int cmlx_fixture(void) { return 7; }
C
cat > "$WORK/span.c" <<'C'
int span_fixture(void) { return 3; }
C
cat > "$WORK/fake.c" <<'C'
int fake_fixture(void) { return 11; }
C
cat > "$WORK/cmlx-foreign.c" <<'C'
extern int fake_fixture(void);
int cmlx_fixture(void) { return fake_fixture() == 11 ? 7 : 0; }
C
cat > "$WORK/cmlx-xkcp.c" <<'C'
int cmlx_fixture(void) { return 7; }
__attribute__((used)) int KeccakP1600_fixture(void) { return 0; }
C
cat > "$WORK/span-foreign.c" <<'C'
extern int fake_fixture(void);
int span_fixture(void) { return fake_fixture() == 11 ? 3 : 0; }
C
cat > "$WORK/span-xkcp.c" <<'C'
int span_fixture(void) { return 3; }
__attribute__((used)) int FIPS202_fixture(void) { return 0; }
C
cat > "$WORK/sym-xkcp.c" <<'C'
__attribute__((used)) int XKCP_fixture(void) { return 0; }
C
cat > "$WORK/sym-kangaroo.c" <<'C'
__attribute__((used)) int KangarooTwelve_fixture(void) { return 0; }
C
cat > "$WORK/sym-lower.c" <<'C'
__attribute__((used)) int xkcp_lower_fixture(void) { return 0; }
C
printf 'int main(void) { return 0; }\n' > "$WORK/stub.c"
printf 'not a mach-o binary\n' > "$WORK/text"

"$CC" -dynamiclib -target arm64-apple-macos14.0 -install_name '@rpath/libfake.dylib' \
  -o "$FAKE_LIBS/libfake.dylib" "$WORK/fake.c" >/dev/null 2>&1 \
  || { echo "fake dylib fixture failed" >&2; exit 2; }
build_framework "$FW" 14.0 "$PCM2TEXT_CMLX_INSTALL_NAME" "$WORK/cmlx.c" \
  || { echo "good framework fixture failed" >&2; exit 2; }
build_span_source "$SPAN" "$WORK/span.c" 11.0 \
  || { echo "good span fixture failed" >&2; exit 2; }
codesign --verify --strict "$FW" >/dev/null 2>&1 || { echo "framework fixture signature broken" >&2; exit 2; }
codesign --verify --strict "$SPAN" >/dev/null 2>&1 || { echo "span fixture signature broken" >&2; exit 2; }

MISSING_INDEX=0
found_missing_marker=0
marker_index=0
for marker in "${PCM2TEXT_MARKERS[@]}"; do
  if [ "$marker" = '{"status":"loading model"}' ]; then
    MISSING_INDEX=$marker_index
    found_missing_marker=1
  fi
  marker_index=$((marker_index + 1))
done
[ "$found_missing_marker" -eq 1 ] || { echo "loading-model marker missing from PCM2TEXT_MARKERS" >&2; exit 2; }

write_marker_source "$WORK/main-good.c" -1 both
write_marker_source "$WORK/main-missing-marker.c" "$MISSING_INDEX" both
write_marker_source "$WORK/main-forbidden-stub.c" -1 both 'PCM2TEXT_STUB_LOAD_FAIL=1'
write_marker_source "$WORK/main-forbidden-prebuilt.c" -1 both 'prebuilt-dlopen'
write_marker_source "$WORK/main-foreign.c" -1 foreign
write_marker_source "$WORK/main-cmlx.c" -1 cmlx
write_marker_source "$WORK/main-span.c" -1 span

GOOD="$WORK/pcm2text-good"
build_helper "$GOOD" "$WORK/main-good.c" 14.0 both \
  -Wl,-rpath,"$PCM2TEXT_HELPER_RPATH" \
  || { echo "good helper fixture failed" >&2; exit 2; }
codesign --verify --strict "$GOOD" >/dev/null 2>&1 \
  || { echo "helper fixture signature broken" >&2; exit 2; }

MINOS13="$WORK/pcm2text-minos13"
build_helper "$MINOS13" "$WORK/main-good.c" 13.0 both \
  -Wl,-rpath,"$PCM2TEXT_HELPER_RPATH" \
  || { echo "minos13 helper fixture failed" >&2; exit 2; }
MINOS15="$WORK/pcm2text-minos15"
build_helper "$MINOS15" "$WORK/main-good.c" 15.0 both \
  -Wl,-rpath,"$PCM2TEXT_HELPER_RPATH" \
  || { echo "minos15 helper fixture failed" >&2; exit 2; }
NO_RPATH="$WORK/pcm2text-no-rpath"
build_helper "$NO_RPATH" "$WORK/main-good.c" 14.0 both \
  || { echo "no-rpath fixture failed" >&2; exit 2; }
BAD_RPATH="$WORK/pcm2text-bad-rpath"
build_helper "$BAD_RPATH" "$WORK/main-good.c" 14.0 both \
  -Wl,-rpath,"$LEGACY_RPATH" \
  || { echo "bad-rpath fixture failed" >&2; exit 2; }
EXTRA_RPATH="$WORK/pcm2text-extra-rpath"
build_helper "$EXTRA_RPATH" "$WORK/main-good.c" 14.0 both \
  -Wl,-rpath,"$PCM2TEXT_HELPER_RPATH" -Wl,-rpath,@loader_path \
  || { echo "extra-rpath fixture failed" >&2; exit 2; }
FOREIGN_DEP="$WORK/pcm2text-foreign-dep"
build_helper "$FOREIGN_DEP" "$WORK/main-foreign.c" 14.0 foreign \
  -Wl,-rpath,"$PCM2TEXT_HELPER_RPATH" \
  || { echo "foreign-dep fixture failed" >&2; exit 2; }
NO_CMLX="$WORK/pcm2text-no-cmlx"
build_helper "$NO_CMLX" "$WORK/main-span.c" 14.0 span \
  -Wl,-rpath,"$PCM2TEXT_HELPER_RPATH" \
  || { echo "no-cmlx fixture failed" >&2; exit 2; }
NO_SPAN="$WORK/pcm2text-no-span"
build_helper "$NO_SPAN" "$WORK/main-cmlx.c" 14.0 cmlx \
  -Wl,-rpath,"$PCM2TEXT_HELPER_RPATH" \
  || { echo "no-span fixture failed" >&2; exit 2; }
XKCP_HELPER="$WORK/pcm2text-xkcp"
build_helper "$XKCP_HELPER" "$WORK/main-good.c" 14.0 both \
  -Wl,-rpath,"$PCM2TEXT_HELPER_RPATH" "$WORK/sym-xkcp.c" \
  || { echo "xkcp helper fixture failed" >&2; exit 2; }
KANGAROO_HELPER="$WORK/pcm2text-kangaroo"
build_helper "$KANGAROO_HELPER" "$WORK/main-good.c" 14.0 both \
  -Wl,-rpath,"$PCM2TEXT_HELPER_RPATH" "$WORK/sym-kangaroo.c" \
  || { echo "kangaroo helper fixture failed" >&2; exit 2; }
LOWER_XKCP_HELPER="$WORK/pcm2text-lower-xkcp"
build_helper "$LOWER_XKCP_HELPER" "$WORK/main-good.c" 14.0 both \
  -Wl,-rpath,"$PCM2TEXT_HELPER_RPATH" "$WORK/sym-lower.c" \
  || { echo "lower-xkcp helper fixture failed" >&2; exit 2; }
DEBUG_PATH_HELPER="$WORK/pcm2text-debug-path"
build_helper "$DEBUG_PATH_HELPER" "$WORK/main-good.c" 14.0 both \
  -Wl,-rpath,"$PCM2TEXT_HELPER_RPATH" -g \
  || { echo "debug-path helper fixture failed" >&2; exit 2; }
MISSING_MARKER="$WORK/pcm2text-missing-marker"
build_helper "$MISSING_MARKER" "$WORK/main-missing-marker.c" 14.0 both \
  -Wl,-rpath,"$PCM2TEXT_HELPER_RPATH" \
  || { echo "missing-marker fixture failed" >&2; exit 2; }
FORBIDDEN_STUB="$WORK/pcm2text-forbidden-stub"
build_helper "$FORBIDDEN_STUB" "$WORK/main-forbidden-stub.c" 14.0 both \
  -Wl,-rpath,"$PCM2TEXT_HELPER_RPATH" \
  || { echo "forbidden-stub fixture failed" >&2; exit 2; }
FORBIDDEN_PREBUILT="$WORK/pcm2text-forbidden-prebuilt"
build_helper "$FORBIDDEN_PREBUILT" "$WORK/main-forbidden-prebuilt.c" 14.0 both \
  -Wl,-rpath,"$PCM2TEXT_HELPER_RPATH" \
  || { echo "forbidden-prebuilt fixture failed" >&2; exit 2; }

UNSIGNED="$WORK/pcm2text-unsigned"
cp "$GOOD" "$UNSIGNED"
codesign --remove-signature "$UNSIGNED" >/dev/null 2>&1 \
  || { echo "cannot strip helper fixture signature" >&2; exit 2; }
NOEXEC="$WORK/pcm2text-noexec"
cp "$GOOD" "$NOEXEC"
chmod -x "$NOEXEC"
EXEC_DEPS="$WORK/pcm2text-exec-path-deps"
cp "$GOOD" "$EXEC_DEPS"
install_name_tool -change '@rpath/Cmlx.framework/Versions/A/Cmlx' \
  '@executable_path/pcm2text-libs/Cmlx.framework/Versions/A/Cmlx' "$EXEC_DEPS" >/dev/null 2>&1 \
  || { echo "install_name_tool Cmlx change failed" >&2; exit 2; }
install_name_tool -change '@rpath/libswiftCompatibilitySpan.dylib' \
  '@executable_path/pcm2text-libs/libswiftCompatibilitySpan.dylib' "$EXEC_DEPS" >/dev/null 2>&1 \
  || { echo "install_name_tool span change failed" >&2; exit 2; }
sign_path "$EXEC_DEPS" || { echo "exec-path-deps re-sign failed" >&2; exit 2; }

X86_ONLY="$WORK/pcm2text-x86-only"
"$CC" -target x86_64-apple-macos14.0 -o "$X86_ONLY" "$WORK/stub.c" >/dev/null 2>&1 \
  || { echo "x86_64 stub failed" >&2; exit 2; }
sign_path "$X86_ONLY"
X86_STUB13="$WORK/stub-x86_13"
"$CC" -target x86_64-apple-macos13.0 -o "$X86_STUB13" "$WORK/stub.c" >/dev/null 2>&1 \
  || { echo "x86_64 minos13 stub failed" >&2; exit 2; }
ARM64E="$WORK/pcm2text-arm64e"
"$CC" -target arm64e-apple-macos14.0 -o "$ARM64E" "$WORK/stub.c" >/dev/null 2>&1 \
  || { echo "arm64e stub failed" >&2; exit 2; }
sign_path "$ARM64E"
UNIVERSAL="$WORK/pcm2text-universal"
"$REAL_LIPO" -create "$GOOD" "$X86_ONLY" -output "$UNIVERSAL" >/dev/null 2>&1 \
  || { echo "universal helper fixture failed" >&2; exit 2; }
sign_path "$UNIVERSAL"
UNIVERSAL_MIXED="$WORK/pcm2text-universal-mixed"
"$REAL_LIPO" -create "$GOOD" "$X86_STUB13" -output "$UNIVERSAL_MIXED" >/dev/null 2>&1 \
  || { echo "mixed-minos universal fixture failed" >&2; exit 2; }
sign_path "$UNIVERSAL_MIXED"

# Framework variants.
FW_FLAT="$WORK/fw-flat.framework"
mkdir -p "$FW_FLAT/Resources"
cp "$INFO_PLIST" "$FW_FLAT/Info.plist"
"$CC" -dynamiclib -target arm64-apple-macos14.0 -install_name "$PCM2TEXT_CMLX_INSTALL_NAME" \
  -o "$FW_FLAT/Cmlx" "$WORK/cmlx.c" >/dev/null 2>&1 \
  || { echo "flat framework binary failed" >&2; exit 2; }
printf 'MTLB fixture\n' > "$FW_FLAT/Resources/default.metallib"
sign_path "$FW_FLAT"

FW_MISSING_BIN="$WORK/fw-missing-bin.framework"
mkdir -p "$FW_MISSING_BIN/Versions/A/Resources"
cp "$INFO_PLIST" "$FW_MISSING_BIN/Versions/A/Resources/Info.plist"
printf 'MTLB fixture\n' > "$FW_MISSING_BIN/Versions/A/Resources/default.metallib"
ln -sfn A "$FW_MISSING_BIN/Versions/Current"
ln -sfn Versions/Current/Cmlx "$FW_MISSING_BIN/Cmlx"
ln -sfn Versions/Current/Resources "$FW_MISSING_BIN/Resources"

FW_MISSING_INFO="$WORK/fw-missing-info.framework"
cp -R "$FW" "$FW_MISSING_INFO"
rm -f "$FW_MISSING_INFO/Versions/A/Resources/Info.plist"
FW_MISSING_METALLIB="$WORK/fw-missing-metallib.framework"
cp -R "$FW" "$FW_MISSING_METALLIB"
rm -f "$FW_MISSING_METALLIB/Versions/A/Resources/default.metallib"
FW_EMPTY_METALLIB="$WORK/fw-empty-metallib.framework"
cp -R "$FW" "$FW_EMPTY_METALLIB"
: > "$FW_EMPTY_METALLIB/Versions/A/Resources/default.metallib"
FW_HEADERS="$WORK/fw-headers.framework"
cp -R "$FW" "$FW_HEADERS"
mkdir -p "$FW_HEADERS/Versions/A/Headers"
printf '/* header */\n' > "$FW_HEADERS/Versions/A/Headers/fixture.h"
FW_MODULES="$WORK/fw-modules.framework"
cp -R "$FW" "$FW_MODULES"
mkdir -p "$FW_MODULES/Versions/A/Modules"
FW_PRIVATE_HEADERS="$WORK/fw-private-headers.framework"
cp -R "$FW" "$FW_PRIVATE_HEADERS"
mkdir -p "$FW_PRIVATE_HEADERS/Versions/A/PrivateHeaders"

FW_WRONG_INSTALL="$WORK/fw-wrong-install.framework"
build_framework "$FW_WRONG_INSTALL" 14.0 '@rpath/libwrong.dylib' "$WORK/cmlx.c" \
  || { echo "wrong-install framework failed" >&2; exit 2; }
FW_MINOS13="$WORK/fw-minos13.framework"
build_framework "$FW_MINOS13" 13.0 "$PCM2TEXT_CMLX_INSTALL_NAME" "$WORK/cmlx.c" \
  || { echo "minos13 framework failed" >&2; exit 2; }
FW_ABS_RPATH="$WORK/fw-abs-rpath.framework"
build_framework "$FW_ABS_RPATH" 14.0 "$PCM2TEXT_CMLX_INSTALL_NAME" "$WORK/cmlx.c" \
  -Wl,-rpath,"$LEGACY_RPATH" \
  || { echo "abs-rpath framework failed" >&2; exit 2; }
FW_FOREIGN="$WORK/fw-foreign.framework"
build_framework "$FW_FOREIGN" 14.0 "$PCM2TEXT_CMLX_INSTALL_NAME" "$WORK/cmlx-foreign.c" \
  -L "$FAKE_LIBS" -lfake \
  || { echo "foreign framework failed" >&2; exit 2; }
FW_XKCP="$WORK/fw-xkcp.framework"
build_framework "$FW_XKCP" 14.0 "$PCM2TEXT_CMLX_INSTALL_NAME" "$WORK/cmlx-xkcp.c" \
  || { echo "xkcp framework failed" >&2; exit 2; }
FW_UNIVERSAL="$WORK/fw-universal.framework"
mkdir -p "$FW_UNIVERSAL/Versions/A"
"$CC" -dynamiclib -target arm64-apple-macos14.0 -install_name "$PCM2TEXT_CMLX_INSTALL_NAME" \
  -o "$WORK/cmlx-arm64" "$WORK/cmlx.c" >/dev/null 2>&1 \
  || { echo "framework arm64 slice failed" >&2; exit 2; }
"$CC" -dynamiclib -target x86_64-apple-macos14.0 -install_name "$PCM2TEXT_CMLX_INSTALL_NAME" \
  -o "$WORK/cmlx-x86_64" "$WORK/cmlx.c" >/dev/null 2>&1 \
  || { echo "framework x86_64 slice failed" >&2; exit 2; }
"$REAL_LIPO" -create "$WORK/cmlx-arm64" "$WORK/cmlx-x86_64" \
  -output "$FW_UNIVERSAL/Versions/A/Cmlx" >/dev/null 2>&1 \
  || { echo "universal framework lipo failed" >&2; exit 2; }
finish_framework_files "$FW_UNIVERSAL" || { echo "universal framework layout failed" >&2; exit 2; }
sign_path "$FW_UNIVERSAL"
FW_UNSIGNED="$WORK/fw-unsigned.framework"
cp -R "$FW" "$FW_UNSIGNED"
codesign --remove-signature "$FW_UNSIGNED" >/dev/null 2>&1 \
  || { echo "cannot strip framework fixture signature" >&2; exit 2; }
FW_SYMLINK="$WORK/fw-symlink.framework"
ln -s "$FW" "$FW_SYMLINK"

# Span dylib variants.
SPAN_14="$WORK/span-14"
build_span_source "$SPAN_14" "$WORK/span.c" 14.0 \
  || { echo "span 14 fixture failed" >&2; exit 2; }
SPAN_141="$WORK/span-141"
build_span_source "$SPAN_141" "$WORK/span.c" 14.1 \
  || { echo "span 14.1 fixture failed" >&2; exit 2; }
SPAN_15="$WORK/span-15"
build_span_source "$SPAN_15" "$WORK/span.c" 15.0 \
  || { echo "span 15 fixture failed" >&2; exit 2; }
SPAN_X86="$WORK/span-x86"
"$CC" -dynamiclib -target x86_64-apple-macos14.0 -install_name "$SPAN_INSTALL" \
  -o "$SPAN_X86" "$WORK/span.c" >/dev/null 2>&1 \
  || { echo "span x86_64 fixture failed" >&2; exit 2; }
sign_path "$SPAN_X86"
SPAN_UNIVERSAL="$WORK/span-universal"
"$REAL_LIPO" -create "$SPAN" "$SPAN_X86" -output "$SPAN_UNIVERSAL" >/dev/null 2>&1 \
  || { echo "universal span fixture failed" >&2; exit 2; }
sign_path "$SPAN_UNIVERSAL"
SPAN_ABS_RPATH="$WORK/span-abs-rpath"
build_span_source "$SPAN_ABS_RPATH" "$WORK/span.c" 14.0 -Wl,-rpath,"$LEGACY_RPATH" \
  || { echo "span abs-rpath fixture failed" >&2; exit 2; }
SPAN_REL_RPATH="$WORK/span-rel-rpath"
cp "$SPAN" "$SPAN_REL_RPATH"
install_name_tool -add_rpath '@loader_path' "$SPAN_REL_RPATH" >/dev/null 2>&1 \
  || { echo "span relative-rpath add failed" >&2; exit 2; }
sign_path "$SPAN_REL_RPATH"
SPAN_FOREIGN="$WORK/span-foreign"
build_span_source "$SPAN_FOREIGN" "$WORK/span-foreign.c" 14.0 -L "$FAKE_LIBS" -lfake \
  || { echo "span foreign-dep fixture failed" >&2; exit 2; }
SPAN_XKCP="$WORK/span-xkcp"
build_span_source "$SPAN_XKCP" "$WORK/span-xkcp.c" 14.0 \
  || { echo "span xkcp fixture failed" >&2; exit 2; }
SPAN_UNSIGNED="$WORK/span-unsigned"
cp "$SPAN" "$SPAN_UNSIGNED"
codesign --remove-signature "$SPAN_UNSIGNED" >/dev/null 2>&1 \
  || { echo "cannot strip span fixture signature" >&2; exit 2; }
SPAN_SYMLINK="$WORK/span-symlink"
ln -s "$SPAN" "$SPAN_SYMLINK"

# Sidecar directory variants.
LIBS_EXTRA="$WORK/libs-extra"
cp -R "$LIBS" "$LIBS_EXTRA"
printf 'extra\n' > "$LIBS_EXTRA/readme.txt"
LIBS_OLD="$WORK/libs-old-sidecars"
cp -R "$LIBS" "$LIBS_OLD"
printf 'legacy\n' > "$LIBS_OLD/libtranscribe.dylib"
printf 'legacy\n' > "$LIBS_OLD/libggml.dylib"
LIBS_OLD_GGML="$WORK/libs-old-libggml"
cp -R "$LIBS" "$LIBS_OLD_GGML"
printf 'legacy\n' > "$LIBS_OLD_GGML/libggml.dylib"
LIBS_NO_FRAMEWORK="$WORK/libs-no-framework"
mkdir -p "$LIBS_NO_FRAMEWORK"
cp "$SPAN" "$LIBS_NO_FRAMEWORK/libswiftCompatibilitySpan.dylib"
LIBS_NO_SPAN="$WORK/libs-no-span"
mkdir -p "$LIBS_NO_SPAN"
cp -R "$FW" "$LIBS_NO_SPAN/Cmlx.framework"
LIBS_BAD_FRAMEWORK="$WORK/libs-bad-framework"
mkdir -p "$LIBS_BAD_FRAMEWORK"
cp -R "$FW_MISSING_METALLIB" "$LIBS_BAD_FRAMEWORK/Cmlx.framework"
cp "$SPAN" "$LIBS_BAD_FRAMEWORK/libswiftCompatibilitySpan.dylib"
LIBS_SYMLINK="$WORK/libs-symlink"
ln -s "$LIBS" "$LIBS_SYMLINK"

# App variants.
make_app() { # <app> <helper> <libs>
  local app="$1" helper="$2" libs="$3"
  mkdir -p "$app/Contents/Resources"
  cp "$helper" "$app/Contents/Resources/pcm2text"
  chmod 0755 "$app/Contents/Resources/pcm2text"
  cp -R "$libs" "$app/Contents/Resources/pcm2text-libs"
}
APP_GOOD="$WORK/app-good"
make_app "$APP_GOOD" "$GOOD" "$LIBS"
APP_EMPTY="$WORK/app-empty"
mkdir -p "$APP_EMPTY"
APP_BAD_HELPER="$WORK/app-bad-helper"
make_app "$APP_BAD_HELPER" "$MINOS13" "$LIBS"
APP_BAD_LIBS="$WORK/app-bad-libs"
make_app "$APP_BAD_LIBS" "$GOOD" "$LIBS"
printf 'legacy\n' > "$APP_BAD_LIBS/Contents/Resources/pcm2text-libs/libtranscribe.dylib"
APP_BAD_FRAMEWORK="$WORK/app-bad-framework"
make_app "$APP_BAD_FRAMEWORK" "$GOOD" "$LIBS"
rm -rf "$APP_BAD_FRAMEWORK/Contents/Resources/pcm2text-libs/Cmlx.framework"
cp -R "$FW_MISSING_METALLIB" "$APP_BAD_FRAMEWORK/Contents/Resources/pcm2text-libs/Cmlx.framework"

# Build-helper --verify-only staging directory.
GOOD_STAGE="$WORK/stage-good"
mkdir -p "$GOOD_STAGE/pcm2text-libs"
cp "$GOOD" "$GOOD_STAGE/pcm2text"
chmod 0755 "$GOOD_STAGE/pcm2text"
cp -R "$FW" "$GOOD_STAGE/pcm2text-libs/Cmlx.framework"
cp "$SPAN" "$GOOD_STAGE/pcm2text-libs/libswiftCompatibilitySpan.dylib"

# ---- low-level verify-r4 checks ---------------------------------------------
echo "==> verify-r4 low-level checks"

run_r4 pcm2text_normalize_archs "  arm64   x86_64 "
CASES=$((CASES + 1))
if [ "$R4_RC" -eq 0 ] && [ "$R4_STDOUT" = "arm64 x86_64" ]; then
  ok "pcm2text_normalize_archs collapses and trims arch lists"
else
  bad "pcm2text_normalize_archs collapses and trims arch lists (got '$R4_STDOUT')"
fi
run_r4 pcm2text_normalize_archs "arm64"
CASES=$((CASES + 1))
if [ "$R4_RC" -eq 0 ] && [ "$R4_STDOUT" = "arm64" ]; then
  ok "pcm2text_normalize_archs keeps a single arch"
else
  bad "pcm2text_normalize_archs keeps a single arch (got '$R4_STDOUT')"
fi

run_r4 pcm2text_version_le 14.0 14.0; expect_check_pass "version_le 14.0 <= 14.0"
run_r4 pcm2text_version_le 13.5 14.0; expect_check_pass "version_le 13.5 <= 14.0"
run_r4 pcm2text_version_le 14 14.0; expect_check_pass "version_le 14 <= 14.0"
run_r4 pcm2text_version_le 14.1 14.0; expect_check_fail "version_le rejects 14.1 > 14.0" ""
run_r4 pcm2text_version_le 15.0 14.0; expect_check_fail "version_le rejects 15.0 > 14.0" ""
run_r4 pcm2text_version_le "" 14.0; expect_check_fail "version_le rejects empty version" ""
run_r4 pcm2text_version_le 14.0 ""; expect_check_fail "version_le rejects empty max" ""

run_r4 pcm2text_minos_pairs "$GOOD"; expect_check_pass "minos_pairs reads single-arch helper"
CASES=$((CASES + 1))
if grep -qE '(default|arm64) 14\.0' "$R4_SUB"; then
  ok "minos_pairs reports minos 14.0 for arm64 helper"
else
  bad "minos_pairs reports minos 14.0 for arm64 helper (got '$R4_STDOUT')"
fi
run_r4 pcm2text_arch_minos "$GOOD" arm64
CASES=$((CASES + 1))
if [ "$R4_RC" -eq 0 ] && [ "$R4_STDOUT" = "14.0" ]; then
  ok "arch_minos returns 14.0 for arm64 helper"
else
  bad "arch_minos returns 14.0 for arm64 helper (rc=$R4_RC, got '$R4_STDOUT')"
fi
run_r4 pcm2text_arch_minos "$WORK/text" arm64; expect_check_fail "arch_minos fails when no minos are reported" ""

run_r4 pcm2text_check_minos "$GOOD" arm64; expect_check_pass "check_minos arm64 14.0 passes"
run_r4 pcm2text_check_minos "$MINOS13" arm64; expect_check_fail "check_minos rejects minos 13.0" "minos is not 14.0: arm64=13.0"
run_r4 pcm2text_check_minos "$MINOS15" arm64; expect_check_fail "check_minos rejects minos 15.0" "minos is not 14.0: arm64=15.0"
run_r4 pcm2text_check_minos "$UNIVERSAL" arm64 x86_64; expect_check_pass "check_minos acceptance both universal slices at 14.0"
run_r4 pcm2text_check_minos "$UNIVERSAL_MIXED" arm64 x86_64; expect_check_fail "check_minos rejects mixed universal minos" "x86_64=13.0"
run_r4 pcm2text_check_minos "$UNIVERSAL" i386; expect_check_fail "check_minos reports missing slice" "missing minos for slice(s): i386"
run_r4 pcm2text_check_minos "$WORK/text" arm64; expect_check_fail "check_minos rejects non-Mach-O text" "vtool -show-build reported no minos"

run_r4 pcm2text_check_span_minos "$SPAN"; expect_check_pass "check_span_minos accepts minos 11.0"
run_r4 pcm2text_check_span_minos "$SPAN_14"; expect_check_pass "check_span_minos accepts minos 14.0"
run_r4 pcm2text_check_span_minos "$SPAN_141"; expect_check_fail "check_span_minos rejects minos 14.1" "minos exceeds 14.0: arm64=14.1"
run_r4 pcm2text_check_span_minos "$SPAN_15"; expect_check_fail "check_span_minos rejects minos 15.0" "minos exceeds 14.0: arm64=15.0"

run_r4 pcm2text_check_arm64_only "$GOOD"; expect_check_pass "check_arm64_only accepts arm64 helper"
run_r4 pcm2text_check_arm64_only "$UNIVERSAL"; expect_check_fail "check_arm64_only rejects universal helper" "x86_64 slice present (must be arm64-only)"
run_r4 pcm2text_check_arm64_only "$X86_ONLY"; expect_check_fail "check_arm64_only rejects x86_64-only helper" "x86_64 slice present (must be arm64-only)"
run_r4 pcm2text_check_arm64_only "$ARM64E"; expect_check_fail "check_arm64_only rejects arm64e-only helper" "expected only arm64 slice (lipo -archs: arm64e)"
run_r4 pcm2text_check_arm64_only "$WORK/text"; expect_check_fail "check_arm64_only reports lipo failure on text" "lipo -archs failed"

run_r4 pcm2text_check_has_arm64 "$GOOD"; expect_check_pass "check_has_arm64 accepts arm64 helper"
run_r4 pcm2text_check_has_arm64 "$UNIVERSAL"; expect_check_pass "check_has_arm64 accepts universal arm64+x86_64"
run_r4 pcm2text_check_has_arm64 "$X86_ONLY"; expect_check_fail "check_has_arm64 rejects x86_64-only" "arm64 slice missing"
run_r4 pcm2text_check_has_arm64 "$ARM64E"; expect_check_fail "check_has_arm64 rejects arm64e-only" "arm64 slice missing"

run_r4 pcm2text_rpaths "$GOOD"
CASES=$((CASES + 1))
if [ "$R4_RC" -eq 0 ] && [ "$R4_STDOUT" = "$PCM2TEXT_HELPER_RPATH" ]; then
  ok "rpaths prints the single helper rpath"
else
  bad "rpaths prints the single helper rpath (got '$R4_STDOUT')"
fi
run_r4 pcm2text_check_rpaths "$GOOD" main; expect_check_pass "check_rpaths main accepts helper rpath"
run_r4 pcm2text_check_rpaths "$NO_RPATH" main; expect_check_fail "check_rpaths main rejects missing rpath" "missing rpath @executable_path/pcm2text-libs"
run_r4 pcm2text_check_rpaths "$BAD_RPATH" main; expect_check_fail "check_rpaths main rejects absolute rpath" "unexpected rpath(s): /opt/build-toolchain/lib"
run_r4 pcm2text_check_rpaths "$EXTRA_RPATH" main; expect_check_fail "check_rpaths main rejects extra rpath" "unexpected rpath(s): @loader_path"
run_r4 pcm2text_check_rpaths "$FW/Versions/A/Cmlx" sidecar; expect_check_pass "check_rpaths sidecar accepts framework binary without rpath"
run_r4 pcm2text_check_rpaths "$SPAN" sidecar; expect_check_pass "check_rpaths sidecar accepts span without rpath"
run_r4 pcm2text_check_rpaths "$SPAN_REL_RPATH" sidecar; expect_check_pass "check_rpaths sidecar accepts relative @loader_path rpath"
run_r4 pcm2text_check_rpaths "$SPAN_ABS_RPATH" sidecar; expect_check_fail "check_rpaths sidecar rejects absolute rpath" "build-machine rpath(s): /opt/build-toolchain/lib"
run_r4 pcm2text_check_rpaths "$FW_ABS_RPATH/Versions/A/Cmlx" sidecar; expect_check_fail "check_rpaths sidecar rejects framework absolute rpath" "build-machine rpath(s): /opt/build-toolchain/lib"

run_r4 pcm2text_otool_deps "$GOOD"; expect_check_pass "otool_deps lists helper dependencies"
CASES=$((CASES + 1))
if grep -qF '@rpath/Cmlx.framework/Versions/A/Cmlx' "$R4_SUB" && grep -qF '@rpath/libswiftCompatibilitySpan.dylib' "$R4_SUB"; then
  ok "otool_deps includes both @rpath sidecars"
else
  bad "otool_deps includes both @rpath sidecars (got '$R4_STDOUT')"
fi
run_r4 pcm2text_check_otool "$GOOD" main; expect_check_pass "check_otool main accepts system + Cmlx + span"
run_r4 pcm2text_check_otool "$EXEC_DEPS" main; expect_check_pass "check_otool main accepts @executable_path sidecar dependency form"
run_r4 pcm2text_check_otool "$FOREIGN_DEP" main; expect_check_fail "check_otool main rejects foreign dependency" "non-system dependencies: @rpath/libfake.dylib"
run_r4 pcm2text_check_otool "$NO_CMLX" main; expect_check_fail "check_otool main reports missing Cmlx" "missing required dependency: Cmlx.framework/Versions/A/Cmlx"
run_r4 pcm2text_check_otool "$NO_SPAN" main; expect_check_fail "check_otool main reports missing span" "missing required dependency: libswiftCompatibilitySpan.dylib"
run_r4 pcm2text_check_otool "$FW/Versions/A/Cmlx" cmlx; expect_check_pass "check_otool cmlx accepts framework binary"
run_r4 pcm2text_check_otool "$FW_FOREIGN/Versions/A/Cmlx" cmlx; expect_check_fail "check_otool cmlx rejects foreign dependency" "non-system dependencies: @rpath/libfake.dylib"
run_r4 pcm2text_check_otool "$SPAN" dylib; expect_check_pass "check_otool dylib accepts span"
run_r4 pcm2text_check_otool "$SPAN_FOREIGN" dylib; expect_check_fail "check_otool dylib rejects foreign dependency" "non-system dependencies: @rpath/libfake.dylib"
run_r4 pcm2text_check_otool "$WORK/text" main; expect_check_fail "check_otool rejects non-Mach-O text" "otool -L listed no dependencies"

run_r4 pcm2text_check_install_name "$FW/Versions/A/Cmlx" "$PCM2TEXT_CMLX_INSTALL_NAME"; expect_check_pass "check_install_name accepts Cmlx framework id"
run_r4 pcm2text_check_install_name "$FW_WRONG_INSTALL/Versions/A/Cmlx" "$PCM2TEXT_CMLX_INSTALL_NAME"; expect_check_fail "check_install_name rejects wrong id" "install name @rpath/libwrong.dylib != @rpath/Cmlx.framework/Versions/A/Cmlx"
run_r4 pcm2text_check_install_name "$SPAN" "$SPAN_INSTALL"; expect_check_pass "check_install_name accepts span id"

run_r4 pcm2text_check_symbols "$GOOD"; expect_check_pass "check_symbols accepts helper without XKCP symbols"
run_r4 pcm2text_check_symbols "$XKCP_HELPER"; expect_check_fail "check_symbols rejects XKCP symbol" "forbidden XKCP/Keccak/Kangaroo/FIPS202 symbol(s)"
run_r4 pcm2text_check_symbols "$KANGAROO_HELPER"; expect_check_fail "check_symbols rejects Kangaroo symbol" "forbidden XKCP/Keccak/Kangaroo/FIPS202 symbol(s)"
run_r4 pcm2text_check_symbols "$LOWER_XKCP_HELPER"; expect_check_fail "check_symbols matches lowercase xkcp" "forbidden XKCP/Keccak/Kangaroo/FIPS202 symbol(s)"
run_r4 pcm2text_check_symbols "$FW_XKCP/Versions/A/Cmlx"; expect_check_fail "check_symbols rejects framework Keccak symbol" "forbidden XKCP/Keccak/Kangaroo/FIPS202 symbol(s)"
run_r4 pcm2text_check_symbols "$SPAN_XKCP"; expect_check_fail "check_symbols rejects span FIPS202 symbol" "forbidden XKCP/Keccak/Kangaroo/FIPS202 symbol(s)"
run_r4 pcm2text_check_symbols "$WORK/does-not-exist"; expect_check_fail "check_symbols reports nm failure" "nm failed"
run_r4 pcm2text_check_build_paths "$GOOD"; expect_check_pass "check_build_paths accepts helper without STAB paths"
run_r4 pcm2text_check_build_paths "$DEBUG_PATH_HELPER"; expect_check_fail "check_build_paths rejects debug STAB source paths" "build-host absolute path(s) in symbols"

run_r4 pcm2text_check_strings "$GOOD"; expect_check_pass "check_strings accepts all required markers"
run_r4 pcm2text_check_strings "$MISSING_MARKER"; expect_check_fail "check_strings reports missing marker" "missing marker '{\"status\":\"loading model\"}'"
run_r4 pcm2text_check_strings "$FORBIDDEN_STUB"; expect_check_fail "check_strings rejects PCM2TEXT_STUB_ marker" "contains forbidden marker 'PCM2TEXT_STUB_'"
run_r4 pcm2text_check_strings "$FORBIDDEN_PREBUILT"; expect_check_fail "check_strings rejects prebuilt-dlopen marker" "contains forbidden marker 'prebuilt-dlopen'"
run_r4 pcm2text_check_strings "$WORK/text"; expect_check_fail "check_strings reports missing markers on text" "missing marker 'pcm2text - local transcription helper (loopback only)'"

run_r4 pcm2text_framework_binary "$FW"
CASES=$((CASES + 1))
if [ "$R4_RC" -eq 0 ] && [ "$R4_STDOUT" = "$FW/Versions/A/Cmlx" ]; then
  ok "framework_binary finds Versions/A/Cmlx"
else
  bad "framework_binary finds Versions/A/Cmlx (got '$R4_STDOUT')"
fi
run_r4 pcm2text_framework_binary "$FW_FLAT"
CASES=$((CASES + 1))
if [ "$R4_RC" -eq 0 ] && [ "$R4_STDOUT" = "$FW_FLAT/Cmlx" ]; then
  ok "framework_binary finds flat Cmlx"
else
  bad "framework_binary finds flat Cmlx (got '$R4_STDOUT')"
fi
run_r4 pcm2text_framework_binary "$FW_MISSING_BIN"; expect_check_fail "framework_binary fails when binary is absent" ""

run_r4 pcm2text_framework_metallib "$FW"
CASES=$((CASES + 1))
if [ "$R4_RC" -eq 0 ] && [ "$R4_STDOUT" = "$FW/Versions/A/Resources/default.metallib" ]; then
  ok "framework_metallib finds Versions/A/Resources/default.metallib"
else
  bad "framework_metallib finds Versions/A/Resources/default.metallib (got '$R4_STDOUT')"
fi
run_r4 pcm2text_framework_metallib "$FW_FLAT"
CASES=$((CASES + 1))
if [ "$R4_RC" -eq 0 ] && [ "$R4_STDOUT" = "$FW_FLAT/Resources/default.metallib" ]; then
  ok "framework_metallib finds flat Resources/default.metallib"
else
  bad "framework_metallib finds flat Resources/default.metallib (got '$R4_STDOUT')"
fi
run_r4 pcm2text_framework_metallib "$FW_MISSING_METALLIB"; expect_check_fail "framework_metallib fails when missing" ""
run_r4 pcm2text_framework_metallib "$FW_EMPTY_METALLIB"; expect_check_fail "framework_metallib fails when empty" ""

run_r4 pcm2text_check_framework_layout "$FW"; expect_check_pass "framework layout accepts standard framework"
run_r4 pcm2text_check_framework_layout "$FW_FLAT"; expect_check_pass "framework layout accepts flat framework"
run_r4 pcm2text_check_framework_layout "$FW_MISSING_INFO"; expect_check_fail "framework layout reports missing Info.plist" "missing:Info.plist"
run_r4 pcm2text_check_framework_layout "$FW_MISSING_METALLIB"; expect_check_fail "framework layout reports missing metallib" "missing:Resources/default.metallib"
run_r4 pcm2text_check_framework_layout "$FW_EMPTY_METALLIB"; expect_check_fail "framework layout reports empty metallib" "missing:Resources/default.metallib"
run_r4 pcm2text_check_framework_layout "$FW_HEADERS"; expect_check_fail "framework layout rejects Headers" "present:Headers"
run_r4 pcm2text_check_framework_layout "$FW_MODULES"; expect_check_fail "framework layout rejects Modules" "present:Modules"
run_r4 pcm2text_check_framework_layout "$FW_PRIVATE_HEADERS"; expect_check_fail "framework layout rejects PrivateHeaders" "present:PrivateHeaders"
run_r4 pcm2text_check_framework_layout "$WORK/does-not-exist"; expect_check_fail "framework layout reports missing directory" "framework directory missing"

run_r4 pcm2text_libs_entry_matches "$GOOD" "$GOOD"; expect_check_pass "libs_entry_matches identical files"
cp "$GOOD" "$WORK/good-copy"
run_r4 pcm2text_libs_entry_matches "$GOOD" "$WORK/good-copy"; expect_check_pass "libs_entry_matches copied files"
printf 'different\n' > "$WORK/good-different"
run_r4 pcm2text_libs_entry_matches "$GOOD" "$WORK/good-different"; expect_check_fail "libs_entry_matches rejects differing files" ""
run_r4 pcm2text_libs_entry_matches "$FW" "$FW"; expect_check_pass "libs_entry_matches identical directories"
run_r4 pcm2text_libs_entry_matches "$FW" "$FW_MISSING_INFO"; expect_check_fail "libs_entry_matches rejects differing directories" ""
run_r4 pcm2text_libs_entry_matches "$GOOD" "$FW"; expect_check_fail "libs_entry_matches rejects file vs directory" ""

run_r4 pcm2text_report_failure "fixture label" dist "failure message" "fixture hint"
expect_r4_fail "report_failure dist emits BAD with hint" "BAD   fixture label failure message fixture hint"
run_r4 pcm2text_report_failure "fixture label" payload "failure message" "fixture hint"
expect_r4_fail "report_failure payload emits gate2 with hint" "gate2 fixture label failure message | fixture hint" gate2

# ---- high-level verify-r4 checks --------------------------------------------
echo "==> verify-r4 check_pcm2text_binary"
run_r4 check_pcm2text_binary "$GOOD" "fixture helper" dist
expect_r4_pass "arm64 minos-14 signed helper with sidecars passes"
run_r4 check_pcm2text_binary "$UNIVERSAL" "fixture helper" dist
expect_r4_fail "universal helper is rejected" "failed the arm64-only architecture check" BAD "x86_64 slice present"
run_r4 check_pcm2text_binary "$X86_ONLY" "fixture helper" dist
expect_r4_fail "x86_64-only helper is rejected" "failed the arm64-only architecture check" BAD "x86_64 slice present"
run_r4 check_pcm2text_binary "$ARM64E" "fixture helper" dist
expect_r4_fail "arm64e-only helper is rejected" "failed the arm64-only architecture check" BAD "expected only arm64 slice"
run_r4 check_pcm2text_binary "$MINOS13" "fixture helper" dist
expect_r4_fail "minos 13.0 helper is rejected" "failed the minos == 14.0 check" BAD "minos is not 14.0: arm64=13.0"
run_r4 check_pcm2text_binary "$MINOS15" "fixture helper" dist
expect_r4_fail "minos 15.0 helper is rejected" "failed the minos == 14.0 check" BAD "minos is not 14.0: arm64=15.0"
run_r4 check_pcm2text_binary "$NO_RPATH" "fixture helper" dist
expect_r4_fail "helper without rpath is rejected" "failed the rpath check" BAD "missing rpath @executable_path/pcm2text-libs"
run_r4 check_pcm2text_binary "$BAD_RPATH" "fixture helper" dist
expect_r4_fail "helper with build-machine rpath is rejected" "failed the rpath check" BAD "unexpected rpath(s): /opt/build-toolchain/lib"
run_r4 check_pcm2text_binary "$EXTRA_RPATH" "fixture helper" dist
expect_r4_fail "helper with extra rpath is rejected" "failed the rpath check" BAD "unexpected rpath(s): @loader_path"
run_r4 check_pcm2text_binary "$FOREIGN_DEP" "fixture helper" dist
expect_r4_fail "helper with foreign dependency is rejected" "failed the otool -L check" BAD "non-system dependencies"
run_r4 check_pcm2text_binary "$NO_CMLX" "fixture helper" dist
expect_r4_fail "helper missing Cmlx is rejected" "failed the otool -L check" BAD "missing required dependency: Cmlx.framework/Versions/A/Cmlx"
run_r4 check_pcm2text_binary "$NO_SPAN" "fixture helper" dist
expect_r4_fail "helper missing span dylib is rejected" "failed the otool -L check" BAD "missing required dependency: libswiftCompatibilitySpan.dylib"
run_r4 check_pcm2text_binary "$XKCP_HELPER" "fixture helper" dist
expect_r4_fail "helper with XKCP symbol is rejected" "failed the symbol check" BAD "forbidden XKCP/Keccak/Kangaroo/FIPS202 symbol(s)"
run_r4 check_pcm2text_binary "$DEBUG_PATH_HELPER" "fixture helper" dist
expect_r4_fail "helper with build-host STAB paths is rejected" "failed the build-path check" BAD "build-host absolute path(s) in symbols"
run_r4 check_pcm2text_binary "$MISSING_MARKER" "fixture helper" dist
expect_r4_fail "helper missing required marker is rejected" "failed the marker check" BAD "missing marker '{\"status\":\"loading model\"}'"
run_r4 check_pcm2text_binary "$FORBIDDEN_STUB" "fixture helper" dist
expect_r4_fail "helper carrying stub marker is rejected" "failed the marker check" BAD "contains forbidden marker 'PCM2TEXT_STUB_'"
run_r4 check_pcm2text_binary "$FORBIDDEN_PREBUILT" "fixture helper" dist
expect_r4_fail "helper carrying prebuilt-dlopen marker is rejected" "failed the marker check" BAD "contains forbidden marker 'prebuilt-dlopen'"
run_r4 check_pcm2text_binary "$UNSIGNED" "fixture helper" dist
expect_r4_fail "unsigned helper is rejected" "fails codesign --verify --strict" BAD "run ./packaging/build-engine.sh"
run_r4 check_pcm2text_binary "$NOEXEC" "fixture helper" dist
expect_r4_fail "non-executable helper is rejected" "is not executable" BAD "run ./packaging/build-engine.sh"
run_r4 check_pcm2text_binary "$WORK/does-not-exist" "fixture helper" dist
expect_r4_fail "missing helper is rejected" "is missing" BAD "run ./packaging/build-engine.sh"
run_r4 check_pcm2text_binary "$EXEC_DEPS" "fixture helper" dist
expect_r4_pass "helper using @executable_path dependency form passes"
run_r4 check_pcm2text_binary "$WORK/does-not-exist" "payload helper" payload
expect_r4_fail "payload severity reports missing helper through gate 2" "payload helper is missing" gate2 "rebuild with ./packaging/build-installer.sh --build-app"
run_r4 check_pcm2text_binary "$MINOS13" "payload helper" payload
expect_r4_fail "payload severity reports minos through gate 2" "payload helper failed the minos == 14.0 check" gate2 "rebuild with ./packaging/build-installer.sh --build-app"
run_r4 check_pcm2text_binary "$FORBIDDEN_STUB" "payload helper" payload
expect_r4_fail "payload severity reports markers through gate 2" "payload helper failed the marker check" gate2 "rebuild with ./packaging/build-installer.sh --build-app"

echo "==> verify-r4 check_pcm2text_framework"
run_r4 check_pcm2text_framework "$FW" "fixture framework" dist
expect_r4_pass "standard signed arm64 minos-14 framework passes"
run_r4 check_pcm2text_framework "$WORK/does-not-exist" "fixture framework" dist
expect_r4_fail "missing framework is rejected" "fixture framework is missing"
run_r4 check_pcm2text_framework "$FW_SYMLINK" "fixture framework" dist
expect_r4_fail "symlink framework directory is rejected" "fixture framework is missing"
run_r4 check_pcm2text_framework "$FW_MISSING_INFO" "fixture framework" dist
expect_r4_fail "framework missing Info.plist is rejected" "failed the framework layout check" BAD "missing:Info.plist"
run_r4 check_pcm2text_framework "$FW_MISSING_METALLIB" "fixture framework" dist
expect_r4_fail "framework missing metallib is rejected" "failed the framework layout check" BAD "missing:Resources/default.metallib"
run_r4 check_pcm2text_framework "$FW_HEADERS" "fixture framework" dist
expect_r4_fail "framework with Headers is rejected" "failed the framework layout check" BAD "present:Headers"
run_r4 check_pcm2text_framework "$FW_MODULES" "fixture framework" dist
expect_r4_fail "framework with Modules is rejected" "failed the framework layout check" BAD "present:Modules"
run_r4 check_pcm2text_framework "$FW_MISSING_BIN" "fixture framework" dist
expect_r4_fail "framework without Cmlx binary is rejected" "has no Cmlx binary"
run_r4 check_pcm2text_framework "$FW_UNSIGNED" "fixture framework" dist
expect_r4_fail "unsigned framework is rejected" "fails codesign --verify --strict"
run_r4 check_pcm2text_framework "$FW_UNIVERSAL" "fixture framework" dist
expect_r4_fail "universal framework is rejected" "failed the arm64-only architecture check" BAD "x86_64 slice present"
run_r4 check_pcm2text_framework "$FW_MINOS13" "fixture framework" dist
expect_r4_fail "minos 13.0 framework is rejected" "failed the minos == 14.0 check" BAD "minos is not 14.0: arm64=13.0"
run_r4 check_pcm2text_framework "$FW_WRONG_INSTALL" "fixture framework" dist
expect_r4_fail "framework with wrong install name is rejected" "failed the install name check" BAD "install name @rpath/libwrong.dylib"
run_r4 check_pcm2text_framework "$FW_ABS_RPATH" "fixture framework" dist
expect_r4_fail "framework with absolute rpath is rejected" "failed the rpath check" BAD "build-machine rpath(s): /opt/build-toolchain/lib"
run_r4 check_pcm2text_framework "$FW_FOREIGN" "fixture framework" dist
expect_r4_fail "framework with foreign dependency is rejected" "failed the otool -L check" BAD "non-system dependencies: @rpath/libfake.dylib"
run_r4 check_pcm2text_framework "$FW_XKCP" "fixture framework" dist
expect_r4_fail "framework with Keccak symbol is rejected" "failed the symbol check" BAD "forbidden XKCP/Keccak/Kangaroo/FIPS202 symbol(s)"
run_r4 check_pcm2text_framework "$FW_MINOS13" "payload framework" payload
expect_r4_fail "payload severity reports framework minos through gate 2" "payload framework failed the minos == 14.0 check" gate2 "rebuild with ./packaging/build-installer.sh --build-app"

echo "==> verify-r4 check_pcm2text_span_dylib"
run_r4 check_pcm2text_span_dylib "$SPAN" "fixture span" dist
expect_r4_pass "signed arm64 minos-11 span dylib passes"
run_r4 check_pcm2text_span_dylib "$SPAN_14" "fixture span" dist
expect_r4_pass "arm64 minos-14 span dylib passes"
run_r4 check_pcm2text_span_dylib "$SPAN_UNIVERSAL" "fixture span" dist
expect_r4_fail "universal arm64+x86_64 span dylib is rejected" "failed the arm64-only architecture check" BAD "x86_64 slice present"
run_r4 check_pcm2text_span_dylib "$SPAN_REL_RPATH" "fixture span" dist
expect_r4_pass "span with relative @loader_path rpath passes"
run_r4 check_pcm2text_span_dylib "$WORK/does-not-exist" "fixture span" dist
expect_r4_fail "missing span is rejected" "fixture span is missing"
run_r4 check_pcm2text_span_dylib "$SPAN_SYMLINK" "fixture span" dist
expect_r4_fail "symlink span dylib is rejected" "fixture span is missing"
run_r4 check_pcm2text_span_dylib "$SPAN_UNSIGNED" "fixture span" dist
expect_r4_fail "unsigned span is rejected" "fails codesign --verify --strict"
run_r4 check_pcm2text_span_dylib "$SPAN_X86" "fixture span" dist
expect_r4_fail "x86_64-only span is rejected" "failed the arm64-only architecture check" BAD "x86_64 slice present"
run_r4 check_pcm2text_span_dylib "$SPAN_141" "fixture span" dist
expect_r4_fail "span minos 14.1 is rejected" "failed the minos <= 14.0 check" BAD "minos exceeds 14.0: arm64=14.1"
run_r4 check_pcm2text_span_dylib "$SPAN_15" "fixture span" dist
expect_r4_fail "span minos 15.0 is rejected" "failed the minos <= 14.0 check" BAD "minos exceeds 14.0: arm64=15.0"
run_r4 check_pcm2text_span_dylib "$SPAN_ABS_RPATH" "fixture span" dist
expect_r4_fail "span with absolute rpath is rejected" "failed the rpath check" BAD "build-machine rpath(s): /opt/build-toolchain/lib"
run_r4 check_pcm2text_span_dylib "$SPAN_FOREIGN" "fixture span" dist
expect_r4_fail "span with foreign dependency is rejected" "failed the otool -L check" BAD "non-system dependencies: @rpath/libfake.dylib"
run_r4 check_pcm2text_span_dylib "$SPAN_XKCP" "fixture span" dist
expect_r4_fail "span with FIPS202 symbol is rejected" "failed the symbol check" BAD "forbidden XKCP/Keccak/Kangaroo/FIPS202 symbol(s)"
run_r4 check_pcm2text_span_dylib "$SPAN_15" "payload span" payload
expect_r4_fail "payload severity reports span minos through gate 2" "payload span failed the minos <= 14.0 check" gate2 "rebuild with ./packaging/build-installer.sh --build-app"

echo "==> verify-r4 check_pcm2text_libs"
run_r4 check_pcm2text_libs "$LIBS" "fixture sidecars" dist
expect_r4_pass "Cmlx.framework plus span sidecar directory passes"
run_r4 check_pcm2text_libs "$LIBS_EXTRA" "fixture sidecars" dist
expect_r4_fail "unexpected extra entry is rejected" "unexpected-entry:readme.txt"
run_r4 check_pcm2text_libs "$LIBS_OLD" "fixture sidecars" dist
expect_r4_fail "legacy sidecars are rejected" "unexpected-entry:libtranscribe.dylib" BAD "unexpected-entry:libggml.dylib"
run_r4 check_pcm2text_libs "$WORK/does-not-exist" "fixture sidecars" dist
expect_r4_fail "missing sidecar directory is rejected" "directory is missing" BAD "run ./packaging/build-engine.sh"
run_r4 check_pcm2text_libs "$LIBS_SYMLINK" "fixture sidecars" dist
expect_r4_fail "symlink sidecar directory is rejected" "directory is missing"
run_r4 check_pcm2text_libs "$LIBS_NO_FRAMEWORK" "fixture sidecars" dist
expect_r4_fail "missing Cmlx.framework is rejected" "Cmlx.framework is missing"
run_r4 check_pcm2text_libs "$LIBS_NO_SPAN" "fixture sidecars" dist
expect_r4_fail "missing span dylib is rejected" "libswiftCompatibilitySpan.dylib is missing"
run_r4 check_pcm2text_libs "$LIBS_BAD_FRAMEWORK" "fixture sidecars" dist
expect_r4_fail "bad framework inside libs is rejected" "Cmlx.framework failed the framework layout check" BAD "missing:Resources/default.metallib"
run_r4 check_pcm2text_libs "$WORK/does-not-exist" "payload sidecars" payload
expect_r4_fail "payload severity reports missing libs directory through gate 2" "payload sidecars directory is missing" gate2 "rebuild with ./packaging/build-installer.sh --build-app"
run_r4 check_pcm2text_libs "$LIBS_OLD_GGML" "payload sidecars" payload
expect_r4_fail "payload severity reports legacy libggml through gate 2" "payload sidecars has unexpected entries" gate2 "unexpected-entry:libggml.dylib"

echo "==> verify-r4 check_pcm2text_in_app"
run_r4 check_pcm2text_in_app "$APP_GOOD" "fixture app"
expect_r4_pass "app with valid helper and sidecars passes payload severity"
run_r4 check_pcm2text_in_app "$APP_GOOD" "fixture app" dist
expect_r4_pass "app with valid helper and sidecars passes dist severity"
run_r4 check_pcm2text_in_app "$APP_EMPTY" "fixture app"
expect_r4_fail "empty app reports missing helper through gate 2" "fixture app transcription helper is missing" gate2 "fixture app transcription sidecars directory is missing"
run_r4 check_pcm2text_in_app "$APP_BAD_HELPER" "fixture app"
expect_r4_fail "app with bad helper reports gate 2" "fixture app transcription helper failed the minos == 14.0 check" gate2 "rebuild with ./packaging/build-installer.sh --build-app"
run_r4 check_pcm2text_in_app "$APP_BAD_LIBS" "fixture app"
expect_r4_fail "app with legacy sidecar reports gate 2" "fixture app transcription sidecars has unexpected entries" gate2 "unexpected-entry:libtranscribe.dylib"
run_r4 check_pcm2text_in_app "$APP_BAD_FRAMEWORK" "fixture app"
expect_r4_fail "app with bad framework reports gate 2" "fixture app transcription sidecars Cmlx.framework failed the framework layout check" gate2 "rebuild with ./packaging/build-installer.sh --build-app"


echo "==> verify-r4 stage-3 arm64-only app binary and minos checks"
run_r4 check_universal_app_binary "$GOOD" "fixture exe"
expect_r4_pass "check_universal_app_binary accepts arm64-only"
run_r4 check_universal_app_binary "$UNIVERSAL" "fixture exe"
expect_r4_fail "check_universal_app_binary rejects a universal binary" \
  "fixture exe is not arm64-only (lipo -archs: 'x86_64 arm64')" gate2 \
  "build the Release app with ARCHS=arm64 (no x86_64 slice)"
run_r4 check_universal_app_binary "$X86_ONLY" "fixture exe"
expect_r4_fail "check_universal_app_binary rejects an x86_64-only binary" \
  "fixture exe is not arm64-only (lipo -archs: 'x86_64')" gate2
run_r4 check_universal_app_binary "$ARM64E" "fixture exe"
expect_r4_fail "check_universal_app_binary rejects an arm64e-only binary" \
  "fixture exe is missing the arm64 slice (lipo -archs: 'arm64e')" gate2
run_r4 check_universal_app_binary "$WORK/does-not-exist" "fixture exe"
expect_r4_fail "check_universal_app_binary rejects a missing binary" \
  "fixture exe is missing" gate2
run_r4 check_universal_app_binary "$UNIVERSAL" "fixture fw" has-arm64
expect_r4_pass "check_universal_app_binary has-arm64 accepts a universal framework"
run_r4 check_universal_app_binary "$GOOD" "fixture fw" has-arm64
expect_r4_pass "check_universal_app_binary has-arm64 accepts an arm64-only framework"
run_r4 check_universal_app_binary "$X86_ONLY" "fixture fw" has-arm64
expect_r4_fail "check_universal_app_binary has-arm64 rejects an x86_64-only framework" \
  "fixture fw is missing the arm64 slice (lipo -archs: 'x86_64')" gate2

make_minos_app() { # <app> <exe> <helper>
  local app="$1" exe="$2" helper="$3"
  rm -rf "$app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>io.github.lionelsy.d3200bridge</string>
  <key>CFBundleExecutable</key><string>D3200 Bridge</string>
</dict>
</plist>
PLIST
  cp "$exe" "$app/Contents/MacOS/D3200 Bridge"
  if [ -n "$helper" ]; then
    cp "$helper" "$app/Contents/Resources/pcm2blackhole"
  fi
}
MINOS_APP="$WORK/minos-app"
make_minos_app "$MINOS_APP" "$GOOD" "$GOOD"
run_r4 check_release_app_minos "$MINOS_APP" "fixture app"
expect_r4_pass "check_release_app_minos accepts minos-14 app executable and bridge"
run_r4 check_release_app_minos "$MINOS_APP" "fixture app"
CASES=$((CASES + 1))
if grep -qF 'ok    fixture app main executable minos == 14.0' "$R4_OUT" \
   && grep -qF 'ok    fixture app embedded bridge minos == 14.0' "$R4_OUT"; then
  ok "check_release_app_minos reports both minos ok lines"
else
  bad "check_release_app_minos ok lines missing"
  sed 's/^/      /' "$R4_OUT"
fi
make_minos_app "$MINOS_APP" "$MINOS13" "$GOOD"
run_r4 check_release_app_minos "$MINOS_APP" "fixture app"
expect_r4_fail "check_release_app_minos gates a minos-13 app executable" \
  "fixture app main executable minos is '13.0', expected 14.0" gate2 \
  "build with MACOSX_DEPLOYMENT_TARGET=14.0"
make_minos_app "$MINOS_APP" "$GOOD" "$MINOS15"
run_r4 check_release_app_minos "$MINOS_APP" "fixture app"
expect_r4_fail "check_release_app_minos gates a minos-15 embedded bridge" \
  "fixture app embedded bridge minos is '15.0', expected 14.0" gate2
make_minos_app "$MINOS_APP" "$GOOD" "$GOOD"
rm -f "$MINOS_APP/Contents/MacOS/D3200 Bridge"
run_r4 check_release_app_minos "$MINOS_APP" "fixture app"
expect_r4_fail "check_release_app_minos gates a missing app executable" \
  "fixture app main executable is missing" gate2
make_minos_app_without_exe() { # <app>; an Info.plist that lacks CFBundleExecutable
  rm -rf "$1"
  mkdir -p "$1/Contents/MacOS"
  cat > "$1/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict><key>CFBundleIdentifier</key><string>io.github.lionelsy.d3200bridge</string></dict>
</plist>
PLIST
}
make_minos_app_without_exe "$MINOS_APP"
run_r4 check_release_app_minos "$MINOS_APP" "fixture app"
expect_r4_fail "check_release_app_minos gates a plist without CFBundleExecutable" \
  "fixture app has no readable CFBundleExecutable" gate2

# macOS 14/15 plutil reports a missing key on STDOUT ("Could not extract
# value, error: No value at that key path ...") together with exit status 1;
# newer releases print the same error on stderr. With the text on stdout,
# `$(plutil ... || true)` captured it as the value and a plist without
# CFBundleExecutable was reported as a "missing main executable" by the CI
# runner while every newer macOS passed, so the real tool can never reproduce
# that failure locally. The shim restores the stdout behavior everywhere.
make_stdout_error_plutil() { # <dir>
  local dir="$1" real
  real="$(command -v plutil)" || return 1
  mkdir -p "$dir"
  cat > "$dir/plutil" <<SH
#!/bin/bash
# Fake plutil with the macOS 14/15 quirk: -extract of a key the (XML) plist
# does not contain prints the error to STDOUT and exits 1. Everything else is
# delegated to the real tool.
if [ "\$1" = "-extract" ] && ! grep -qF "<key>\$2</key>" "\${!#}"; then
  printf '%s: Could not extract value, error: No value at that key path or invalid key path: %s\n' "\${!#}" "\$2"
  exit 1
fi
exec "$real" "\$@"
SH
  chmod +x "$dir/plutil"
}
FAKE_PLUTIL_DIR="$WORK/fake-plutil"
if ! make_stdout_error_plutil "$FAKE_PLUTIL_DIR"; then
  bad "cannot create the stdout-error plutil shim"
else
  # The shim must really behave like macOS 14/15, or the cases below are vacuous.
  shim_out="$(PATH="$FAKE_PLUTIL_DIR:$PATH" plutil -extract CFBundleExecutable raw -o - "$MINOS_APP/Contents/Info.plist" 2>/dev/null)"
  expect_equal "plutil shim exits 1 for a missing key" "$?" "1"
  CASES=$((CASES + 1))
  if grep -qF 'Could not extract value, error: No value at that key path' <<< "$shim_out"; then
    ok "plutil shim reports a missing key on stdout (macOS 14/15 behavior)"
  else
    bad "plutil shim did not print the missing-key error to stdout (got '$shim_out')"
  fi

  R4_PREPEND_PATH="$FAKE_PLUTIL_DIR"
  run_r4 check_release_app_minos "$MINOS_APP" "fixture app"
  R4_PREPEND_PATH=""
  CASES=$((CASES + 1))
  if [ "$R4_RC" -eq 0 ] \
     && grep -qF 'gate2 fixture app has no readable CFBundleExecutable' "$R4_OUT" \
     && ! grep -qF 'main executable' "$R4_OUT" \
     && ! grep -qF 'Could not extract value' "$R4_OUT" \
     && ! grep -qF 'Could not extract value' "$R4_SUB"; then
    ok "check_release_app_minos reports an unreadable CFBundleExecutable under a stdout-error plutil"
  else
    bad "check_release_app_minos mistook plutil's stdout error text for CFBundleExecutable (rc=$R4_RC)"
    sed 's/^/      /' "$R4_OUT"
    sed 's/^/      /' "$R4_SUB"
  fi

  # Control: with the key present the shim delegates to the real tool.
  make_minos_app "$MINOS_APP" "$GOOD" "$GOOD"
  R4_PREPEND_PATH="$FAKE_PLUTIL_DIR"
  run_r4 check_release_app_minos "$MINOS_APP" "fixture app"
  R4_PREPEND_PATH=""
  expect_r4_pass "check_release_app_minos still accepts a valid app under the plutil shim"
fi
R4_PREPEND_PATH=""

# The same contract for every script that reads a plist: a failed extraction
# is decided by the exit status, never by `|| true`, which would hand the
# macOS 14/15 stdout error text on as the value.
plutil_or_true_hits="$(cd "$ROOT" && grep -nE 'plutil -extract.*\|\| *true' \
  packaging/*.sh packaging/driver-scripts/* packaging/ci/*.sh bridge/*.sh engine/*.sh 2>/dev/null || true)"
CASES=$((CASES + 1))
if [ -z "$plutil_or_true_hits" ]; then
  ok "no packaging/bridge/engine script swallows a failed plutil -extract with '|| true'"
else
  bad "plutil -extract must branch on the exit status, not '|| true': $plutil_or_true_hits"
fi

# Under pipefail, piping into an early-exit grep can report "no match": grep
# -q / -m / -L quit on the first hit and the producer then fails with SIGPIPE
# (grep-pipefail-test.sh reproduces the real-world case). shellcheck flags
# this only since 0.12 (SC2337) and the Homebrew shellcheck on the CI image
# is newer than many local installs, so the pattern is rejected here whatever
# the local shellcheck version: every lint target of run-shellcheck.sh (same
# list) plus the product build/verify scripts, which that gate does not lint.
early_exit_grep_re='(^|[^|&|])\|[[:space:]]*grep[[:space:]]+([^|]*[[:space:]])?(-[A-Za-z]*[qmL][A-Za-z]*|--quiet|--silent|--max-count|--files-without-match)([[:space:]]|=)'
early_exit_grep_hits="$(cd "$ROOT" && grep -nE "$early_exit_grep_re" \
  packaging/embed-debug-helper.sh packaging/verify-license.sh \
  packaging/ci/check-deps-license.sh packaging/ci/check-helper-arch.sh \
  packaging/ci/release-assets.sh packaging/ci/run-packaging-tests.sh \
  packaging/ci/run-shellcheck.sh packaging/tests/engine-helper-test.sh \
  packaging/tests/verify-license-coverage-test.sh packaging/ci/tests/run-*.sh \
  packaging/verify-r4.sh packaging/build-installer.sh packaging/build-driver.sh \
  packaging/build-engine.sh engine/build-helper.sh 2>/dev/null || true)"
CASES=$((CASES + 1))
if [ -z "$early_exit_grep_hits" ]; then
  ok "no linted or product build/verify script pipes into an early-exit grep (shellcheck SC2337)"
else
  bad "grep -q/-m/-L must read from '<<<' or '< <(cmd)', never from a pipe under pipefail: $early_exit_grep_hits"
fi

# ---- build-installer.sh pcm2text embedding / sidecar contract ----------------
echo "==> build-installer pcm2text embedding and sidecar contract"
BUILD_INSTALLER="$ROOT/packaging/build-installer.sh"
BI_FUNCS="$WORK/bi-funcs.sh"
BI_CONSTS="$WORK/bi-consts.sh"
: > "$BI_FUNCS"
: > "$BI_CONSTS"
for bi_fn in load_strings_once normalize_arch_list require_arm64_only_binary \
             require_arm64_slice_binary pcm2text_sidecar_is_dir \
             pcm2text_validate_sidecar_dir pcm2text_libs_entry_matches \
             ensure_adhoc_signed require_pcm2text_helper \
             require_pcm2text_sidecars embed_pcm2text_helper preflight_pcm2text_helper; do
  body="$(extract_func "$BUILD_INSTALLER" "$bi_fn")"
  [ -n "$body" ] || { echo "cannot extract $bi_fn from build-installer.sh" >&2; exit 2; }
  printf '%s\n\n' "$body" >> "$BI_FUNCS"
done
for bi_var in PCM2TEXT_SOURCE PCM2TEXT_MLX PCM2TEXT_CMLX_FRAMEWORK PCM2TEXT_SPAN_DYLIB; do
  grep -m 1 -E "^${bi_var}=" "$BUILD_INSTALLER" >> "$BI_CONSTS" || {
    echo "cannot extract $bi_var from build-installer.sh" >&2
    exit 2
  }
done
awk '/^PCM2TEXT_SIDECARS=\(/ { flag = 1 } flag { print } flag && /^\)[[:space:]]*$/ { exit }' \
  "$BUILD_INSTALLER" >> "$BI_CONSTS"
printf '\n' >> "$BI_CONSTS"

BI_OUT="$WORK/bi.out"
BI_SUB="$WORK/bi-sub.out"
BI_RC=0
BI_PCM2TEXT=""
run_bi() { # <function> [args...]
  : > "$BI_OUT"
  (
    set -uo pipefail
    # shellcheck disable=SC1090
    . "$BI_CONSTS"
    # shellcheck disable=SC1090
    . "$BI_FUNCS"
    PCM2TEXT="$BI_PCM2TEXT"
    # shellcheck disable=SC2034
    LOADED_STRINGS_KEY=""
    # shellcheck disable=SC2034
    LOADED_STRINGS=""
    "$@"
  ) > "$BI_SUB" 2>&1
  BI_RC=$?
}
expect_bi_pass() { # <desc>
  CASES=$((CASES + 1))
  if [ "$BI_RC" -eq 0 ] && [ ! -s "$BI_SUB" ]; then
    ok "$1"
  else
    bad "$1 (rc=$BI_RC)"
    sed 's/^/      /' "$BI_SUB"
  fi
}
expect_bi_fail() { # <desc> <needle>
  CASES=$((CASES + 1))
  if [ "$BI_RC" -ne 0 ] && grep -qF -- "$2" "$BI_SUB"; then
    ok "$1"
  else
    bad "$1 (rc=$BI_RC, need '$2')"
    sed 's/^/      /' "$BI_SUB"
  fi
}

mk_libs() { # <dir> <framework> <span>
  rm -rf "$1"
  mkdir -p "$1"
  cp -R "$2" "$1/Cmlx.framework"
  cp "$3" "$1/libswiftCompatibilitySpan.dylib"
}
make_stage() { # <dir> <helper> <libs>
  local dir="$1" helper="$2" libs="$3"
  rm -rf "$dir"
  mkdir -p "$dir"
  if [ -n "$helper" ]; then
    cp "$helper" "$dir/pcm2text"
    chmod 0755 "$dir/pcm2text"
  fi
  if [ -n "$libs" ]; then
    cp -R "$libs" "$dir/pcm2text-libs"
  fi
}
make_bi_app() { # <app> <helper> <libs>
  local app="$1" helper="$2" libs="$3"
  rm -rf "$app"
  mkdir -p "$app/Contents/Resources"
  if [ -n "$helper" ]; then
    cp "$helper" "$app/Contents/Resources/pcm2text"
  fi
  if [ -n "$libs" ]; then
    cp -R "$libs" "$app/Contents/Resources/pcm2text-libs"
  fi
}

BI_STAGE_GOOD="$WORK/bi-stage-good"
make_stage "$BI_STAGE_GOOD" "$GOOD" "$LIBS"
BI_PCM2TEXT="$BI_STAGE_GOOD/pcm2text"
BI_APP="$WORK/bi-app"

echo "==> build-installer require_pcm2text_helper"
make_bi_app "$BI_APP" "$GOOD" "$LIBS"
run_bi require_pcm2text_helper "$BI_APP" "fixture"
expect_bi_pass "require_pcm2text_helper accepts the Swift MLX marker surface"
make_bi_app "$BI_APP" "$MISSING_MARKER" "$LIBS"
run_bi require_pcm2text_helper "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_helper rejects a missing marker" \
  "fixture: embedded transcription helper is missing '{\"status\":\"loading model\"}' (rebuild it with packaging/build-engine.sh)"
make_bi_app "$BI_APP" "$FORBIDDEN_STUB" "$LIBS"
run_bi require_pcm2text_helper "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_helper rejects PCM2TEXT_STUB_" \
  "fixture: embedded transcription helper contains test-stub markers (never ship the stub helper)"
make_bi_app "$BI_APP" "$UNSIGNED" "$LIBS"
run_bi require_pcm2text_helper "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_helper rejects an unsigned helper" \
  "fixture: embedded transcription helper signature does not verify"
make_bi_app "$BI_APP" "$NOEXEC" "$LIBS"
run_bi require_pcm2text_helper "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_helper rejects a non-executable helper" \
  "fixture: embedded transcription helper is not executable"
make_bi_app "$BI_APP" "" "$LIBS"
run_bi require_pcm2text_helper "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_helper rejects a missing helper" \
  "fixture: embedded transcription helper not found"

echo "==> build-installer require_pcm2text_sidecars"
make_bi_app "$BI_APP" "$GOOD" "$LIBS"
run_bi require_pcm2text_sidecars "$BI_APP" "fixture"
expect_bi_pass "require_pcm2text_sidecars accepts Cmlx.framework + libswiftCompatibilitySpan.dylib"
make_bi_app "$BI_APP" "$GOOD" "$LIBS_OLD"
run_bi require_pcm2text_sidecars "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_sidecars rejects legacy sidecars" \
  "fixture: embedded transcription sidecars: unexpected entry in $BI_APP/Contents/Resources/pcm2text-libs: lib"
make_bi_app "$BI_APP" "$GOOD" "$LIBS_OLD_GGML"
run_bi require_pcm2text_sidecars "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_sidecars rejects libggml sidecars" \
  "fixture: embedded transcription sidecars: unexpected entry in $BI_APP/Contents/Resources/pcm2text-libs: libggml.dylib"
make_bi_app "$BI_APP" "$GOOD" "$LIBS_EXTRA"
run_bi require_pcm2text_sidecars "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_sidecars rejects extra sidecar entries" \
  "fixture: embedded transcription sidecars: unexpected entry in $BI_APP/Contents/Resources/pcm2text-libs: readme.txt"
make_bi_app "$BI_APP" "$GOOD" "$LIBS_NO_FRAMEWORK"
run_bi require_pcm2text_sidecars "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_sidecars rejects a missing Cmlx.framework" \
  "fixture: embedded transcription sidecars: missing transcription helper sidecar directory: $BI_APP/Contents/Resources/pcm2text-libs/Cmlx.framework"
make_bi_app "$BI_APP" "$GOOD" "$LIBS_NO_SPAN"
run_bi require_pcm2text_sidecars "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_sidecars rejects a missing span dylib" \
  "fixture: embedded transcription sidecars: missing transcription helper sidecar: $BI_APP/Contents/Resources/pcm2text-libs/libswiftCompatibilitySpan.dylib"
make_bi_app "$BI_APP" "$GOOD" ""
run_bi require_pcm2text_sidecars "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_sidecars rejects a missing app sidecar directory" \
  "fixture: embedded transcription sidecars not found: $BI_APP/Contents/Resources/pcm2text-libs"
make_bi_app "$BI_APP" "$GOOD" "$LIBS"
rm -rf "$BI_APP/Contents/Resources/pcm2text-libs"
ln -s "$LIBS" "$BI_APP/Contents/Resources/pcm2text-libs"
run_bi require_pcm2text_sidecars "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_sidecars rejects a symlinked sidecar directory" \
  "fixture: embedded transcription sidecars not found: $BI_APP/Contents/Resources/pcm2text-libs"
make_bi_app "$BI_APP" "$GOOD" "$LIBS"
rm -rf "$BI_APP/Contents/Resources/pcm2text-libs/Cmlx.framework"
cp -R "$FW_UNIVERSAL" "$BI_APP/Contents/Resources/pcm2text-libs/Cmlx.framework"
run_bi require_pcm2text_sidecars "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_sidecars rejects an embedded Cmlx that differs from the signed source" \
  "fixture: embedded transcription sidecar differs from $BI_STAGE_GOOD/pcm2text-libs/Cmlx.framework"
make_bi_app "$BI_APP" "$GOOD" "$LIBS"
rm -f "$BI_APP/Contents/Resources/pcm2text-libs/libswiftCompatibilitySpan.dylib"
cp "$SPAN_UNIVERSAL" "$BI_APP/Contents/Resources/pcm2text-libs/libswiftCompatibilitySpan.dylib"
run_bi require_pcm2text_sidecars "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_sidecars rejects an embedded span that differs from the signed source" \
  "fixture: embedded transcription sidecar differs from $BI_STAGE_GOOD/pcm2text-libs/libswiftCompatibilitySpan.dylib"

BI_LIBS_UNI_FW="$WORK/bi-libs-uni-fw"
mk_libs "$BI_LIBS_UNI_FW" "$FW_UNIVERSAL" "$SPAN"
BI_STAGE_UNI_FW="$WORK/bi-stage-uni-fw"
make_stage "$BI_STAGE_UNI_FW" "$GOOD" "$BI_LIBS_UNI_FW"
make_bi_app "$BI_APP" "$GOOD" "$BI_LIBS_UNI_FW"
BI_PCM2TEXT="$BI_STAGE_UNI_FW/pcm2text"
run_bi require_pcm2text_sidecars "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_sidecars rejects a universal Cmlx.framework" \
  "fixture: embedded Cmlx.framework is not arm64-only (lipo -archs: x86_64 arm64)"

BI_LIBS_UNI_SPAN="$WORK/bi-libs-uni-span"
mk_libs "$BI_LIBS_UNI_SPAN" "$FW" "$SPAN_UNIVERSAL"
BI_STAGE_UNI_SPAN="$WORK/bi-stage-uni-span"
make_stage "$BI_STAGE_UNI_SPAN" "$GOOD" "$BI_LIBS_UNI_SPAN"
make_bi_app "$BI_APP" "$GOOD" "$BI_LIBS_UNI_SPAN"
BI_PCM2TEXT="$BI_STAGE_UNI_SPAN/pcm2text"
run_bi require_pcm2text_sidecars "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_sidecars rejects a universal span dylib" \
  "fixture: embedded libswiftCompatibilitySpan.dylib is not arm64-only (lipo -archs: x86_64 arm64)"

BI_LIBS_X86_SPAN="$WORK/bi-libs-x86-span"
mk_libs "$BI_LIBS_X86_SPAN" "$FW" "$SPAN_X86"
BI_STAGE_X86_SPAN="$WORK/bi-stage-x86-span"
make_stage "$BI_STAGE_X86_SPAN" "$GOOD" "$BI_LIBS_X86_SPAN"
make_bi_app "$BI_APP" "$GOOD" "$BI_LIBS_X86_SPAN"
BI_PCM2TEXT="$BI_STAGE_X86_SPAN/pcm2text"
run_bi require_pcm2text_sidecars "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_sidecars rejects an x86_64-only span dylib" \
  "fixture: embedded libswiftCompatibilitySpan.dylib is not arm64-only (lipo -archs: x86_64)"

BI_LIBS_UNSIGNED_SPAN="$WORK/bi-libs-unsigned-span"
mk_libs "$BI_LIBS_UNSIGNED_SPAN" "$FW" "$SPAN_UNSIGNED"
BI_STAGE_UNSIGNED_SPAN="$WORK/bi-stage-unsigned-span"
make_stage "$BI_STAGE_UNSIGNED_SPAN" "$GOOD" "$BI_LIBS_UNSIGNED_SPAN"
make_bi_app "$BI_APP" "$GOOD" "$BI_LIBS_UNSIGNED_SPAN"
BI_PCM2TEXT="$BI_STAGE_UNSIGNED_SPAN/pcm2text"
run_bi require_pcm2text_sidecars "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_sidecars rejects an unsigned span dylib" \
  "fixture: embedded transcription sidecar signature does not verify: $BI_APP/Contents/Resources/pcm2text-libs/libswiftCompatibilitySpan.dylib"

BI_LIBS_UNSIGNED_FW="$WORK/bi-libs-unsigned-fw"
mk_libs "$BI_LIBS_UNSIGNED_FW" "$FW_UNSIGNED" "$SPAN"
BI_STAGE_UNSIGNED_FW="$WORK/bi-stage-unsigned-fw"
make_stage "$BI_STAGE_UNSIGNED_FW" "$GOOD" "$BI_LIBS_UNSIGNED_FW"
make_bi_app "$BI_APP" "$GOOD" "$BI_LIBS_UNSIGNED_FW"
BI_PCM2TEXT="$BI_STAGE_UNSIGNED_FW/pcm2text"
run_bi require_pcm2text_sidecars "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_sidecars rejects an unsigned Cmlx.framework" \
  "fixture: embedded transcription sidecar signature does not verify: $BI_APP/Contents/Resources/pcm2text-libs/Cmlx.framework"

BI_STAGE_OLD="$WORK/bi-stage-old"
make_stage "$BI_STAGE_OLD" "$GOOD" "$LIBS_OLD"
make_bi_app "$BI_APP" "$GOOD" "$LIBS_OLD"
BI_PCM2TEXT="$BI_STAGE_OLD/pcm2text"
run_bi require_pcm2text_sidecars "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_sidecars rejects legacy source sidecars" \
  "fixture: transcription helper source: unexpected entry in $BI_STAGE_OLD/pcm2text-libs: lib"

BI_STAGE_NOLIBS="$WORK/bi-stage-nolibs"
make_stage "$BI_STAGE_NOLIBS" "$GOOD" ""
make_bi_app "$BI_APP" "$GOOD" "$LIBS"
BI_PCM2TEXT="$BI_STAGE_NOLIBS/pcm2text"
run_bi require_pcm2text_sidecars "$BI_APP" "fixture"
expect_bi_fail "require_pcm2text_sidecars rejects a missing source sidecar directory" \
  "fixture: transcription helper source: transcription helper sidecar directory missing: $BI_STAGE_NOLIBS/pcm2text-libs"

echo "==> build-installer embed_pcm2text_helper"
BI_PCM2TEXT="$BI_STAGE_GOOD/pcm2text"
make_bi_app "$BI_APP" "" "$LIBS_OLD"
run_bi embed_pcm2text_helper "$BI_APP"
CASES=$((CASES + 1))
if [ "$BI_RC" -eq 0 ] \
   && cmp -s "$GOOD" "$BI_APP/Contents/Resources/pcm2text" \
   && diff -rq "$FW" "$BI_APP/Contents/Resources/pcm2text-libs/Cmlx.framework" >/dev/null 2>&1 \
   && cmp -s "$SPAN" "$BI_APP/Contents/Resources/pcm2text-libs/libswiftCompatibilitySpan.dylib" \
   && [ ! -e "$BI_APP/Contents/Resources/pcm2text-libs/libtranscribe.dylib" ] \
   && [ ! -e "$BI_APP/Contents/Resources/pcm2text-libs/libggml.dylib" ] \
   && [ "$(find "$BI_APP/Contents/Resources/pcm2text-libs" -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort | tr '\n' ' ')" = "Cmlx.framework libswiftCompatibilitySpan.dylib " ]; then
  ok "embed_pcm2text_helper installs Cmlx.framework + span and drops legacy sidecars"
else
  bad "embed_pcm2text_helper output is wrong (rc=$BI_RC)"
  sed 's/^/      /' "$BI_SUB"
fi
run_bi require_pcm2text_sidecars "$BI_APP" "fixture"
expect_bi_pass "embedded app sidecars pass require_pcm2text_sidecars"
make_bi_app "$BI_APP" "" "$LIBS_OLD"
BI_PCM2TEXT="$BI_STAGE_NOLIBS/pcm2text"
run_bi embed_pcm2text_helper "$BI_APP"
expect_bi_fail "embed_pcm2text_helper fails closed without source sidecars" \
  "embedded transcription helper source: transcription helper sidecar directory missing: $BI_STAGE_NOLIBS/pcm2text-libs"
BI_PCM2TEXT="$BI_STAGE_OLD/pcm2text"
make_bi_app "$BI_APP" "" "$LIBS"
run_bi embed_pcm2text_helper "$BI_APP"
expect_bi_fail "embed_pcm2text_helper rejects legacy source sidecars" \
  "embedded transcription helper source: unexpected entry in $BI_STAGE_OLD/pcm2text-libs: lib"
BI_PCM2TEXT="$WORK/does-not-exist/pcm2text"
run_bi embed_pcm2text_helper "$BI_APP"
expect_bi_fail "embed_pcm2text_helper rejects a missing helper" \
  "transcription helper not found: $WORK/does-not-exist/pcm2text"

echo "==> build-installer preflight_pcm2text_helper"
run_bi_preflight() { # <pcm2text-path>
  : > "$BI_OUT"
  (
    set -uo pipefail
    # shellcheck disable=SC1090
    . "$BI_CONSTS"
    # shellcheck disable=SC1090
    . "$BI_FUNCS"
    # shellcheck disable=SC2034
    PCM2TEXT="$1"
    preflight_pcm2text_helper
  ) > "$BI_SUB" 2>&1
  BI_RC=$?
}
BI_PCM2TEXT="$BI_STAGE_GOOD/pcm2text"
run_bi_preflight "$BI_PCM2TEXT"
expect_bi_pass "preflight_pcm2text_helper accepts the good MLX helper stage"
run_bi_preflight "$WORK/does-not-exist/pcm2text"
expect_bi_fail "preflight_pcm2text_helper rejects a missing helper" \
  "transcription helper not found: $WORK/does-not-exist/pcm2text"
BI_STAGE_NOEXEC="$WORK/bi-stage-noexec"
make_stage "$BI_STAGE_NOEXEC" "$GOOD" "$LIBS"
chmod -x "$BI_STAGE_NOEXEC/pcm2text"
run_bi_preflight "$BI_STAGE_NOEXEC/pcm2text"
expect_bi_fail "preflight_pcm2text_helper rejects a non-executable helper" \
  "transcription helper is not executable: $BI_STAGE_NOEXEC/pcm2text"
run_bi_preflight "$BI_STAGE_NOLIBS/pcm2text"
expect_bi_fail "preflight_pcm2text_helper rejects missing sidecars" \
  "transcription helper: transcription helper sidecar directory missing: $BI_STAGE_NOLIBS/pcm2text-libs"
BI_LIBS_NOBIN="$WORK/bi-libs-nobin"
mk_libs "$BI_LIBS_NOBIN" "$FW_MISSING_BIN" "$SPAN"
BI_STAGE_NOBIN="$WORK/bi-stage-nobin"
make_stage "$BI_STAGE_NOBIN" "$GOOD" "$BI_LIBS_NOBIN"
run_bi_preflight "$BI_STAGE_NOBIN/pcm2text"
expect_bi_fail "preflight_pcm2text_helper rejects Cmlx.framework without a binary" \
  "transcription helper Cmlx.framework has no binary: $BI_STAGE_NOBIN/pcm2text-libs/Cmlx.framework"
BI_LIBS_NOMTL="$WORK/bi-libs-nomtl"
mk_libs "$BI_LIBS_NOMTL" "$FW_MISSING_METALLIB" "$SPAN"
BI_STAGE_NOMTL="$WORK/bi-stage-nomtl"
make_stage "$BI_STAGE_NOMTL" "$GOOD" "$BI_LIBS_NOMTL"
run_bi_preflight "$BI_STAGE_NOMTL/pcm2text"
expect_bi_fail "preflight_pcm2text_helper rejects a framework missing default.metallib" \
  "transcription helper Cmlx.framework is missing Resources/default.metallib"

echo "==> build-installer sidecar helpers"
run_bi pcm2text_validate_sidecar_dir "$LIBS" "fixture libs"
expect_bi_pass "pcm2text_validate_sidecar_dir accepts the two sidecars"
run_bi pcm2text_validate_sidecar_dir "$LIBS_EXTRA" "fixture libs"
expect_bi_fail "pcm2text_validate_sidecar_dir rejects extra entries" \
  "fixture libs: unexpected entry in $LIBS_EXTRA: readme.txt"
run_bi pcm2text_validate_sidecar_dir "$LIBS_OLD" "fixture libs"
expect_bi_fail "pcm2text_validate_sidecar_dir rejects legacy libtranscribe" \
  "fixture libs: unexpected entry in $LIBS_OLD: lib"
run_bi pcm2text_validate_sidecar_dir "$LIBS_OLD_GGML" "fixture libs"
expect_bi_fail "pcm2text_validate_sidecar_dir rejects legacy libggml" \
  "fixture libs: unexpected entry in $LIBS_OLD_GGML: libggml.dylib"
run_bi pcm2text_validate_sidecar_dir "$LIBS_NO_FRAMEWORK" "fixture libs"
expect_bi_fail "pcm2text_validate_sidecar_dir rejects a missing Cmlx.framework" \
  "fixture libs: missing transcription helper sidecar directory: $LIBS_NO_FRAMEWORK/Cmlx.framework"
run_bi pcm2text_validate_sidecar_dir "$LIBS_NO_SPAN" "fixture libs"
expect_bi_fail "pcm2text_validate_sidecar_dir rejects a missing span dylib" \
  "fixture libs: missing transcription helper sidecar: $LIBS_NO_SPAN/libswiftCompatibilitySpan.dylib"
run_bi pcm2text_validate_sidecar_dir "$LIBS_SYMLINK" "fixture libs"
expect_bi_fail "pcm2text_validate_sidecar_dir rejects a symlinked libs directory" \
  "fixture libs: transcription helper sidecar directory missing: $LIBS_SYMLINK"
run_bi pcm2text_validate_sidecar_dir "$WORK/does-not-exist" "fixture libs"
expect_bi_fail "pcm2text_validate_sidecar_dir rejects a missing directory" \
  "fixture libs: transcription helper sidecar directory missing: $WORK/does-not-exist"

run_bi pcm2text_libs_entry_matches "$LIBS" "$LIBS"
expect_bi_pass "pcm2text_libs_entry_matches accepts identical frameworks"
run_bi pcm2text_libs_entry_matches "$LIBS" "$LIBS_EXTRA"
CASES=$((CASES + 1))
if [ "$BI_RC" -ne 0 ]; then ok "pcm2text_libs_entry_matches rejects a differing framework tree"; else bad "pcm2text_libs_entry_matches accepted a differing framework tree"; fi
run_bi pcm2text_libs_entry_matches "$SPAN" "$SPAN"
expect_bi_pass "pcm2text_libs_entry_matches accepts identical files"
run_bi pcm2text_libs_entry_matches "$SPAN" "$SPAN_UNIVERSAL"
CASES=$((CASES + 1))
if [ "$BI_RC" -ne 0 ]; then ok "pcm2text_libs_entry_matches rejects differing files"; else bad "pcm2text_libs_entry_matches accepted differing files"; fi
run_bi pcm2text_libs_entry_matches "$LIBS" "$SPAN"
CASES=$((CASES + 1))
if [ "$BI_RC" -ne 0 ]; then ok "pcm2text_libs_entry_matches rejects file vs directory"; else bad "pcm2text_libs_entry_matches accepted file vs directory"; fi
run_bi pcm2text_libs_entry_matches "$WORK/does-not-exist" "$SPAN"
CASES=$((CASES + 1))
if [ "$BI_RC" -ne 0 ]; then ok "pcm2text_libs_entry_matches rejects a missing path"; else bad "pcm2text_libs_entry_matches accepted a missing path"; fi

run_bi require_arm64_only_binary "$GOOD" "fixture binary"
expect_bi_pass "build-installer require_arm64_only_binary accepts arm64"
run_bi require_arm64_only_binary "$UNIVERSAL" "fixture binary"
expect_bi_fail "build-installer require_arm64_only_binary rejects universal" \
  "fixture binary is not arm64-only (lipo -archs: x86_64 arm64)"
run_bi require_arm64_only_binary "$X86_ONLY" "fixture binary"
expect_bi_fail "build-installer require_arm64_only_binary rejects x86_64-only" \
  "fixture binary is not arm64-only (lipo -archs: x86_64)"
run_bi require_arm64_only_binary "$ARM64E" "fixture binary"
expect_bi_fail "build-installer require_arm64_only_binary rejects arm64e-only" \
  "fixture binary is missing the arm64 slice (lipo -archs: arm64e)"
run_bi require_arm64_only_binary "$WORK/does-not-exist" "fixture binary"
expect_bi_fail "build-installer require_arm64_only_binary rejects a missing file" \
  "fixture binary not found: $WORK/does-not-exist"
run_bi require_arm64_slice_binary "$SPAN" "fixture span"
expect_bi_pass "build-installer require_arm64_slice_binary accepts arm64"
run_bi require_arm64_slice_binary "$SPAN_UNIVERSAL" "fixture span"
expect_bi_pass "build-installer require_arm64_slice_binary accepts universal span"
run_bi require_arm64_slice_binary "$SPAN_X86" "fixture span"
expect_bi_fail "build-installer require_arm64_slice_binary rejects x86_64-only" \
  "fixture span is missing the arm64 slice (lipo -archs: x86_64)"
run_bi require_arm64_slice_binary "$WORK/does-not-exist" "fixture span"
expect_bi_fail "build-installer require_arm64_slice_binary rejects a missing file" \
  "fixture span not found: $WORK/does-not-exist"

# ---- engine/build-helper.sh --verify-only ------------------------------------
echo "==> engine/build-helper.sh --verify-only"
VERIFY_OUT=""
VERIFY_RC=0
run_verify_only() { # <dir>
  VERIFY_OUT="$(bash "$BUILD_HELPER" --verify-only "$1" 2>&1)"
  VERIFY_RC=$?
}
expect_verify_ok() { # <desc> <dir>
  CASES=$((CASES + 1))
  run_verify_only "$2"
  if [ "$VERIFY_RC" -eq 0 ] && grep -qF 'ok: helper outputs verified:' <<< "$VERIFY_OUT"; then
    ok "$1"
  else
    bad "$1 (rc=$VERIFY_RC)"
    printf '%s\n' "$VERIFY_OUT" | sed 's/^/      /'
  fi
}
expect_verify_fail() { # <desc> <dir> <needle>
  CASES=$((CASES + 1))
  run_verify_only "$2"
  if [ "$VERIFY_RC" -ne 0 ] && grep -qF -- "$3" <<< "$VERIFY_OUT"; then
    ok "$1"
  else
    bad "$1 (rc=$VERIFY_RC, need '$3')"
    printf '%s\n' "$VERIFY_OUT" | sed 's/^/      /'
  fi
}

expect_verify_ok "verify-only accepts good helper output directory" "$GOOD_STAGE"

STAGE_LEGACY="$WORK/stage-legacy"
cp -R "$GOOD_STAGE" "$STAGE_LEGACY"
printf 'static\n' > "$STAGE_LEGACY/backend-mode"
expect_verify_fail "verify-only rejects stale backend-mode marker" "$STAGE_LEGACY" "legacy backend-mode marker present"

STAGE_EXTRA="$WORK/stage-extra"
cp -R "$GOOD_STAGE" "$STAGE_EXTRA"
printf 'extra\n' > "$STAGE_EXTRA/pcm2text-libs/readme.txt"
expect_verify_fail "verify-only rejects unexpected sidecar entry" "$STAGE_EXTRA" "unexpected helper sidecar entry: readme.txt"

STAGE_OLD="$WORK/stage-old-sidecar"
cp -R "$GOOD_STAGE" "$STAGE_OLD"
printf 'legacy\n' > "$STAGE_OLD/pcm2text-libs/libggml.dylib"
expect_verify_fail "verify-only rejects legacy libggml sidecar" "$STAGE_OLD" "unexpected helper sidecar entry: libggml.dylib"

STAGE_NO_SPAN="$WORK/stage-no-span"
cp -R "$GOOD_STAGE" "$STAGE_NO_SPAN"
rm -f "$STAGE_NO_SPAN/pcm2text-libs/libswiftCompatibilitySpan.dylib"
expect_verify_fail "verify-only rejects missing span dylib" "$STAGE_NO_SPAN" "libswiftCompatibilitySpan.dylib missing:"

STAGE_NO_HELPER="$WORK/stage-no-helper"
cp -R "$GOOD_STAGE" "$STAGE_NO_HELPER"
rm -f "$STAGE_NO_HELPER/pcm2text"
expect_verify_fail "verify-only rejects missing helper binary" "$STAGE_NO_HELPER" "helper missing:"

STAGE_BAD_FW="$WORK/stage-bad-framework"
cp -R "$GOOD_STAGE" "$STAGE_BAD_FW"
rm -rf "$STAGE_BAD_FW/pcm2text-libs/Cmlx.framework"
cp -R "$FW_MISSING_METALLIB" "$STAGE_BAD_FW/pcm2text-libs/Cmlx.framework"
expect_verify_fail "verify-only rejects framework missing metallib" "$STAGE_BAD_FW" "framework layout problems: missing:Resources/default.metallib"

STAGE_MINOS="$WORK/stage-minos13"
cp -R "$GOOD_STAGE" "$STAGE_MINOS"
cp "$MINOS13" "$STAGE_MINOS/pcm2text"
expect_verify_fail "verify-only rejects helper minos 13.0" "$STAGE_MINOS" "helper minos is 13.0, expected 14.0"

STAGE_X86_HELPER="$WORK/stage-x86-helper"
cp -R "$GOOD_STAGE" "$STAGE_X86_HELPER"
cp "$X86_ONLY" "$STAGE_X86_HELPER/pcm2text"
chmod 0755 "$STAGE_X86_HELPER/pcm2text"
expect_verify_fail "verify-only rejects x86_64 helper" "$STAGE_X86_HELPER" "x86_64 slice present (must be arm64-only)"

STAGE_BAD_RPATH_HELPER="$WORK/stage-bad-rpath-helper"
cp -R "$GOOD_STAGE" "$STAGE_BAD_RPATH_HELPER"
cp "$BAD_RPATH" "$STAGE_BAD_RPATH_HELPER/pcm2text"
chmod 0755 "$STAGE_BAD_RPATH_HELPER/pcm2text"
expect_verify_fail "verify-only rejects helper build-machine rpath" "$STAGE_BAD_RPATH_HELPER" "unexpected rpath(s): /opt/build-toolchain/lib"

STAGE_XKCP_HELPER="$WORK/stage-xkcp-helper"
cp -R "$GOOD_STAGE" "$STAGE_XKCP_HELPER"
cp "$XKCP_HELPER" "$STAGE_XKCP_HELPER/pcm2text"
chmod 0755 "$STAGE_XKCP_HELPER/pcm2text"
expect_verify_fail "verify-only rejects helper XKCP symbol" "$STAGE_XKCP_HELPER" "forbidden XKCP/Keccak/Kangaroo/FIPS202 symbol(s)"

STAGE_DEBUG_PATH_HELPER="$WORK/stage-debug-path-helper"
cp -R "$GOOD_STAGE" "$STAGE_DEBUG_PATH_HELPER"
cp "$DEBUG_PATH_HELPER" "$STAGE_DEBUG_PATH_HELPER/pcm2text"
chmod 0755 "$STAGE_DEBUG_PATH_HELPER/pcm2text"
expect_verify_fail "verify-only rejects helper with build-host STAB paths" "$STAGE_DEBUG_PATH_HELPER" "build-host absolute path(s) in symbols"

STAGE_X86_FW="$WORK/stage-x86-framework"
cp -R "$GOOD_STAGE" "$STAGE_X86_FW"
rm -rf "$STAGE_X86_FW/pcm2text-libs/Cmlx.framework"
cp -R "$FW_UNIVERSAL" "$STAGE_X86_FW/pcm2text-libs/Cmlx.framework"
expect_verify_fail "verify-only rejects x86_64 Cmlx.framework" "$STAGE_X86_FW" "x86_64 slice present (must be arm64-only)"

STAGE_ABS_RPATH_FW="$WORK/stage-abs-rpath-framework"
cp -R "$GOOD_STAGE" "$STAGE_ABS_RPATH_FW"
rm -rf "$STAGE_ABS_RPATH_FW/pcm2text-libs/Cmlx.framework"
cp -R "$FW_ABS_RPATH" "$STAGE_ABS_RPATH_FW/pcm2text-libs/Cmlx.framework"
expect_verify_fail "verify-only rejects Cmlx build-machine rpath" "$STAGE_ABS_RPATH_FW" "build-machine rpath(s): /opt/build-toolchain/lib"

STAGE_XKCP_FW="$WORK/stage-xkcp-framework"
cp -R "$GOOD_STAGE" "$STAGE_XKCP_FW"
rm -rf "$STAGE_XKCP_FW/pcm2text-libs/Cmlx.framework"
cp -R "$FW_XKCP" "$STAGE_XKCP_FW/pcm2text-libs/Cmlx.framework"
expect_verify_fail "verify-only rejects Cmlx XKCP symbol" "$STAGE_XKCP_FW" "forbidden XKCP/Keccak/Kangaroo/FIPS202 symbol(s)"

STAGE_UNI_SPAN="$WORK/stage-universal-span"
cp -R "$GOOD_STAGE" "$STAGE_UNI_SPAN"
cp "$SPAN_UNIVERSAL" "$STAGE_UNI_SPAN/pcm2text-libs/libswiftCompatibilitySpan.dylib"
expect_verify_fail "verify-only rejects universal span dylib" "$STAGE_UNI_SPAN" "x86_64 slice present (must be arm64-only)"

STAGE_ABS_RPATH_SPAN="$WORK/stage-abs-rpath-span"
cp -R "$GOOD_STAGE" "$STAGE_ABS_RPATH_SPAN"
cp "$SPAN_ABS_RPATH" "$STAGE_ABS_RPATH_SPAN/pcm2text-libs/libswiftCompatibilitySpan.dylib"
expect_verify_fail "verify-only rejects span build-machine rpath" "$STAGE_ABS_RPATH_SPAN" "build-machine rpath(s): /opt/build-toolchain/lib"

STAGE_XKCP_SPAN="$WORK/stage-xkcp-span"
cp -R "$GOOD_STAGE" "$STAGE_XKCP_SPAN"
cp "$SPAN_XKCP" "$STAGE_XKCP_SPAN/pcm2text-libs/libswiftCompatibilitySpan.dylib"
expect_verify_fail "verify-only rejects span XKCP symbol" "$STAGE_XKCP_SPAN" "forbidden XKCP/Keccak/Kangaroo/FIPS202 symbol(s)"

# build-helper's own check_symbols_xkcp must fail closed when nm errors or
# reports no symbols (never treat missing symbol data as clean).
run_helper_fn() { # <function> [args...]
  (
    set -uo pipefail
    # shellcheck disable=SC1090
    . "$BUILD_HELPER"
    "$@"
  )
}
HELPER_SUB="$WORK/helper-sub.out"
NM_MOCK_DIR="$WORK/nm-mock"
mkdir -p "$NM_MOCK_DIR"
cat > "$NM_MOCK_DIR/nm" <<'MOCK'
#!/bin/bash
echo "mock nm: malformed object" >&2
exit 1
MOCK
chmod +x "$NM_MOCK_DIR/nm"
PATH="$NM_MOCK_DIR:$PATH" run_helper_fn check_symbols_xkcp "$GOOD" > "$HELPER_SUB" 2>&1
HELPER_RC=$?
CASES=$((CASES + 1))
if [ "$HELPER_RC" -ne 0 ] && grep -qF "nm failed" "$HELPER_SUB"; then
  ok "build-helper check_symbols_xkcp fails closed on nm error"
else
  bad "build-helper check_symbols_xkcp fails closed on nm error (rc=$HELPER_RC)"
  sed 's/^/      /' "$HELPER_SUB"
fi
cat > "$NM_MOCK_DIR/nm" <<'MOCK'
#!/bin/bash
echo "no symbols" >&2
exit 0
MOCK
chmod +x "$NM_MOCK_DIR/nm"
PATH="$NM_MOCK_DIR:$PATH" run_helper_fn check_symbols_xkcp "$GOOD" > "$HELPER_SUB" 2>&1
HELPER_RC=$?
CASES=$((CASES + 1))
if [ "$HELPER_RC" -ne 0 ] && grep -qF "nm" "$HELPER_SUB"; then
  ok "build-helper check_symbols_xkcp fails closed on nm no-symbols"
else
  bad "build-helper check_symbols_xkcp fails closed on nm no-symbols (rc=$HELPER_RC)"
  sed 's/^/      /' "$HELPER_SUB"
fi
run_helper_fn check_no_build_paths "$DEBUG_PATH_HELPER" > "$HELPER_SUB" 2>&1
HELPER_RC=$?
CASES=$((CASES + 1))
if [ "$HELPER_RC" -ne 0 ] && grep -qF "build-host absolute path(s) in symbols" "$HELPER_SUB"; then
  ok "build-helper check_no_build_paths rejects debug STAB paths"
else
  bad "build-helper check_no_build_paths rejects debug STAB paths (rc=$HELPER_RC)"
  sed 's/^/      /' "$HELPER_SUB"
fi
run_helper_fn check_no_build_paths "$GOOD" > "$HELPER_SUB" 2>&1
HELPER_RC=$?
CASES=$((CASES + 1))
if [ "$HELPER_RC" -eq 0 ]; then
  ok "build-helper check_no_build_paths accepts helper without STAB paths"
else
  bad "build-helper check_no_build_paths accepts helper without STAB paths (rc=$HELPER_RC)"
  sed 's/^/      /' "$HELPER_SUB"
fi

THIN_SPAN="$WORK/thin-span/libswiftCompatibilitySpan.dylib"
THIN_SPAN_BEFORE="$(lipo -archs "$SPAN_UNIVERSAL" 2>&1 | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')"
run_helper_fn thin_span_dylib "$SPAN_UNIVERSAL" "$THIN_SPAN" > "$HELPER_SUB" 2>&1
HELPER_RC=$?
THIN_SPAN_ARCHS="$(lipo -archs "$THIN_SPAN" 2>&1 | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')"
THIN_SPAN_DUAL=0
case " $THIN_SPAN_BEFORE " in
  *" arm64 "*)
    case " $THIN_SPAN_BEFORE " in
      *" x86_64 "*) THIN_SPAN_DUAL=1 ;;
    esac
    ;;
esac
CASES=$((CASES + 1))
if [ "$HELPER_RC" -eq 0 ] && [ "$THIN_SPAN_DUAL" -eq 1 ] && [ "$THIN_SPAN_ARCHS" = "arm64" ]; then
  ok "build-helper thin_span_dylib thins a dual-arch dylib to arm64-only"
else
  bad "build-helper thin_span_dylib thins a dual-arch dylib to arm64-only (rc=$HELPER_RC, before='$THIN_SPAN_BEFORE', after='$THIN_SPAN_ARCHS')"
  sed 's/^/      /' "$HELPER_SUB"
fi
THIN_SPAN_X86="$WORK/thin-span-x86.dylib"
run_helper_fn thin_span_dylib "$SPAN_X86" "$THIN_SPAN_X86" > "$HELPER_SUB" 2>&1
HELPER_RC=$?
CASES=$((CASES + 1))
if [ "$HELPER_RC" -ne 0 ] && grep -qF "has no arm64 slice" "$HELPER_SUB" && [ ! -e "$THIN_SPAN_X86" ]; then
  ok "build-helper thin_span_dylib rejects an x86_64-only dylib"
else
  bad "build-helper thin_span_dylib rejects an x86_64-only dylib (rc=$HELPER_RC)"
  sed 's/^/      /' "$HELPER_SUB"
fi

STAGE_MARKER="$WORK/stage-missing-marker"
cp -R "$GOOD_STAGE" "$STAGE_MARKER"
cp "$MISSING_MARKER" "$STAGE_MARKER/pcm2text"
expect_verify_fail "verify-only rejects helper missing marker" "$STAGE_MARKER" "missing marker '{\"status\":\"loading model\"}'"

# ---- static wiring and contract agreement ------------------------------------
echo "==> static wiring and contract agreement"

expect_equal "verify-r4 PCM2TEXT_CMLX_FRAMEWORK value" "$PCM2TEXT_CMLX_FRAMEWORK" "Cmlx.framework"
expect_equal "verify-r4 PCM2TEXT_SPAN_DYLIB value" "$PCM2TEXT_SPAN_DYLIB" "libswiftCompatibilitySpan.dylib"
expect_equal "verify-r4 PCM2TEXT_CMLX_INSTALL_NAME value" "$PCM2TEXT_CMLX_INSTALL_NAME" '@rpath/Cmlx.framework/Versions/A/Cmlx'
expect_equal "verify-r4 PCM2TEXT_HELPER_RPATH value" "$PCM2TEXT_HELPER_RPATH" '@executable_path/pcm2text-libs'
expect_equal "verify-r4 PCM2TEXT_SYMBOL_PATTERN value" "$PCM2TEXT_SYMBOL_PATTERN" 'XKCP|Keccak|Kangaroo|FIPS202'
expect_equal "verify-r4 requires exactly two sidecars" "${#PCM2TEXT_SIDECAR_ALL[@]}" "2"
expect_equal "verify-r4 sidecar list first entry" "${PCM2TEXT_SIDECAR_ALL[0]}" "Cmlx.framework"
expect_equal "verify-r4 sidecar list second entry" "${PCM2TEXT_SIDECAR_ALL[1]}" "libswiftCompatibilitySpan.dylib"
expect_equal "verify-r4 marker count" "${#PCM2TEXT_MARKERS[@]}" "18"
expect_equal "verify-r4 forbidden marker count" "${#PCM2TEXT_FORBIDDEN_MARKERS[@]}" "8"

dump_array() { # <script> <array-name>
  local file="$1" name="$2" body tmp
  body="$(extract_array "$file" "$name")"
  [ -n "$body" ] || return 1
  tmp="$WORK/array-dump.sh"
  printf '%s\n' "$body" > "$tmp"
  # shellcheck disable=SC2016
  printf 'printf "%%s\\n" "${%s[@]}"\n' "$name" >> "$tmp"
  bash "$tmp"
}

expect_arrays_equal() { # <desc> <fileA> <nameA> <fileB> <nameB>
  CASES=$((CASES + 1))
  local a b
  a="$(dump_array "$2" "$3")"
  b="$(dump_array "$4" "$5")"
  if [ -n "$a" ] && [ "$a" = "$b" ]; then
    ok "$1"
  else
    bad "$1 (arrays differ)"
  fi
}

expect_arrays_equal "verify-r4 markers match build-helper markers" \
  "$VERIFY_R4" PCM2TEXT_MARKERS "$BUILD_HELPER" HELPER_REQUIRED_MARKERS
expect_arrays_equal "verify-r4 forbidden markers match build-helper forbidden markers" \
  "$VERIFY_R4" PCM2TEXT_FORBIDDEN_MARKERS "$BUILD_HELPER" HELPER_FORBIDDEN_MARKERS

dump_array "$VERIFY_R4" PCM2TEXT_FORBIDDEN_MARKERS > "$WORK/verify-forbidden.txt"
for forbidden in PCM2TEXT_STUB_ 'stub[' transcribe.cpp transcribe_abi libtranscribe.dylib libggml silero_vad prebuilt-dlopen; do
  CASES=$((CASES + 1))
  if grep -qxF -- "$forbidden" "$WORK/verify-forbidden.txt"; then
    ok "verify-r4 forbidden marker pinned: $forbidden"
  else
    bad "verify-r4 forbidden marker missing: $forbidden"
  fi
done
dump_array "$VERIFY_R4" PCM2TEXT_MARKERS > "$WORK/verify-markers.txt"
for required in '--token-stdin' '--max-seconds' 'X-D3200-Token' 'unsupported-model-type' \
                'invalid language' 'expected 16 kHz WAV' 'normalize_punctuation' \
                'model load failed' 'family' 'quant' 'source' 'context'; do
  CASES=$((CASES + 1))
  if grep -qxF -- "$required" "$WORK/verify-markers.txt"; then
    ok "verify-r4 required marker pinned: $required"
  else
    bad "verify-r4 required marker missing: $required"
  fi
done

scalar_value() { # <file> <name>
  local file="$1" name="$2" line
  line="$(grep -m 1 -E "^${name}=" "$file" || true)"
  [ -n "$line" ] || return 1
  line="${line#*=}"
  case "$line" in
    \'*\') line="${line#\'}"; line="${line%\'}" ;;
    \"*\") line="${line#\"}"; line="${line%\"}" ;;
  esac
  printf '%s' "$line"
}

expect_equal "build-helper CMLX_FRAMEWORK_NAME matches verify-r4" \
  "$(scalar_value "$BUILD_HELPER" CMLX_FRAMEWORK_NAME)" "$PCM2TEXT_CMLX_FRAMEWORK"
expect_equal "build-helper SPAN_DYLIB_NAME matches verify-r4" \
  "$(scalar_value "$BUILD_HELPER" SPAN_DYLIB_NAME)" "$PCM2TEXT_SPAN_DYLIB"
expect_equal "build-helper CMLX_INSTALL_NAME matches verify-r4" \
  "$(scalar_value "$BUILD_HELPER" CMLX_INSTALL_NAME)" "$PCM2TEXT_CMLX_INSTALL_NAME"
expect_equal "build-helper HELPER_RPATH matches verify-r4" \
  "$(scalar_value "$BUILD_HELPER" HELPER_RPATH)" "$PCM2TEXT_HELPER_RPATH"
expect_equal "build-helper XKCP symbol pattern matches verify-r4" \
  "$(scalar_value "$BUILD_HELPER" HELPER_XKCP_SYMBOL_PATTERN)" "$PCM2TEXT_SYMBOL_PATTERN"
expect_equal "build-helper minimum macOS is 14.0" \
  "$(scalar_value "$BUILD_HELPER" HELPER_MIN_MACOS)" "14.0"
expect_equal "build-helper sidecar directory name" \
  "$(scalar_value "$BUILD_HELPER" HELPER_SIDECAR_DIR)" "pcm2text-libs"
expect_equal "build-helper helper identifier" \
  "$(scalar_value "$BUILD_HELPER" HELPER_IDENTIFIER)" "io.github.lionelsy.d3200bridge.pcm2text"
expect_equal "build-helper Cmlx SHA-256 pin" \
  "$(scalar_value "$BUILD_HELPER" CMLX_SHA256)" "096f91a34e760cf1b255a9c9bcad4131f9a6b856bb2ea0b460ce353d4610531d"
expect_equal "build-helper mlx-swift commit pin" \
  "$(scalar_value "$BUILD_HELPER" MLX_SWIFT_COMMIT)" "4838dd67987ffb10bfa75005cdf5f8766171d3e8"
expect_equal "build-helper mlx-audio-swift commit pin" \
  "$(scalar_value "$BUILD_HELPER" MLX_AUDIO_COMMIT)" "ea001a1087a813abd1d73d7267fb9f807bddb319"

expect_file_contains() { # <desc> <file> <needle>
  CASES=$((CASES + 1))
  if grep -qF -- "$3" "$2"; then
    ok "$1"
  else
    bad "$1 (missing '$3' in ${2#"$ROOT"/})"
  fi
}

expect_file_absent() { # <desc> <file> <needle>
  CASES=$((CASES + 1))
  if grep -qF -- "$3" "$2"; then
    bad "$1 (unexpected '$3' in ${2#"$ROOT"/})"
  else
    ok "$1"
  fi
}

expect_file_contains "verify-r4 checks the framework layout" "$VERIFY_R4" "check_pcm2text_framework"
expect_file_contains "verify-r4 checks the span dylib" "$VERIFY_R4" "check_pcm2text_span_dylib"
expect_file_contains "verify-r4 checks span arm64-only" "$VERIFY_R4" 'pcm2text_check_arm64_only "$dylib"'
expect_file_contains "verify-r4 checks the sidecar directory" "$VERIFY_R4" "check_pcm2text_libs"
expect_file_contains "verify-r4 checks the app helper and libs" "$VERIFY_R4" "check_pcm2text_in_app"
expect_file_contains "verify-r4 section checks dist/r4/pcm2text" "$VERIFY_R4" 'check_pcm2text_binary "$PCM2TEXT_BIN" "pcm2text" dist'
expect_file_contains "verify-r4 section checks dist/r4/pcm2text-libs" "$VERIFY_R4" 'check_pcm2text_libs "$OUT/pcm2text-libs"'
expect_file_contains "verify-r4 rejects stale backend-mode" "$VERIFY_R4" "dist/r4/backend-mode is a stale marker"
for legacy in check_pcm2text_sidecars pcm2text_dist_backend_mode pcm2text_minos_le_12 \
              PCM2TEXT_SIDECAR_DUALS PCM2TEXT_SIDECAR_METAL; do
  expect_file_absent "verify-r4 no longer defines $legacy" "$VERIFY_R4" "$legacy"
done
expect_file_absent "verify-r4 no longer calls verify_artifact.py" "$VERIFY_R4" "verify_artifact.py"

scan_legacy() { # <file> <array-start-literal>
  awk -v start="$2" '
    index($0, start) == 1 { skip = 1 }
    skip {
      if ($0 ~ /^\)[[:space:]]*$/) { skip = 0 }
      next
    }
    /libtranscribe\.dylib|libggml|silero_vad|prebuilt-dlopen|transcribe\.cpp|transcribe_abi/ {
      print FILENAME ":" NR ":" $0
    }
  ' "$1"
}

for pair in \
  "$VERIFY_R4|PCM2TEXT_FORBIDDEN_MARKERS=(" \
  "$BUILD_HELPER|HELPER_FORBIDDEN_MARKERS=("; do
  scan_file="${pair%%|*}"
  scan_start="${pair#*|}"
  CASES=$((CASES + 1))
  scan_hits="$(scan_legacy "$scan_file" "$scan_start")"
  if [ -z "$scan_hits" ]; then
    ok "legacy C++/ggml names only appear in forbidden-marker list: ${scan_file#"$ROOT"/}"
  else
    bad "legacy C++/ggml names outside forbidden-marker list: $scan_hits"
  fi
done

expect_file_contains "build-helper downloads Cmlx without proxies" "$BUILD_HELPER" "curl --noproxy '*'"
expect_file_contains "build-helper uses the resolved lockfile" "$BUILD_HELPER" "--force-resolved-versions"
expect_file_contains "build-helper thins Cmlx to arm64" "$BUILD_HELPER" "-thin arm64"
expect_file_contains "build-helper thins Span to arm64" "$BUILD_HELPER" "thin_span_dylib"
expect_file_contains "build-helper strips helper debug symbols" "$BUILD_HELPER" 'strip -x "$STAGE_DIR/pcm2text"'
expect_file_contains "build-helper verifies no build-host symbol paths" "$BUILD_HELPER" "check_no_build_paths"
expect_file_contains "build-helper validates cached checkout status" "$BUILD_HELPER" "checkout_status_matches_patch"
expect_file_contains "build-helper hashes extracted Cmlx tree" "$BUILD_HELPER" "Cmlx.xcframework.tree.sha256"
expect_file_contains "build-helper deletes build-machine rpaths" "$BUILD_HELPER" "install_name_tool -delete_rpath"
expect_file_contains "build-helper signs ad-hoc" "$BUILD_HELPER" "codesign --force --sign -"
expect_file_contains "build-helper verifies outputs" "$BUILD_HELPER" "verify_outputs"
for legacy in PCM2TEXT_SIDECARS check_pcm2text_sidecars; do
  expect_file_absent "build-helper has no legacy variable/function $legacy" "$BUILD_HELPER" "$legacy"
done
CASES=$((CASES + 1))
if grep -qE 'xcrun[[:space:]]+metal|downloadComponent[[:space:]]+MetalToolchain|xcrun[[:space:]]+metal' \
   "$BUILD_HELPER" "$BUILD_ENGINE" "$VERIFY_R4" "$CI_YML" "$RELEASE_YML"; then
  bad "build/verify scripts or workflows must not invoke Metal shader compilation"
else
  ok "build/verify scripts and workflows never invoke Metal shader compilation"
fi

expect_file_contains "build-engine delegates to engine/build-helper.sh" "$BUILD_ENGINE" 'HELPER="$ENGINE_DIR/build-helper.sh"'
expect_file_contains "build-engine verifies cached outputs" "$BUILD_ENGINE" '--verify-only "$CACHE_OUT"'
expect_file_contains "build-engine verifies installed outputs" "$BUILD_ENGINE" '--verify-only "$OUT"'
expect_file_contains "build-engine builds into cache output" "$BUILD_ENGINE" '--out "$CACHE_OUT"'
expect_file_contains "build-engine removes stale backend-mode marker" "$BUILD_ENGINE" 'rm -f "$OUT/backend-mode"'
expect_file_contains "build-engine pins mlx-swift in fingerprint" "$BUILD_ENGINE" 'mlx_swift=0.33.1@4838dd67987ffb10bfa75005cdf5f8766171d3e8'
expect_file_contains "build-engine pins mlx-audio-swift in fingerprint" "$BUILD_ENGINE" 'mlx_audio_swift=v0.2.2@ea001a1087a813abd1d73d7267fb9f807bddb319'
expect_file_contains "build-engine pins Cmlx SHA-256 in fingerprint" "$BUILD_ENGINE" 'cmlx_sha256=096f91a34e760cf1b255a9c9bcad4131f9a6b856bb2ea0b460ce353d4610531d'
for legacy in libtranscribe libggml silero_vad PCM2TEXT_SIDECARS verify_artifact.py; do
  expect_file_absent "build-engine has no legacy reference to $legacy" "$BUILD_ENGINE" "$legacy"
done

expect_file_contains "check-helper-arch enforces minos 14.0" "$CHECK_ARCH" 'helper must target macOS 14.0'
expect_file_contains "check-helper-arch enforces helper rpath" "$CHECK_ARCH" '@executable_path/pcm2text-libs'
expect_file_contains "check-helper-arch accepts Cmlx framework path" "$CHECK_ARCH" '@rpath/Cmlx.framework/Versions/A/Cmlx'
expect_file_contains "check-helper-arch accepts span dylib path" "$CHECK_ARCH" 'libswiftCompatibilitySpan.dylib'
expect_file_contains "check-helper-arch rejects XKCP symbols" "$CHECK_ARCH" 'XKCP|Keccak|Kangaroo|FIPS202'
expect_file_absent "check-helper-arch has no legacy sidecars" "$CHECK_ARCH" "libtranscribe"
expect_file_absent "check-helper-arch has no legacy ggml dependency" "$CHECK_ARCH" "libggml"
expect_file_absent "check-helper-arch has no legacy silero dependency" "$CHECK_ARCH" "silero_vad"

expect_file_contains "offline gate runs engine/tests/run.sh" "$VERIFY_OFFLINE" 'engine/tests/run.sh'
expect_file_contains "shellcheck gate covers engine-helper-test.sh" "$RUN_SHELLCHECK" 'packaging/tests/engine-helper-test.sh'
expect_file_contains "CI uses the macos-26 runner" "$CI_YML" "runs-on: macos-26"
expect_file_absent "CI does not use the older macos-15 runner" "$CI_YML" "macos-15"
expect_file_absent "CI does not use macos-latest" "$CI_YML" "macos-latest"
expect_file_absent "CI never selects the Xcode 26.3 toolchain" "$CI_YML" "Xcode_26.3"
expect_file_absent "CI never overrides the active Xcode" "$CI_YML" "DEVELOPER_DIR"
expect_file_contains "CI helper guard requires Xcode >= 26.4" "$CI_YML" "Xcode >= 26.4 is required"
expect_file_contains "CI helper guard requires Swift >= 6.3" "$CI_YML" "Swift >= 6.3 is required"
expect_file_contains "CI builds the Swift MLX helper" "$CI_YML" "bash packaging/build-engine.sh"
expect_file_contains "CI verifies vendored swift-asn1 NOTICE byte-for-byte" "$CI_YML" "cmp engine/.build/spm/checkouts/swift-asn1/NOTICE.txt LICENSES/swift-asn1-NOTICE.txt"
expect_file_contains "CI verifies vendored mlx-swift ACKNOWLEDGMENTS byte-for-byte" "$CI_YML" "cmp engine/.build/mlx-swift/ACKNOWLEDGMENTS.md LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt"
expect_file_contains "CI runs the helper arch check" "$CI_YML" "bash packaging/ci/check-helper-arch.sh dist/r4/pcm2text"
expect_file_contains "CI runs engine offline tests" "$CI_YML" "bash engine/tests/run.sh"
expect_file_contains "CI smoke-tests unsupported model type" "$CI_YML" "unsupported-model-type"
expect_file_contains "CI scanning rejects PCM2TEXT_STUB_ marker" "$CI_YML" "PCM2TEXT_STUB_"
expect_file_contains "release build uses macos-26" "$RELEASE_YML" "runs-on: macos-26"
expect_file_absent "release build does not use the older macos-15 runner" "$RELEASE_YML" "macos-15"
expect_file_absent "release build does not use macos-latest" "$RELEASE_YML" "macos-latest"
expect_file_absent "release build never selects the Xcode 26.3 toolchain" "$RELEASE_YML" "Xcode_26.3"
expect_file_absent "release build never overrides the active Xcode" "$RELEASE_YML" "DEVELOPER_DIR"
expect_file_contains "release helper guard requires Xcode >= 26.4" "$RELEASE_YML" "Xcode >= 26.4 is required"
expect_file_contains "release helper guard requires Swift >= 6.3" "$RELEASE_YML" "Swift >= 6.3 is required"
expect_file_contains "release build builds the Swift MLX helper" "$RELEASE_YML" "bash packaging/build-engine.sh"
expect_file_contains "release build verifies vendored swift-asn1 NOTICE byte-for-byte" "$RELEASE_YML" "cmp engine/.build/spm/checkouts/swift-asn1/NOTICE.txt LICENSES/swift-asn1-NOTICE.txt"
expect_file_contains "release build verifies vendored mlx-swift ACKNOWLEDGMENTS byte-for-byte" "$RELEASE_YML" "cmp engine/.build/mlx-swift/ACKNOWLEDGMENTS.md LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt"
expect_file_contains "release offline gates run engine tests" "$RELEASE_YML" "bash engine/tests/run.sh"


# ---- stage-3 build-installer / verify-r4 static contract ---------------------
BUILD_INSTALLER="${BUILD_INSTALLER:-$ROOT/packaging/build-installer.sh}"

extract_bi_markers() {
  awk '
    /for marker in \\$/ { flag = 1; next }
    flag && /; do/ { sub(/; do.*/, ""); print; exit }
    flag { print }
  ' "$BUILD_INSTALLER" | sed -e "s/^[[:space:]]*'//" -e 's/[[:space:]]*\\$//' -e "s/'$//"
}
extract_bi_markers > "$WORK/bi-markers.txt"
dump_array "$VERIFY_R4" PCM2TEXT_MARKERS > "$WORK/r4-markers.txt"
CASES=$((CASES + 1))
if [ -s "$WORK/bi-markers.txt" ] && diff -u "$WORK/r4-markers.txt" "$WORK/bi-markers.txt" >/dev/null 2>&1; then
  ok "build-installer pcm2text marker table matches verify-r4/build-helper"
else
  bad "build-installer pcm2text marker table differs from verify-r4"
  diff -u "$WORK/r4-markers.txt" "$WORK/bi-markers.txt" 2>/dev/null | sed 's/^/      /' || true
fi
expect_file_contains "build-installer checks PCM2TEXT_STUB_" "$BUILD_INSTALLER" "'PCM2TEXT_STUB_'"
expect_file_contains "build-installer checks stub[" "$BUILD_INSTALLER" "'stub['"

BI_STATIC_CONSTS="$WORK/bi-static-consts.sh"
: > "$BI_STATIC_CONSTS"
for bi_var in PCM2TEXT_CMLX_FRAMEWORK PCM2TEXT_SPAN_DYLIB; do
  grep -m 1 -E "^${bi_var}=" "$BUILD_INSTALLER" >> "$BI_STATIC_CONSTS" || true
done
awk '/^PCM2TEXT_SIDECARS=\(/ { flag = 1 } flag { print } flag && /^\)[[:space:]]*$/ { exit }' \
  "$BUILD_INSTALLER" >> "$BI_STATIC_CONSTS"
printf 'printf "%%s\\n" "${PCM2TEXT_SIDECARS[@]}"\n' >> "$BI_STATIC_CONSTS"
bi_sidecars="$(bash "$BI_STATIC_CONSTS")"
r4_sidecars="$(dump_array "$VERIFY_R4" PCM2TEXT_SIDECAR_ALL)"
CASES=$((CASES + 1))
if [ -n "$bi_sidecars" ] && [ "$bi_sidecars" = "$r4_sidecars" ]; then
  ok "build-installer sidecar set matches verify-r4 PCM2TEXT_SIDECAR_ALL"
else
  bad "build-installer sidecar set differs from verify-r4"
fi
expect_equal "build-installer PCM2TEXT_SOURCE value" \
  "$(scalar_value "$BUILD_INSTALLER" PCM2TEXT_SOURCE)" "mlx-swift"
expect_equal "build-installer PCM2TEXT_MLX value" \
  "$(scalar_value "$BUILD_INSTALLER" PCM2TEXT_MLX)" "mlx-swift 0.33.1 / mlx-audio-swift v0.2.2"
expect_equal "build-installer CMLX_FRAMEWORK matches verify-r4" \
  "$(scalar_value "$BUILD_INSTALLER" PCM2TEXT_CMLX_FRAMEWORK)" "$PCM2TEXT_CMLX_FRAMEWORK"
expect_equal "build-installer SPAN_DYLIB matches verify-r4" \
  "$(scalar_value "$BUILD_INSTALLER" PCM2TEXT_SPAN_DYLIB)" "$PCM2TEXT_SPAN_DYLIB"

expect_file_contains "build-installer manifest writes pcm2text_source" "$BUILD_INSTALLER" 'pcm2text_source=$PCM2TEXT_SOURCE'
expect_file_contains "build-installer manifest writes pcm2text_mlx" "$BUILD_INSTALLER" 'pcm2text_mlx=$PCM2TEXT_MLX'
expect_file_contains "build-installer compiles the bridge for arm64 macOS 14.0" "$BUILD_INSTALLER" 'target arm64-apple-macos14.0'
expect_file_contains "build-installer defines build_bridge" "$BUILD_INSTALLER" 'build_bridge()'
expect_file_contains "build-installer calls build_bridge" "$BUILD_INSTALLER" 'if ! build_bridge; then'
expect_file_contains "build-installer checks the staged app main executable is arm64-only" "$BUILD_INSTALLER" 'require_arm64_only_binary "$APP/Contents/MacOS/$app_exe_name"'
expect_file_contains "build-installer checks App.framework AOT is arm64-only" "$BUILD_INSTALLER" 'require_arm64_only_binary "$APP_AOT"'
expect_file_contains "build-installer requires an arm64 slice in FlutterMacOS" "$BUILD_INSTALLER" 'require_arm64_slice_binary "$FLUTTER_FW"'
expect_file_contains "build-installer checks the embedded bridge is arm64-only" "$BUILD_INSTALLER" 'require_arm64_only_binary "$HELPER"'
expect_file_contains "build-installer checks the pcm2text helper is arm64-only" "$BUILD_INSTALLER" 'require_arm64_only_binary "$PCM2TEXT_HELPER"'
expect_file_contains "build-installer checks the driver is arm64-only" "$BUILD_INSTALLER" 'require_arm64_only_binary "$DRIVER_BIN"'
expect_file_contains "build-installer embeds the pcm2text helper" "$BUILD_INSTALLER" 'embed_pcm2text_helper "$APP"'
expect_file_contains "build-installer checks Cmlx in the app payload" "$BUILD_INSTALLER" 'pcm2text-libs/Cmlx.framework/Versions/A/Cmlx'
expect_file_contains "build-installer checks span in the app payload" "$BUILD_INSTALLER" 'pcm2text-libs/libswiftCompatibilitySpan.dylib'
expect_file_contains "build-installer requires arm64-only span sidecar" "$BUILD_INSTALLER" 'require_arm64_only_binary "$libs_dst/$PCM2TEXT_SPAN_DYLIB"'
expect_file_contains "build-installer Distribution restricts hostArchitectures" "$BUILD_INSTALLER" 'hostArchitectures="arm64"'
expect_file_contains "build-installer Distribution requires macOS 14.0" "$BUILD_INSTALLER" '<os-version min="14.0"/>'
for legacy in pcm2text_backend_mode PCM2TEXT_ENGINE_MODE backend-mode \
              libtranscribe.dylib libggml.dylib libggml-base.dylib libggml-cpu.dylib libggml-metal.dylib \
              silero_vad build_universal_bridge x86_64-apple-macos 'lipo -create'; do
  expect_file_absent "build-installer has no legacy $legacy" "$BUILD_INSTALLER" "$legacy"
done

expect_file_contains "verify-r4 defines check_release_app_minos" "$VERIFY_R4" 'check_release_app_minos() {'
expect_file_contains "verify-r4 runs check_release_app_minos on dist app" "$VERIFY_R4" 'check_release_app_minos "$DIST_APP" "dist/$APP_NAME"'
expect_file_contains "verify-r4 runs check_release_app_minos on installer payload" "$VERIFY_R4" 'check_release_app_minos "$PAYLOAD_APP" "installer app payload"'
expect_file_contains "verify-r4 checks main executable arm64-only" "$VERIFY_R4" 'check_universal_app_binary "$app/Contents/MacOS/$app_exe_name" "$label main executable"'
expect_file_contains "verify-r4 checks App.framework AOT arm64-only" "$VERIFY_R4" 'check_universal_app_binary "$aot" "$label App.framework AOT"'
expect_file_contains "verify-r4 allows universal FlutterMacOS framework" "$VERIFY_R4" 'check_universal_app_binary "$flutter_fw" "$label FlutterMacOS framework" has-arm64'
expect_file_contains "verify-r4 checks embedded bridge arm64-only" "$VERIFY_R4" 'check_universal_app_binary "$helper" "$label embedded helper"'
expect_file_contains "verify-r4 checks driver arm64-only" "$VERIFY_R4" 'driver is not arm64-only'
expect_file_contains "verify-r4 checks driver minos 14.0" "$VERIFY_R4" 'driver minos == 14.0'
expect_file_contains "verify-r4 checks driver LSMinimumSystemVersion 14.0" "$VERIFY_R4" 'driver LSMinimumSystemVersion = 14.0'
expect_file_contains "verify-r4 checks Distribution hostArchitectures arm64" "$VERIFY_R4" 'installer Distribution restricts hostArchitectures to arm64 (no x86_64)'
expect_file_contains "verify-r4 checks Distribution os-version 14.0" "$VERIFY_R4" 'installer Distribution requires macOS 14.0 (<os-version min="14.0"/>)'
expect_file_contains "verify-r4 checks pcm2text source manifest field" "$VERIFY_R4" 'build-manifest pcm2text_source = mlx-swift'
expect_file_contains "verify-r4 checks pcm2text mlx manifest field" "$VERIFY_R4" 'build-manifest pcm2text_mlx = mlx-swift 0.33.1 / mlx-audio-swift v0.2.2'
expect_file_contains "verify-r4 rejects pcm2text_backend_mode" "$VERIFY_R4" 'build-manifest has no pcm2text_backend_mode field'
expect_file_contains "verify-r4 checks Cmlx sidecar in installer BOM" "$VERIFY_R4" 'for sidecar in Cmlx.framework libswiftCompatibilitySpan.dylib; do'
expect_file_contains "release-assets requires pcm2text_source=mlx-swift" "$ROOT/packaging/ci/release-assets.sh" 'pcm2text_source=mlx-swift'
expect_file_contains "release-assets requires pcm2text_mlx pin" "$ROOT/packaging/ci/release-assets.sh" 'pcm2text_mlx=mlx-swift 0.33.1 / mlx-audio-swift v0.2.2'
expect_file_contains "release-assets rejects pcm2text_backend_mode" "$ROOT/packaging/ci/release-assets.sh" 'still contains the removed pcm2text_backend_mode field'

# ---- summary -----------------------------------------------------------------
echo
if [ "$FAIL" -ne 0 ]; then
  echo "ENGINE HELPER TESTS: FAILURES PRESENT"
  exit 1
fi
echo "ENGINE HELPER TESTS: ALL PASS ($CASES cases)"
exit 0
