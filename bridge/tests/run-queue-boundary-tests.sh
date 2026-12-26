#!/bin/bash
# Offline regression tests for the bridge's output-queue render accounting.
#
# While the player is running with nothing scheduled its player timeline keeps
# advancing. Counting that silent timeline advance as rendered audio hides a
# fresh burst's real backlog, so the stale-backlog drop and the drift resampler
# correction stop seeing it. This runner extracts the production queue
# accounting value type and the queue decision state machine verbatim from
# the combined bridge sources (bridge/main.swift, bridge/BridgePolicy.swift,
# bridge/BridgeSelfTest.swift) into a scratch directory, compiles them with a
# deterministic Swift harness, and drives them through:
#
#   * silent idle gaps followed by a 240 ms burst (the backlog must read 140 ms
#     at the next tick, never 0 ms);
#   * rescheduling inside one tick interval and multi-chunk bursts;
#   * continuous underload, steady 120 ms prefill, and input faster than render;
#   * the >320 ms drop, post-drop verify, drained recovery and restart paths
#     plus the exact 320 ms boundary;
#   * reset, backward-timeline re-anchoring, zero/non-positive frames, a
#     missing sample time and a mixed-operation invariant sweep.
#
# It also checks the production source contract for the schedule/observe/reset
# wiring and log markers, then compiles the full helper and runs only its
# `--self-test` (which exits before CoreAudio is touched).
#
# Everything here is read-only for the repository and the system: builds happen
# in one mktemp directory, no audio device or driver is opened, no socket is
# created, no ffmpeg process is started, and no privilege is requested. Audible
# behaviour and the long soak are not covered here.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/queue-boundary-tests.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0

step() { printf '\n==> %s\n' "$*"; }
ok()   { printf 'OK    %s\n' "$*"; }
bad()  { printf 'BAD   %s\n' "$*"; FAIL=1; }
info() { printf '      %s\n' "$*"; }

SRC="$ROOT/bridge/main.swift"
POLICY_SRC="$ROOT/bridge/BridgePolicy.swift"
SELFTEST_SRC="$ROOT/bridge/BridgeSelfTest.swift"
command -v swiftc >/dev/null 2>&1 || { echo "swiftc not found" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "python3 not found (needed to extract the queue declarations)" >&2; exit 2; }
[ -f "$SRC" ] || { echo "missing $SRC" >&2; exit 2; }
[ -f "$POLICY_SRC" ] || { echo "missing $POLICY_SRC" >&2; exit 2; }
[ -f "$SELFTEST_SRC" ] || { echo "missing $SELFTEST_SRC" >&2; exit 2; }
[ -f "$ROOT/bridge/AudioProcessor.swift" ] || { echo "missing bridge/AudioProcessor.swift" >&2; exit 2; }
[ -f "$ROOT/bridge/DriftResampler.swift" ] || { echo "missing bridge/DriftResampler.swift" >&2; exit 2; }

# Read-only combined bridge source for declaration extraction and the source
# contract checks.
BRIDGE_SOURCES="$WORK/bridge-sources.swift"
cat "$SRC" "$POLICY_SRC" "$SELFTEST_SRC" > "$BRIDGE_SOURCES"
SRC="$BRIDGE_SOURCES"

# ---------------------------------------------------------------------------
# Source-contract helpers. Every match strips `//` comments first so a mention
# inside a comment can never satisfy an assertion.
# ---------------------------------------------------------------------------
strip_comments() { sed -e 's|//.*||'; }

code_lines() { strip_comments < "$SRC"; }

anchor_count() { # literal
  NEEDLE="$1" awk '
    { code = $0; sub(/\/\/.*/, "", code) }
    index(code, ENVIRON["NEEDLE"]) > 0 { n++ }
    END { print n + 0 }
  ' "$SRC"
}

DUP_LOG="$WORK/anchor-duplicates.log"
: > "$DUP_LOG"

note_duplicate_anchor() { # literal
  printf '%s\n' "$1" >> "$DUP_LOG"
}

report_duplicate_anchors() {
  local anchor
  while IFS= read -r anchor; do
    bad "source anchor is not unique: \`$anchor\`"
  done < <(sort -u "$DUP_LOG")
  : > "$DUP_LOG"
}

match_literal() { # literal text
  NEEDLE="$1" awk '
    { code = $0; sub(/\/\/.*/, "", code) }
    index(code, ENVIRON["NEEDLE"]) > 0 { found = 1 }
    END { exit(found ? 0 : 1) }
  ' <<< "$2"
}

match_regex() { # regex text
  RE="$1" awk '
    { code = $0; sub(/\/\/.*/, "", code) }
    code ~ ENVIRON["RE"] { found = 1 }
    END { exit(found ? 0 : 1) }
  ' <<< "$2"
}

count_code() {
  local n
  n=$(code_lines | grep -F -c -- "$1" || true)
  printf '%s' "${n:-0}"
}

expect_count_code() { # literal expected label
  local n
  n=$(count_code "$1")
  if [ "$n" = "$2" ]; then
    ok "$3"
  else
    bad "$3 (found $n, expected $2)"
  fi
}

expect_one_in() { # literal text label
  local n
  n=$(grep -F -c -- "$1" <<< "$2" || true)
  if [ "$n" -eq 1 ]; then
    ok "$3"
  else
    bad "$3 (found $n, expected 1)"
  fi
}

expect_count_in() { # literal expected text label
  local n
  n=$(grep -F -c -- "$1" <<< "$3" || true)
  if [ "$n" -eq "$2" ]; then
    ok "$4"
  else
    bad "$4 (found $n, expected $2)"
  fi
}

have_in() { # literal text label
  if match_literal "$1" "$2"; then
    ok "$3"
  else
    bad "$3 (missing \`$1\`)"
  fi
}

expect_regex_in() { # regex text label
  if match_regex "$1" "$2"; then
    ok "$3"
  else
    bad "$3 (missing regex \`$1\`)"
  fi
}

forbid_in() { # literal text label
  if match_literal "$1" "$2"; then
    bad "$3 (unexpected \`$1\`)"
  else
    ok "$3"
  fi
}

# Top-level definition printed through the first closing brace in column 0.
# A duplicated anchor is reported by the result step and yields no slice.
slice_def() { # literal
  local n
  n=$(anchor_count "$1")
  if [ "$n" -gt 1 ]; then
    note_duplicate_anchor "$1"
    return 0
  fi
  awk -v pat="$1" '
    {
      line = $0
      sub(/\/\/.*/, "", line)
      if (!found && index(line, pat) > 0) found = 1
      if (found) {
        print line
        if (started && line ~ /^}[[:space:]]*$/) exit
        started = 1
      }
    }
  ' "$SRC"
}

first_line_re() { # text regex
  RE="$2" awk '
    { code = $0; sub(/\/\/.*/, "", code) }
    code ~ ENVIRON["RE"] { print NR; exit }
  ' <<< "$1"
}

