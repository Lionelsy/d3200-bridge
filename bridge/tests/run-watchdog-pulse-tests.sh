#!/bin/bash
# Offline regression tests for the readback watchdog's missed-pulse recovery.
#
# The continuous no-hear predicate catches a device that is silent while loud
# output keeps flowing. Short utterances separated by pauses longer than the
# loud window never keep that predicate alive, yet they still represent real
# audio the device failed to deliver. This runner checks:
#
#   * the missed-pulse tracker model: one minute of 400 ms loud / 1600 ms
#     quiet at several watchdog tick rates and phases fires reliably; healthy
#     readback with a 320 ms queue delay and pure silence never fire; the
#     continuous-speech baseline still registers without any tracker fires;
#     the 30 s window and 6-pulse threshold bound accumulation; a heard pulse
#     clears at once; a readback older than the oldest start clears nothing; a
#     single loud run is counted once; reset restores the initial state;
#   * the source anchors that bind the tracker into bridge/main.swift and
#     bridge/BridgePolicy.swift: every tracker access holds probeLock, the
#     tracker is reset on restart success, monitor rebind, monitor sleep, the
#     recent-readback early return, the sleeping early return and every
#     non-allowed arming outcome, and the allowed verdict observes once per
#     tick with the one-increment / one-restart / one-log-line wiring while the
#     continuous predicate, constants, tap buffer and thresholds stay intact.
#
# Everything here is read-only for the repository and the system: the probe
# harness and every check run in one mktemp directory, no audio device, driver,
# socket or process is opened, and no privilege is requested. Real-device
# behaviour and the long soak are not covered here.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/watchdog-pulse-tests.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0

step() { printf '\n==> %s\n' "$*"; }
ok()   { printf 'OK    %s\n' "$*"; }
bad()  { printf 'BAD   %s\n' "$*"; FAIL=1; }
info() { printf '      %s\n' "$*"; }

MAIN_SRC="$ROOT/bridge/main.swift"
POLICY_SRC="$ROOT/bridge/BridgePolicy.swift"
SELFTEST_SRC="$ROOT/bridge/BridgeSelfTest.swift"
AUDIO_SRC="$ROOT/bridge/AudioProcessor.swift"

command -v swiftc >/dev/null 2>&1 || { echo "swiftc not found" >&2; exit 2; }
for src_file in "$MAIN_SRC" "$POLICY_SRC" "$SELFTEST_SRC" "$AUDIO_SRC"; do
  [ -f "$src_file" ] || { echo "missing $src_file" >&2; exit 2; }
done

# ---------------------------------------------------------------------------
# Source-contract helpers. Every match strips `//` comments first so a mention
# inside a comment can never satisfy an assertion. Only `//` comments are
# stripped; block comments and string literals are scanned as written.
# ---------------------------------------------------------------------------

strip_code() { # <file>
  sed -e 's|//.*||' "$1"
}

count_lit() { # <literal> <file>
  local n
  n=$({ strip_code "$2" | grep -F -o -- "$1" || true; } | wc -l | tr -d ' ')
  printf '%s' "${n:-0}"
}

count_exact_line() { # <line> <file>
  local n
  n=$(strip_code "$2" | grep -F -x -c -- "$1" || true)
  printf '%s' "${n:-0}"
}

expect_count() { # <literal> <expected> <file> <label>
  local n
  n=$(count_lit "$1" "$3")
  if [ "$n" = "$2" ]; then
    ok "$4"
  else
    bad "$4 (found $n, expected $2)"
  fi
}

expect_exact_line() { # <line> <expected> <file> <label>
  local n
  n=$(count_exact_line "$1" "$3")
  if [ "$n" = "$2" ]; then
    ok "$4"
  else
    bad "$4 (found $n, expected $2)"
  fi
}

expect_decl_line() { # <trimmed-line> <file> <label>: one declaration line matches exactly
  local n
  n=$(strip_code "$2" | awk -v want="$1" '
    {
      line = $0
      sub(/^[ \t]+/, "", line)
      sub(/[ \t]+$/, "", line)
      if (line == want) n++
    }
    END { print n + 0 }
  ')
  if [ "$n" = "1" ]; then
    ok "$3"
  else
    bad "$3 (found $n matching lines, expected 1)"
  fi
}

# Top-level definition printed through the first closing brace in column 0.
slice_def() { # <literal> <file>
  awk -v pat="$1" '
    {
      line = $0
      sub(/\/\/.*/, "", line)
      if (!found) {
        if (index(line, pat) > 0) found = 1
        else next
      }
      print line
      if (started && line ~ /^}[[:space:]]*$/) exit
      started = 1
    }
  ' "$2"
}

# From the line containing the literal through the first column-0 closing brace.
slice_to_top_close() { # <literal> <file>
  awk -v pat="$1" '
    {
      line = $0
      sub(/\/\/.*/, "", line)
      if (!found) {
        if (index(line, pat) > 0) found = 1
        else next
      }
      print line
      if (line ~ /^}[[:space:]]*$/) exit
    }
  ' "$2"
}

# From the line containing the literal through the closing brace at that line's
# indentation.
slice_block_at() { # <literal> <file>
  awk -v pat="$1" '
    {
      line = $0
      sub(/\/\/.*/, "", line)
      if (!found) {
        if (index(line, pat) > 0) {
          found = 1
          match(line, /^[ \t]*/)
          indent = RLENGTH
          print line
        }
        next
      }
      print line
      t = line
      sub(/[ \t]+$/, "", t)
      if (t ~ /^[ \t]*}$/) {
        match(t, /^[ \t]*/)
        if (RLENGTH == indent) exit
      }
    }
  ' "$2"
}

# One case body of an arming switch: from the case label through the next case
# label or the closing brace at the case indentation.
case_body_of() { # <case-label-literal> <switch-slice-file>
  awk -v pat="$1" '
    {
      line = $0
      sub(/\/\/.*/, "", line)
      if (!found) {
        if (index(line, pat) > 0) {
          found = 1
          match(line, /^[ \t]*/)
          indent = RLENGTH
        }
        next
      }
      if (line ~ /^[ \t]*case[ \t]/ || line ~ /^[ \t]*default[ \t]*:/) exit
      t = line
      sub(/[ \t]+$/, "", t)
      if (t ~ /^[ \t]*}$/) {
        match(t, /^[ \t]*/)
        if (RLENGTH <= indent) exit
      }
      print line
    }
  ' "$2"
}

