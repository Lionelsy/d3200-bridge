#!/bin/bash
# Offline regression tests for the missed-pulse readback tracker after real
# audibility has been observed.
#
# The tracker must keep working after normal healthy operation: once a real
# readback arrives, later short utterances that are not read back must still
# accumulate and trigger recovery inside the bounded window. A run that was
# heard back must not leave the tracker pinned to that run so that every later
# tick returns early and no unheard utterance is ever counted again.
#
# The harness compiles the real tracker (BridgePolicy.swift with
# AudioProcessor.swift) and drives it with the same rules as the production
# readback watchdog: 20 ms PCM cadence, loud runs split by the 0.7 s loud
# window, 1 Hz or 2 Hz watchdog ticks at several phases, a readback within
# 0.5 s resets the tracker and skips the verdicts, and a readback that arrives
# later than that feeds the tracker as the last real heard time.
#
# Negative controls pin the existing behaviour: healthy readback for a whole
# minute never fires, and readback that was never heard keeps the established
# one-minute matrix values for 400 ms loud / 1600 ms quiet.
#
# Everything here is read-only for the repository and the system; the harness
# runs in a temporary directory, no audio device is opened, and no privilege
# is requested.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/watchdog-pulse-after-readback.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

POLICY_SRC="$ROOT/bridge/BridgePolicy.swift"
AUDIO_SRC="$ROOT/bridge/AudioProcessor.swift"

command -v swiftc >/dev/null 2>&1 || { echo "swiftc not found" >&2; exit 2; }
for src_file in "$POLICY_SRC" "$AUDIO_SRC"; do
  [ -f "$src_file" ] || { echo "missing $src_file" >&2; exit 2; }
done

cat > "$WORK/main.swift" <<'SWIFT'
import Foundation

var harnessFailures = 0

func check(_ condition: Bool, _ label: String, _ detail: String = "") {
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
    return String(format: "%.1f s", Double(ms) / 1000.0)
}

struct SimResult {
    var fireTimesMs: [Int]
    var firstFireMs: Int?
    var pendingAtEndMs: Int?
}