latest_line_re() { # text regex
  RE="$2" awk '
    { code = $0; sub(/\/\/.*/, "", code) }
    code ~ ENVIRON["RE"] { last = NR }
    END { if (last) print last }
  ' <<< "$1"
}

order_ok() { # earlier-regex later-regex text label
  local a b
  a=$(first_line_re "$3" "$1")
  b=$(first_line_re "$3" "$2")
  if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; then
    ok "$4"
  else
    bad "$4 (earlier=$a later=$b)"
  fi
}

# Runs a binary in the background with a wall-clock limit (exit 124 on
# timeout) so a stuck harness fails the suite instead of blocking it.
run_with_limit() { # outfile seconds command...
  local out="$1"
  local limit="$2"
  shift 2
  "$@" > "$out" 2>&1 &
  local pid=$!
  local waited=0
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$waited" -ge $((limit * 10)) ]; then
      kill -9 "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      return 124
    fi
    waited=$((waited + 1))
    sleep 0.1
  done
  wait "$pid"
}

# The helper is only ever started with `--self-test`, which exits before any
# CoreAudio call.
run_cli() { # outfile seconds args...
  local out="$1"
  local limit="$2"
  shift 2
  case " $* " in
    *" --self-test "*) ;;
    *)
      echo "refusing to run the helper without --self-test" >&2
      return 97
      ;;
  esac
  run_with_limit "$out" "$limit" "$WORK/pcm2blackhole" "$@"
}

# ---------------------------------------------------------------------------
# Step 1: extract the pure queue declarations, check the source contract and
# run the deterministic accounting harness.
# ---------------------------------------------------------------------------
step "1/2 extract production queue declarations and check the source contract"

cat > "$WORK/extract_queue_decls.py" <<'PY'
#!/usr/bin/env python3
"""Copy the pure queue declarations verbatim out of the bridge sources.

The bridge sources (bridge/main.swift, bridge/BridgePolicy.swift,
bridge/BridgeSelfTest.swift) include a program entry point and cannot be linked
into a second executable, so the queue accounting value type and decision
state machine are copied into a scratch file that is compiled with the
harness. Only top-level declarations are matched; comments and string literals
are blanked while finding declarations and matching braces, but the emitted
text keeps the original source.

An anchor that matches more than one declaration is a failure, never resolved
to the first match.
"""

import re
import sys

REQUIRED = [
    ("enum", "QueueAction"),
    ("struct", "QueueVerdict"),
    ("struct", "QueueDecision"),
    ("struct", "RenderQueueAccounting"),
]

MODIFIERS = r"(?:(?:private|fileprivate|internal|public|final|indirect)[ \t]+)*"


def code_view(source: str) -> str:
    """Blank comments and string literals, preserving offsets and newlines."""
    out = []
    i = 0
    n = len(source)
    in_line = False
    block_depth = 0
    while i < n:
        c = source[i]
        if in_line:
            if c == "\n":
                in_line = False
                out.append("\n")
            else:
                out.append(" ")
            i += 1
            continue
        if block_depth > 0:
            if source.startswith("/*", i):
                block_depth += 1
                out.append("  ")
                i += 2
                continue
            if source.startswith("*/", i):
                block_depth -= 1
                out.append("  ")
                i += 2
                continue
            out.append("\n" if c == "\n" else " ")
            i += 1
            continue
        if c == "/" and source.startswith("//", i):
            in_line = True
            out.append("  ")
            i += 2
            continue
        if c == "/" and source.startswith("/*", i):
            block_depth = 1
            out.append("  ")
            i += 2
            continue
        if source.startswith('"""', i):
            out.append("   ")
            i += 3
            while i < n:
                if source.startswith('"""', i):
                    out.append("   ")
                    i += 3
                    break
                out.append("\n" if source[i] == "\n" else " ")
                i += 1
            continue
        if c == '"':
            out.append(" ")
            i += 1
            while i < n:
                if source[i] == "\\" and i + 1 < n:
                    out.append("  ")
                    i += 2
                    continue
                if source[i] == '"':
                    out.append(" ")
                    i += 1
                    break
                out.append("\n" if source[i] == "\n" else " ")
                i += 1
            continue
        out.append(c)
        i += 1
    return "".join(out)


def block_end(code: str, start: int):
    brace = code.find("{", start)
    if brace < 0:
        return None
    depth = 0
    i = brace
    while i < len(code):
        if code[i] == "{":
            depth += 1
        elif code[i] == "}":
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    return None


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: extract_queue_decls.py <main.swift> <out.swift>", file=sys.stderr)
        return 64
    source_path, out_path = sys.argv[1], sys.argv[2]
    with open(source_path, "r", encoding="utf-8") as handle:
        source = handle.read()

    code = code_view(source)
    depth_at = [0] * (len(code) + 1)
    depth = 0
    for i, ch in enumerate(code):
        depth_at[i] = depth
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth = max(0, depth - 1)

    pieces = []
    missing = []
    duplicates = []
    for kind, name in REQUIRED:
        pattern = re.compile(
            r"(?m)^[ \t]*" + MODIFIERS + r"(?:struct|enum|class|actor)[ \t]+"
            + re.escape(name) + r"(?=[ \t<{(:=]|$)"
        )
        matches = [
            match.start()
            for match in pattern.finditer(code)
            if depth_at[match.start()] == 0
        ]
        if not matches:
            missing.append("%s %s" % (kind, name))
            continue
        if len(matches) > 1:
            duplicates.append("%s %s (%d matches)" % (kind, name, len(matches)))
            continue
        start = matches[0]
        end = block_end(code, start)
        if end is None:
            missing.append("%s %s (unterminated)" % (kind, name))
            continue
        lines = source[start:end].split("\n")
        lines[0] = re.sub(r"^([ \t]*)(?:private|fileprivate)[ \t]+", r"\1", lines[0])
        pieces.append("// extracted from bridge sources: %s %s" % (kind, name))
        pieces.append("\n".join(lines))
        print("EXTRACTED %s %s" % (kind, name))

    header = [
        "// Generated by bridge/tests/run-queue-boundary-tests.sh.",
        "// Do not edit: the authoritative declarations live in bridge/main.swift,",
        "// bridge/BridgePolicy.swift and bridge/BridgeSelfTest.swift.",
        "import Foundation",
        "",
    ]
    with open(out_path, "w", encoding="utf-8") as handle:
        handle.write("\n".join(header))
        handle.write("\n\n".join(pieces))
        handle.write("\n")

    for item in missing:
        print("MISSING " + item)
    for item in duplicates:
        print("DUPLICATE " + item)
    print("EXTRACTED %d of %d required declarations into %s"
          % (len(pieces) // 2, len(REQUIRED), out_path))
    if missing or duplicates:
        print("SUMMARY %d declarations missing, %d anchors duplicated"
              % (len(missing), len(duplicates)))
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
PY

EXTRACT_RC=0
if python3 "$WORK/extract_queue_decls.py" "$SRC" "$WORK/queue_decls.swift" \
     > "$WORK/extract.log" 2>&1; then
  EXTRACT_RC=0
else
  EXTRACT_RC=$?
fi
cat "$WORK/extract.log"

EXTRACT_BAD=0
while IFS= read -r line; do
  case "$line" in
    MISSING\ *)
      bad "missing production declaration: ${line#MISSING }"
      EXTRACT_BAD=$((EXTRACT_BAD + 1))
      ;;
    DUPLICATE\ *)
      bad "duplicated production declaration: ${line#DUPLICATE }"
      EXTRACT_BAD=$((EXTRACT_BAD + 1))
      ;;
  esac
