#!/bin/bash
# Behaviour tests for packaging/ci/run-packaging-tests.sh.
#
# Copies the REAL runner into a throwaway fixture root and populates
# packaging/tests/*.sh and packaging/ci/tests/run-*.sh with stub scripts that
# log their execution. Verifies both directories run, a failure does not stop
# the remaining scripts, any failure yields a non-zero exit, and an all-pass
# run exits 0. Non-matching files are ignored.
#
# Final line: PACKAGING TEST RUNNER TESTS: ALL PASS | FAILURES PRESENT

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
REAL="$ROOT/packaging/ci/run-packaging-tests.sh"
[ -f "$REAL" ] || { echo "missing runner: $REAL" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/packaging-tests-runner-tests.XXXXXX")"
trap 'rm -rf "${WORK:?}"' EXIT

FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

FIX="$WORK/fixture"
mkdir -p "$FIX/packaging/ci/tests" "$FIX/packaging/tests"
cp "$REAL" "$FIX/packaging/ci/run-packaging-tests.sh"

make_stub() { # <path> <name> [exit-code]
  local path="$1" name="$2" code="${3:-0}"
  cat > "$path" <<EOF
#!/bin/bash
printf '%s\n' "$name" >> "\$RUN_LOG"
exit $code
EOF
}

make_stub "$FIX/packaging/tests/a-pass.sh" "packaging-tests:a-pass" 0
make_stub "$FIX/packaging/tests/b-fail.sh" "packaging-tests:b-fail" 1
make_stub "$FIX/packaging/tests/c-after.sh" "packaging-tests:c-after" 0
make_stub "$FIX/packaging/ci/tests/run-1-pass.sh" "ci-tests:run-1-pass" 0
make_stub "$FIX/packaging/ci/tests/run-2-after.sh" "ci-tests:run-2-after" 0
make_stub "$FIX/packaging/ci/tests/helper.sh" "ci-tests:helper-should-not-run" 0
make_stub "$FIX/packaging/ci/other.sh" "ci:other-should-not-run" 0

LOG="$WORK/run.log"

echo "==> failure propagates without stopping remaining scripts"
CASES=$((CASES + 1))
: > "$LOG"
OUT="$(RUN_LOG="$LOG" bash "$FIX/packaging/ci/run-packaging-tests.sh" 2>&1)"
RC=$?
expect_log="packaging-tests:a-pass
packaging-tests:b-fail
packaging-tests:c-after
ci-tests:run-1-pass
ci-tests:run-2-after"
if [ "$RC" -eq 1 ] \
  && [ "$(cat "$LOG")" = "$expect_log" ] \
  && printf '%s\n' "$OUT" | grep -qF 'FAILED: packaging/tests/b-fail.sh' \
  && printf '%s\n' "$OUT" | grep -qF 'PACKAGING TESTS: FAIL'; then
  ok "failure exits 1, both directories run, and b-fail does not stop later scripts"
else
  bad "failure propagation case (rc=$RC)"
  printf '%s\n' "$OUT" | sed 's/^/      /'
  printf '%s\n' "log:"; sed 's/^/      /' "$LOG"
fi

echo "==> all pass"
CASES=$((CASES + 1))
make_stub "$FIX/packaging/tests/b-fail.sh" "packaging-tests:b-fail" 0
: > "$LOG"
OUT="$(RUN_LOG="$LOG" bash "$FIX/packaging/ci/run-packaging-tests.sh" 2>&1)"
RC=$?
if [ "$RC" -eq 0 ] \
  && [ "$(cat "$LOG")" = "$expect_log" ] \
  && printf '%s\n' "$OUT" | grep -qF 'PACKAGING TESTS: PASS (5 files)'; then
  ok "all-pass run exits 0 and runs every test in both directories"
else
  bad "all-pass case (rc=$RC)"
  printf '%s\n' "$OUT" | sed 's/^/      /'
  printf '%s\n' "log:"; sed 's/^/      /' "$LOG"
fi

echo "==> only the newest file failed"
CASES=$((CASES + 1))
make_stub "$FIX/packaging/ci/tests/run-2-after.sh" "ci-tests:run-2-after" 1
: > "$LOG"
OUT="$(RUN_LOG="$LOG" bash "$FIX/packaging/ci/run-packaging-tests.sh" 2>&1)"
RC=$?
if [ "$RC" -eq 1 ] && [ "$(cat "$LOG")" = "$expect_log" ] \
  && printf '%s\n' "$OUT" | grep -qF 'FAILED: packaging/ci/tests/run-2-after.sh'; then
  ok "CI test failure also yields non-zero exit"
else
  bad "CI test failure case (rc=$RC)"
  printf '%s\n' "$OUT" | sed 's/^/      /'
fi

echo "==> empty fixture fails loudly"
CASES=$((CASES + 1))
EMPTY="$WORK/empty"
mkdir -p "$EMPTY/packaging/ci"
cp "$REAL" "$EMPTY/packaging/ci/run-packaging-tests.sh"
OUT="$(bash "$EMPTY/packaging/ci/run-packaging-tests.sh" 2>&1)"
RC=$?
if [ "$RC" -eq 1 ] && printf '%s\n' "$OUT" | grep -qF 'no packaging tests found'; then
  ok "runner with no tests exits 1"
else
  bad "empty runner fixture (rc=$RC)"
  printf '%s\n' "$OUT" | sed 's/^/      /'
fi

echo
if [ "$FAIL" -ne 0 ]; then
  echo "PACKAGING TEST RUNNER TESTS: FAILURES PRESENT"
  exit 1
fi
echo "PACKAGING TEST RUNNER TESTS: ALL PASS ($CASES cases)"
exit 0