# Prints "<inside> <outside>" for occurrences of the literal in the file, where
# inside means between probeLock.lock() and probeLock.unlock(). A
# `defer { probeLock.unlock() }` holds the region until a closing brace at a
# lower indentation than the defer line.
lock_scan() { # <literal> <file>
  awk -v target="$1" '
    {
      line = $0
      sub(/\/\/.*/, "", line)
      trimmed = line
      sub(/^[ \t]+/, "", trimmed)
      sub(/[ \t]+$/, "", trimmed)
      has_lock = index(line, "probeLock.lock()") > 0
      has_unlock = index(line, "probeLock.unlock()") > 0
      is_defer = (index(line, "defer") > 0 && has_unlock)
      if (index(line, target) > 0) {
        if (has_lock || inlock) inside++
        else outside++
      }
      if (has_lock) inlock = 1
      if (has_unlock && !is_defer) inlock = 0
      if (is_defer) {
        deferred = 1
        match(line, /^[ \t]*/)
        defer_indent = RLENGTH
      }
      if (deferred && trimmed == "}") {
        match(line, /^[ \t]*/)
        if (RLENGTH < defer_indent) { inlock = 0; deferred = 0 }
      }
    }
    END { printf "%d %d\n", inside + 0, outside + 0 }
  ' "$2"
}

# Prints "<returns> <uncovered>": a return is covered when a probeLock-guarded
# noHearPulseTracker.reset() appeared earlier in the same text.
returns_locked_reset() { # <file>
  awk '
    {
      line = $0
      sub(/\/\/.*/, "", line)
      trimmed = line
      sub(/^[ \t]+/, "", trimmed)
      sub(/[ \t]+$/, "", trimmed)
      has_lock = index(line, "probeLock.lock()") > 0
      has_unlock = index(line, "probeLock.unlock()") > 0
      is_defer = (index(line, "defer") > 0 && has_unlock)
      if (index(line, "noHearPulseTracker.reset()") > 0) {
        if (has_lock || inlock) covered = 1
      }
      if (trimmed ~ /^return([ ;]|$)/) {
        rets++
        if (!covered) uncovered++
      }
      if (has_lock) inlock = 1
      if (has_unlock && !is_defer) inlock = 0
      if (is_defer) {
        deferred = 1
        match(line, /^[ \t]*/)
        defer_indent = RLENGTH
      }
      if (deferred && trimmed == "}") {
        match(line, /^[ \t]*/)
        if (RLENGTH < defer_indent) { inlock = 0; deferred = 0 }
      }
    }
    END { printf "%d %d\n", rets + 0, uncovered + 0 }
  ' "$1"
}

# Lines from the first probeLock.lock() through the next probeLock.unlock().
probe_block() { # <function-slice-file>
  awk '
    { line = $0; sub(/\/\/.*/, "", line) }
    !started && index(line, "probeLock.lock()") > 0 { started = 1 }
    started { print line }
    started && index(line, "probeLock.unlock()") > 0 && index(line, "probeLock.lock()") == 0 { exit }
  ' "$1"
}

# The nearest probeLock.lock()..probeLock.unlock() region containing the first
# occurrence of the literal; exits 1 when no such region exists.
probe_region_containing() { # <literal> <file>
  awk -v target="$1" '
    { lines[NR] = $0; code[NR] = $0; sub(/\/\/.*/, "", code[NR]) }
    END {
      ti = 0
      for (i = 1; i <= NR; i++) {
        if (index(code[i], target) > 0) { ti = i; break }
      }
      if (ti == 0) exit 1
      a = ti
      if (index(code[ti], "probeLock.lock()") == 0) {
        a = 0
        for (i = ti - 1; i >= 1; i--) {
          if (index(code[i], "probeLock.lock()") > 0) { a = i; break }
        }
        if (a == 0) exit 1
      }
      b = ti
      if (index(code[ti], "probeLock.unlock()") == 0) {
        b = 0
        for (i = ti + 1; i <= NR; i++) {
          if (index(code[i], "probeLock.unlock()") > 0) { b = i; break }
        }
        if (b == 0) exit 1
      }
      for (i = a; i <= b; i++) print code[i]
    }
  ' "$2"
}

# From the first line containing the start literal through its balanced closing
# parenthesis, joined on one line with spaces.
extract_call() { # <start-literal> <file>
  awk -v pat="$1" '
    {
      line = $0
      sub(/\/\/.*/, "", line)
      if (!found) {
        pos = index(line, pat)
        if (pos == 0) next
        found = 1
        line = substr(line, pos)
      }
      out = out (out == "" ? "" : " ") line
      n = length(line)
      for (i = 1; i <= n; i++) {
        c = substr(line, i, 1)
        if (c == "(") depth++
        else if (c == ")") {
          depth--
          if (depth == 0) { print out; exit }
        }
      }
    }
  ' "$2"
}

normalize_text() { # <stdin>
  tr '\n' ' ' | sed -e 's/[[:space:]][[:space:]]*/ /g' -e 's/^ //' -e 's/ $//'
}

normalize_call() { # <stdin>: whitespace-insensitive view of a call expression
  normalize_text | sed -e 's/( /(/g' -e 's/ )/)/g' -e 's/ ,/,/g'
}

check_early_return_reset() { # <block-file> <label>
  local block="$1" label="$2"
  local n locks inside outside rets_line rets uncovered
  n=$(count_lit "noHearPulseTracker.reset()" "$block")
  locks=$(lock_scan "noHearPulseTracker.reset()" "$block")
  inside="${locks%% *}"
  outside="${locks##* }"
  rets_line=$(returns_locked_reset "$block")
  rets="${rets_line%% *}"
  uncovered="${rets_line##* }"
  if [ "$n" -ge 1 ] && [ "$inside" = "$n" ] && [ "$outside" = "0" ] \
     && [ "$rets" = "1" ] && [ "$uncovered" = "0" ]; then
    ok "$label"
  else
    bad "$label (resets=$n locked=$inside unlocked=$outside returns=$rets uncovered=$uncovered)"
  fi
}