done < "$WORK/extract.log"
if [ "$EXTRACT_RC" -eq 0 ] && [ "$EXTRACT_BAD" -eq 0 ]; then
  ok "extracted QueueAction, QueueVerdict, QueueDecision and RenderQueueAccounting"
else
  bad "production declaration extraction failed (exit $EXTRACT_RC, $EXTRACT_BAD missing/duplicated)"
fi

# -- Accounting value type wiring ------------------------------------------
expect_count_code 'var queueAccounting = RenderQueueAccounting()' 1 \
  "queueAccounting is the single RenderQueueAccounting value"
expect_count_code 'renderedTotal = min(scheduledTotal, renderedTotal + delta)' 0 \
  "the old silent-timeline clamp no longer feeds renderedTotal"
expect_count_code 'scheduledTotal += Int64(frames)' 0 \
  "scheduling no longer grows scheduledTotal without settling the timeline"
expect_count_code 'let queueTargetMs: Double = QueueDecision.targetMs' 1 \
  "the queue target still comes from QueueDecision"

RESET_FN=$(slice_def 'func resetQueueAccounting() {')
if [ -n "$RESET_FN" ]; then
  ok "resetQueueAccounting definition found"
  expect_one_in 'queueAccounting.reset()' "$RESET_FN" \
    "resetQueueAccounting delegates to queueAccounting.reset()"
  forbid_in 'scheduledTotal' "$RESET_FN" \
    "resetQueueAccounting no longer writes the old loose counters"
else
  bad "resetQueueAccounting definition not found"
fi

CURRENT_FN=$(slice_def 'func currentPlayerSampleTime() -> Int64? {')
if [ -n "$CURRENT_FN" ]; then
  ok "currentPlayerSampleTime definition found"
  have_in 'player.lastRenderTime' "$CURRENT_FN" \
    "currentPlayerSampleTime reads player.lastRenderTime"
  have_in 'player.playerTime(forNodeTime: nodeTime)' "$CURRENT_FN" \
    "currentPlayerSampleTime converts through the node time"
  have_in 'Int64(playerTime.sampleTime)' "$CURRENT_FN" \
    "currentPlayerSampleTime returns an Int64 sample time"
else
  bad "currentPlayerSampleTime definition not found"
fi

UPDATE_FN=$(slice_def 'func updateRenderedTotal() {')
if [ -n "$UPDATE_FN" ]; then
  ok "updateRenderedTotal definition found"
  expect_one_in 'currentPlayerSampleTime()' "$UPDATE_FN" \
    "updateRenderedTotal samples the player timeline"
  expect_one_in 'queueAccounting.observe(sampleTime: sampleTime)' "$UPDATE_FN" \
    "updateRenderedTotal folds the observation through the accounting value"
  forbid_in 'renderedTotal' "$UPDATE_FN" \
    "updateRenderedTotal no longer clamps against scheduledTotal directly"
else
  bad "updateRenderedTotal definition not found"
fi

SCHEDULE=$(slice_def 'func schedule(_ chunk: Data) {')
if [ -n "$SCHEDULE" ]; then
  ok "schedule definition found"
  expect_one_in 'let schedulingSampleTime = currentPlayerSampleTime()' "$SCHEDULE" \
    "schedule samples the player timeline once before scheduling"
  expect_one_in 'player.scheduleBuffer(' "$SCHEDULE" \
    "one scheduleBuffer call site"
  expect_one_in 'queueAccounting.schedule(frames: Int64(frames), sampleTime: schedulingSampleTime)' "$SCHEDULE" \
    "schedule settles the old timeline and adds the new frames through queueAccounting"
  expect_one_in 'processor.process(resampler.process(chunk, step: resampler.step))' "$SCHEDULE" \
    "the single resample+DSP pass is unchanged"
  expect_count_in 'resetQueueAccounting()' 2 "$SCHEDULE" \
    "schedule keeps both explicit reset paths (long pause and first buffer)"
  last_reset_line=$(latest_line_re "$SCHEDULE" 'resetQueueAccounting\(\)')
  sample_line=$(first_line_re "$SCHEDULE" 'let schedulingSampleTime = currentPlayerSampleTime\(\)')
  buffer_line=$(first_line_re "$SCHEDULE" 'player\.scheduleBuffer\(')
  if [ -n "$last_reset_line" ] && [ -n "$sample_line" ] && [ -n "$buffer_line" ] \
     && [ "$last_reset_line" -lt "$sample_line" ] && [ "$sample_line" -lt "$buffer_line" ]; then
    ok "schedule samples after every resetQueueAccounting() and before scheduleBuffer"
  else
    bad "schedule samples after every resetQueueAccounting() and before scheduleBuffer (reset=$last_reset_line sample=$sample_line buffer=$buffer_line)"
  fi
  order_ok 'let schedulingSampleTime = currentPlayerSampleTime\(\)' 'queueAccounting\.schedule\(' "$SCHEDULE" \
    "the sampled time is passed to queueAccounting.schedule"
  expect_one_in 'pendingAudioFrames = queueAccounting.pendingFrames' "$SCHEDULE" \
    "the sleep-gate mirror uses queueAccounting.pendingFrames"
  forbid_in 'scheduledTotal' "$SCHEDULE" \
    "schedule no longer touches the old scheduledTotal global"
else
  bad "schedule definition not found"
fi

