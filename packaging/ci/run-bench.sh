#!/bin/bash
# Offline performance benchmark runner.
#
# Usage: packaging/ci/run-bench.sh [--help] [--list] [--out-dir DIR]
#
# Runs three groups of micro-benchmarks against the current working tree:
#   1. Dart benchmarks in soundcore-manager/tool/bench (flutter test)
#   2. Bridge DSP and allocation benchmarks in bridge/tests/bench
#   3. Bridge log queue throughput (declarations extracted from bridge sources)
# and prints one summary table. No audio device, network, installer or
# privilege is used; all build products and temporary files stay in a private
# directory that is removed on exit.
#
# Exit codes: 0 all benchmarks passed, 1 benchmark or validation failure,
# 2 usage error or missing required tool.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
EXPECTED="$ROOT/bridge/tests/bench/expected_benchmarks.txt"
OUT_DIR=""
LIST_ONLY=0

usage() {
  cat <<'EOF'
usage: packaging/ci/run-bench.sh [--help] [--list] [--out-dir DIR]

Runs the offline performance benchmarks and prints a summary table.

  --help         show this help and exit
  --list         list the benchmark steps and names and exit
  --out-dir DIR  also write results.jsonl and results.json to DIR

Requires flutter, swiftc, clang and python3. No audio device, network,
installation or privilege is used. Working files live in a private temporary
directory that is removed on exit.
Exit codes: 0 all benchmarks passed, 1 benchmark or validation failure,
2 usage error or missing required tool.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --help)
      usage
      exit 0
      ;;
    --list)
      LIST_ONLY=1
      shift
      ;;
    --out-dir)
      if [ "$#" -lt 2 ] || [ -z "${2:-}" ]; then
        echo "run-bench: --out-dir requires a directory" >&2
        exit 2
      fi
      OUT_DIR="$2"
      shift 2
      ;;
    --out-dir=*)
      OUT_DIR="${1#--out-dir=}"
      if [ -z "$OUT_DIR" ]; then
        echo "run-bench: --out-dir requires a directory" >&2
        exit 2
      fi
      shift
      ;;
    *)
      echo "run-bench: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ ! -f "$EXPECTED" ]; then
  echo "run-bench: missing benchmark list: $EXPECTED" >&2
  exit 2
fi

if [ "$LIST_ONLY" -eq 1 ]; then
  echo "steps:"
  echo "  dart       Dart benchmarks (flutter test tool/bench/dart_bench_test.dart)"
  echo "  dsp        Bridge DSP and allocation benchmarks (bridge/tests/bench/dsp_bench.swift)"
  echo "  log-queue  Bridge log queue throughput (bridge/tests/bench/log_queue_bench.swift)"
  echo "benchmarks:"
  sed 's/^/  /' "$EXPECTED"
  exit 0
fi

require_tool() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "run-bench: required tool not found: $1" >&2
    exit 2
  fi
}

require_tool flutter
require_tool swiftc
require_tool clang
require_tool python3

for required in \
  "$ROOT/soundcore-manager/pubspec.yaml" \
  "$ROOT/soundcore-manager/tool/bench/dart_bench_test.dart" \
  "$ROOT/bridge/main.swift" \
  "$ROOT/bridge/BridgePolicy.swift" \
  "$ROOT/bridge/BridgeSelfTest.swift" \
  "$ROOT/bridge/AudioProcessor.swift" \
  "$ROOT/bridge/DriftResampler.swift" \
  "$ROOT/bridge/tests/bench/alloc_counter.c" \
  "$ROOT/bridge/tests/bench/dsp_bench.swift" \
  "$ROOT/bridge/tests/bench/extract_log_queue.py" \
  "$ROOT/bridge/tests/bench/log_queue_bench.swift" \
  "$ROOT/bridge/tests/bench/summarize_bench.py"
do
  if [ ! -f "$required" ]; then
    echo "run-bench: missing required file: $required" >&2
    exit 2
  fi
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/d3200-bench.XXXXXX")"
mkdir -p "$WORK/tmp"
# Read-only combined bridge source for the log-queue declaration extractor.
BRIDGE_SOURCES="$WORK/bridge-sources.swift"
cat "$ROOT/bridge/main.swift" \
    "$ROOT/bridge/BridgePolicy.swift" \
    "$ROOT/bridge/BridgeSelfTest.swift" > "$BRIDGE_SOURCES"
