#!/bin/bash
# Static/behavioural tests for verify-r4.sh hardening.
#
# Pins three properties of the local gate:
#   1. the Swift parse stage covers all five bridge sources (main.swift,
#      BridgePolicy.swift, BridgeSelfTest.swift, the sound-field DSP and the
#      drift resampler), and the command it runs still parses the real tree;
#   2. every inspection temp directory is created under one TMP_ROOT;
#   3. that TMP_ROOT is removed on every exit path, including an argument error
#      (`exit 2`) and `--help` (`exit 0`).
#
# The temp-cleanup cases run the real script with TMPDIR pointed at a scratch
# directory. They never let it reach the artifact inspection (which reads
# dist/), never install anything and never need privileges.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
VERIFY="$ROOT/packaging/verify-r4.sh"
BRIDGE="$ROOT/bridge"
[ -f "$VERIFY" ] || { echo "verify-r4.sh not found: $VERIFY" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/verify-r4-hardening-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

# ---- 1. the parse stage names all five bridge sources -----------------------
CASES=$((CASES + 1))
LIST_LINE="$(grep -nF 'BRIDGE_SWIFT_FILES=(' "$VERIFY" | head -1 | cut -d: -f1 || true)"
PARSE_LINE="$(grep -nF 'swiftc -parse "${BRIDGE_SWIFT_FILES[@]}"' "$VERIFY" | head -1 | cut -d: -f1 || true)"
if [ -n "$LIST_LINE" ] && [ -n "$PARSE_LINE" ] \
   && sed -n "${LIST_LINE}p" "$VERIFY" | grep -qF 'bridge/main.swift' \
   && sed -n "${LIST_LINE}p" "$VERIFY" | grep -qF 'bridge/BridgePolicy.swift' \
   && sed -n "${LIST_LINE}p" "$VERIFY" | grep -qF 'bridge/BridgeSelfTest.swift' \
   && sed -n "${LIST_LINE}p" "$VERIFY" | grep -qF 'bridge/AudioProcessor.swift' \
   && sed -n "${LIST_LINE}p" "$VERIFY" | grep -qF 'bridge/DriftResampler.swift'; then
  ok "verify-r4 parses main.swift, BridgePolicy.swift, BridgeSelfTest.swift, AudioProcessor.swift and DriftResampler.swift"
else
  bad "verify-r4's Swift parse stage does not cover all five bridge sources"
fi

# Run the array definition and the parse command as the script spells them, so
# a renamed or malformed list fails here rather than in the offline gate.
if command -v swiftc >/dev/null 2>&1; then
  CASES=$((CASES + 1))
  if [ -n "$LIST_LINE" ] && [ -n "$PARSE_LINE" ] && (
      cd "$ROOT"
      eval "$(sed -n "${LIST_LINE}p" "$VERIFY")"
      [ "${#BRIDGE_SWIFT_FILES[@]}" -eq 5 ] || exit 1
      swiftc -parse "${BRIDGE_SWIFT_FILES[@]}"
    ) > "$WORK/parse.out" 2>&1; then
    ok "the lifted swiftc -parse command accepts the current bridge sources"
  else
    bad "the lifted swiftc -parse command fails"
    sed 's/^/      /' "$WORK/parse.out" | tail -20
  fi
else
  echo "SKIP  swiftc not available; parse execution skipped"
fi

# ---- 2. temp directories live under one TMP_ROOT ---------------------------
# The only bare `mktemp -d` call may be the TMP_ROOT creation; every other
# expansion must go through mk_tmp so the EXIT trap can remove it.
CASES=$((CASES + 1))
MKTEMP_COUNT="$(grep -c 'mktemp -d' "$VERIFY" || true)"
ROOT_CREATE="$(grep -c 'TMP_ROOT="$(mktemp -d' "$VERIFY" || true)"
MK_TMP="$(grep -c 'mk_tmp()' "$VERIFY" || true)"
TRAP_LINE="$(grep -cF 'trap cleanup_tmp EXIT' "$VERIFY" || true)"
if [ "$MKTEMP_COUNT" -eq 2 ] && [ "$ROOT_CREATE" -eq 1 ] && [ "$MK_TMP" -eq 1 ] && [ "$TRAP_LINE" -eq 1 ]; then
  ok "verify-r4 creates every temp directory under TMP_ROOT (single EXIT trap)"
else
  bad "verify-r4 temp-dir plumbing changed (mktemp=$MKTEMP_COUNT root=$ROOT_CREATE mk_tmp=$MK_TMP trap=$TRAP_LINE)"
fi

# ---- 3. the TMP_ROOT is removed on an argument-error exit and on --help ----
run_cleanup_case() { # <description> <expected-rc> <arg>...
  local desc="$1" want_rc="$2"; shift 2
  local scratch out rc leftover
  CASES=$((CASES + 1))
  scratch="$WORK/scratch-$CASES"
  mkdir -p "$scratch"
  out="$WORK/cleanup-$CASES.out"
  set +e
  TMPDIR="$scratch" bash "$VERIFY" "$@" > "$out" 2>&1
  rc=$?
  set -e
  leftover="$(find "$scratch" -mindepth 1 -print -quit 2>/dev/null || true)"
  if [ "$rc" -eq "$want_rc" ] && [ -z "$leftover" ]; then
    ok "$desc (exit $rc, no temp directory left behind)"
  else
    bad "$desc (rc=$rc want=$want_rc, leftover='${leftover:-}')"
    sed 's/^/      /' "$out" | tail -20
  fi
}
run_cleanup_case "unknown argument cleans up its temp directory" 2 --definitely-not-a-mode
run_cleanup_case "--help cleans up its temp directory" 0 --help

if [ "$FAIL" -eq 0 ]; then
  echo "VERIFY-R4 HARDENING TESTS: ALL PASS ($CASES checks, real script, temp TMPDIR only)"
else
  echo "VERIFY-R4 HARDENING TESTS: FAILURES PRESENT" >&2
  exit 1
fi