ENFORCE=$(slice_def 'func enforceQueueBound() {')
if [ -n "$ENFORCE" ]; then
  ok "enforceQueueBound definition found"
  expect_one_in 'updateRenderedTotal()' "$ENFORCE" \
    "the 1 Hz tick still observes the player timeline"
  expect_regex_in 'queueMs[[:space:]]*=[[:space:]]*Double\(queueAccounting\.pendingFrames\)[[:space:]]*/[[:space:]]*48\.0' "$ENFORCE" \
    "queueMs is derived from queueAccounting.pendingFrames at 48 frames per ms"
  expect_regex_in 'pendingAudioFrames[[:space:]]*=[[:space:]]*queueAccounting\.pendingFrames' "$ENFORCE" \
    "pendingAudioFrames mirrors queueAccounting.pendingFrames on the 1 Hz tick"
  forbid_in 'scheduledTotal' "$ENFORCE" \
    "enforceQueueBound no longer subtracts the old globals directly"
  forbid_in 'renderedTotal' "$ENFORCE" \
    "enforceQueueBound no longer reads the old renderedTotal global"
  expect_one_in 'resetQueueAccounting()' "$ENFORCE" \
    "the drop branch still resets the queue accounting"
  expect_one_in '[Bridge] queue=\(Int(queueMs))ms' "$ENFORCE" \
    "the queue log format is unchanged"
  expect_one_in '[Bridge] queue still \(Int(queueMs))ms after drop -> restart engine' "$ENFORCE" \
    "the post-drop restart log line is unchanged"
  expect_count_in '-> drop stale backlog' 1 "$ENFORCE" \
    "the stale-backlog drop log marker is unchanged"
  have_in 'min(250.0, max(-250.0, queueMs - queueTargetMs))' "$ENFORCE" \
    "the drift error clamp is unchanged"
  have_in 'resampler.step = 1.0 + error * 1.5e-5' "$ENFORCE" \
    "the drift step gain is unchanged"
else
  bad "enforceQueueBound definition not found"
fi

RESTART_FN=$(slice_def 'func finishRestartSuccess(rebindMonitor: Bool) {')
if [ -n "$RESTART_FN" ]; then
  ok "finishRestartSuccess definition found"
  expect_one_in 'resetQueueAccounting()' "$RESTART_FN" \
    "the restart success path still resets queue accounting"
else
  bad "finishRestartSuccess definition not found"
fi

expect_count_code 'pcm2blackhole ready:' 1 \
  "ready marker unchanged"
expect_count_code '[Bridge] connected to' 1 \
  "connected marker unchanged"
expect_count_code '[Bridge] monitor listening on' 1 \
  "monitor listening marker unchanged"
expect_count_code 'engine restart succeeded' 1 \
  "engine restart succeeded marker unchanged"

# -- Deterministic accounting harness --------------------------------------
cat > "$WORK/queue_boundary_harness.swift" <<'SWIFT'
// Deterministic harness for the bridge's output-queue render accounting and
// the queue decision state machine. The production declarations are copied
// verbatim from the bridge sources by the runner; this file only drives them.
//
// Nothing here starts CoreAudio or touches an audio device.

import Foundation

@main
enum QueueBoundaryHarness {
    private static var checks = 0
    private static var failures = 0