check_case_reset() { # <case-body-file> <expected-returns> <label>
  local body="$1" exp="$2" label="$3"
  if [ ! -s "$body" ]; then
    bad "$label (case body not found)"
    return 0
  fi
  local n locks inside outside rets_line rets uncovered
  n=$(count_lit "noHearPulseTracker.reset()" "$body")
  locks=$(lock_scan "noHearPulseTracker.reset()" "$body")
  inside="${locks%% *}"
  outside="${locks##* }"
  rets_line=$(returns_locked_reset "$body")
  rets="${rets_line%% *}"
  uncovered="${rets_line##* }"
  if [ "$n" -ge 1 ] && [ "$inside" = "$n" ] && [ "$outside" = "0" ] \
     && [ "$rets" = "$exp" ] && [ "$uncovered" = "0" ]; then
    ok "$label"
  else
    bad "$label (resets=$n locked=$inside unlocked=$outside returns=$rets expected=$exp uncovered=$uncovered)"
  fi
}

reset_in_probe_block() { # <function-literal> <label>
  local func="$1" label="$2"
  local slice="$WORK/func-slice.swift" block="$WORK/func-probe-block.swift"
  slice_def "$func" "$MAIN_SRC" > "$slice"
  if ! grep -F -q -- "$func" "$slice"; then
    bad "$label (function not found)"
    return 0
  fi
  local locks unlocks in_block in_func
  locks=$(count_lit "probeLock.lock()" "$slice")
  unlocks=$(count_lit "probeLock.unlock()" "$slice")
  if [ "$locks" != "1" ] || [ "$unlocks" != "1" ]; then
    bad "$label (found $locks lock and $unlocks unlock lines, expected one each)"
    return 0
  fi
  probe_block "$slice" > "$block"
  in_block=$(count_lit "noHearPulseTracker.reset()" "$block")
  in_func=$(count_lit "noHearPulseTracker.reset()" "$slice")
  if [ "$in_block" = "1" ] && [ "$in_func" = "1" ]; then
    ok "$label"
  else
    bad "$label (reset in probeLock block=$in_block, in function=$in_func, expected 1 and 1)"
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

# ---------------------------------------------------------------------------
# Step 1: compile and run the missed-pulse tracker harness.
# ---------------------------------------------------------------------------
step "1/3 compile and run the pulse tracker harness"

cat > "$WORK/main.swift" <<'SWIFT'
import Foundation

var harnessFailures = 0
var harnessChecks = 0

func check(_ condition: Bool, _ label: String, _ detail: String = "") {
    harnessChecks += 1
    if condition {
        if detail.isEmpty {
            print("PASS \(label)")
        } else {
            print("PASS \(label) (\(detail))")
        }
    } else {
        harnessFailures += 1
        if detail.isEmpty {
            print("FAIL \(label)")
        } else {
            print("FAIL \(label) (\(detail))")
        }
    }
}

let base = Date(timeIntervalSinceReferenceDate: 0)

func at(_ ms: Int) -> Date {
    return base.addingTimeInterval(Double(ms) / 1000.0)
}

func fmtMs(_ ms: Int?) -> String {
    guard let ms = ms else { return "none" }
    return String(format: "%.1fs", Double(ms) / 1000.0)
}

func fmtSec(_ date: Date?) -> String {
    guard let date = date else { return "nil" }
    return String(format: "%.1fs", date.timeIntervalSince(base))
}

// MARK: - Simulation model

struct SimResult {
    var continuousHits: Int
    var trackerFires: Int
    var firstFireMs: Int?
    var maxMissed: Int
    var fireTimesMs: [Int]
}

// 20 ms cadence over one minute; loud chunks follow the schedule() rule; ticks
// at rate and phase; a loud chunk at a tick's instant is applied before the
// tick. With readbackDelayMs set, a loud chunk scheduled at t is heard at
// t + delay and the latest such timestamp at each tick feeds both predicates.
// A recent readback (within 0.5 s) resets the tracker and skips both
// predicates, mirroring the allowed watchdog branch.
func simulate(
    loudMs: Int,
    quietMs: Int,
    rate: Double,
    phaseMs: Int,
    readbackDelayMs: Int?
) -> SimResult {
    let durationMs = 60000
    let cadenceMs = 20
    let steps = durationMs / cadenceMs
    let periodMs = max(1, loudMs + quietMs)
    let periodSteps = periodMs / cadenceMs
    let loudSteps = loudMs / cadenceMs
    let tickPeriodMs = Int((1000.0 / rate).rounded())
    var ticks: [Int] = []
    var k = 0
    while phaseMs + k * tickPeriodMs < durationMs {
        ticks.append(phaseMs + k * tickPeriodMs)
        k += 1
    }
    var tickIndex = 0
    var lastLoudOutAt = Date.distantPast
    var loudRunStartAt = Date.distantPast
    var lastRealHeardAt = Date.distantPast
    var pendingHeardMs: [Int] = []
    var heardIndex = 0
    var tracker = NoHearPulseTracker()
    var continuousHits = 0
    var fireTimesMs: [Int] = []
    var maxMissed = 0

    for i in 0..<steps {
        let nowMs = i * cadenceMs
        let now = at(nowMs)
        if loudSteps > 0 && (i % periodSteps) < loudSteps {
            if lastLoudOutAt == Date.distantPast
                || now.timeIntervalSince(lastLoudOutAt) > noHearLoudWindowSeconds {
                loudRunStartAt = now
            }
            lastLoudOutAt = now
            if let delay = readbackDelayMs {
                pendingHeardMs.append(nowMs + delay)
            }
        }
        while tickIndex < ticks.count && ticks[tickIndex] <= nowMs {
            let tickMs = ticks[tickIndex]
            tickIndex += 1
            if readbackDelayMs != nil {
                while heardIndex < pendingHeardMs.count && pendingHeardMs[heardIndex] <= tickMs {
                    let heardAt = at(pendingHeardMs[heardIndex])
                    if lastRealHeardAt == Date.distantPast || heardAt > lastRealHeardAt {
                        lastRealHeardAt = heardAt
                    }
                    heardIndex += 1
                }
            }
            let tickNow = at(tickMs)
            if tickNow.timeIntervalSince(lastRealHeardAt) < 0.5 {
                tracker.reset()
                continue
            }
            if noHearShouldFire(
                now: tickNow,
                lastHeardAt: lastRealHeardAt,
                lastLoudOutAt: lastLoudOutAt,
                loudRunStartAt: loudRunStartAt
            ) {
                continuousHits += 1
            }
            if tracker.observe(
                now: tickNow,
                loudRunStartAt: loudRunStartAt,
                lastLoudOutAt: lastLoudOutAt,
                lastRealHeardAt: lastRealHeardAt
            ) {
                fireTimesMs.append(tickMs)
            }
            maxMissed = max(maxMissed, tracker.missedCount)
        }
    }
    return SimResult(
        continuousHits: continuousHits,
        trackerFires: fireTimesMs.count,
        firstFireMs: fireTimesMs.first,
        maxMissed: maxMissed,
        fireTimesMs: fireTimesMs
    )
}

// MARK: - Tracker constants and initial state

check(
    abs(noHearLoudWindowSeconds - 0.7) < 1e-9
        && abs(noHearGraceSeconds - 1.5) < 1e-9
        && abs(noHearRecentReadbackSeconds - 0.5) < 1e-9
        && abs(noHearPulseWindowSeconds - 30.0) < 1e-9
        && noHearPulseThreshold == 6,
    "the no-hear and pulse constants keep their pinned values",
    "loud=\(noHearLoudWindowSeconds) grace=\(noHearGraceSeconds) recent=\(noHearRecentReadbackSeconds) window=\(noHearPulseWindowSeconds) threshold=\(noHearPulseThreshold)"
)

do {
    let fresh = NoHearPulseTracker()
    check(
        fresh.missedCount == 0
            && fresh.missedPulseStarts.isEmpty
            && fresh.pendingRunStart == nil
            && fresh.lastFinalizedRunStart == nil
            && fresh == NoHearPulseTracker(),
        "a new pulse tracker starts empty and compares equal to a fresh value",
        "missed=\(fresh.missedCount) pending=\(fmtSec(fresh.pendingRunStart)) final=\(fmtSec(fresh.lastFinalizedRunStart))"
    )
}

// MARK: - One minute of 400 ms loud / 1600 ms quiet without readback

let matrixRows: [(rate: Double, phaseMs: Int, fires: Int, firstMs: Int)] = [
    (0.5, 0, 4, 12000),
    (0.5, 500, 4, 12500),
    (1.0, 0, 4, 12000),
    (1.0, 500, 5, 11500),
    (2.0, 0, 5, 11500),
    (2.0, 500, 5, 11500),
]
for row in matrixRows {
    let r = simulate(loudMs: 400, quietMs: 1600, rate: row.rate, phaseMs: row.phaseMs, readbackDelayMs: nil)
    let label = String(
        format: "400 ms loud and 1600 ms quiet at %.1f Hz phase %.1f fires %d times, first at %.1f s, with no continuous hits",
        row.rate, Double(row.phaseMs) / 1000.0, row.fires, Double(row.firstMs) / 1000.0
    )
    check(
        r.trackerFires == row.fires && r.firstFireMs == row.firstMs && r.continuousHits == 0,
        label,
        "fires=\(r.trackerFires) first=\(fmtMs(r.firstFireMs)) continuous=\(r.continuousHits) times=\(r.fireTimesMs.map { fmtMs($0) })"
    )
}

// MARK: - Healthy readback with a 320 ms queue delay

for rate in [0.5, 1.0, 2.0] {
    for phaseMs in [0, 500] {
        let r = simulate(loudMs: 400, quietMs: 1600, rate: rate, phaseMs: phaseMs, readbackDelayMs: 320)
        let label = String(
            format: "healthy readback with 0.32 s delay at %.1f Hz phase %.1f never fires",
            rate, Double(phaseMs) / 1000.0
        )
        check(
            r.trackerFires == 0 && r.continuousHits == 0,
            label,
            "fires=\(r.trackerFires) continuous=\(r.continuousHits) maxMissed=\(r.maxMissed)"
        )
    }
}

// MARK: - Pure silence and the continuous-speech baseline

do {
    let r = simulate(loudMs: 0, quietMs: 2000, rate: 1.0, phaseMs: 0, readbackDelayMs: nil)
    check(
        r.trackerFires == 0 && r.continuousHits == 0,
        "pure silence never fires the continuous predicate or the tracker",
        "fires=\(r.trackerFires) continuous=\(r.continuousHits)"
    )
}

do {
    let r = simulate(loudMs: 1600, quietMs: 400, rate: 1.0, phaseMs: 0, readbackDelayMs: nil)
    check(
        r.continuousHits == 58 && r.trackerFires == 0,
        "continuous loud output still fires the continuous predicate 58 times with no tracker fire",
        "continuous=\(r.continuousHits) fires=\(r.trackerFires)"
    )
}

// MARK: - Unit scenarios

struct TickState {
    var tickMs: Int
    var fired: Bool
    var missedCount: Int
    var pendingRunStart: Date?
    var lastFinalizedRunStart: Date?
    var missedPulseStarts: [Date]
}

func runTicks(
    pulses: [Int],
    loudMs: Int = 400,
    ticks: [Int],
    heardAt: (Int) -> Date,
    startingTracker: NoHearPulseTracker = NoHearPulseTracker()
) -> (states: [TickState], tracker: NoHearPulseTracker) {
    var lastLoudOutAt = Date.distantPast
    var loudRunStartAt = Date.distantPast
    var tracker = startingTracker
    var states: [TickState] = []
    var chunks: [Int] = []
    for start in pulses {
        var t = start
        while t < start + loudMs {
            chunks.append(t)
            t += 20
        }
    }
    chunks.sort()
    var chunkIndex = 0
    for tickMs in ticks {
        while chunkIndex < chunks.count && chunks[chunkIndex] <= tickMs {
            let now = at(chunks[chunkIndex])
            chunkIndex += 1
            if lastLoudOutAt == Date.distantPast
                || now.timeIntervalSince(lastLoudOutAt) > noHearLoudWindowSeconds {
                loudRunStartAt = now
            }
            lastLoudOutAt = now
        }
        let tickNow = at(tickMs)
        let fired = tracker.observe(
            now: tickNow,
            loudRunStartAt: loudRunStartAt,
            lastLoudOutAt: lastLoudOutAt,
            lastRealHeardAt: heardAt(tickMs)
        )
        states.append(TickState(
            tickMs: tickMs,
            fired: fired,
            missedCount: tracker.missedCount,
            pendingRunStart: tracker.pendingRunStart,
            lastFinalizedRunStart: tracker.lastFinalizedRunStart,
            missedPulseStarts: tracker.missedPulseStarts
        ))
    }
    return (states, tracker)
}

// Five missed pulses, 31 s of quiet, then one more pulse: the oldest missed
// start has left the 30 s window, so the sixth does not reach the threshold.
do {
    let starts = [0, 2000, 4000, 6000, 8000, 39400]
    let ticks = Array(stride(from: 1000, through: 60000, by: 1000))
    let out = runTicks(pulses: starts, ticks: ticks, heardAt: { _ in Date.distantPast }).states
    let fires = out.filter { $0.fired }.count
    let at10 = out.first { $0.tickMs == 10000 }!
    let maxMissed = out.map { $0.missedCount }.max() ?? 0
    let endMissed = out.last!.missedCount
    check(
        fires == 0 && at10.missedCount == 5 && maxMissed == 5 && endMissed == 1,
        "five missed pulses, 31 s of quiet and one more pulse do not fire",
        "fires=\(fires) missed@10=\(at10.missedCount) maxMissed=\(maxMissed) endMissed=\(endMissed)"
    )
}

// Five missed pulses, then a heard pulse: the observe that sees the readback
// returns false and drops every missed start at once, leaving the pending run
// marker untouched.
do {
    let starts = [0, 2000, 4000, 6000, 8000, 12000]
    let ticks = Array(stride(from: 1000, through: 20000, by: 1000))
    let out = runTicks(pulses: starts, ticks: ticks, heardAt: { tickMs in
        tickMs >= 13000 ? at(12500) : Date.distantPast
    }).states
    let at11 = out.first { $0.tickMs == 11000 }!
    let at12 = out.first { $0.tickMs == 12000 }!
    let at13 = out.first { $0.tickMs == 13000 }!
    let fires = out.filter { $0.fired }.count
    check(
        at11.missedCount == 5 && at12.missedCount == 5 && !at12.fired && fires == 0,
        "five missed pulses accumulate before the heard pulse arrives",
        "missed@11=\(at11.missedCount) missed@12=\(at12.missedCount) fires=\(fires)"
    )
    let later = out.filter { $0.tickMs >= 13000 }
    check(
        !at13.fired && at13.missedCount == 0 && at13.pendingRunStart == at(12000)
            && later.allSatisfy { !$0.fired && $0.missedCount == 0 },
        "a heard pulse clears the accumulation on the observe that sees it",
        "fire@13=\(at13.fired) missed@13=\(at13.missedCount) pending@13=\(fmtSec(at13.pendingRunStart))"
    )
}

// A readback timestamp earlier than the oldest missed start clears nothing; a
// readback at the oldest start clears the accumulation.
do {
    let starts = [0, 2000, 4000, 6000, 8000]
    let ticks = Array(stride(from: 1000, through: 13000, by: 1000))
    let out = runTicks(pulses: starts, ticks: ticks, heardAt: { tickMs in
        if tickMs == 11000 { return at(-10) }
        if tickMs >= 12000 { return at(0) }
        return Date.distantPast
    }).states
    let at10 = out.first { $0.tickMs == 10000 }!
    let at11 = out.first { $0.tickMs == 11000 }!
    let at12 = out.first { $0.tickMs == 12000 }!
    check(
        at10.missedCount == 5 && !at11.fired && at11.missedCount == 5
            && at11.missedPulseStarts == [at(0), at(2000), at(4000), at(6000), at(8000)],
        "a readback earlier than the oldest missed start clears nothing",
        "missed@10=\(at10.missedCount) missed@11=\(at11.missedCount)"
    )
    check(
        !at12.fired && at12.missedCount == 0 && out.filter { $0.fired }.isEmpty,
        "a readback exactly at the oldest missed start clears the accumulation",
        "missed@12=\(at12.missedCount) fires=\(out.filter { $0.fired }.count)"
    )
}

// A single 400 ms run is finalized once and never recaptured over ten ticks.
do {
    let ticks = Array(stride(from: 0, through: 11000, by: 1000))
    let out = runTicks(pulses: [0], ticks: ticks, heardAt: { _ in Date.distantPast }).states
    let perTick = out.map { $0.missedCount }
    let at2 = out.first { $0.tickMs == 2000 }!
    check(
        out.filter { $0.fired }.isEmpty
            && perTick == [0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1]
            && at2.pendingRunStart == nil
            && at2.lastFinalizedRunStart == at(0)
            && out.last!.missedPulseStarts == [at(0)],
        "a single loud run is finalized once and never recaptured over ten ticks",
        "missedPerTick=\(perTick) final=\(fmtSec(at2.lastFinalizedRunStart))"
    )
}

// No minimum run length: a single 20 ms loud chunk still counts as one missed
// pulse once the run is finalized.
do {
    let out = runTicks(
        pulses: [0],
        loudMs: 20,
        ticks: [0, 1000, 2000, 3000],
        heardAt: { _ in Date.distantPast }
    ).states
    let perTick = out.map { $0.missedCount }
    check(
        out.filter { $0.fired }.isEmpty && perTick == [0, 1, 1, 1]
            && out.last!.missedPulseStarts == [at(0)],
        "a twenty millisecond loud run still counts as one missed pulse",
        "missedPerTick=\(perTick)"
    )
}

// Six missed pulses fire once; the fire clears only the missed starts and the
// finalized-run marker prevents recapturing the run that just fired.
do {
    let starts = [0, 2000, 4000, 6000, 8000, 10000]
    let ticks = Array(stride(from: 1000, through: 21000, by: 1000))
    let out = runTicks(pulses: starts, ticks: ticks, heardAt: { _ in Date.distantPast }).states
    let fires = out.filter { $0.fired }.map { $0.tickMs }
    let at12 = out.first { $0.tickMs == 12000 }!
    let after = out.filter { $0.tickMs > 12000 }
    check(
        fires == [12000]
            && at12.missedCount == 0
            && at12.missedPulseStarts.isEmpty
            && at12.pendingRunStart == nil
            && at12.lastFinalizedRunStart == at(10000)
            && after.allSatisfy { !$0.fired && $0.missedCount == 0 },
        "a fire clears only the missed starts and keeps the finalized run marker",
        "fires=\(fires) missed@12=\(at12.missedCount) final=\(fmtSec(at12.lastFinalizedRunStart)) laterFires=\(after.filter { $0.fired }.count)"
    )
}

// Reset clears every stored field; one missed pulse afterwards does not fire.
do {
    let starts = [0, 2000, 4000, 6000, 8000, 10000]
    let ticks = Array(stride(from: 1000, through: 10000, by: 1000))
    let before = runTicks(pulses: starts, ticks: ticks, heardAt: { _ in Date.distantPast })
    let last = before.states.last!
    var tracker = before.tracker
    let pendingBefore = last.pendingRunStart
    let finalBefore = last.lastFinalizedRunStart
    let missedBefore = last.missedCount
    tracker.reset()
    check(
        missedBefore == 5 && pendingBefore == at(10000) && finalBefore == at(8000)
            && tracker == NoHearPulseTracker()
            && tracker.missedCount == 0
            && tracker.missedPulseStarts.isEmpty
            && tracker.pendingRunStart == nil
            && tracker.lastFinalizedRunStart == nil,
        "reset restores the pulse tracker to its initial state",
        "beforeMissed=\(missedBefore) beforePending=\(fmtSec(pendingBefore)) beforeFinal=\(fmtSec(finalBefore))"
    )
    let after = runTicks(
        pulses: [20000],
        ticks: [21000, 22000, 23000, 24000],
        heardAt: { _ in Date.distantPast },
        startingTracker: tracker
    )
    let fires = after.states.filter { $0.fired }.count
    let endMissed = after.states.last!.missedCount
    let endFinal = after.states.last!.lastFinalizedRunStart
    check(
        fires == 0 && endMissed == 1 && endFinal == at(20000),
        "one missed pulse after reset does not fire",
        "fires=\(fires) missed=\(endMissed) final=\(fmtSec(endFinal))"
    )
}

// A distant-past loud run marker (either one) drops a pending run without
// recording a miss.
do {
    let first = runTicks(pulses: [0], ticks: [0, 1000], heardAt: { _ in Date.distantPast })
    var tracker = first.tracker
    let pendingBefore = first.states.last!.pendingRunStart
    let droppedByStart = tracker.observe(
        now: at(2000),
        loudRunStartAt: Date.distantPast,
        lastLoudOutAt: at(380),
        lastRealHeardAt: Date.distantPast
    )
    let pendingAfterStart = tracker.pendingRunStart
    let missedAfterStart = tracker.missedCount
    let finalAfterStart = tracker.lastFinalizedRunStart

    var second = NoHearPulseTracker()
    _ = second.observe(
        now: at(0),
        loudRunStartAt: at(0),
        lastLoudOutAt: at(0),
        lastRealHeardAt: Date.distantPast
    )
    let pendingSecond = second.pendingRunStart
    let droppedByOut = second.observe(
        now: at(1000),
        loudRunStartAt: at(0),
        lastLoudOutAt: Date.distantPast,
        lastRealHeardAt: Date.distantPast
    )
    let pendingAfterOut = second.pendingRunStart
    let missedAfterOut = second.missedCount

    check(
        pendingBefore == at(0)
            && droppedByStart == false
            && pendingAfterStart == nil
            && missedAfterStart == 0
            && finalAfterStart == nil
            && pendingSecond == at(0)
            && droppedByOut == false
            && pendingAfterOut == nil
            && missedAfterOut == 0,
        "distant past loud run markers drop a pending pulse without a miss",
        "pending=\(fmtSec(pendingBefore)) droppedStart=\(droppedByStart) pendingAfter=\(fmtSec(pendingAfterStart))"
    )
}

if harnessFailures == 0 {
    print("PULSE HARNESS PASS")
    exit(0)
}
print("PULSE HARNESS FAIL (\(harnessFailures) failures)")
exit(1)
SWIFT

if swiftc -swift-version 5 \
     "$POLICY_SRC" \
     "$AUDIO_SRC" \
     "$WORK/main.swift" \
     -o "$WORK/pulse_harness" \
     2> "$WORK/harness-build.err"; then
  ok "pulse harness compiled"
  HARNESS_BUILT=1
else
  bad "pulse harness compiled"
  sed -n '1,60p' "$WORK/harness-build.err" >&2
  HARNESS_BUILT=0
fi

if [ "$HARNESS_BUILT" -eq 1 ]; then
  harness_rc=0
  if run_with_limit "$WORK/harness.log" 60 "$WORK/pulse_harness"; then
    harness_rc=0
  else
    harness_rc=$?
  fi
  while IFS= read -r line; do
    case "$line" in
      PASS\ *) ok "pulse: ${line#PASS }" ;;
      FAIL\ *) bad "pulse: ${line#FAIL }" ;;
    esac
  done < "$WORK/harness.log"
  if [ "$harness_rc" -eq 124 ]; then
    bad "pulse harness timed out"
  elif [ "$harness_rc" -eq 0 ] && grep -Fqx 'PULSE HARNESS PASS' "$WORK/harness.log"; then
    ok "pulse harness passed"
  else
    bad "pulse harness failed (exit $harness_rc)"
  fi
