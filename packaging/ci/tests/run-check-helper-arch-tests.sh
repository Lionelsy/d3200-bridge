#!/bin/bash
# Behaviour tests for packaging/ci/check-helper-arch.sh.
#
# Builds a host-only and a universal (arm64 + x86_64) Mach-O stub in a
# temporary directory, then exercises the real checker against those binaries
# and against a fake lipo on PATH for edge-case architecture lists and failure
# propagation. The repository is only read; nothing is installed or privileged.
#
# Final line: CHECK-HELPER-ARCH TESTS: ALL PASS | FAILURES PRESENT

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
SCRIPT="$ROOT/packaging/ci/check-helper-arch.sh"
[ -f "$SCRIPT" ] || { echo "missing checker: $SCRIPT" >&2; exit 2; }

if command -v clang >/dev/null 2>&1; then
  CC=clang
elif command -v cc >/dev/null 2>&1; then
  CC=cc
else
  echo "missing required command: clang or cc" >&2
  exit 2
fi
command -v lipo >/dev/null 2>&1 || { echo "missing required command: lipo" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/check-helper-arch-tests.XXXXXX")"
trap 'rm -rf "${WORK:?}"' EXIT

FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

cat > "$WORK/stub.c" <<'C'
int main(void) { return 0; }
C
"$CC" -o "$WORK/host-only" "$WORK/stub.c" || { echo "stub compile failed" >&2; exit 2; }
"$CC" -arch arm64 -arch x86_64 -o "$WORK/universal" "$WORK/stub.c" || { echo "universal stub compile failed" >&2; exit 2; }
printf 'not a mach-o binary\n' > "$WORK/text"

OUT=""
RC=0
run_checker() { # <bin-path> [PATH prefix]
  local bin="$1" prefix="${2:-}"
  if [ -n "$prefix" ]; then
    OUT="$(PATH="$prefix:$PATH" bash "$SCRIPT" "$bin" 2>&1)"
  else
    OUT="$(bash "$SCRIPT" "$bin" 2>&1)"
  fi
  RC=$?
}

expect_ok() { # <desc> <bin-path> [PATH prefix]
  CASES=$((CASES + 1))
  run_checker "$2" "${3:-}"
  if [ "$RC" -eq 0 ] && printf '%s\n' "$OUT" | grep -qxF 'RESULT: OK'; then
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
    OUT="$(bash "$SCRIPT" "$bin" 2>&1)"
    RC=$?
  else
    OUT="$(PATH="$prefix:$PATH" bash "$SCRIPT" "$bin" 2>&1)"
    RC=$?
  fi
  if [ "$RC" -eq "$want" ] && printf '%s\n' "$OUT" | grep -qF -- "$needle"; then
    ok "$desc"
  else
    bad "$desc (rc=$RC, expected rc=$want and '$needle')"
    printf '%s\n' "$OUT" | sed 's/^/      /'
  fi
}

echo "==> usage and basic failures"
CASES=$((CASES + 1))
OUT="$(bash "$SCRIPT" 2>&1)"
RC=$?
if [ "$RC" -eq 2 ] && printf '%s\n' "$OUT" | grep -qF 'usage:'; then
  ok "missing argument exits 2 with usage"
else
  bad "missing argument exits 2 with usage (rc=$RC)"
  printf '%s\n' "$OUT" | sed 's/^/      /'
fi

CASES=$((CASES + 1))
OUT="$(bash "$SCRIPT" "$WORK/universal" extra 2>&1)"
RC=$?
if [ "$RC" -eq 2 ]; then
  ok "extra argument exits 2"
else
  bad "extra argument exits 2 (rc=$RC)"
  printf '%s\n' "$OUT" | sed 's/^/      /'
fi

expect_fail "missing file exits 1" "$WORK/does-not-exist" "not found"
expect_fail "text file exits 1" "$WORK/text" "lipo -archs failed"

echo "==> real binaries"
expect_ok "universal arm64+x86_64 binary passes" "$WORK/universal"
expect_fail "host-only binary fails and names the missing slice" "$WORK/host-only" "slice missing"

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

stub_case() { # <desc> <archs or empty> <expect pass|fail> [needle] [exit-code]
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
  OUT="$(LIPO_LOG="$WORK/lipo.log" LIPO_STATE="$STUB_STATE" PATH="$STUB_BIN:$PATH" \
    bash "$SCRIPT" "$WORK/universal" 2>&1)"
  RC=$?
  if [ "$expect" = "pass" ]; then
    if [ "$RC" -eq 0 ] && printf '%s\n' "$OUT" | grep -qxF 'RESULT: OK' \
      && grep -q '^\-archs ' "$WORK/lipo.log"; then
      ok "$desc"
    else
      bad "$desc (rc=$RC)"
      printf '%s\n' "$OUT" | sed 's/^/      /'
    fi
  else
    if [ "$RC" -ne 0 ] && printf '%s\n' "$OUT" | grep -qF -- "$needle"; then
      ok "$desc"
    else
      bad "$desc (rc=$RC, expected failure with '$needle')"
      printf '%s\n' "$OUT" | sed 's/^/      /'
    fi
  fi
}

stub_case "arm64e x86_64 fails (arm64e is not arm64)" "arm64e x86_64" fail "arm64 slice missing"
stub_case "x86_64 only fails" "x86_64" fail "arm64 slice missing"
stub_case "arm64 only fails" "arm64" fail "x86_64 slice missing"
stub_case "x86_64h arm64 fails (x86_64h is not x86_64)" "x86_64h arm64" fail "x86_64 slice missing"
stub_case "x86_64 arm64 passes" "x86_64 arm64" pass
stub_case "arm64 x86_64 arm64e passes with extra slice" "arm64 x86_64 arm64e" pass
stub_case "empty lipo output fails" "" fail "slice missing"
stub_case "lipo failure propagates" "arm64 x86_64" fail "lipo -archs failed" 1

echo
if [ "$FAIL" -ne 0 ]; then
  echo "CHECK-HELPER-ARCH TESTS: FAILURES PRESENT"
  exit 1
fi
echo "CHECK-HELPER-ARCH TESTS: ALL PASS ($CASES cases)"
exit 0