    private static func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        checks += 1
        if ok {
            print("PASS  \(name)")
        } else {
            failures += 1
            print("FAIL  \(name)\(detail.isEmpty ? "" : " -- \(detail)")")
        }
    }

    private static func approx(_ lhs: Double, _ rhs: Double, tolerance: Double = 1e-9) -> Bool {
        abs(lhs - rhs) <= tolerance
    }

    private static func milliseconds(_ frames: Int64) -> Double {
        Double(frames) / 48.0
    }

    private static func driftStep(for queueMs: Double) -> (error: Double, step: Double) {
        let error = min(250.0, max(-250.0, queueMs - QueueDecision.targetMs))
        return (error, 1.0 + error * 1.5e-5)
    }

    private static func constantCases() {
        check(
            "queue target stays 120 ms",
            QueueDecision.targetMs == 120
        )
        check(
            "queue jump threshold stays 320 ms",
            QueueDecision.queueJumpMs == 320
        )
        check(
            "verify threshold stays 256 ms",
            QueueDecision.verifyThresholdMs == 256
        )
        check(
            "verify delay stays 2 s",
            QueueDecision.verifyDelay == 2.0
        )
        check(
            "drop escalation window stays 30 s",
            QueueDecision.dropWindow == 30.0
        )
        check(
            "low-backlog clear window stays 60 s",
            QueueDecision.lowClear == 60.0
        )
        check(
            "low-backlog threshold stays 200 ms",
            QueueDecision.lowThresholdMs == 200
        )
    }

    private static func idleSilenceCases() {
        var accounting = RenderQueueAccounting()
        check(
            "fresh accounting starts at zero",
            accounting.scheduledTotal == 0
                && accounting.renderedTotal == 0
                && accounting.lastPlayerSampleTime == 0
                && accounting.pendingFrames == 0
        )
        var allTicksOk = true
        var detail = ""
        for second in 1...10 {
            let sample = Int64(second) * 48_000
            accounting.observe(sampleTime: sample)
            if accounting.scheduledTotal != 0
                || accounting.renderedTotal != 0
                || accounting.pendingFrames != 0
                || accounting.lastPlayerSampleTime != sample {
                allTicksOk = false
                detail += " t=\(second)s rendered=\(accounting.renderedTotal)"
                    + " pending=\(accounting.pendingFrames)"
            }
        }
        check(
            "10 s of silent idle ticks never counts timeline advance as rendered",
            allTicksOk,
            detail
        )
        accounting.observe(sampleTime: 504_000)
        check(
            "half-second silent tick still leaves rendered at zero",
            accounting.renderedTotal == 0
                && accounting.pendingFrames == 0
                && accounting.lastPlayerSampleTime == 504_000
        )
    }

    private static func burstAfterSilenceCases() {
        var accounting = RenderQueueAccounting()
        accounting.observe(sampleTime: 480_000) // 1 Hz idle tick at t = 10.0 s
        accounting.schedule(frames: 11_520, sampleTime: 523_200) // 240 ms burst at t = 10.9 s
        check(
            "scheduling after idle leaves the new burst fully pending",
            accounting.scheduledTotal == 11_520
                && accounting.renderedTotal == 0
                && accounting.pendingFrames == 11_520,
            "scheduled=\(accounting.scheduledTotal) rendered=\(accounting.renderedTotal)"
                + " pending=\(accounting.pendingFrames)"
        )
        accounting.observe(sampleTime: 528_000) // 1 Hz tick at t = 11.0 s
        let pendingMs = milliseconds(accounting.pendingFrames)
        check(
            "100 ms into a 240 ms burst reports a 140 ms backlog",
            accounting.renderedTotal == 4_800
                && accounting.pendingFrames == 6_720
                && approx(pendingMs, 140.0),
            "rendered=\(accounting.renderedTotal) pending=\(accounting.pendingFrames)"
                + " queueMs=\(pendingMs)"
        )

        let corrected = driftStep(for: pendingMs)
        let zeroReading = driftStep(for: 0.0)
        let resampler = DriftResampler()
        _ = resampler.process(Data(count: 1_920), step: corrected.step)
        check(
            "a real 140 ms backlog requests draining (step > 1)",
            corrected.error > 0
                && corrected.step > 1.0
                && resampler.step > 1.0
                && resampler.step <= 1.02,
            "error=\(corrected.error) step=\(corrected.step) adopted=\(resampler.step)"
        )
        check(
            "a mistaken 0 ms reading would lean the wrong way (step < 1)",
            zeroReading.error < 0 && zeroReading.step < 1.0,
            "error=\(zeroReading.error) step=\(zeroReading.step)"
        )

        accounting.observe(sampleTime: 534_720) // burst end at t = 11.14 s
        check(
            "the burst drains exactly to zero at its end",
            accounting.renderedTotal == 11_520
                && accounting.pendingFrames == 0
                && accounting.lastPlayerSampleTime == 534_720
        )
        accounting.observe(sampleTime: 576_000) // t = 12.0 s
        check(
            "silence after the burst creates no credit",
            accounting.renderedTotal == 11_520
                && accounting.scheduledTotal == 11_520
                && accounting.pendingFrames == 0
                && accounting.lastPlayerSampleTime == 576_000
        )
    }

    private static func sameIntervalRescheduleCases() {
        var accounting = RenderQueueAccounting()
        accounting.schedule(frames: 960, sampleTime: 0)
        accounting.observe(sampleTime: 960)
        check(
            "first chunk drains before the idle gap",
            accounting.renderedTotal == 960 && accounting.pendingFrames == 0
        )
        accounting.schedule(frames: 4_320, sampleTime: 48_000)
        check(
            "idle delta before a new schedule is discarded, not credited to the new burst",
            accounting.scheduledTotal == 5_280
                && accounting.renderedTotal == 960
                && accounting.pendingFrames == 4_320
                && accounting.lastPlayerSampleTime == 48_000,
            "scheduled=\(accounting.scheduledTotal) rendered=\(accounting.renderedTotal)"
                + " pending=\(accounting.pendingFrames)"
        )
        accounting.observe(sampleTime: 51_840)
        check(
            "80 ms after rescheduling reports the remaining 10 ms of the 90 ms burst",
            accounting.renderedTotal == 4_800
                && accounting.pendingFrames == 480
                && approx(milliseconds(accounting.pendingFrames), 10.0),
            "rendered=\(accounting.renderedTotal) pending=\(accounting.pendingFrames)"
        )
        accounting.observe(sampleTime: 52_800)
        check(
            "the rescheduled burst clamps at its own frame count",
            accounting.renderedTotal == 5_280
                && accounting.scheduledTotal == 5_280
                && accounting.pendingFrames == 0
        )
        accounting.observe(sampleTime: 100_000)
        check(
            "idle after the rescheduled burst stays drained",
            accounting.renderedTotal == 5_280 && accounting.pendingFrames == 0
        )
    }

    private static func multiChunkBurstCases() {
        var rapid = RenderQueueAccounting()
        rapid.observe(sampleTime: 48_000)
        for _ in 0..<12 {
            rapid.schedule(frames: 960, sampleTime: 96_000)
        }
        check(
            "12 rapidly scheduled 20 ms chunks accumulate a 240 ms backlog",
            rapid.scheduledTotal == 11_520
                && rapid.renderedTotal == 0
                && rapid.pendingFrames == 11_520
                && rapid.lastPlayerSampleTime == 96_000,
            "scheduled=\(rapid.scheduledTotal) rendered=\(rapid.renderedTotal)"
                + " pending=\(rapid.pendingFrames)"
        )
        rapid.observe(sampleTime: 100_800)
        check(
            "rapid burst reads 140 ms at the next tick",
            rapid.renderedTotal == 4_800 && rapid.pendingFrames == 6_720
        )

        var staggered = RenderQueueAccounting()
        staggered.observe(sampleTime: 48_000)
        var staggeredOk = true
        for index in 1...12 {
            let sample = 48_000 + Int64(index) * 240
            staggered.schedule(frames: 960, sampleTime: sample)
            let expectedRendered = Int64(index - 1) * 240
            if staggered.renderedTotal != expectedRendered
                || staggered.scheduledTotal != Int64(index) * 960 {
                staggeredOk = false
            }
        }
        check(
            "12 staggered chunks settle each previous cycle before adding new frames",
            staggeredOk
                && staggered.renderedTotal == 2_640
                && staggered.scheduledTotal == 11_520
                && staggered.pendingFrames == 8_880,
            "scheduled=\(staggered.scheduledTotal) rendered=\(staggered.renderedTotal)"
                + " pending=\(staggered.pendingFrames)"
        )
        staggered.observe(sampleTime: 51_360)
        check(
            "the tick after the staggered burst reports the remaining backlog",
            staggered.renderedTotal == 3_120 && staggered.pendingFrames == 8_400
        )
    }

    private static func continuousUnderloadCases() {
        var accounting = RenderQueueAccounting()
        var drainedOk = true
        var negativePending = false
        var base: Int64 = 0
        var detail = ""
        for round in 1...25 {
            base += 48_000
            accounting.schedule(frames: 960, sampleTime: base)
            if accounting.pendingFrames != 960 {
                drainedOk = false
                detail += " round\(round) scheduled=\(accounting.pendingFrames)"
            }
            accounting.observe(sampleTime: base + 960)
            if accounting.pendingFrames != 0
                || accounting.renderedTotal != accounting.scheduledTotal {
                drainedOk = false
                detail += " round\(round) drained=\(accounting.pendingFrames)"
            }
            accounting.observe(sampleTime: base + 49_000)
            if accounting.pendingFrames < 0 {
                negativePending = true
            }
            if accounting.renderedTotal != accounting.scheduledTotal
                || accounting.pendingFrames != 0 {
                drainedOk = false
                detail += " round\(round) idle=\(accounting.pendingFrames)"
            }
            base += 49_000
        }
        check(
            "25 underloaded 20 ms chunks with idle gaps never go negative and drain exactly",
            drainedOk && !negativePending,
            detail
        )
        let burstAt = base + 48_000
        accounting.schedule(frames: 960, sampleTime: burstAt)
        accounting.observe(sampleTime: burstAt + 480)
        check(
            "a 20 ms burst 10 ms after scheduling reports 10 ms, not 0",
            accounting.pendingFrames == 480
                && approx(milliseconds(accounting.pendingFrames), 10.0),
            "pending=\(accounting.pendingFrames)"
        )
        accounting.observe(sampleTime: burstAt + 960)
        check(
            "that burst drains cleanly",
            accounting.pendingFrames == 0
                && accounting.renderedTotal == accounting.scheduledTotal
        )
    }

    private static func steadyStateAndDriftCases() {
        var accounting = RenderQueueAccounting()
        accounting.schedule(frames: 5_760, sampleTime: 0)
        check(
            "a 120 ms prefill starts fully pending",
            accounting.scheduledTotal == 5_760
                && accounting.renderedTotal == 0
                && accounting.pendingFrames == 5_760
        )
        var constant = true
        var detail = ""
        for cycle in 1...100 {
            accounting.schedule(frames: 960, sampleTime: Int64(cycle) * 960)
            if accounting.pendingFrames != 5_760 {
                constant = false
                detail += " cycle\(cycle)=\(accounting.pendingFrames)"
            }
        }
        let steadyMs = milliseconds(accounting.pendingFrames)
        let steady = driftStep(for: steadyMs)
        let steadyResampler = DriftResampler()
        _ = steadyResampler.process(Data(count: 1_920), step: steady.step)
        check(
            "100 steady 20 ms cycles keep a constant 120 ms backlog",
            constant && accounting.pendingFrames == 5_760 && approx(steadyMs, 120.0),
            detail
        )
        check(
            "steady 120 ms state keeps drift error at zero and step at 1.0",
            approx(steady.error, 0.0)
                && approx(steady.step, 1.0)
                && approx(steadyResampler.step, 1.0),
            "error=\(steady.error) step=\(steady.step) adopted=\(steadyResampler.step)"
        )

        var growing = RenderQueueAccounting()
        growing.schedule(frames: 960, sampleTime: 0)
        var monotonic = true
        var previousPending: Int64 = 960
        for cycle in 1...100 {
            growing.schedule(frames: 1_200, sampleTime: Int64(cycle) * 960)
            let pending = growing.pendingFrames
            if pending <= previousPending {
                monotonic = false
            }
            previousPending = pending
        }
        let growingMs = milliseconds(growing.pendingFrames)
        let growingCorrection = driftStep(for: growingMs)
        let growingResampler = DriftResampler()
        _ = growingResampler.process(Data(count: 1_920), step: growingCorrection.step)
        check(
            "input faster than render grows the backlog every 20 ms cycle",
            monotonic
                && growing.pendingFrames == 24_960
                && approx(growingMs, 520.0),
            "pending=\(growing.pendingFrames) queueMs=\(growingMs)"
        )
        check(
            "a growing backlog clamps drift error positive and step above 1.0",
            growingCorrection.error > 0
                && growingCorrection.step > 1.0
                && growingCorrection.step <= 1.02
                && growingResampler.step > 1.0,
            "error=\(growingCorrection.error) step=\(growingCorrection.step)"
                + " adopted=\(growingResampler.step)"
        )
    }

    private static func droppedDecision(at start: Date)
        -> (decision: QueueDecision, dropTime: Date, ok: Bool) {
        var decision = QueueDecision()
        var accounting = RenderQueueAccounting()
        accounting.observe(sampleTime: 480_000)
        accounting.schedule(frames: 28_800, sampleTime: 523_200)
        accounting.observe(sampleTime: 528_000)
        let firstMs = milliseconds(accounting.pendingFrames)
        let firstVerdict = decision.evaluate(
            now: start,
            queueMs: firstMs,
            dropStillOutstanding: false
        )
        accounting.schedule(frames: 28_800, sampleTime: 571_200)
        accounting.observe(sampleTime: 576_000)
        let secondMs = milliseconds(accounting.pendingFrames)
        let dropTime = start.addingTimeInterval(1)
        let secondVerdict = decision.evaluate(
            now: dropTime,
            queueMs: secondMs,
            dropStillOutstanding: false
        )
        let ok = firstVerdict.action == .none
            && secondVerdict.action == .drop
            && decision.dropsSinceRestart == 1
        return (decision, dropTime, ok)
    }

    private static func thresholdAndRecoveryCases() {
        let start = Date(timeIntervalSinceReferenceDate: 1_000_000)
        var decision = QueueDecision()
        var accounting = RenderQueueAccounting()
        accounting.observe(sampleTime: 480_000)
        accounting.schedule(frames: 28_800, sampleTime: 523_200)
        accounting.observe(sampleTime: 528_000)
        var currentMs = milliseconds(accounting.pendingFrames)
        check(
            "silent gap before a 600 ms burst still reads 500 ms at the tick",
            accounting.pendingFrames == 24_000 && approx(currentMs, 500.0),
            "pending=\(accounting.pendingFrames) queueMs=\(currentMs)"
        )
        var verdict = decision.evaluate(
            now: start,
            queueMs: currentMs,
            dropStillOutstanding: false
        )
        check(
            "the first tick above 320 ms waits instead of dropping",
            verdict.action == .none
                && !verdict.verified
                && decision.highQueueChecks == 1,
            "action=\(verdict.action) verified=\(verdict.verified)"
                + " high=\(decision.highQueueChecks)"
        )

        accounting.schedule(frames: 28_800, sampleTime: 571_200)
        accounting.observe(sampleTime: 576_000)
        currentMs = milliseconds(accounting.pendingFrames)
        check(
            "a second burst keeps the next tick above the threshold",
            accounting.pendingFrames == 24_000 && approx(currentMs, 500.0),
            "pending=\(accounting.pendingFrames) queueMs=\(currentMs)"
        )
        verdict = decision.evaluate(
            now: start.addingTimeInterval(1),
            queueMs: currentMs,
            dropStillOutstanding: false
        )
        check(
            "two consecutive >320 ms ticks trigger the stale-backlog drop",
            verdict.action == .drop
                && !verdict.verified
                && decision.dropsSinceRestart == 1,
            "action=\(verdict.action) verified=\(verdict.verified)"
                + " drops=\(decision.dropsSinceRestart)"
        )

        // The drop path stops/plays the player and resets the accounting.
        accounting.reset()
        accounting.schedule(frames: 28_800, sampleTime: 91_200)
        accounting.observe(sampleTime: 96_000)
        currentMs = milliseconds(accounting.pendingFrames)
        check(
            "a fresh 500 ms backlog after drop reset is visible at verify time",
            accounting.pendingFrames == 24_000
                && approx(currentMs, 500.0)
                && accounting.renderedTotal == 4_800,
            "pending=\(accounting.pendingFrames) queueMs=\(currentMs)"
        )
        let stillFull = decision.evaluate(
            now: start.addingTimeInterval(3),
            queueMs: currentMs,
            dropStillOutstanding: false
        )
        check(
            "verify with more than 256 ms still queued escalates to an engine restart",
            stillFull.action == .restart && stillFull.verified,
            "action=\(stillFull.action) verified=\(stillFull.verified)"
        )

        let recoveredDrop = droppedDecision(at: start.addingTimeInterval(10))
        check(
            "accounting-driven drop history established for the recovery case",
            recoveredDrop.ok
        )
        var recoveredDecision = recoveredDrop.decision
        var recovered = RenderQueueAccounting()
        recovered.schedule(frames: 9_600, sampleTime: 4_800)
        recovered.observe(sampleTime: 14_400)
        recovered.observe(sampleTime: 96_000)
        check(
            "a recovered queue drains to zero before verify",
            recovered.pendingFrames == 0
                && recovered.renderedTotal == recovered.scheduledTotal
        )
        let cleared = recoveredDecision.evaluate(
            now: recoveredDrop.dropTime.addingTimeInterval(2),
            queueMs: milliseconds(recovered.pendingFrames),
            dropStillOutstanding: false
        )
        check(
            "verify with a drained queue passes without restarting and keeps drop history",
            cleared.action == .none
                && cleared.verified
                && recoveredDecision.dropsSinceRestart == 1
                && recoveredDecision.lastDropAt == recoveredDrop.dropTime,
            "action=\(cleared.action) verified=\(cleared.verified)"
                + " drops=\(recoveredDecision.dropsSinceRestart)"
        )
        let longHealthy = recoveredDecision.evaluate(
            now: recoveredDrop.dropTime.addingTimeInterval(63),
            queueMs: 0,
            dropStillOutstanding: false
        )
        check(
            "60 s of sustained <200 ms after passing verify clears drop history",
            longHealthy.action == .none
                && !longHealthy.verified
                && recoveredDecision.dropsSinceRestart == 0
                && recoveredDecision.lastDropAt == nil,
            "action=\(longHealthy.action) verified=\(longHealthy.verified)"
                + " drops=\(recoveredDecision.dropsSinceRestart)"
        )

        let outstandingDrop = droppedDecision(at: start.addingTimeInterval(20))
        check(
            "accounting-driven drop history established for the outstanding case",
            outstandingDrop.ok
        )
        var outstandingDecision = outstandingDrop.decision
        let outstandingVerdict = outstandingDecision.evaluate(
            now: outstandingDrop.dropTime.addingTimeInterval(2),
            queueMs: 0,
            dropStillOutstanding: true
        )
        check(
            "verify with outstanding dropped buffers restarts even at 0 ms",
            outstandingVerdict.action == .restart && outstandingVerdict.verified,
            "action=\(outstandingVerdict.action) verified=\(outstandingVerdict.verified)"
        )

        // Sustained backlog below the 320 ms threshold never drops.
        var lowDecision = QueueDecision()
        var low = RenderQueueAccounting()
        low.observe(sampleTime: 48_000)
        var lowOk = true
        var lowDetail = ""
        for tick in 0..<3 {
            let sample = 48_000 + Int64(tick) * 48_000
            low.schedule(frames: 14_400, sampleTime: sample)
            low.observe(sampleTime: sample)
            let ms = milliseconds(low.pendingFrames)
            let lowVerdict = lowDecision.evaluate(
                now: start.addingTimeInterval(Double(tick)),
                queueMs: ms,
                dropStillOutstanding: false
            )
            if low.pendingFrames != 14_400
                || !approx(ms, 300.0)
                || lowVerdict.action != .none
                || lowDecision.highQueueChecks != 0 {
                lowOk = false
                lowDetail += " tick\(tick) pending=\(low.pendingFrames) ms=\(ms)"
                    + " action=\(lowVerdict.action) high=\(lowDecision.highQueueChecks)"
            }
        }
        check(
            "three sustained 300 ms ticks stay below the drop threshold",
            lowOk,
            lowDetail
        )

        // Exact boundary: 320 ms is not above the >320 ms jump threshold.
        var boundaryAccounting = RenderQueueAccounting()
        boundaryAccounting.schedule(frames: 15_360, sampleTime: 48_000)
        boundaryAccounting.observe(sampleTime: 48_000)
        let boundaryMs = milliseconds(boundaryAccounting.pendingFrames)
        var boundaryDecision = QueueDecision()
        let boundaryVerdict = boundaryDecision.evaluate(
            now: start,
            queueMs: boundaryMs,
            dropStillOutstanding: false
        )
        check(
            "exactly 320 ms stays below the >320 ms drop threshold",
            boundaryAccounting.pendingFrames == 15_360
                && approx(boundaryMs, 320.0)
                && boundaryVerdict.action == .none
                && boundaryDecision.highQueueChecks == 0,
            "pending=\(boundaryAccounting.pendingFrames) ms=\(boundaryMs)"
                + " high=\(boundaryDecision.highQueueChecks)"
        )
    }

    private static func resetAndEdgeCases() {
        var accounting = RenderQueueAccounting()
        accounting.schedule(frames: 960, sampleTime: 1_000)
        accounting.observe(sampleTime: 1_480)
        accounting.reset()
        check(
            "reset clears scheduled, rendered and last sample time",
            accounting.scheduledTotal == 0
                && accounting.renderedTotal == 0
                && accounting.lastPlayerSampleTime == 0
                && accounting.pendingFrames == 0
        )

        var restarted = RenderQueueAccounting()
        restarted.reset()
        restarted.observe(sampleTime: 100_000)
        check(
            "silence after a reset never counts toward rendered",
            restarted.renderedTotal == 0
                && restarted.pendingFrames == 0
                && restarted.lastPlayerSampleTime == 100_000
        )
        restarted.schedule(frames: 960, sampleTime: 100_000)
        restarted.observe(sampleTime: 100_480)
        check(
            "post-restart scheduling anchors at the scheduling sample time",
            restarted.renderedTotal == 480
                && restarted.pendingFrames == 480
                && restarted.lastPlayerSampleTime == 100_480
        )

        var fresh = RenderQueueAccounting()
        fresh.schedule(frames: 960, sampleTime: 100_000)
        check(
            "scheduling at a nonzero sample time after reset keeps rendered at zero",
            fresh.scheduledTotal == 960
                && fresh.renderedTotal == 0
                && fresh.pendingFrames == 960
                && fresh.lastPlayerSampleTime == 100_000
        )
        fresh.observe(sampleTime: 100_480)
        check(
            "rendering after a nonzero baseline counts only scheduled frames",
            fresh.renderedTotal == 480 && fresh.pendingFrames == 480
        )

        var backward = RenderQueueAccounting()
        backward.schedule(frames: 960, sampleTime: 10_000)
        backward.observe(sampleTime: 5_000)
        check(
            "a backward player timeline only re-anchors last and keeps totals",
            backward.scheduledTotal == 960
                && backward.renderedTotal == 0
                && backward.pendingFrames == 960
                && backward.lastPlayerSampleTime == 5_000
        )
        backward.observe(sampleTime: 5_960)
        check(
            "rendering resumes from the re-anchored baseline",
            backward.renderedTotal == 960
                && backward.pendingFrames == 0
                && backward.lastPlayerSampleTime == 5_960
        )

        var zero = RenderQueueAccounting()
        zero.schedule(frames: 960, sampleTime: 0)
        zero.observe(sampleTime: 480)
        zero.schedule(frames: 0, sampleTime: 480)
        check(
            "scheduling zero frames leaves the totals unchanged",
            zero.scheduledTotal == 960
                && zero.renderedTotal == 480
                && zero.pendingFrames == 480
                && zero.lastPlayerSampleTime == 480
        )
        zero.schedule(frames: -100, sampleTime: 480)
        check(
            "scheduling negative frames leaves scheduledTotal unchanged",
            zero.scheduledTotal == 960
                && zero.renderedTotal == 480
                && zero.pendingFrames == 480
        )

        var noSample = RenderQueueAccounting()
        noSample.schedule(frames: 960, sampleTime: nil)
        check(
            "scheduling without a sample time adds frames and keeps the baseline",
            noSample.scheduledTotal == 960
                && noSample.renderedTotal == 0
                && noSample.pendingFrames == 960
                && noSample.lastPlayerSampleTime == 0
        )
        noSample.observe(sampleTime: 480)
        check(
            "a later observation resumes counting from the preserved baseline",
            noSample.renderedTotal == 480
                && noSample.pendingFrames == 480
                && noSample.lastPlayerSampleTime == 480
        )

        var fuzz = RenderQueueAccounting()
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        var lastSample: Int64 = 0
        var invariantOk = true
        var invariantDetail = ""
        for iteration in 0..<500 {
            seed &+= 0x9E37_79B9_7F4A_7C15
            var z = seed
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            let random = z ^ (z >> 31)
            switch random % 5 {
            case 0:
                fuzz.reset()
                lastSample = 0
            case 1, 2:
                let frames = Int64(random % 20_000)
                let mode = (random >> 8) % 5
                var sample: Int64?
                if mode == 0 {
                    sample = nil
                } else if mode == 4 && lastSample > 1_000 {
                    sample = lastSample - Int64((random >> 16) % 1_000) - 1
                } else {
                    sample = lastSample + Int64((random >> 16) % 5_000)
                }
                if let sample {
                    lastSample = sample
                }
                fuzz.schedule(frames: frames, sampleTime: sample)
            default:
                let backwardJump = (random >> 8) % 6 == 0
                if backwardJump && lastSample > 1_000 {
                    lastSample -= Int64((random >> 16) % 500) + 1
                } else {
                    lastSample += Int64((random >> 16) % 5_000)
                }
                fuzz.observe(sampleTime: lastSample)
            }
            if fuzz.renderedTotal < 0
                || fuzz.renderedTotal > fuzz.scheduledTotal
                || fuzz.pendingFrames != fuzz.scheduledTotal - fuzz.renderedTotal
                || fuzz.pendingFrames < 0 {
                invariantOk = false
                invariantDetail = "iter=\(iteration) scheduled=\(fuzz.scheduledTotal)"
                    + " rendered=\(fuzz.renderedTotal) pending=\(fuzz.pendingFrames)"
                break
            }
        }
        check(
            "mixed operations keep 0 <= rendered <= scheduled and pending = scheduled - rendered",
            invariantOk,
            invariantDetail
        )
    }

    static func main() {
        print("== queue constants ==")
        constantCases()
        print("== silent idle timeline ==")
        idleSilenceCases()
        print("== burst after silence ==")
        burstAfterSilenceCases()
        print("== reschedule inside one tick interval ==")
        sameIntervalRescheduleCases()
        print("== multi-chunk bursts ==")
        multiChunkBurstCases()
        print("== continuous underload ==")
        continuousUnderloadCases()
        print("== steady state and drift direction ==")
        steadyStateAndDriftCases()
        print("== thresholds, drop and recovery ==")
        thresholdAndRecoveryCases()
        print("== reset and edge cases ==")
        resetAndEdgeCases()
        print("")
        print("checks: \(checks), failures: \(failures)")
        if failures == 0 {
            print("QUEUE BOUNDARY HARNESS PASS")
            exit(0)
        }
        print("QUEUE BOUNDARY HARNESS FAIL (\(failures) of \(checks))")
        exit(1)
    }
}
SWIFT