else
  bad "pulse harness did not run"
fi

# ---------------------------------------------------------------------------
# Step 2: source anchors in bridge/BridgePolicy.swift and bridge/main.swift.
# ---------------------------------------------------------------------------
step "2/3 source anchors in bridge/BridgePolicy.swift and bridge/main.swift"

# The pulse tracker model constants.
expect_decl_line "let noHearPulseWindowSeconds: TimeInterval = 30.0" "$POLICY_SRC" \
  "noHearPulseWindowSeconds is declared as 30.0 seconds"
expect_decl_line "let noHearPulseThreshold: Int = 6" "$POLICY_SRC" \
  "noHearPulseThreshold is declared as 6 pulses"

# The continuous no-hear constants and predicate stay untouched.
expect_decl_line "let noHearLoudWindowSeconds: TimeInterval = 0.7" "$POLICY_SRC" \
  "the continuous no-hear loud window is still 0.7 seconds"
expect_decl_line "let noHearGraceSeconds: TimeInterval = 1.5" "$POLICY_SRC" \
  "the no-hear grace is still 1.5 seconds"
expect_decl_line "let noHearRecentReadbackSeconds: TimeInterval = 0.5" "$POLICY_SRC" \
  "the recent readback window is still 0.5 seconds"

slice_def "func noHearShouldFire(" "$POLICY_SRC" > "$WORK/should_fire.swift"
should_fire_norm=$(normalize_text < "$WORK/should_fire.swift")
expected_should_fire="func noHearShouldFire( now: Date, lastHeardAt: Date, lastLoudOutAt: Date, loudRunStartAt: Date ) -> Bool { let loudAgo = now.timeIntervalSince(lastLoudOutAt) let silentAnchor = max(lastHeardAt, loudRunStartAt) let silentAgo = now.timeIntervalSince(silentAnchor) return loudAgo < noHearLoudWindowSeconds && silentAgo > noHearGraceSeconds }"
if [ -n "$should_fire_norm" ] && [ "$should_fire_norm" = "$expected_should_fire" ]; then
  ok "the noHearShouldFire signature and body are unchanged"