CHILD_PID=""
KILLER_PID=""
WATCHDOG_PID=""

# Child processes inherit a private TMPDIR and D3200_BENCH_TMP so no benchmark
# can write outside $WORK. The Swift benchmarks read D3200_BENCH_TMP because
# the system temporary-directory APIs do not follow TMPDIR on macOS.
export TMPDIR="$WORK/tmp"
export D3200_BENCH_TMP="$WORK/tmp"
export D3200_BENCH_OUT="$WORK/dart.jsonl"

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  if [ -n "$KILLER_PID" ]; then
    terminate_process_tree "$KILLER_PID" 0
    kill -TERM "$KILLER_PID" 2>/dev/null || true
    wait "$KILLER_PID" 2>/dev/null || true
    KILLER_PID=""
  fi
  if [ -n "$WATCHDOG_PID" ]; then
    terminate_process_tree "$WATCHDOG_PID" 0
    wait "$WATCHDOG_PID" 2>/dev/null || true
    WATCHDOG_PID=""
  fi
  if [ -n "$CHILD_PID" ]; then
    terminate_process_tree "$CHILD_PID" 1
    wait "$CHILD_PID" 2>/dev/null || true
    CHILD_PID=""
  fi
  rm -rf "$WORK"
  exit "$rc"
}

# list_process_tree <pid>
# Prints every descendant of <pid> deepest-first, then <pid> itself, from a
# single `ps` snapshot walked recursively in awk. Uses only stock macOS tools.
# $$ and $PPID are never emitted.
list_process_tree() {
  local root="$1"
  local self="$$"
  local parent="$PPID"
  case "$root" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$root" -le 1 ] || [ "$root" = "$self" ] || [ "$root" = "$parent" ]; then
    return 0
  fi
  ps -axo pid=,ppid= 2>/dev/null | awk -v root="$root" -v self="$self" -v parent="$parent" '
    {
      pid = $1 + 0
      ppid = $2 + 0
      if (pid <= 1) next
      if (pid == self || pid == parent) next
      idx = nkids[ppid] + 0
      kids[ppid, idx] = pid
      nkids[ppid] = idx + 1
    }
    function walk(node,   i, child) {
      for (i = 0; i < nkids[node] + 0; i++) {
        child = kids[node, i]
        if (child in seen) continue
        seen[child] = 1
        walk(child)
        print child
      }
    }
    END {
      if (root == self || root == parent) exit
      seen[root] = 1
      walk(root)
      print root
    }
  '
}

# terminate_process_tree <pid> [grace-seconds]
# Captures the whole process tree below <pid>, sends TERM deepest-first (root
# last), waits up to the grace period, then sends KILL to every captured PID
# plus any descendants spawned meanwhile. Never signals $$ or $PPID and never
# fails the caller under set -e.
terminate_process_tree() {
  local root="$1"
  local grace="${2:-0}"
  case "$root" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$root" -le 1 ] || [ "$root" = "$$" ] || [ "$root" = "$PPID" ]; then
    return 0
  fi
  local captured="" refreshed="" pid="" seen=" "
  captured="$(list_process_tree "$root" 2>/dev/null || true)"
  for pid in $captured; do
    kill -TERM "$pid" 2>/dev/null || true
  done
  if [ "$grace" -gt 0 ] 2>/dev/null; then
    sleep "$grace" || true
  fi
  refreshed="$(list_process_tree "$root" 2>/dev/null || true)"
  for pid in $captured $refreshed "$root"; do
    case "$seen" in
      *" $pid "*) continue ;;
    esac
    seen="$seen$pid "
    if [ "$pid" = "$$" ] || [ "$pid" = "$PPID" ]; then
      continue
    fi
    kill -KILL "$pid" 2>/dev/null || true
  done
  return 0
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

