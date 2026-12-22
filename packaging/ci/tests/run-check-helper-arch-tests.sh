#!/bin/bash
# Behaviour tests for packaging/ci/check-helper-arch.sh.
#
# Builds real arm64 macOS 14 helper fixtures linked against throwaway
# Cmlx.framework and libswiftCompatibilitySpan.dylib stubs, then exercises the
# real checker against valid and contract-breaking binaries: universal and
# x86_64-only slices, arm64e, wrong minos, missing/extra/absolute rpath,
# non-system and missing dependencies, forbidden XKCP symbols, and tool
# failure propagation via PATH stubs. The repository is only read; nothing is
# installed or privileged.
#
# Final line: CHECK-HELPER-ARCH TESTS: ALL PASS | FAILURES PRESENT

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
SCRIPT="$ROOT/packaging/ci/check-helper-arch.sh"
[ -f "$SCRIPT" ] || { echo "missing checker: $SCRIPT" >&2; exit 2; }

if [ -x /usr/bin/clang ]; then
  CC=/usr/bin/clang
elif command -v clang >/dev/null 2>&1; then
  CC="$(command -v clang)"
elif command -v cc >/dev/null 2>&1; then
  CC="$(command -v cc)"
else
  echo "missing required command: clang or cc" >&2
  exit 2
fi
if [ -x /usr/bin/lipo ]; then
  REAL_LIPO=/usr/bin/lipo
else
  REAL_LIPO="$(command -v lipo)"
fi
for tool in vtool otool nm; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing required command: $tool" >&2; exit 2; }
done
if [ ! -x /usr/bin/lipo ] || [ ! -x /usr/bin/vtool ] || [ ! -x /usr/bin/otool ] || [ ! -x /usr/bin/nm ]; then
  echo "missing required macOS toolchain commands under /usr/bin" >&2
  exit 2
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/check-helper-arch-tests.XXXXXX")"
trap 'rm -rf "${WORK:?}"' EXIT

FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

# Keep the real macOS tools ahead of any locally installed toolchain copies
# while allowing a stubbed tool directory to shadow them when requested.
BASE_PATH="/usr/bin:/bin:/usr/sbin:/sbin"
OUT=""
RC=0
run_checker() { # <bin-path> [PATH prefix]
  local bin="$1" prefix="${2:-}"
  if [ -n "$prefix" ]; then
    OUT="$(PATH="$prefix:$BASE_PATH" bash "$SCRIPT" "$bin" 2>&1)"
  else
    OUT="$(PATH="$BASE_PATH" bash "$SCRIPT" "$bin" 2>&1)"
  fi
  RC=$?
}

expect_ok() { # <desc> <bin-path> [PATH prefix]
  CASES=$((CASES + 1))
  run_checker "$2" "${3:-}"
  if [ "$RC" -eq 0 ] && grep -qxF 'RESULT: OK' <<< "$OUT"; then
    ok "$1"
  else
    bad "$1 (rc=$RC)"
    printf '%s\n' "$OUT" | sed 's/^/      /'
  fi
}

expect_fail() { # <desc> <bin-path> <needle> [expected-rc] [PATH prefix]
  CASES=$((CASES + 1))
  local desc="$1" bin="$2" needle="$3" want="${4:-1}" prefix="${5:-}"
  if [ -z "$prefix" ]; then
    OUT="$(PATH="$BASE_PATH" bash "$SCRIPT" "$bin" 2>&1)"
  else
    OUT="$(PATH="$prefix:$BASE_PATH" bash "$SCRIPT" "$bin" 2>&1)"
  fi
  RC=$?
  if [ "$RC" -eq "$want" ] && grep -qF -- "$needle" <<< "$OUT"; then
    ok "$desc"
  else
    bad "$desc (rc=$RC, expected rc=$want and '$needle')"
    printf '%s\n' "$OUT" | sed 's/^/      /'
  fi
}

echo "==> usage and basic failures"
CASES=$((CASES + 1))
OUT="$(PATH="$BASE_PATH" bash "$SCRIPT" 2>&1)"
RC=$?
if [ "$RC" -eq 2 ] && grep -qF 'usage:' <<< "$OUT"; then
  ok "missing argument exits 2 with usage"
else
  bad "missing argument exits 2 with usage (rc=$RC)"
  printf '%s\n' "$OUT" | sed 's/^/      /'
fi

