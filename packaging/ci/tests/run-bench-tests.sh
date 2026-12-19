#!/bin/bash
# Behaviour and policy tests for packaging/ci/run-bench.sh.
#
# Reads the repository and writes only inside one temporary directory. It
# validates the runner CLI, its static safety/hygiene constraints, the log
# queue declaration extractor, the JSONL summarizer and (with PATH stubs) the
# process-tree cleanup on timeout and on TERM; it never runs the full
# benchmarks and does not require flutter, swiftc or clang.
#
# Final line: BENCH-RUNNER-TESTS: PASS | FAILURES PRESENT

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
RUNNER="$ROOT/packaging/ci/run-bench.sh"
EXTRACTOR="$ROOT/bridge/tests/bench/extract_log_queue.py"
SUMMARIZER="$ROOT/bridge/tests/bench/summarize_bench.py"
LOG_BENCH="$ROOT/bridge/tests/bench/log_queue_bench.swift"
EXPECTED="$ROOT/bridge/tests/bench/expected_benchmarks.txt"
MAIN_SWIFT="$ROOT/bridge/main.swift"
POLICY_SWIFT="$ROOT/bridge/BridgePolicy.swift"
SELFTEST_SWIFT="$ROOT/bridge/BridgeSelfTest.swift"
DART_BENCH="$ROOT/soundcore-manager/tool/bench/dart_bench_test.dart"
DART_COMMON="$ROOT/soundcore-manager/tool/bench/bench_common.dart"
DSP_BENCH="$ROOT/bridge/tests/bench/dsp_bench.swift"
ALLOC_COUNTER="$ROOT/bridge/tests/bench/alloc_counter.c"

for required in \
  "$RUNNER" "$EXTRACTOR" "$SUMMARIZER" "$LOG_BENCH" "$EXPECTED" \
  "$MAIN_SWIFT" "$POLICY_SWIFT" "$SELFTEST_SWIFT" \
  "$DART_BENCH" "$DART_COMMON" "$DSP_BENCH" "$ALLOC_COUNTER"
do
  if [ ! -f "$required" ]; then
    echo "missing required file: $required" >&2
    exit 2
  fi
