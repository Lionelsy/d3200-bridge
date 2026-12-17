#!/bin/bash
# Run the packaging script tests and the CI helper self-tests in one pass.
#
# Order: packaging/tests/*.sh, then packaging/ci/tests/run-*.sh. Every script
# runs even after an earlier failure, so one invocation reports all failures;
# the exit status is still non-zero if any of them failed.
#
# Usage: bash packaging/ci/run-packaging-tests.sh
# Exit codes: 0 all passed, 1 at least one failed or none found, 2 setup error.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT" || exit 2

status=0
count=0
failed=0

run_one() { # <relative test path>
  local t="$1"
  printf '\n==> %s\n' "$t"
  count=$((count + 1))
  if bash "$t"; then
    return 0
  fi
  echo "FAILED: $t" >&2
  status=1
  failed=$((failed + 1))
  return 0
}

for t in packaging/tests/*.sh; do
  [ -f "$t" ] || continue
  run_one "$t"
done
for t in packaging/ci/tests/run-*.sh; do
  [ -f "$t" ] || continue
  run_one "$t"
done

if [ "$count" -eq 0 ]; then
  echo "no packaging tests found" >&2
  exit 1
fi
if [ "$status" -ne 0 ]; then
  printf 'PACKAGING TESTS: FAIL (%d of %d files failed)\n' "$failed" "$count" >&2
  exit 1
fi
printf 'PACKAGING TESTS: PASS (%d files)\n' "$count"
exit 0