else
  bad "the noHearShouldFire signature and body are unchanged (got \`$should_fire_norm\`)"
fi

# The readback tap buffer, loud thresholds and stale window are unchanged.
expect_count "installTap(onBus: 0, bufferSize: 4096," 1 "$MAIN_SRC" \
  "the readback tap still installs with a 4096-frame buffer"
expect_decl_line "let probeThreshold: Float = 0.01" "$MAIN_SRC" \
  "the probe threshold is still 0.01"
expect_decl_line "let outgoingThreshold: Int16 = 328" "$MAIN_SRC" \
  "the outgoing loud threshold is still 328"
expect_decl_line "monitorTapStale = tapAgo > 2.0" "$MAIN_SRC" \
  "the monitor tap stale window is still 2.0 seconds"

# The tracker global and the probeLock rule.
strip_code "$MAIN_SRC" > "$WORK/main.code.swift"
if [ "$(count_lit "var noHearPulseTracker = NoHearPulseTracker()" "$MAIN_SRC")" = "1" ] \
   && grep -Eq '^var noHearPulseTracker = NoHearPulseTracker\(\)[[:space:]]*$' "$WORK/main.code.swift"; then
  ok "main.swift declares the pulse tracker global once"
else
  bad "main.swift declares the pulse tracker global once"