HARNESS_BUILT=0
if [ "$EXTRACT_RC" -eq 0 ] && [ "$EXTRACT_BAD" -eq 0 ]; then
  if swiftc -swift-version 5 -o "$WORK/queue_harness" \
       "$WORK/queue_decls.swift" \
       "$ROOT/bridge/DriftResampler.swift" \
       "$WORK/queue_boundary_harness.swift" \
       2> "$WORK/harness-build.err"; then
    ok "queue boundary harness compiled"
    HARNESS_BUILT=1
  else
    bad "queue boundary harness compiled"
    sed -n '1,60p' "$WORK/harness-build.err" >&2
  fi
else
  info "harness build skipped because the production declarations are unavailable"
fi

if [ "$HARNESS_BUILT" -eq 1 ]; then
  harness_rc=0
  if run_with_limit "$WORK/harness.log" 60 "$WORK/queue_harness"; then
    harness_rc=0
  else
    harness_rc=$?
  fi
  cat "$WORK/harness.log"
  if [ "$harness_rc" -eq 124 ]; then
    bad "queue boundary harness timed out"
  elif [ "$harness_rc" -eq 0 ] \
       && grep -q '^QUEUE BOUNDARY HARNESS PASS$' "$WORK/harness.log"; then
    ok "queue boundary harness passed"
  else
    bad "queue boundary harness failed (exit $harness_rc, $(grep -c '^FAIL' "$WORK/harness.log" || true) failing checks)"
  fi