CASES=$((CASES + 1))
OUT="$(PATH="$BASE_PATH" bash "$SCRIPT" "$WORK/placeholder" extra 2>&1)"
RC=$?
if [ "$RC" -eq 2 ]; then
  ok "extra argument exits 2"
else
  bad "extra argument exits 2 (rc=$RC)"
  printf '%s\n' "$OUT" | sed 's/^/      /'
fi

printf 'not a mach-o binary\n' > "$WORK/text"
expect_fail "missing file exits 1" "$WORK/does-not-exist" "not found"
expect_fail "text file exits 1" "$WORK/text" "lipo -archs failed"

echo "==> building helper fixtures"
cat > "$WORK/stub.c" <<'C'
int main(void) { return 0; }
C
cat > "$WORK/cmlx.c" <<'C'
int cmlx_fixture(void) { return 7; }
C
cat > "$WORK/span.c" <<'C'
int span_fixture(void) { return 3; }
C
cat > "$WORK/main.c" <<'C'
extern int cmlx_fixture(void);
extern int span_fixture(void);
int main(void) { return (cmlx_fixture() + span_fixture()) == 10 ? 0 : 1; }
C
cat > "$WORK/main_cmlx.c" <<'C'
extern int cmlx_fixture(void);
int main(void) { return cmlx_fixture() == 7 ? 0 : 1; }
C
cat > "$WORK/main_span.c" <<'C'
extern int span_fixture(void);
int main(void) { return span_fixture() == 3 ? 0 : 1; }
C
cat > "$WORK/fake.c" <<'C'
int fake_fixture(void) { return 11; }
C
cat > "$WORK/main_foreign.c" <<'C'
extern int cmlx_fixture(void);
extern int span_fixture(void);
extern int fake_fixture(void);
int main(void) { return (cmlx_fixture() + span_fixture() + fake_fixture()) == 21 ? 0 : 1; }
C

LIBS="$WORK/fixture-libs"
FW="$LIBS/Cmlx.framework"
mkdir -p "$FW/Versions/A"
"$CC" -dynamiclib -target arm64-apple-macos14.0 \
  -install_name '@rpath/Cmlx.framework/Versions/A/Cmlx' \
  -o "$FW/Versions/A/Cmlx" "$WORK/cmlx.c" || { echo "Cmlx fixture failed" >&2; exit 2; }
ln -sfn A "$FW/Versions/Current"
ln -sfn Versions/Current/Cmlx "$FW/Cmlx"
"$CC" -dynamiclib -target arm64-apple-macos11.0 \
  -install_name '@rpath/libswiftCompatibilitySpan.dylib' \
  -o "$LIBS/libswiftCompatibilitySpan.dylib" "$WORK/span.c" || { echo "span fixture failed" >&2; exit 2; }
"$CC" -dynamiclib -target arm64-apple-macos14.0 \
  -install_name '@rpath/libfake.dylib' \
  -o "$LIBS/libfake.dylib" "$WORK/fake.c" || { echo "fake dylib fixture failed" >&2; exit 2; }

build_helper() { # <out> <source> [extra args...]
  local out="$1" src="$2"
  shift 2
  "$CC" -target arm64-apple-macos14.0 -o "$out" "$src" \
    -F "$LIBS" -framework Cmlx \
    -L "$LIBS" -lswiftCompatibilitySpan "$@"
}

GOOD="$WORK/helper-good"
build_helper "$GOOD" "$WORK/main.c" -Wl,-rpath,@executable_path/pcm2text-libs \
  || { echo "good fixture build failed" >&2; exit 2; }

X86_STUB="$WORK/stub-x86_64"
"$CC" -target x86_64-apple-macos14.0 -o "$X86_STUB" "$WORK/stub.c" \
  || { echo "x86_64 stub build failed" >&2; exit 2; }
ARM64_STUB="$WORK/stub-arm64"
"$CC" -target arm64-apple-macos14.0 -o "$ARM64_STUB" "$WORK/stub.c" \
  || { echo "arm64 stub build failed" >&2; exit 2; }

UNIVERSAL="$WORK/helper-universal"
"$REAL_LIPO" -create "$GOOD" "$X86_STUB" -output "$UNIVERSAL" >/dev/null 2>&1 \
  || { echo "universal fixture build failed" >&2; exit 2; }

MINOS13="$WORK/helper-minos13"
"$CC" -target arm64-apple-macos13.0 -o "$MINOS13" "$WORK/stub.c" \
  || { echo "minos13 fixture build failed" >&2; exit 2; }