done
if ! command -v python3 >/dev/null 2>&1; then
  echo "missing required command: python3" >&2
  exit 2
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/bench-runner-tests.XXXXXX")"
# Read-only combined bridge source for the extractor behaviour checks.
BRIDGE_SOURCES="$WORK/bridge-sources.swift"
cat "$MAIN_SWIFT" "$POLICY_SWIFT" "$SELFTEST_SWIFT" > "$BRIDGE_SOURCES"
ACTIVE_RUNNER_PID=""
RUNNER_RC=""
SENTINEL_PID=""
cleanup_dynamic() {
  local f p d
  if [ -n "$ACTIVE_RUNNER_PID" ]; then
    kill -KILL "$ACTIVE_RUNNER_PID" 2>/dev/null || true
    wait "$ACTIVE_RUNNER_PID" 2>/dev/null || true
    ACTIVE_RUNNER_PID=""
  fi
  if [ -n "$SENTINEL_PID" ]; then
    kill -KILL "$SENTINEL_PID" 2>/dev/null || true
    wait "$SENTINEL_PID" 2>/dev/null || true
    SENTINEL_PID=""
  fi
  for d in "$WORK"/tree-pids-*; do
    [ -d "$d" ] || continue
    for f in "$d"/*.pid; do
      [ -f "$f" ] || continue
      p="$(cat "$f" 2>/dev/null || true)"
      case "$p" in ''|*[!0-9]*) continue ;; esac
      kill -KILL "$p" 2>/dev/null || true
    done
  done
  rm -rf "$WORK"
}
trap cleanup_dynamic EXIT

FAIL=0
OUT=""
RC=0

ok() { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

run_capture() {
  local rc=0
  OUT="$("$@" 2>&1)" || rc=$?
  RC=$rc
}

expect_rc() { # <desc> <want-rc> <cmd...>
  local desc="$1" want="$2"
  shift 2
  run_capture "$@"
  if [ "$RC" -eq "$want" ]; then
    ok "$desc"
  else
    bad "$desc (exit $RC, expected $want)"
    printf '%s\n' "$OUT" | sed 's/^/      /'
  fi
}

expect_rc_with() { # <desc> <want-rc> <needle> <cmd...>
  local desc="$1" want="$2" needle="$3"
  shift 3
  run_capture "$@"
  if [ "$RC" -eq "$want" ] && grep -Fq -- "$needle" <<< "$OUT"; then
    ok "$desc"
  else
    bad "$desc (exit $RC, expected $want and output containing expected text)"
    printf '%s\n' "$OUT" | sed 's/^/      /'
  fi
}

assert_present() { # <desc> <file> <needle>
  if grep -Fq -- "$3" "$2"; then
    ok "$1"
  else
    bad "$1 (expected text missing)"
  fi
}

assert_absent() { # <desc> <file> <needle>
  if grep -Fq -- "$3" "$2"; then
    bad "$1 (forbidden text present)"
  else
    ok "$1"
  fi
}

# ---------------------------------------------------------------------------
# CLI and static runner checks.
# ---------------------------------------------------------------------------
expect_rc "runner: bash -n" 0 bash -n "$RUNNER"
expect_rc_with "runner: --help exits 0 with usage" 0 "usage:" bash "$RUNNER" --help
run_capture bash "$RUNNER" --help
if grep -Fq -- "--out-dir" <<< "$OUT" && grep -Fq -- "--list" <<< "$OUT"; then
  ok "runner: --help documents --out-dir and --list"
else
  bad "runner: --help is missing option documentation"
fi

run_capture bash "$RUNNER" --list
if [ "$RC" -eq 0 ]; then
  ok "runner: --list exits 0"
else
  bad "runner: --list exited $RC"
fi
LIST_OUT="$OUT"
for step in dart dsp log-queue; do
  if grep -Fq -- "$step" <<< "$LIST_OUT"; then
    ok "runner: --list mentions step $step"
  else
    bad "runner: --list missing step $step"
  fi
done
for bench in \
  ogg_mux_frames_ms \
  ogg_stream_write_30min_ms \
  realtime_slice_plaintext_us_per_slice \
  local_facts_cache_hit_ms \
  batch_rename_apply_template_ms \
  dsp_shirt_ns_per_sample \
  hot_path_allocations_per_block \
  log_queue_lines_per_sec
do
  if grep -Fq -- "$bench" <<< "$LIST_OUT"; then
    ok "runner: --list includes $bench"
  else
    bad "runner: --list missing $bench"
  fi
done
EXPECTED_COUNT="$(grep -c . "$EXPECTED")"
EXPECTED_UNIQUE="$(sort -u "$EXPECTED" | wc -l | tr -d ' ')"
if [ "$EXPECTED_COUNT" -eq 15 ] && [ "$EXPECTED_UNIQUE" -eq 15 ]; then
  ok "expected benchmark list has 15 unique names"
else
  bad "expected benchmark list must have 15 unique names (count=$EXPECTED_COUNT unique=$EXPECTED_UNIQUE)"
fi
missing_in_list=0
while IFS= read -r bench; do
  [ -n "$bench" ] || continue
  if ! grep -Fq -- "$bench" <<< "$LIST_OUT"; then
    missing_in_list=$((missing_in_list + 1))
  fi
done < "$EXPECTED"
if [ "$missing_in_list" -eq 0 ]; then
  ok "runner: --list includes every expected benchmark name"
else
  bad "runner: --list is missing $missing_in_list expected benchmark names"
fi

expect_rc_with "runner: unknown argument exits 2" 2 "unknown argument" \
  bash "$RUNNER" --bogus-option
expect_rc_with "runner: --out-dir without value exits 2" 2 "--out-dir" \
  bash "$RUNNER" --out-dir
expect_rc_with "runner: empty --out-dir= exits 2" 2 "--out-dir" \
  bash "$RUNNER" --out-dir=

mkdir -p "$WORK/no-flutter-bin"
expect_rc_with "runner: missing required tool exits 2" 2 "required tool not found: flutter" \
  env PATH="$WORK/no-flutter-bin:/usr/bin:/bin" bash "$RUNNER"

assert_present "runner: uses set -euo pipefail" "$RUNNER" "set -euo pipefail"
assert_present "runner: uses mktemp" "$RUNNER" "mktemp -d"
assert_present "runner: registers cleanup trap" "$RUNNER" "trap cleanup EXIT"
assert_present "runner: removes temporary workspace" "$RUNNER" 'rm -rf "$WORK"'
assert_present "runner: passes D3200_BENCH_TMP" "$RUNNER" "D3200_BENCH_TMP"
assert_present "runner: points TMPDIR into workspace" "$RUNNER" 'TMPDIR="$WORK/tmp"'
assert_present "runner: bounds each step" "$RUNNER" "run_bounded"
assert_present "runner: has a global watchdog" "$RUNNER" "sleep 170"
assert_present "runner: runs the Dart benchmarks" "$RUNNER" "flutter test tool/bench/dart_bench_test.dart"
assert_present "runner: compiles the allocation counter" "$RUNNER" "alloc_counter.c"
assert_present "runner: compiles the DSP benchmark" "$RUNNER" "dsp_bench.swift"
assert_present "runner: extracts log queue declarations" "$RUNNER" "extract_log_queue.py"
assert_present "runner: compiles the log queue benchmark" "$RUNNER" "log_queue_bench.swift"
assert_present "runner: summarizes through python" "$RUNNER" "summarize_bench.py"
assert_present "runner: supports --out-dir" "$RUNNER" "--out-dir)"
assert_absent "runner: does not rely on pkill -P" "$RUNNER" "pkill -P"
assert_absent "runner: does not invoke pkill" "$RUNNER" "pkill"

# Split needles so this test file itself never contains the forbidden
# literals or private path names it scans for.
NO_SUDO="su""do"
NO_KILLALL="kill""all core""audiod"
NO_USERS="/Us""ers/"
NO_WORK_PATH=".w""ork/"
NO_ZCODE=".z""code/"
NO_AGENTS="AG""ENTS.md"
NO_UI_ID="UI""-"
NO_BUG_ID="B""UG-"
NO_PERF_ID="PE""RF-"
NO_FEAT_ID="FE""AT-"
NO_OPT_ID="OP""T-"
NO_NEW_ID="NE""W-"

for needle in "$NO_SUDO" "$NO_KILLALL"; do
  assert_absent "runner: no forbidden system command literal" "$RUNNER" "$needle"
done
for file in \
  "$RUNNER" "$DART_BENCH" "$DART_COMMON" "$DSP_BENCH" "$ALLOC_COUNTER" \
  "$LOG_BENCH" "$EXTRACTOR" "$SUMMARIZER" "$EXPECTED"
do
  file_fail=0
  for needle in "$NO_USERS" "$NO_WORK_PATH" "$NO_ZCODE" "$NO_AGENTS" \
    "$NO_UI_ID" "$NO_BUG_ID" "$NO_PERF_ID" "$NO_FEAT_ID" "$NO_OPT_ID" \
    "$NO_NEW_ID"
  do
    if grep -Fq -- "$needle" "$file"; then
      bad "private path, personal path or internal id present: $(basename "$file")"
      file_fail=1
    fi
  done
  if [ "$file_fail" -eq 0 ]; then
    ok "clean public hygiene: $(basename "$file")"
  fi
done

# ---------------------------------------------------------------------------
# Log queue benchmark temporary-directory policy.
# ---------------------------------------------------------------------------
NO_NS_TEMP="NSTemporary""Directory"
NO_FILEMANAGER_TEMP="temporary""Directory"
assert_absent "log bench: does not use NSTemporaryDirectory" "$LOG_BENCH" "$NO_NS_TEMP"
assert_absent "log bench: does not use temporaryDirectory" "$LOG_BENCH" "$NO_FILEMANAGER_TEMP"
assert_present "log bench: reads D3200_BENCH_TMP" "$LOG_BENCH" "D3200_BENCH_TMP"
assert_present "log bench: creates exclusive log file" "$LOG_BENCH" "O_CREAT"
assert_present "log bench: unlinks the temporary file" "$LOG_BENCH" "unlink(logPath)"
assert_present "log bench: checks dropped lines" "$LOG_BENCH" "logBackpressure.dropped"
assert_present "log bench: uses flushLogs" "$LOG_BENCH" "flushLogs()"
assert_present "log bench: measures a direct write baseline" "$LOG_BENCH" "writeStderrLine(line)"
assert_present "log bench: bounds slowdown against direct writes" "$LOG_BENCH" "logQueueMaxSlowdownVersusDirectWrite"
assert_present "log bench: keeps an absolute throughput floor" "$LOG_BENCH" "logQueueMinLinesPerSec"

# ---------------------------------------------------------------------------
# Extractor behaviour.
# ---------------------------------------------------------------------------
OUT_SWIFT="$WORK/LogQueueDecls.swift"
expect_rc "extractor: extracts the real bridge/main.swift" 0 \
  python3 "$EXTRACTOR" "$BRIDGE_SOURCES" "$OUT_SWIFT"
if [ -f "$OUT_SWIFT" ]; then
  for token in \
    "import Foundation" \
    "struct LogBackpressure" \
    "func writeStderrLine" \
    "let logQueue" \
    "let logLock" \
    "var logBackpressure" \
    "func writeLog" \
    "func flushLogs"
  do
    assert_present "extractor output contains declaration: $token" "$OUT_SWIFT" "$token"
  done
else
  bad "extractor: output file was not created"
fi

sed 's/^func writeLog(/func writeLogRenamed(/' "$MAIN_SWIFT" > "$WORK/main_missing.swift"
expect_rc_with "extractor: missing anchor exits 2" 2 "MISSING func writeLog" \
  python3 "$EXTRACTOR" "$WORK/main_missing.swift" "$WORK/missing.swift"

cp "$MAIN_SWIFT" "$WORK/main_duplicate.swift"
printf '\nfunc writeStderrLine(_ s: String) {}\n' >> "$WORK/main_duplicate.swift"
expect_rc_with "extractor: duplicate anchor exits 2" 2 "DUP func writeStderrLine" \
  python3 "$EXTRACTOR" "$WORK/main_duplicate.swift" "$WORK/duplicate.swift"

# ---------------------------------------------------------------------------
# Summarizer behaviour with synthetic JSONL.
# ---------------------------------------------------------------------------
python3 - "$EXPECTED" "$WORK/valid.jsonl" <<'PY'
import json
import sys

expected_path, out_path = sys.argv[1], sys.argv[2]
with open(expected_path, "r", encoding="utf-8") as handle:
    names = [line.strip() for line in handle if line.strip()]
with open(out_path, "w", encoding="utf-8") as handle:
    for index, name in enumerate(names):
        record = {
            "name": name,
            "samples": 5,
            "median": 1.5 + index,
            "p95": 2.5 + index,
            "unit": "unit",
        }
        handle.write(json.dumps(record) + "\n")
PY

mkdir -p "$WORK/clean-work/tmp" "$WORK/out"
expect_rc_with "summarizer: valid input passes" 0 "BENCH: PASS (15 benchmarks)" \
  python3 "$SUMMARIZER" \
    --expected "$EXPECTED" \
    --jsonl "$WORK/valid.jsonl" \
    --work-dir "$WORK/clean-work" \
    --out-dir "$WORK/out"
for artifact in "$WORK/out/results.jsonl" "$WORK/out/results.json"; do
  if [ -f "$artifact" ]; then
    ok "summarizer: wrote $(basename "$artifact")"
  else
    bad "summarizer: did not write $(basename "$artifact")"
  fi
done
if python3 - "$WORK/out/results.json" <<'PY'
import json
import sys
with open(sys.argv[1], "r", encoding="utf-8") as handle:
    data = json.load(handle)
assert isinstance(data, list) and len(data) == 15
PY
then
  ok "summarizer: results.json contains the 15 records"
else
  bad "summarizer: results.json is not a 15-record array"
fi

head -n 14 "$WORK/valid.jsonl" > "$WORK/missing.jsonl"
expect_rc_with "summarizer: missing benchmark fails" 1 "missing benchmarks" \
  python3 "$SUMMARIZER" --expected "$EXPECTED" --jsonl "$WORK/missing.jsonl"

sed 's/"median": 1.5/"median": NaN/' "$WORK/valid.jsonl" > "$WORK/nan.jsonl"
expect_rc_with "summarizer: non-finite number fails" 1 "non-finite median" \
  python3 "$SUMMARIZER" --expected "$EXPECTED" --jsonl "$WORK/nan.jsonl"

mkdir -p "$WORK/dirty-work/tmp/AnkerRecorder"
expect_rc_with "summarizer: shared temp root residue fails" 1 "tmp/AnkerRecorder" \
  python3 "$SUMMARIZER" --expected "$EXPECTED" --jsonl "$WORK/valid.jsonl" \
    --work-dir "$WORK/dirty-work"

mkdir -p "$WORK/log-residue/tmp"
printf 'leftover\n' > "$WORK/log-residue/tmp/log-queue-123.txt"
expect_rc_with "summarizer: log queue temp file residue fails" 1 "leftover log queue temp file" \
  python3 "$SUMMARIZER" --expected "$EXPECTED" --jsonl "$WORK/valid.jsonl" \
    --work-dir "$WORK/log-residue"

mkdir -p "$WORK/dart-residue/tmp/d3200_bench_abc"
expect_rc_with "summarizer: Dart bench temp dir residue fails" 1 "leftover Dart benchmark temp dir" \
  python3 "$SUMMARIZER" --expected "$EXPECTED" --jsonl "$WORK/valid.jsonl" \
    --work-dir "$WORK/dart-residue"

# ---------------------------------------------------------------------------
# Process-tree cleanup regression (timeout and TERM paths).
#
# PATH stubs let the runner reach the first benchmark step without flutter,
# swiftc or clang. The flutter stub spawns a grandchild (/bin/sleep 600) and
# records both PIDs; the sleep stub keeps the timeout loop from burning its
# 75 iterations before the grandchild exists and bounds the 170s watchdog.
# ---------------------------------------------------------------------------
TREE_BIN="$WORK/tree-bin"
mkdir -p "$TREE_BIN"

cat > "$TREE_BIN/flutter" <<'EOF'
#!/bin/bash
printf '%s\n' "$$" > "$TREE_PID_DIR/child.pid"
/bin/sleep 600 &
printf '%s\n' "$!" > "$TREE_PID_DIR/grandchild.pid"
printf 'ready\n' > "$TREE_PID_DIR/ready"
wait
EOF
chmod +x "$TREE_BIN/flutter"

cat > "$TREE_BIN/sleep" <<'EOF'
#!/bin/bash
n="${1:-0}"
if [ "$n" = "170" ]; then
  [ -n "${TREE_PID_DIR:-}" ] && printf '%s\n' "$$" > "$TREE_PID_DIR/watchdog.pid"
  exec /bin/sleep 20
fi
if [ "${TREE_SLEEP_MODE:-}" = "timeout" ]; then
  if [ -n "${TREE_PID_DIR:-}" ] && [ ! -f "$TREE_PID_DIR/ready" ]; then
    exec /bin/sleep 0.05
  fi
  if [ "$n" = "1" ]; then
    exit 0
  fi
fi
exec /bin/sleep "$n"
EOF
chmod +x "$TREE_BIN/sleep"

for tool in swiftc clang python3; do
  printf '#!/bin/bash\nexit 0\n' > "$TREE_BIN/$tool"
  chmod +x "$TREE_BIN/$tool"
done

read_tree_pid() { # <pid-file>
  local p=""
  [ -f "$1" ] && p="$(cat "$1" 2>/dev/null || true)"
  case "$p" in
    ''|*[!0-9]*) printf '' ;;
    *) printf '%s' "$p" ;;
  esac
}

launch_tree_runner() { # <mode> <tmp-base> <pid-dir> <outfile>
  local mode="$1" base="$2" pids="$3" out="$4"
  rm -rf "$base" "$pids"
  mkdir -p "$base" "$pids"
  PATH="$TREE_BIN:$PATH" TMPDIR="$base" TREE_PID_DIR="$pids" TREE_SLEEP_MODE="$mode" \
    bash "$RUNNER" > "$out" 2>&1 &
  ACTIVE_RUNNER_PID=$!
}

wait_tree_runner() { # <max-tenths>
  local max="$1" waited=0
  RUNNER_RC=""
  while kill -0 "$ACTIVE_RUNNER_PID" 2>/dev/null; do
    if [ "$waited" -ge "$max" ]; then
      kill -KILL "$ACTIVE_RUNNER_PID" 2>/dev/null || true
      wait "$ACTIVE_RUNNER_PID" 2>/dev/null || true
      ACTIVE_RUNNER_PID=""
      RUNNER_RC="timeout"
      return 1
    fi
    /bin/sleep 0.1
    waited=$((waited + 1))
  done
  local rc=0
  wait "$ACTIVE_RUNNER_PID" || rc=$?
  ACTIVE_RUNNER_PID=""
  RUNNER_RC="$rc"
  return 0
}

wait_for_ready() { # <pid-dir> <max-tenths>
  local pids="$1" max="$2" waited=0
  while [ ! -f "$pids/ready" ]; do
    if [ "$waited" -ge "$max" ] \
       || ! kill -0 "$ACTIVE_RUNNER_PID" 2>/dev/null; then
      return 1
    fi
    /bin/sleep 0.1
    waited=$((waited + 1))
  done
  return 0
}

wait_pid_gone() { # <pid> <max-tenths>
  local pid="$1" max="$2" waited=0
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$waited" -ge "$max" ]; then
      return 1
    fi
    /bin/sleep 0.1
    waited=$((waited + 1))
  done
  return 0
}

start_sentinel() {
  /bin/sleep 60 &
  SENTINEL_PID=$!
}

stop_sentinel() {
  if [ -n "$SENTINEL_PID" ]; then
    kill -KILL "$SENTINEL_PID" 2>/dev/null || true
    wait "$SENTINEL_PID" 2>/dev/null || true
    SENTINEL_PID=""
  fi
}

assert_tree_clean() { # <prefix> <pid-dir> <tmp-base>
  local prefix="$1" pids="$2" base="$3" c g
  c="$(read_tree_pid "$pids/child.pid")"
  g="$(read_tree_pid "$pids/grandchild.pid")"
  if [ -n "$c" ] && [ -n "$g" ] && [ "$c" != "$g" ]; then
    if wait_pid_gone "$c" 50 && wait_pid_gone "$g" 50; then
      ok "$prefix: child and grandchild processes are terminated"
    else
      bad "$prefix: benchmark process tree survived (child=$c grandchild=$g)"
    fi
  else
    bad "$prefix: process tree PIDs were not recorded (child=${c:-none} grandchild=${g:-none})"
  fi
  if [ -z "$(find "$base" -mindepth 1 -maxdepth 1 -print 2>/dev/null)" ]; then
    ok "$prefix: temporary workspace removed"
  else
    bad "$prefix: temporary workspace residue remains"
    find "$base" -mindepth 1 -maxdepth 1 -print 2>/dev/null | sed 's/^/      /' || true
  fi
  if [ -n "$SENTINEL_PID" ] && kill -0 "$SENTINEL_PID" 2>/dev/null; then
    ok "$prefix: unrelated sentinel process survives"
  else
    bad "$prefix: unrelated sentinel process was killed"
  fi
}

# Scenario A: the 75s timeout path kills the child and its grandchild.
PID_DIR="$WORK/tree-pids-timeout"
TMP_BASE="$WORK/tree-tmp-timeout"
TREE_OUT="$WORK/tree-timeout.out"
start_sentinel
launch_tree_runner timeout "$TMP_BASE" "$PID_DIR" "$TREE_OUT"
if wait_tree_runner 300; then
  case "$RUNNER_RC" in
    137|143) ok "timeout scenario: runner exits non-zero after timeout ($RUNNER_RC)" ;;
    *) bad "timeout scenario: unexpected runner exit $RUNNER_RC"
       sed 's/^/      /' "$TREE_OUT" ;;
  esac
else
  bad "timeout scenario: runner did not exit within 30s"
  sed 's/^/      /' "$TREE_OUT"
fi
if grep -Fq -- "timed out after 75s" "$TREE_OUT"; then
  ok "timeout scenario: reports the 75s timeout"
else
  bad "timeout scenario: missing timeout message"
  sed 's/^/      /' "$TREE_OUT"
fi
assert_tree_clean "timeout scenario" "$PID_DIR" "$TMP_BASE"
stop_sentinel

# Scenario B: TERM to the runner runs cleanup and kills the whole tree.
PID_DIR="$WORK/tree-pids-signal"
TMP_BASE="$WORK/tree-tmp-signal"
TREE_OUT="$WORK/tree-signal.out"
start_sentinel
launch_tree_runner signal "$TMP_BASE" "$PID_DIR" "$TREE_OUT"
if wait_for_ready "$PID_DIR" 100; then
  kill -TERM "$ACTIVE_RUNNER_PID" 2>/dev/null || true
  if wait_tree_runner 300; then
    if [ "$RUNNER_RC" = "143" ]; then
      ok "signal scenario: runner exits on TERM (143)"
    else
      bad "signal scenario: expected exit 143 on TERM, got $RUNNER_RC"
      sed 's/^/      /' "$TREE_OUT"
    fi
  else
    bad "signal scenario: runner did not exit within 30s after TERM"
  fi
else
  bad "signal scenario: benchmark child never became ready"
  kill -KILL "$ACTIVE_RUNNER_PID" 2>/dev/null || true
  wait "$ACTIVE_RUNNER_PID" 2>/dev/null || true
  ACTIVE_RUNNER_PID=""
  sed 's/^/      /' "$TREE_OUT"
fi
assert_tree_clean "signal scenario" "$PID_DIR" "$TMP_BASE"
stop_sentinel

if [ "$FAIL" -ne 0 ]; then
  echo "BENCH-RUNNER-TESTS: FAILURES PRESENT"
  exit 1
fi
echo "BENCH-RUNNER-TESTS: PASS"
exit 0
