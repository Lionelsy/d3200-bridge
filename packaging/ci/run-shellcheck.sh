#!/bin/bash
# Run shellcheck over the CI helper scripts owned by this directory.
#
# Scope: the explicit list below plus packaging/ci/tests/run-*.sh. There is no
# packaging/ci/*.sh glob, so a sibling benchmark runner or other optional
# script is not pulled in until its owner adds it here.
#
# Usage: bash packaging/ci/run-shellcheck.sh [--require]
#
# Without --require, a missing shellcheck is reported as an explicit SKIP and
# the script exits 0 (local development on a machine without shellcheck).
# With --require, a missing shellcheck is a hard error (exit 2), so CI cannot
# silently skip the lint.
# Exit codes: 0 pass/skip, 1 lint failure or missing lint target, 2 usage or
# required tool missing.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
REQUIRE=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --require)
      REQUIRE=1
      shift
      ;;
    -h|--help)
      sed -n '2,15p' "$0"
      exit 0
      ;;
    *)
      echo "unknown argument: $1 (usage: $0 [--require])" >&2
      exit 2
      ;;
  esac
done

cd "$ROOT" || exit 2

FILES=(
  "packaging/embed-debug-helper.sh"
  "packaging/verify-license.sh"
  "packaging/ci/check-deps-license.sh"
  "packaging/ci/check-helper-arch.sh"
  "packaging/ci/release-assets.sh"
  "packaging/ci/run-packaging-tests.sh"
  "packaging/ci/run-shellcheck.sh"
  "packaging/tests/engine-helper-test.sh"
  "packaging/tests/verify-license-coverage-test.sh"
)
for t in "$ROOT"/packaging/ci/tests/run-*.sh; do
  [ -f "$t" ] || continue
  FILES+=("${t#"$ROOT"/}")
done

if ! command -v shellcheck >/dev/null 2>&1; then
  if [ "$REQUIRE" -eq 1 ]; then
    echo "shellcheck is required but not installed; install with: brew install shellcheck" >&2
    exit 2
  fi
  echo "SKIP: shellcheck not installed (install with: brew install shellcheck)"
  exit 0
fi

status=0
failed=0
count=0
for f in "${FILES[@]}"; do
  count=$((count + 1))
  if [ ! -f "$f" ]; then
    echo "FAIL: lint target not found: $f" >&2
    status=1
    failed=$((failed + 1))
    continue
  fi
  printf '==> shellcheck %s\n' "$f"
  if ! shellcheck --shell=bash --severity=warning -- "$f"; then
    echo "FAIL: shellcheck reported issues in $f" >&2
    status=1
    failed=$((failed + 1))
  fi
done

if [ "$status" -ne 0 ]; then
  printf 'SHELLCHECK: FAIL (%d of %d files)\n' "$failed" "$count" >&2
  exit 1
fi
printf 'SHELLCHECK: PASS (%d files)\n' "$count"
exit 0