MINOS15="$WORK/helper-minos15"
"$CC" -target arm64-apple-macos15.0 -o "$MINOS15" "$WORK/stub.c" \
  || { echo "minos15 fixture build failed" >&2; exit 2; }
ARM64E="$WORK/helper-arm64e"
"$CC" -target arm64e-apple-macos14.0 -o "$ARM64E" "$WORK/stub.c" \
  || { echo "arm64e fixture build failed" >&2; exit 2; }

NO_RPATH="$WORK/helper-no-rpath"
build_helper "$NO_RPATH" "$WORK/main.c" \
  || { echo "no-rpath fixture build failed" >&2; exit 2; }
BAD_RPATH="$WORK/helper-bad-rpath"
build_helper "$BAD_RPATH" "$WORK/main.c" \
  -Wl,-rpath,/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift-6.2/macosx \
  || { echo "bad-rpath fixture build failed" >&2; exit 2; }
EXTRA_RPATH="$WORK/helper-extra-rpath"
build_helper "$EXTRA_RPATH" "$WORK/main.c" \
  -Wl,-rpath,@executable_path/pcm2text-libs -Wl,-rpath,@loader_path \
  || { echo "extra-rpath fixture build failed" >&2; exit 2; }

FOREIGN_DEP="$WORK/helper-foreign-dep"
build_helper "$FOREIGN_DEP" "$WORK/main_foreign.c" \
  -L "$LIBS" -lfake -Wl,-rpath,@executable_path/pcm2text-libs \
  || { echo "foreign-dep fixture build failed" >&2; exit 2; }
NO_CMLX="$WORK/helper-no-cmlx"
"$CC" -target arm64-apple-macos14.0 -o "$NO_CMLX" "$WORK/main_span.c" \
  -L "$LIBS" -lswiftCompatibilitySpan -Wl,-rpath,@executable_path/pcm2text-libs \
  || { echo "no-cmlx fixture build failed" >&2; exit 2; }
NO_SPAN="$WORK/helper-no-span"
"$CC" -target arm64-apple-macos14.0 -o "$NO_SPAN" "$WORK/main_cmlx.c" \
  -F "$LIBS" -framework Cmlx -Wl,-rpath,@executable_path/pcm2text-libs \
  || { echo "no-span fixture build failed" >&2; exit 2; }

echo "==> real binaries"
expect_ok "arm64 minos 14.0 helper with sidecars and rpath passes" "$GOOD"
expect_fail "universal arm64+x86_64 helper is rejected" "$UNIVERSAL" "x86_64 slice present"
expect_fail "x86_64-only helper is rejected" "$X86_STUB" "x86_64 slice present"
expect_fail "arm64e-only helper is rejected" "$ARM64E" "arm64 slice missing"
expect_fail "helper with minos 13.0 is rejected" "$MINOS13" "minos is 13.0"
expect_fail "helper with minos 15.0 is rejected" "$MINOS15" "minos is 15.0"
expect_fail "helper without LC_RPATH is rejected" "$NO_RPATH" "missing rpath"
expect_fail "helper with absolute build-machine rpath is rejected" "$BAD_RPATH" "unexpected rpath"
expect_fail "helper with an extra rpath is rejected" "$EXTRA_RPATH" "unexpected rpath"
expect_fail "helper linked to a non-system dylib is rejected" "$FOREIGN_DEP" "non-system dependency"
expect_fail "helper missing the Cmlx dependency is rejected" "$NO_CMLX" "missing required dependency"
expect_fail "helper missing libswiftCompatibilitySpan is rejected" "$NO_SPAN" "missing required dependency"

for sym in XKCP_fixture KeccakP1600_fixture KangarooTwelve_fixture FIPS202_fixture; do
  sym_src="$WORK/sym-$sym.c"
  printf 'int %s(void) { return 0; }\n' "$sym" > "$sym_src"
  sym_bin="$WORK/helper-sym-$sym"
  build_helper "$sym_bin" "$WORK/main.c" "$sym_src" \
    -Wl,-rpath,@executable_path/pcm2text-libs \
    || { echo "fixture with $sym failed" >&2; exit 2; }
  expect_fail "forbidden symbol $sym is rejected" "$sym_bin" "$sym"
done

