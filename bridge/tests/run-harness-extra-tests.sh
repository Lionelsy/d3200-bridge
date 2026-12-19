#!/bin/bash
# Offline runner for the extra bridge decision harnesses.
#
# What it does, all read-only for the repo and the system:
#   0. syntax-checks this script and the declaration extractor, checks both
#      are executable, and runs the extractor self-test;
#   1. extracts the pure decision declarations from the combined bridge sources
#      (bridge/main.swift, bridge/BridgePolicy.swift, bridge/BridgeSelfTest.swift)
#      into a scratch file and compiles/runs the idle-sleep harness with
#      Foundation and Darwin only (no AVFoundation or CoreAudio);
#   2. compiles/runs the log-queue harness the same way, captures its stderr
#      and asserts the flushed probe line reached it;
#   3. checks source order: handleRestartFailure flushes the log queue before
#      exit(1), SIGPIPE is ignored exactly once as the first non-import code
#      line, and monitorIdleSleep defaults to false with the flag setting it
#      true exactly once;
#   4. re-asserts the extracted slice hygiene: exactly 21 declarations, only
#      Foundation/Darwin imports, no audio API tokens, no top-level
#      options/engine declarations, and the flushLogs default timeout.
#
# Builds and fixtures live only inside one mktemp directory removed by the
# trap. No audio device, driver, socket, network address or helper process is
# touched.
#
# Run: bash bridge/tests/run-harness-extra-tests.sh
# Final line: HARNESS-EXTRA TESTS: ALL PASS | HARNESS-EXTRA TESTS: FAILURES PRESENT
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/harness-extra-tests.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0

step() { printf '\n==> %s\n' "$*"; }
ok()   { printf 'OK    %s\n' "$*"; }
bad()  { printf 'BAD   %s\n' "$*"; FAIL=1; }
info() { printf '      %s\n' "$*"; }

SRC="$ROOT/bridge/main.swift"
POLICY_SRC="$ROOT/bridge/BridgePolicy.swift"
SELFTEST_SRC="$ROOT/bridge/BridgeSelfTest.swift"
HARNESS_DIR="$ROOT/bridge/tests/harness"
EXTRACTOR="$HARNESS_DIR/extract_declarations.sh"
SUPPORT="$HARNESS_DIR/harness_support.swift"
IDLE_SRC="$HARNESS_DIR/idle_sleep_harness.swift"
LOGQ_SRC="$HARNESS_DIR/log_queue_harness.swift"
SELF="$ROOT/bridge/tests/run-harness-extra-tests.sh"

command -v swiftc >/dev/null 2>&1 || { echo "swiftc not found" >&2; exit 2; }
[ -f "$SRC" ] || { echo "missing $SRC" >&2; exit 2; }
[ -f "$POLICY_SRC" ] || { echo "missing $POLICY_SRC" >&2; exit 2; }
[ -f "$SELFTEST_SRC" ] || { echo "missing $SELFTEST_SRC" >&2; exit 2; }
for required in "$EXTRACTOR" "$SUPPORT" "$IDLE_SRC" "$LOGQ_SRC" "$SELF"; do
  [ -f "$required" ] || { echo "missing $required" >&2; exit 2; }
done

# Extractor input: read-only combined bridge source. SRC stays pointed at
# main.swift for the source-order checks in step 3.
ALL_SRC="$WORK/bridge-sources.swift"
cat "$SRC" "$POLICY_SRC" "$SELFTEST_SRC" > "$ALL_SRC"

# ---------------------------------------------------------------------------
step "0/5 syntax check and extractor self-test"

if [ -x "$EXTRACTOR" ] && [ -x "$SELF" ]; then
  ok "harness scripts are executable"
else
  bad "harness scripts are not executable (expected +x on extractor and runner)"
fi

if bash -n "$SELF" && bash -n "$EXTRACTOR"; then
  ok "shell syntax check for runner and extractor"
else
  bad "shell syntax check for runner and extractor"
