#!/bin/bash
# Policy and invocation tests for packaging/ci/run-shellcheck.sh.
#
# A stub shellcheck on PATH records the exact arguments and can force a
# finding; a PATH without shellcheck (only /usr/bin:/bin) verifies the
# explicit SKIP default and the --require failure mode. The real script is run
# from the real repository (read-only) and from a throwaway root to prove
# missing lint targets fail.
#
# Final line: SHELLCHECK POLICY TESTS: ALL PASS | FAILURES PRESENT

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
SCRIPT="$ROOT/packaging/ci/run-shellcheck.sh"
[ -f "$SCRIPT" ] || { echo "missing script: $SCRIPT" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/shellcheck-policy-tests.XXXXXX")"
trap 'rm -rf "${WORK:?}"' EXIT

FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

STUB_BIN="$WORK/bin"
STUB_STATE="$WORK/state"
LOG="$WORK/shellcheck.log"
mkdir -p "$STUB_BIN" "$STUB_STATE"
cat > "$STUB_BIN/shellcheck" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$SHELLCHECK_LOG"
if [ -f "$SHELLCHECK_STATE/fail-match" ]; then
  match="$(cat "$SHELLCHECK_STATE/fail-match")"
  case "$*" in
    *"$match"*)
      echo "stub shellcheck: forced finding in $match" >&2
      exit 1
      ;;
  esac
fi
exit 0
STUB
chmod +x "$STUB_BIN/shellcheck"

expected_files() {
  printf '%s\n' \
    packaging/embed-debug-helper.sh \
    packaging/verify-license.sh \
    packaging/ci/check-deps-license.sh \
    packaging/ci/check-helper-arch.sh \
    packaging/ci/release-assets.sh \
    packaging/ci/run-packaging-tests.sh \
    packaging/ci/run-shellcheck.sh \
    packaging/tests/engine-helper-test.sh \
    packaging/tests/verify-license-coverage-test.sh
  local t
  for t in "$ROOT"/packaging/ci/tests/run-*.sh; do
    [ -f "$t" ] || continue
    printf '%s\n' "${t#"$ROOT"/}"
  done
}

echo "==> stub shellcheck: all pass"
CASES=$((CASES + 1))
rm -f "$LOG" "$STUB_STATE/fail-match"
OUT="$(SHELLCHECK_LOG="$LOG" SHELLCHECK_STATE="$STUB_STATE" PATH="$STUB_BIN:$PATH" \
  bash "$SCRIPT" 2>&1)"
RC=$?
missing_calls=0
while IFS= read -r f; do
  [ -n "$f" ] || continue
  if ! grep -qxF -- "--shell=bash --severity=warning -- $f" "$LOG"; then
    echo "      missing stub call for $f" >&2
    missing_calls=1
  fi
done < <(expected_files)
if [ "$RC" -eq 0 ] && [ "$missing_calls" -eq 0 ] \
  && ! grep -qF -- 'packaging/ci/run-bench.sh' "$LOG"; then
  ok "all lint targets invoked once with --shell=bash --severity=warning and pass"
else
  bad "stub shellcheck all-pass run (rc=$RC, missing_calls=$missing_calls)"
  printf '%s\n' "$OUT" | sed 's/^/      /'
  sed 's/^/      log: /' "$LOG" 2>/dev/null || true
fi

echo "==> stub shellcheck: finding makes the runner fail"
CASES=$((CASES + 1))
rm -f "$LOG"
printf '%s\n' "packaging/ci/check-helper-arch.sh" > "$STUB_STATE/fail-match"
OUT="$(SHELLCHECK_LOG="$LOG" SHELLCHECK_STATE="$STUB_STATE" PATH="$STUB_BIN:$PATH" \
  bash "$SCRIPT" 2>&1)"
RC=$?
expected_count=0
while IFS= read -r _f; do
  [ -n "$_f" ] && expected_count=$((expected_count + 1))
done < <(expected_files)
logged_count="$(wc -l < "$LOG" | tr -d ' ')"
if [ "$RC" -eq 1 ] \
  && [ "$logged_count" -eq "$expected_count" ] \
  && grep -qF 'FAIL: shellcheck reported issues in packaging/ci/check-helper-arch.sh' <<< "$OUT" \
  && grep -qF 'SHELLCHECK: FAIL' <<< "$OUT" \
  && grep -qxF -- '--shell=bash --severity=warning -- packaging/ci/run-shellcheck.sh' "$LOG"; then
  ok "a shellcheck finding fails the run and the remaining targets still run"
else
  bad "stub shellcheck finding path (rc=$RC, logged=$logged_count/$expected_count)"
  printf '%s\n' "$OUT" | sed 's/^/      /'
fi
rm -f "$STUB_STATE/fail-match"

echo "==> missing shellcheck"
if PATH="/usr/bin:/bin" command -v shellcheck >/dev/null 2>&1; then
  echo "BAD   shellcheck unexpectedly present in /usr/bin:/bin; cannot test absence" >&2
  FAIL=1
else
  CASES=$((CASES + 1))
  OUT="$(PATH="/usr/bin:/bin" bash "$SCRIPT" 2>&1)"
  RC=$?
  if [ "$RC" -eq 0 ] && grep -qF 'SKIP: shellcheck not installed' <<< "$OUT" \
    && grep -qF 'brew install shellcheck' <<< "$OUT"; then
    ok "default mode without shellcheck prints explicit SKIP and exits 0"
  else
    bad "default mode without shellcheck (rc=$RC)"
    printf '%s\n' "$OUT" | sed 's/^/      /'
  fi

  CASES=$((CASES + 1))
  OUT="$(PATH="/usr/bin:/bin" bash "$SCRIPT" --require 2>&1)"
  RC=$?
  if [ "$RC" -eq 2 ] && grep -qF 'shellcheck is required but not installed' <<< "$OUT" \
    && grep -qF 'brew install shellcheck' <<< "$OUT"; then
    ok "--require without shellcheck exits 2 with install hint"
  else
    bad "--require without shellcheck (rc=$RC, expected 2)"
    printf '%s\n' "$OUT" | sed 's/^/      /'
  fi
fi

echo "==> missing lint target fails"
CASES=$((CASES + 1))
FAKE="$WORK/fake-root"
mkdir -p "$FAKE/packaging/ci"
cp "$SCRIPT" "$FAKE/packaging/ci/run-shellcheck.sh"
rm -f "$LOG" "$STUB_STATE/fail-match"
OUT="$(SHELLCHECK_LOG="$LOG" SHELLCHECK_STATE="$STUB_STATE" PATH="$STUB_BIN:$PATH" \
  bash "$FAKE/packaging/ci/run-shellcheck.sh" 2>&1)"
RC=$?
if [ "$RC" -eq 1 ] && grep -qF 'lint target not found: packaging/embed-debug-helper.sh' <<< "$OUT" \
  && grep -qF 'SHELLCHECK: FAIL' <<< "$OUT"; then
  ok "missing lint target is a failure"
else
  bad "missing lint target (rc=$RC, expected 1)"
  printf '%s\n' "$OUT" | sed 's/^/      /'
fi

echo
if [ "$FAIL" -ne 0 ]; then
  echo "SHELLCHECK POLICY TESTS: FAILURES PRESENT"
  exit 1
fi
echo "SHELLCHECK POLICY TESTS: ALL PASS ($CASES cases)"
exit 0