// Drives the tracker with the production watchdog rules. Speech starts at
// speechOffsetMs; loud runs of loudMs every loudMs + quietMs; readback of
// every loud chunk scheduled before healthyMs arrives delayMs later, and no
// chunk scheduled at or after healthyMs is ever heard back.
func simulate(
    loudMs: Int,
    quietMs: Int,
    healthyMs: Int,
    deadMs: Int,
    readbackDelayMs: Int?,
    rate: Double,
    phaseMs: Int,
    speechOffsetMs: Int = 0
) -> SimResult {
    let totalMs = speechOffsetMs + healthyMs + deadMs
    let cadenceMs = 20
    let steps = totalMs / cadenceMs
    let periodMs = max(1, loudMs + quietMs)
    let periodSteps = periodMs / cadenceMs
    let loudSteps = loudMs / cadenceMs
    let tickPeriodMs = Int((1000.0 / rate).rounded())
    var ticks: [Int] = []
    var k = 0
    while phaseMs + k * tickPeriodMs < totalMs {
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
    var fireTimesMs: [Int] = []
    for i in 0..<steps {
        let nowMs = i * cadenceMs
        let now = at(nowMs)
        let speechMs = nowMs - speechOffsetMs
        if speechMs >= 0 && loudSteps > 0
            && ((speechMs / cadenceMs) % periodSteps) < loudSteps {
            if lastLoudOutAt == Date.distantPast
                || now.timeIntervalSince(lastLoudOutAt) > noHearLoudWindowSeconds {
                loudRunStartAt = now
            }
            lastLoudOutAt = now
            if let delay = readbackDelayMs, speechMs < healthyMs {
                pendingHeardMs.append(nowMs + delay)
            }
        }
        while tickIndex < ticks.count && ticks[tickIndex] <= nowMs {
            let tickMs = ticks[tickIndex]
            tickIndex += 1
            while heardIndex < pendingHeardMs.count
                && pendingHeardMs[heardIndex] <= tickMs {
                let heardAt = at(pendingHeardMs[heardIndex])
                if lastRealHeardAt == Date.distantPast || heardAt > lastRealHeardAt {
                    lastRealHeardAt = heardAt
                }
                heardIndex += 1
            }
            let tickNow = at(tickMs)
            // Mirrors the allowed watchdog branch: a real readback inside the
            // recent-readback window resets the tracker and skips the verdicts.
            if tickNow.timeIntervalSince(lastRealHeardAt) < 0.5 {
                tracker.reset()
                continue
            }
            if tracker.observe(
                now: tickNow,
                loudRunStartAt: loudRunStartAt,
                lastLoudOutAt: lastLoudOutAt,
                lastRealHeardAt: lastRealHeardAt
            ) {
                fireTimesMs.append(tickMs)
            }
        }
    }
    let pendingMs = tracker.pendingRunStart.map {
        Int(($0.timeIntervalSince(base) * 1000.0).rounded())
    }
    return SimResult(
        fireTimesMs: fireTimesMs,
        firstFireMs: fireTimesMs.first,
        pendingAtEndMs: pendingMs
    )
}

// A run that was heard back must not pin the tracker. Once a real readback
// clears the accumulation, later unheard short utterances must still be
// counted and reach the threshold.
do {
    var tracker = NoHearPulseTracker()
    // The first 400 ms utterance starts at 2.0 s, is captured as pending at
    // the 3.0 s tick, and its readback is heard at 2.4 s.
    let heardFired = tracker.observe(
        now: at(3000),
        loudRunStartAt: at(2000),
        lastLoudOutAt: at(2400),
        lastRealHeardAt: at(2400)
    )
    let missedAfterHeard = tracker.missedCount
    let pendingAfterHeard = tracker.pendingRunStart.map {
        fmtMs(Int(($0.timeIntervalSince(base) * 1000.0).rounded()))
    } ?? "nil"
    // Eight later 400 ms utterances every 2 s, none of them read back: the
    // last real heard time stays at 2.4 s.
    var fires = 0
    for run in 0..<8 {
        let start = 4000 + run * 2000
        _ = tracker.observe(
            now: at(start + 1000),
            loudRunStartAt: at(start),
            lastLoudOutAt: at(start + 400),
            lastRealHeardAt: at(2400)
        )
        if tracker.observe(
            now: at(start + 2000),
            loudRunStartAt: at(start),
            lastLoudOutAt: at(start + 400),
            lastRealHeardAt: at(2400)
        ) {
            fires += 1
        }
    }
    check(
        !heardFired && missedAfterHeard == 0,
        "a heard pulse does not fire the tracker",
        "fired=\(heardFired) missed=\(missedAfterHeard) pending=\(pendingAfterHeard)"
    )
    let endPending = tracker.pendingRunStart.map {
        fmtMs(Int(($0.timeIntervalSince(base) * 1000.0).rounded()))
    } ?? "nil"
    check(
        fires == 1,
        "unheard pulses after a heard pulse still reach the threshold and fire once",
        "fires=\(fires) missed=\(tracker.missedCount) pendingAtEnd=\(endPending)"
    )
}

// Healthy readback for the first 12 s, then only zeros from the tap while
// 400 ms utterances keep coming every 2 s for a minute. Recovery must still
// fire inside the bounded window, whatever the tick phase, rate, or where the
// speaker's utterances fall relative to the watchdog timer.
let healthyMs = 12000
let deadMs = 60000
let stopScenarios: [(label: String, rate: Double, phaseMs: Int, offsetMs: Int)] = [
    ("1 Hz phase 0 aligned", 1.0, 0, 0),
    ("1 Hz phase 0 with 300 ms speech offset", 1.0, 0, 300),
    ("1 Hz phase 0.5", 1.0, 500, 0),
    ("2 Hz phase 0", 2.0, 0, 0),
]
for scenario in stopScenarios {
    let r = simulate(
        loudMs: 400,
        quietMs: 1600,
        healthyMs: healthyMs,
        deadMs: deadMs,
        readbackDelayMs: 320,
        rate: scenario.rate,
        phaseMs: scenario.phaseMs,
        speechOffsetMs: scenario.offsetMs
    )
    let stopAt = scenario.offsetMs + healthyMs
    let deadFires = r.fireTimesMs.filter { $0 >= stopAt }
    let firstAfterStop = deadFires.first
    let withinWindow = firstAfterStop.map { $0 - stopAt <= 13000 } ?? false
    let firstText = firstAfterStop.map {
        String(format: "%.1f s after stop", Double($0 - stopAt) / 1000.0)
    } ?? "none"
    check(
        !deadFires.isEmpty && withinWindow,
        "short utterances fire within 13 s after healthy readback stops (\(scenario.label))",
        "deadFires=\(deadFires.count) first=\(firstText) pendingAtEnd=\(fmtMs(r.pendingAtEndMs))"
    )
}

// Negative control: healthy readback for a whole minute never fires.
for row in [(rate: 1.0, phaseMs: 0), (rate: 1.0, phaseMs: 500), (rate: 2.0, phaseMs: 0), (rate: 0.5, phaseMs: 500)] {
    let r = simulate(
        loudMs: 400,
        quietMs: 1600,
        healthyMs: 60000,
        deadMs: 0,
        readbackDelayMs: 320,
        rate: row.rate,
        phaseMs: row.phaseMs
    )
    check(
        r.fireTimesMs.isEmpty,
        "healthy readback for one minute never fires the tracker (rate \(row.rate), phase \(row.phaseMs))",
        "fires=\(r.fireTimesMs.count)"
    )
}

// Negative control: when no readback is ever heard, the established matrix
// rows for 400 ms loud / 1600 ms quiet stay unchanged.
let matrixRows: [(phase: Double, phaseMs: Int, fires: Int, firstMs: Int)] = [
    (0.0, 0, 4, 12000),
    (0.5, 500, 5, 11500),
]
for row in matrixRows {
    let r = simulate(
        loudMs: 400,
        quietMs: 1600,
        healthyMs: 0,
        deadMs: 60000,
        readbackDelayMs: nil,
        rate: 1.0,
        phaseMs: row.phaseMs
    )
    check(
        r.fireTimesMs.count == row.fires && r.firstFireMs == row.firstMs,
        String(format: "no readback from the start keeps %d fires with first at %.1f s (1 Hz phase %.1f)",
               row.fires, Double(row.firstMs) / 1000.0, row.phase),
        "fires=\(r.fireTimesMs.count) first=\(fmtMs(r.firstFireMs))"
    )
}

if harnessFailures == 0 {
    print("RECOVERY HARNESS PASS")
    exit(0)
}
print("RECOVERY HARNESS FAIL (\(harnessFailures) failures)")
exit(1)
SWIFT

if swiftc -swift-version 5 \
     "$POLICY_SRC" \
     "$AUDIO_SRC" \
     "$WORK/main.swift" \
     -o "$WORK/pulse_recovery_harness" \
     2> "$WORK/harness-build.err"; then
  ok "pulse recovery harness compiled"
else
  bad "pulse recovery harness compiled"
  sed -n '1,60p' "$WORK/harness-build.err" >&2
  echo "WATCHDOG PULSE RECOVERY TESTS: FAILURES PRESENT" >&2
  exit 1
fi

harness_rc=0
"$WORK/pulse_recovery_harness" > "$WORK/harness.log" 2>&1 || harness_rc=$?
while IFS= read -r line; do
  case "$line" in
    PASS\ *) ok "${line#PASS }" ;;
    FAIL\ *) bad "${line#FAIL }" ;;
  esac
done < "$WORK/harness.log"
if [ "$harness_rc" -ne 0 ] || ! grep -Fqx 'RECOVERY HARNESS PASS' "$WORK/harness.log"; then
  bad "pulse recovery harness passed (exit $harness_rc)"
else
  ok "pulse recovery harness passed"
fi

if [ "$FAIL" -eq 0 ]; then
  echo "WATCHDOG PULSE RECOVERY TESTS: ALL PASS"
else
  echo "WATCHDOG PULSE RECOVERY TESTS: FAILURES PRESENT" >&2
  exit 1
fi