fi

ST_LOG="$WORK/extractor-selftest.log"
ST_RC=0
if "$EXTRACTOR" --self-test > "$ST_LOG" 2>&1; then
  ST_RC=0
else
  ST_RC=$?
fi
if [ "$ST_RC" -eq 0 ] && grep -q '^EXTRACTOR SELF-TEST PASS$' "$ST_LOG"; then
  ok "extractor self-test passed"
else
  bad "extractor self-test failed (exit $ST_RC)"
  if [ -f "$ST_LOG" ]; then cat "$ST_LOG" >&2; fi
fi

# ---------------------------------------------------------------------------
step "1/5 extract declarations and run idle-sleep harness"

SLICED="$WORK/sliced.swift"
EX_LOG="$WORK/extract.log"
EX_RC=0
if "$EXTRACTOR" extract "$ALL_SRC" "$SLICED" > "$EX_LOG" 2>&1; then
  EX_RC=0
else
  EX_RC=$?
fi
if [ -s "$EX_LOG" ]; then cat "$EX_LOG"; fi
if [ "$EX_RC" -eq 0 ] && [ -f "$SLICED" ]; then
  ok "declarations extracted from bridge/main.swift"
else
  bad "declaration extraction failed (exit $EX_RC)"
fi

IDLE_BIN="$WORK/idle_sleep_harness"
IDLE_BUILD_LOG="$WORK/idle-build.log"
IDLE_BUILD_RC=0
if [ -f "$SLICED" ]; then
  if swiftc -swift-version 5 -o "$IDLE_BIN" \
      "$SLICED" "$SUPPORT" "$IDLE_SRC" > "$IDLE_BUILD_LOG" 2>&1; then
    IDLE_BUILD_RC=0
  else
    IDLE_BUILD_RC=$?
  fi
else
  IDLE_BUILD_RC=1
fi
if [ "$IDLE_BUILD_RC" -eq 0 ]; then
  ok "idle-sleep harness compiled (Foundation/Darwin only)"
else
  bad "idle-sleep harness compile failed (exit $IDLE_BUILD_RC)"
  if [ -f "$IDLE_BUILD_LOG" ]; then cat "$IDLE_BUILD_LOG" >&2; fi
fi

IDLE_LOG="$WORK/idle.log"
IDLE_RC=0
if [ -x "$IDLE_BIN" ]; then
  if "$IDLE_BIN" > "$IDLE_LOG" 2>&1; then
    IDLE_RC=0
  else
    IDLE_RC=$?
  fi
else
  IDLE_RC=127
fi
if [ "$IDLE_RC" -eq 0 ] && [ -f "$IDLE_LOG" ] \
   && grep -q '^IDLE-SLEEP HARNESS PASS$' "$IDLE_LOG" \
   && ! grep -q '^FAIL' "$IDLE_LOG"; then
  ok "idle-sleep harness passed"
else
  bad "idle-sleep harness failed (exit $IDLE_RC)"
  if [ -f "$IDLE_LOG" ]; then cat "$IDLE_LOG" >&2; fi
fi

# ---------------------------------------------------------------------------
step "2/5 run log-queue harness (SIGPIPE, backpressure, flush)"

LOG_BIN="$WORK/log_queue_harness"
LOG_BUILD_LOG="$WORK/log-build.log"
LOG_BUILD_RC=0
if [ -f "$SLICED" ]; then
  if swiftc -swift-version 5 -o "$LOG_BIN" \
      "$SLICED" "$SUPPORT" "$LOGQ_SRC" > "$LOG_BUILD_LOG" 2>&1; then
    LOG_BUILD_RC=0
  else
    LOG_BUILD_RC=$?
  fi
else
  LOG_BUILD_RC=1
fi
if [ "$LOG_BUILD_RC" -eq 0 ]; then
  ok "log-queue harness compiled (Foundation/Darwin only)"