fi

access_res=$(lock_scan "noHearPulseTracker." "$MAIN_SRC")
access_in="${access_res%% *}"
access_out="${access_res##* }"
if [ "$access_in" -ge 1 ] && [ "$access_out" = "0" ]; then
  ok "every pulse tracker access in main.swift holds probeLock"
else
  bad "every pulse tracker access in main.swift holds probeLock (inside=$access_in outside=$access_out)"
fi

expect_count "noHearPulseTracker.observe(" 1 "$MAIN_SRC" \
  "main.swift observes the pulse tracker at exactly one site"

# Resets inside the existing probeLock blocks.
reset_in_probe_block "func finishRestartSuccess(rebindMonitor: Bool) {" \
  "finishRestartSuccess resets the pulse tracker inside its probeLock block"
reset_in_probe_block "func rebindMonitor() {" \
  "rebindMonitor resets the pulse tracker inside its probeLock block"
reset_in_probe_block "func performMonitorSleep() {" \
  "performMonitorSleep resets the pulse tracker inside its probeLock block"

# checkReadback resets: the recent-readback early return, the sleeping early
# return, and every non-allowed arming outcome inside its own case body.
slice_def "func checkReadback() {" "$MAIN_SRC" > "$WORK/check_readback.swift"

slice_block_at "if noHearShouldResetRestarts(" "$WORK/check_readback.swift" > "$WORK/recent_block.swift"
check_early_return_reset "$WORK/recent_block.swift" \
  "checkReadback resets the pulse tracker on the recent readback early return"

