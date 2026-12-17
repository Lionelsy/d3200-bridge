#!/bin/bash
# --help / usage tests for packaging/uninstall.sh.
#
# The usage block used to be a single-quoted heredoc, so it printed a literal
# "$0" instead of the script name. These cases run the real script (no root
# needed: --help and the argument-error path exit before the root check) and
# assert the rendered text names the script and never contains "$0".
#
# If the suite ever runs as root, the bare-root case is skipped: it would block
# waiting for the confirmation prompt instead of exiting.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
UNINSTALL="$ROOT/packaging/uninstall.sh"
[ -f "$UNINSTALL" ] || { echo "uninstall.sh not found: $UNINSTALL" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/uninstall-help-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

run_uninstall() { # <output-file> <arg>...
  local out="$1"; shift
  set +e
  printf 'no\n' | bash "$UNINSTALL" "$@" > "$out" 2>&1
  RC=$?
  set -e
}

expect_clean_usage() { # <description> <expected-rc> <output-file>
  local desc="$1" want_rc="$2" out="$3"
  CASES=$((CASES + 1))
  if [ "$RC" -ne "$want_rc" ]; then
    bad "$desc (rc=$RC want=$want_rc)"
    sed 's/^/      /' "$out"
    return 0
  fi
  if grep -qF '$0' "$out"; then
    bad "$desc: output still prints a literal \$0"
    sed 's/^/      /' "$out"
    return 0
  fi
  if ! grep -qF 'Usage: sudo uninstall.sh [--legacy]' "$out"; then
    bad "$desc: usage line does not name uninstall.sh"
    sed 's/^/      /' "$out"
    return 0
  fi
  if ! grep -qF -- '--legacy' "$out"; then
    bad "$desc: usage does not document --legacy"
    sed 's/^/      /' "$out"
    return 0
  fi
  ok "$desc (exit $RC, script name rendered, no literal \$0)"
}

# 1. --help
OUT="$WORK/help.out"
run_uninstall "$OUT" --help
expect_clean_usage "--help renders the usage block" 0 "$OUT"

# 2. -h behaves like --help
OUT="$WORK/h.out"
run_uninstall "$OUT" -h
expect_clean_usage "-h renders the usage block" 0 "$OUT"

# 3. unknown argument: usage goes to stderr and the exit status is 2
OUT="$WORK/unknown.out"
run_uninstall "$OUT" --definitely-not-a-flag
expect_clean_usage "unknown argument prints the usage block" 2 "$OUT"

# 4. non-root invocation refuses before prompting and names the real script
if [ "$(id -u)" -ne 0 ]; then
  OUT="$WORK/nonroot.out"
  run_uninstall "$OUT"
  CASES=$((CASES + 1))
  if [ "$RC" -eq 1 ] && grep -qF 'this script must run as root' "$OUT" \
     && ! grep -qF '$0' "$OUT" \
     && grep -qF 'run: sudo ' "$OUT"; then
    ok "non-root invocation refuses with a rendered script name (exit 1)"
  else
    bad "non-root invocation message is wrong (rc=$RC)"
    sed 's/^/      /' "$OUT"
  fi
else
  echo "SKIP  non-root case (the test suite is running as root)"
fi

if [ "$FAIL" -eq 0 ]; then
  echo "UNINSTALL HELP TESTS: ALL PASS ($CASES checks, real script, no root needed)"
else
  echo "UNINSTALL HELP TESTS: FAILURES PRESENT" >&2
  exit 1
fi