RUN_RC=0
run_bounded() {
  local limit="$1"
  shift
  rm -f "$WORK/.terminating"
  "$@" &
  CHILD_PID=$!
  local child="$CHILD_PID"
  (
    local slept=0
    while [ "$slept" -lt "$limit" ]; do
      sleep 1
      if ! kill -0 "$child" 2>/dev/null; then
        exit 0
      fi
      slept=$((slept + 1))
    done
    if kill -0 "$child" 2>/dev/null; then
      echo "run-bench: command timed out after ${limit}s" >&2
      : > "$WORK/.terminating"
      terminate_process_tree "$child" 2
    fi
  ) &
  KILLER_PID=$!
  local rc=0
  wait "$child" || rc=$?
  CHILD_PID=""
  if [ -f "$WORK/.terminating" ]; then
    # Let the timeout killer finish its TERM -> grace -> KILL pass before we
    # stop the killer subshell itself.
    wait "$KILLER_PID" 2>/dev/null || true
  else
    terminate_process_tree "$KILLER_PID" 0
    wait "$KILLER_PID" 2>/dev/null || true
  fi
  KILLER_PID=""
  rm -f "$WORK/.terminating"
  RUN_RC=$rc
  return 0
}

run_checked() {
  local limit="$1"
  shift
  run_bounded "$limit" "$@"
  if [ "$RUN_RC" -ne 0 ]; then
    echo "run-bench: command failed (exit $RUN_RC): $*" >&2
    exit "$RUN_RC"
  fi
}

run_dart_bench() {
  cd "$1" || return 2
  exec flutter test tool/bench/dart_bench_test.dart
}

MAIN_PID=$$
(
  sleep 170 &
  WATCHDOG_SLEEP=$!
  wait "$WATCHDOG_SLEEP" 2>/dev/null || exit 0
  echo "run-bench: global watchdog expired after 170s" >&2
  kill -TERM "$MAIN_PID" 2>/dev/null || true
) &
WATCHDOG_PID=$!

echo "==> [1/3] Dart benchmarks"
run_checked 75 run_dart_bench "$ROOT/soundcore-manager"
if [ ! -f "$WORK/dart.jsonl" ]; then
  echo "run-bench: Dart benchmark produced no output file" >&2
  exit 1
fi

echo "==> [2/3] Bridge DSP and allocation benchmarks"
run_checked 45 clang -O2 -c "$ROOT/bridge/tests/bench/alloc_counter.c" -o "$WORK/alloc.o"
run_checked 45 swiftc -O -swift-version 5 \
  "$ROOT/bridge/AudioProcessor.swift" \
  "$ROOT/bridge/DriftResampler.swift" \
  "$WORK/alloc.o" \
  "$ROOT/bridge/tests/bench/dsp_bench.swift" \
  -o "$WORK/dsp_bench"
run_checked 45 "$WORK/dsp_bench" > "$WORK/dsp.jsonl"

echo "==> [3/3] Bridge log queue benchmark"
run_checked 35 python3 "$ROOT/bridge/tests/bench/extract_log_queue.py" \
  "$BRIDGE_SOURCES" "$WORK/LogQueueDecls.swift"
run_checked 35 swiftc -O -swift-version 5 \
  "$WORK/LogQueueDecls.swift" \
  "$ROOT/bridge/tests/bench/log_queue_bench.swift" \
  -o "$WORK/log_bench"
run_checked 35 "$WORK/log_bench" > "$WORK/log.jsonl"

echo "==> Summary"
if [ -n "$OUT_DIR" ]; then
  python3 "$ROOT/bridge/tests/bench/summarize_bench.py" \
    --expected "$EXPECTED" \
    --jsonl "$WORK/dart.jsonl" \
    --jsonl "$WORK/dsp.jsonl" \
    --jsonl "$WORK/log.jsonl" \
    --work-dir "$WORK" \
    --out-dir "$OUT_DIR"
else
  python3 "$ROOT/bridge/tests/bench/summarize_bench.py" \
    --expected "$EXPECTED" \
    --jsonl "$WORK/dart.jsonl" \
    --jsonl "$WORK/dsp.jsonl" \
    --jsonl "$WORK/log.jsonl" \
    --work-dir "$WORK"
fi