slice_block_at "if sleeperEnabled, sleepMode != .awake {" "$WORK/check_readback.swift" > "$WORK/sleeping_block.swift"
check_early_return_reset "$WORK/sleeping_block.swift" \
  "checkReadback resets the pulse tracker on the sleeping early return"

slice_block_at "switch canArmNoHear(" "$WORK/check_readback.swift" > "$WORK/arm_switch.swift"
case_body_of "case .permissionDenied:" "$WORK/arm_switch.swift" > "$WORK/case_denied.swift"
case_body_of "case .permissionUndetermined:" "$WORK/arm_switch.swift" > "$WORK/case_undetermined.swift"
case_body_of "case .monitorNotBound" "$WORK/arm_switch.swift" > "$WORK/case_notbound.swift"
case_body_of "case .allowed:" "$WORK/arm_switch.swift" > "$WORK/case_allowed.swift"

check_case_reset "$WORK/case_denied.swift" 1 \
  "permissionDenied resets the pulse tracker before returning"
check_case_reset "$WORK/case_undetermined.swift" 2 \
  "permissionUndetermined resets the pulse tracker before both returns"
check_case_reset "$WORK/case_notbound.swift" 1 \
  "monitorNotBound and waitingForTap reset the pulse tracker before returning"

allowed_resets=$(count_lit "noHearPulseTracker.reset()" "$WORK/case_allowed.swift")
allowed_refs=$(count_lit "noHearPulseTracker." "$WORK/case_allowed.swift")
if [ -s "$WORK/case_allowed.swift" ] && [ "$allowed_resets" = "0" ] && [ "$allowed_refs" = "0" ]; then
  ok "the allowed arming outcome does not reset the pulse tracker"
else
  bad "the allowed arming outcome does not reset the pulse tracker (resets=$allowed_resets tracker references=$allowed_refs)"
fi

r_recent=$(count_lit "noHearPulseTracker.reset()" "$WORK/recent_block.swift")
r_sleep=$(count_lit "noHearPulseTracker.reset()" "$WORK/sleeping_block.swift")
r_denied=$(count_lit "noHearPulseTracker.reset()" "$WORK/case_denied.swift")
r_undet=$(count_lit "noHearPulseTracker.reset()" "$WORK/case_undetermined.swift")
r_notbound=$(count_lit "noHearPulseTracker.reset()" "$WORK/case_notbound.swift")
sum_rb=$((r_recent + r_sleep + r_denied + r_undet + r_notbound))
total_rb=$(count_lit "noHearPulseTracker.reset()" "$WORK/check_readback.swift")
if [ "$total_rb" -ge 5 ] && [ "$total_rb" = "$sum_rb" ]; then
  ok "checkReadback resets the pulse tracker only at the named reset sites"
else
  bad "checkReadback resets the pulse tracker only at the named reset sites (total=$total_rb named sites=$sum_rb)"
fi

expect_count "noHearPulseTracker.observe(" 1 "$WORK/check_readback.swift" \
  "checkReadback observes the pulse tracker exactly once"