else
  bad "log-queue harness compile failed (exit $LOG_BUILD_RC)"
  if [ -f "$LOG_BUILD_LOG" ]; then cat "$LOG_BUILD_LOG" >&2; fi
fi

LOG_OUT="$WORK/log-stdout.txt"
LOG_ERR="$WORK/log-stderr.txt"
LOG_RC=0
if [ -x "$LOG_BIN" ]; then
  if "$LOG_BIN" > "$LOG_OUT" 2> "$LOG_ERR"; then
    LOG_RC=0
  else
    LOG_RC=$?
  fi
else
  LOG_RC=127
fi
if [ "$LOG_RC" -eq 0 ] && [ -f "$LOG_OUT" ] && [ -f "$LOG_ERR" ] \
   && grep -q '^LOG-QUEUE HARNESS PASS$' "$LOG_OUT" \
   && ! grep -q '^FAIL' "$LOG_OUT" \
   && grep -Fq 'harness-log-queue-probe' "$LOG_ERR"; then
  ok "log-queue harness passed and flushed its probe line to stderr"
else
  bad "log-queue harness failed (exit $LOG_RC)"
  if [ -f "$LOG_OUT" ]; then
    echo "--- harness stdout ---" >&2
    cat "$LOG_OUT" >&2
  fi
  if [ -f "$LOG_ERR" ]; then
    echo "--- harness stderr ---" >&2
    cat "$LOG_ERR" >&2
  fi
fi

# ---------------------------------------------------------------------------
step "3/5 source-order checks (restart flush, SIGPIPE, idle-sleep default)"

RESTART_BLOCK="$WORK/restart-failure.swift"
RESTART_ERR="$WORK/restart.err"
RB_RC=0
if "$EXTRACTOR" --block 'func handleRestartFailure(' "$SRC" > "$RESTART_BLOCK" 2> "$RESTART_ERR"; then
  RB_RC=0
else
  RB_RC=$?
fi
if [ "$RB_RC" -eq 0 ] && awk '
  { code = $0; sub(/\/\/.*/, "", code) }
  code ~ /if shouldExit/ && !a { a = NR }
  code ~ /flushLogs\(\)/ && !b { b = NR }
  code ~ /exit\(1\)/ && !c { c = NR }
  END { exit !(a > 0 && b > a && c > b) }
' "$RESTART_BLOCK"; then
  ok "handleRestartFailure flushes the log queue before exit(1)"
else
  bad "handleRestartFailure does not flush the log queue before exit(1) (exit $RB_RC)"
  if [ -f "$RESTART_BLOCK" ]; then cat "$RESTART_BLOCK" >&2; fi
  if [ -s "$RESTART_ERR" ]; then cat "$RESTART_ERR" >&2; fi
fi

if awk '
  { code = $0; sub(/\/\/.*/, "", code); lines[NR] = code }
  END {
    count = 0
    first = ""
    for (i = 1; i <= NR; i++) {
      line = lines[i]
      if (index(line, "_ = signal(SIGPIPE, SIG_IGN)") > 0) count++
      t = line
      gsub(/^[ \t]+/, "", t)
      gsub(/[ \t]+$/, "", t)
      if (t == "") continue
      if (t ~ /^import[ \t]/) continue
      if (first == "") first = t
    }
    if (count != 1) {
      print "SIGPIPE ignore count is " count ", expected 1" > "/dev/stderr"
      exit 1
    }
    if (first != "_ = signal(SIGPIPE, SIG_IGN)") {
      print "first non-import code line is: " first > "/dev/stderr"
      exit 1
    }
  }
' "$SRC"; then
  ok "SIGPIPE is ignored exactly once as the first non-import code line"
else
  bad "SIGPIPE ignore is not the first non-import code line or not unique"
fi

count_code_literal() { # literal
  local literal="$1"
  CODE_LITERAL="$literal" awk '
    { code = $0; sub(/\/\/.*/, "", code) }
    index(code, ENVIRON["CODE_LITERAL"]) > 0 { n++ }
    END { print n + 0 }
  ' "$SRC"
}