echo "==> fake lipo architecture lists"
STUB_BIN="$WORK/stub-bin"
STUB_STATE="$WORK/stub-state"
mkdir -p "$STUB_BIN" "$STUB_STATE"
cat > "$STUB_BIN/lipo" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$LIPO_LOG"
if [ -f "$LIPO_STATE/exit" ]; then
  rc="$(cat "$LIPO_STATE/exit")"
  echo "stub lipo: forced failure" >&2
  exit "$rc"
fi
if [ -f "$LIPO_STATE/archs" ]; then
  cat "$LIPO_STATE/archs"
fi
exit 0
STUB
chmod +x "$STUB_BIN/lipo"

stub_lipo_case() { # <desc> <archs or empty> <expect pass|fail> [needle] [exit-code]
  local desc="$1" archs="$2" expect="$3" needle="${4:-}" exit_code="${5:-}"
  rm -f "$STUB_STATE/exit"
  : > "$STUB_STATE/archs"
  if [ -n "$archs" ]; then
    printf '%s\n' "$archs" > "$STUB_STATE/archs"
  fi
  if [ -n "$exit_code" ]; then
    printf '%s\n' "$exit_code" > "$STUB_STATE/exit"
  fi
  CASES=$((CASES + 1))
  rm -f "$WORK/lipo.log"
  OUT="$(LIPO_LOG="$WORK/lipo.log" LIPO_STATE="$STUB_STATE" \
    PATH="$STUB_BIN:$BASE_PATH" bash "$SCRIPT" "$GOOD" 2>&1)"
  RC=$?
  if [ "$expect" = "pass" ]; then
    if [ "$RC" -eq 0 ] && grep -qxF 'RESULT: OK' <<< "$OUT" \
      && grep -q -- '-archs ' "$WORK/lipo.log"; then
      ok "$desc"
    else
      bad "$desc (rc=$RC)"
      printf '%s\n' "$OUT" | sed 's/^/      /'
    fi
  else
    if [ "$RC" -ne 0 ] && grep -qF -- "$needle" <<< "$OUT"; then
      ok "$desc"
    else
      bad "$desc (rc=$RC, expected failure with '$needle')"
      printf '%s\n' "$OUT" | sed 's/^/      /'
    fi
  fi
}

stub_lipo_case "stub lipo arm64 passes the architecture check" "arm64" pass
stub_lipo_case "stub lipo x86_64 arm64 is rejected" "x86_64 arm64" fail "x86_64 slice present"
stub_lipo_case "stub lipo arm64 x86_64 is rejected" "arm64 x86_64" fail "x86_64 slice present"
stub_lipo_case "stub lipo x86_64 only is rejected" "x86_64" fail "x86_64 slice present"
stub_lipo_case "stub lipo arm64e fails (arm64e is not arm64)" "arm64e" fail "arm64 slice missing"
stub_lipo_case "stub lipo arm64 arm64e is rejected" "arm64 arm64e" fail "unexpected architecture"
stub_lipo_case "stub lipo empty output is rejected" "" fail "no architectures"
stub_lipo_case "stub lipo failure propagates" "arm64" fail "lipo -archs failed" 7

echo "==> tool failure propagation"
rm -f "$STUB_BIN/lipo"
make_tool_stub() { # <name> <script-body>
  local name="$1" body="$2"
  printf '#!/bin/bash\n%s\n' "$body" > "$STUB_BIN/$name"
  chmod +x "$STUB_BIN/$name"
}
make_tool_stub vtool 'echo "stub vtool failure" >&2; exit 1'
expect_fail "vtool failure propagates" "$GOOD" "vtool -show-build failed" 1 "$STUB_BIN"
rm -f "$STUB_BIN/vtool"
make_tool_stub otool 'echo "stub otool failure" >&2; exit 1'
expect_fail "otool failure propagates" "$GOOD" "otool -l failed" 1 "$STUB_BIN"
rm -f "$STUB_BIN/otool"
make_tool_stub nm 'echo "stub nm failure" >&2; exit 1'
expect_fail "nm failure propagates" "$GOOD" "nm failed" 1 "$STUB_BIN"
make_tool_stub nm 'echo "no symbols" >&2; exit 0'
expect_fail "nm reporting no symbols fails closed" "$GOOD" "nm reported no symbols" 1 "$STUB_BIN"
rm -f "$STUB_BIN/nm"

echo
if [ "$FAIL" -ne 0 ]; then
  echo "CHECK-HELPER-ARCH TESTS: FAILURES PRESENT"
  exit 1
fi
echo "CHECK-HELPER-ARCH TESTS: ALL PASS ($CASES cases)"
exit 0