# The verdict slice: from the continuous predicate call through the closing
# brace of checkReadback.
slice_to_top_close "let outputSilent = noHearShouldFire(" "$MAIN_SRC" > "$WORK/verdict.swift"

expect_count "noHearPulseTracker.observe(" 1 "$WORK/verdict.swift" \
  "the verdict observes the pulse tracker once"
observe_locks=$(lock_scan "noHearPulseTracker.observe(" "$WORK/verdict.swift")
observe_in="${observe_locks%% *}"
observe_out="${observe_locks##* }"
if [ "$observe_in" = "1" ] && [ "$observe_out" = "0" ]; then
  ok "the verdict observes the pulse tracker inside probeLock"
else
  bad "the verdict observes the pulse tracker inside probeLock (inside=$observe_in outside=$observe_out)"
fi

if region=$(probe_region_containing "noHearPulseTracker.observe(" "$WORK/verdict.swift"); then
  printf '%s\n' "$region" > "$WORK/observe_region.swift"
  observe_args_ok=1
  for lit in "lastRealHeardAt: lastRealHeardAt" "lastLoudOutAt: lastLoudOutAt" "loudRunStartAt: loudRunStartAt"; do
    if [ "$(count_lit "$lit" "$WORK/observe_region.swift")" != "1" ]; then
      observe_args_ok=0
    fi
  done
  if [ "$(count_lit "noHearEffectiveHeardAt" "$WORK/observe_region.swift")" != "0" ]; then
    observe_args_ok=0
  fi
  if [ "$(count_lit "lastRestartGraceAt" "$WORK/observe_region.swift")" != "0" ]; then
    observe_args_ok=0
  fi
  if [ "$observe_args_ok" = "1" ]; then
    ok "the verdict observes with the real readback globals inside probeLock"
  else
    bad "the verdict observes with the real readback globals inside probeLock"
  fi
else
  bad "the verdict observes with the real readback globals inside probeLock (probeLock region around observe not found)"
fi

expect_count "outputSilent || monitorTapStale || trackerFired" 1 "$WORK/verdict.swift" \
  "the verdict fires on outputSilent, monitorTapStale or trackerFired once"
expect_count "monitorTapStale && !outputSilent" 1 "$WORK/verdict.swift" \
  "the verdict picks the monitor tap stale log line when only the tap is stale"
expect_count "noHearRestarts += 1" 1 "$WORK/verdict.swift" \
  "the verdict increments noHearRestarts once"
expect_count "noHearRestarts >= 2" 1 "$WORK/verdict.swift" \
  "the verdict rebuilds the monitor after two restarts"
expect_count "rebindMonitor()" 1 "$WORK/verdict.swift" \
  "the verdict calls rebindMonitor once"
expect_count "requestRestart()" 1 "$WORK/verdict.swift" \
  "the verdict calls requestRestart once"

# The continuous predicate call and the effective-heard helper.
expect_count "noHearShouldFire(" 1 "$WORK/verdict.swift" \
  "the verdict calls noHearShouldFire once"
if call=$(extract_call "let outputSilent = noHearShouldFire(" "$WORK/verdict.swift"); then
  printf '%s\n' "$call" > "$WORK/should_fire_call.swift"
else
  : > "$WORK/should_fire_call.swift"
fi
call_norm=$(normalize_call < "$WORK/should_fire_call.swift")
expected_call="let outputSilent = noHearShouldFire(now: now, lastHeardAt: noHearEffectiveHeardAt(lastRealHeardAt: realHeardAt, lastRestartGraceAt: restartGraceAt), lastLoudOutAt: loudOutAt, loudRunStartAt: loudRunStart)"
if [ -n "$call_norm" ] && [ "$call_norm" = "$expected_call" ]; then
  ok "the verdict keeps the continuous noHearShouldFire call unchanged"
else
  bad "the verdict keeps the continuous noHearShouldFire call unchanged (got \`$call_norm\`)"
fi
eff_in_slice=$(count_lit "noHearEffectiveHeardAt(" "$WORK/verdict.swift")
eff_in_call=$(count_lit "noHearEffectiveHeardAt(" "$WORK/should_fire_call.swift")
if [ "$eff_in_slice" = "1" ] && [ "$eff_in_call" = "1" ]; then
  ok "the verdict evaluates noHearEffectiveHeardAt once inside noHearShouldFire"
else
  bad "the verdict evaluates noHearEffectiveHeardAt once inside noHearShouldFire (in slice=$eff_in_slice in call=$eff_in_call)"
fi

# The verdict writes only the two existing watchdog log lines.
expect_count "writeLog(" 2 "$WORK/verdict.swift" \
  "the verdict keeps exactly two writeLog calls"
stale_line='            writeLog("[Bridge] watchdog: monitor tap stale -> restart (no-hear #\(noHearRestarts))")'
silent_line='            writeLog("[Bridge] watchdog: output silent at device -> restart (no-hear #\(noHearRestarts))")'
expect_exact_line "$stale_line" 1 "$WORK/verdict.swift" \
  "the monitor tap stale verdict log line is byte-identical"
expect_exact_line "$silent_line" 1 "$WORK/verdict.swift" \
  "the output silent verdict log line is byte-identical"

# No new string contains the four global helper markers.
cat "$MAIN_SRC" "$POLICY_SRC" "$SELFTEST_SRC" > "$WORK/bridge-sources.swift"
expect_count 'pcm2blackhole ready:' 1 "$WORK/bridge-sources.swift" \
  "the pcm2blackhole ready marker is not duplicated"
expect_count '[Bridge] connected to' 1 "$WORK/bridge-sources.swift" \
  "the bridge connected marker is not duplicated"
expect_count '[Bridge] monitor listening on' 1 "$WORK/bridge-sources.swift" \
  "the monitor listening marker is not duplicated"
expect_count 'engine restart succeeded' 1 "$WORK/bridge-sources.swift" \
  "the engine restart succeeded marker is not duplicated"

# ---------------------------------------------------------------------------
# Step 3: result.
# ---------------------------------------------------------------------------
step "3/3 result"
info "real-device readback behaviour and the long soak are not covered here;"
info "they need a deployed machine."
if [ "$FAIL" -eq 0 ]; then
  echo "WATCHDOG PULSE TESTS: ALL PASS"
else
  echo "WATCHDOG PULSE TESTS: FAILURES PRESENT" >&2
  exit 1
fi