else
  bad "queue boundary harness did not run"
fi

# ---------------------------------------------------------------------------
# Step 2: full helper compile + --self-test only.
# ---------------------------------------------------------------------------
step "2/2 compiled helper --self-test"

HELPER_RC=0
if swiftc -swift-version 5 -o "$WORK/pcm2blackhole" \
     "$ROOT/bridge/main.swift" \
     "$ROOT/bridge/BridgePolicy.swift" \
     "$ROOT/bridge/BridgeSelfTest.swift" \
     "$ROOT/bridge/AudioProcessor.swift" \
     "$ROOT/bridge/DriftResampler.swift" \
     -framework AVFoundation -framework CoreAudio 2> "$WORK/bridge-build.err"; then
  ok "helper compiled"
else
  bad "helper compiled"
  sed -n '1,60p' "$WORK/bridge-build.err" >&2
  HELPER_RC=1
fi

if [ "$HELPER_RC" -eq 0 ]; then
  self_rc=0
  if run_cli "$WORK/self-test.log" 15 --self-test; then
    self_rc=0
  else
    self_rc=$?
  fi
  if [ "$self_rc" -eq 124 ]; then
    bad "helper --self-test timed out"
    sed -n '1,40p' "$WORK/self-test.log" >&2 || true
  elif [ "$self_rc" -eq 0 ] && grep -Fq 'SELF-TEST PASS' "$WORK/self-test.log"; then
    ok "helper --self-test passed"
  else
    bad "helper --self-test failed (exit $self_rc)"
    tail -40 "$WORK/self-test.log" >&2 || true
  fi
else
  bad "helper --self-test did not run"
fi

# ---------------------------------------------------------------------------
step "result"
report_duplicate_anchors
info "audible behaviour, real device timeline behaviour and the long soak are"
info "not covered here; they need a deployed machine."
if [ "$FAIL" -eq 0 ]; then
  echo "QUEUE BOUNDARY TESTS: ALL PASS"
else
  echo "QUEUE BOUNDARY TESTS: FAILURES PRESENT" >&2
  exit 1
fi