DEFAULT_FALSE_COUNT="$(count_code_literal 'var monitorIdleSleep = false')"
if [ "$DEFAULT_FALSE_COUNT" = "1" ]; then
  ok "BridgeOptions defaults monitorIdleSleep to false exactly once"
else
  bad "BridgeOptions monitorIdleSleep = false count is $DEFAULT_FALSE_COUNT (expected 1)"
fi

DEFAULT_TRUE_COUNT="$(count_code_literal 'var monitorIdleSleep = true')"
if [ "$DEFAULT_TRUE_COUNT" = "0" ]; then
  ok "BridgeOptions never defaults monitorIdleSleep to true"
else
  bad "BridgeOptions monitorIdleSleep = true default count is $DEFAULT_TRUE_COUNT (expected 0)"
fi

FLAG_COUNT="$(count_code_literal 'options.monitorIdleSleep = true')"
if [ "$FLAG_COUNT" = "1" ]; then
  ok "--monitor-idle-sleep sets options.monitorIdleSleep = true exactly once"
else
  bad "options.monitorIdleSleep = true count is $FLAG_COUNT (expected 1)"
fi

# ---------------------------------------------------------------------------
step "4/5 extracted slice hygiene and declaration count"

if [ ! -f "$SLICED" ]; then
  bad "extracted slice is missing; hygiene assertions cannot run"
else
  SLICED_COUNT="$(grep -c '^// extracted declaration: ' "$SLICED" || true)"
  if [ "$SLICED_COUNT" = "21" ]; then
    ok "extracted slice contains exactly 21 declarations"
  else
    bad "extracted slice declaration count is $SLICED_COUNT (expected 21)"
  fi

  if awk '
    /^import / {
      n++
      if ($0 == "import Foundation") f = 1
      else if ($0 == "import Darwin") d = 1
      else {
        print "unexpected import line: " $0 > "/dev/stderr"
        bad = 1
      }
    }
    END {
      if (n != 2 || !f || !d) {
        print "imports: total=" n " foundation=" f + 0 " darwin=" d + 0 > "/dev/stderr"
        bad = 1
      }
      exit bad ? 1 : 0
    }
  ' "$SLICED"; then
    ok "extracted slice imports only Foundation and Darwin"
  else
    bad "extracted slice imports are not exactly Foundation and Darwin"
  fi

  if grep -nE 'AVAudio|AudioObject|import CoreAudio|import AVFoundation' "$SLICED" \
      > "$WORK/sliced-forbidden.txt" 2>&1; then
    bad "extracted slice contains forbidden audio API tokens"
    cat "$WORK/sliced-forbidden.txt" >&2
  else
    ok "extracted slice contains no audio API tokens or framework imports"
  fi

  if awk '
    /^[ \t]*(let|var)[ \t]+(options|engine)([^A-Za-z0-9_]|$)/ {
      print "top-level runtime declaration leaked into slice: " $0 > "/dev/stderr"
      found = 1
    }
    END { exit found ? 1 : 0 }
  ' "$SLICED"; then
    ok "extracted slice has no top-level options/engine declarations"
  else
    bad "extracted slice leaked a top-level runtime declaration"
  fi

  if grep -Eq '^func flushLogs\(timeout: TimeInterval = 2\.0\)' "$SLICED"; then
    ok "flushLogs default timeout is 2.0 s in the extracted slice"
  else
    bad "flushLogs default timeout is not 2.0 s in the extracted slice"
  fi
fi

# ---------------------------------------------------------------------------
step "5/5 result"
info "audible wake playback, real CoreAudio stop/start and a real 2 s wake"
info "timeout are NOT covered here; they need a deployed machine."
if [ "$FAIL" -eq 0 ]; then
  echo "HARNESS-EXTRA TESTS: ALL PASS"
else
  echo "HARNESS-EXTRA TESTS: FAILURES PRESENT" >&2
  exit 1
fi
