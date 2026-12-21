#!/bin/bash
# Offline gate for the bridge sound-field processor and the two bridge scripts.
#
# Nothing here needs a CoreAudio device, a helper binary, ffmpeg or a network
# port: every build, fixture, stub and log lives in a mktemp directory, and the
# repository is only read.
#
# Steps
#   1. syntax + source contracts for bridge/soak-30m.sh and
#      bridge/start-bridge.sh (token checks read comment-stripped copies;
#      necessary, not sufficient for the queue-column behaviour; step 5
#      exercises the real functions)
#   2. hot-path shape of bridge/AudioProcessor.swift (block-scheduled gains,
#      precomputed thresholds) on comment-stripped source
#   3. sample-by-sample comparison of AudioProcessor against the frozen
#      reference in bridge/tests/dsp/, including the 240-case step scan
#   4. offline replay of synthetic soak logs through `soak-30m.sh --verify-log`
#      (run header parsing, run-meta precedence, short / forced verdicts) plus a
#      mutation check that reading the first log line instead of the
#      `duration=` line turns the short replay red
#   5. queue_tick / watch_helpers behaviour, extracted from the real script:
#      empty log, growing log, static log with a dropped-backlog line. The
#      same builder and assertions are first checked against a synthetic
#      contract-shaped pair, so a harness bug is reported as a harness bug.
#   6. start-bridge.sh single-writer behaviour with stubbed nc and helper:
#      refuse before launch, bounded backoff, refuse after backoff, runtime
#      second-helper detection, two default-scan cases that never inject the
#      seam (own helper only, and a second helper visible through ps), and a
#      control copy without a helper
#
# Final line: DSP-EQUIVALENCE: PASS (exit 0) or DSP-EQUIVALENCE: FAILED (<n>)
# (exit 1). A missing prerequisite is a failure, never a skip. Audible
# behaviour, the 30-minute soak and the live profile hot reload still need a
# deployed machine and are not claimed here.

set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SOAK="$ROOT/bridge/soak-30m.sh"
START="$ROOT/bridge/start-bridge.sh"
PROC="$ROOT/bridge/AudioProcessor.swift"
RESAMPLER="$ROOT/bridge/DriftResampler.swift"
DSP_DIR="$ROOT/bridge/tests/dsp"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/dsp-equivalence.XXXXXX")"

FAILS=0
WATCHDOG_PID=""

step() { printf '\n==> %s\n' "$*"; }
ok()   { printf 'OK    %s\n' "$*"; }
bad()  { printf 'BAD   %s\n' "$*"; FAILS=$(( FAILS + 1 )); }

cleanup() {
  [ -n "${WATCHDOG_PID:-}" ] && kill "$WATCHDOG_PID" 2>/dev/null || true
  [ -n "${STOP_FILE:-}" ] && : > "$STOP_FILE" 2>/dev/null || true
  rm -rf "$WORK" 2>/dev/null || true
  return 0
}
trap cleanup EXIT INT TERM

# Hard stop for a hung child. bash 3.2 has no `timeout`, so poll.
(
  ticks=0
  while [ "$ticks" -lt 2400 ]; do
    command sleep 0.1
    ticks=$(( ticks + 1 ))
  done
  echo "TIMEOUT: the runner exceeded 240 s" >&2
  kill -TERM $$ 2>/dev/null
) &
WATCHDOG_PID=$!

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

file_has() { grep -Fq -- "$2" "$1" 2>/dev/null; }

# Print the body of a top-level shell function: from a line that is exactly
# `name() {` to the next line that is exactly `}`. Both anchors must be at
# column 0; an empty result is reported as a failure by the caller.
extract_fn() {
  awk -v name="$2" '
    $0 == name "() {" { inside = 1 }
    inside { print }
    inside && $0 == "}" { exit }
  ' "$1"
}

# Print a Swift method body: from the first line containing the token to the
# next line that is exactly four spaces and a closing brace.
slice_method() {
  local file="$1" token="$2" start
  start="$(grep -n -F -- "$token" "$file" 2>/dev/null | head -n 1 | cut -d: -f1)"
  [ -n "$start" ] || return 0
  awk -v s="$start" 'NR >= s { print; if (NR > s && $0 == "    }") exit }' "$file"
}

run_bounded() {  # <seconds> <output file> <command...>
  local secs="$1" out="$2"
  shift 2
  "$@" > "$out" 2>&1 &
  local pid=$!
  local ticks=0 limit=$(( secs * 10 ))
  while [ "$ticks" -lt "$limit" ]; do
    kill -0 "$pid" 2>/dev/null || break
    command sleep 0.1
    ticks=$(( ticks + 1 ))
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill -TERM "$pid" 2>/dev/null || true
    command sleep 0.3
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null
    return 124
  fi
  wait "$pid" 2>/dev/null
  return $?
}

# ---------------------------------------------------------------------------
# 1. Script syntax and source contracts
# ---------------------------------------------------------------------------

step "1/6 script syntax and source contracts"

if command -v swiftc >/dev/null 2>&1; then
  ok "swiftc available"
else
  bad "swiftc not found; the processor comparison cannot run"
fi

for f in "$SOAK" "$START"; do
  if bash -n "$f" 2> "$WORK/syntax.err"; then
    ok "bash -n $(basename "$f")"
  else
    bad "bash -n $(basename "$f")"
    sed -n '1,20p' "$WORK/syntax.err" >&2
  fi
done

# Comment-stripped copies: every source assertion below reads one of these, so
# a comment can neither satisfy a check nor trip a "must not appear" one. Only
# `bash -n` and the two real files' own execution run on the raw bytes.
SOAK_CODE="$WORK/soak-30m.code.sh"
START_CODE="$WORK/start-bridge.code.sh"
strip_shell_comments() {  # <script> <output>
  awk '{ sub(/(^|[[:space:]])#.*$/, ""); print }' "$1" > "$2"
}
strip_shell_comments "$SOAK" "$SOAK_CODE"
strip_shell_comments "$START" "$START_CODE"
soak_has() { grep -Fq -- "$1" "$SOAK_CODE" 2>/dev/null; }
soak_count() { grep -Fc -- "$1" "$SOAK_CODE" 2>/dev/null || true; }
start_has() { grep -Fq -- "$1" "$START_CODE" 2>/dev/null; }

# Self-test for the stripper: a token that only lives in a comment must not
# survive into the copy, and real code must.
printf '# run-meta: in a comment\nx=1  # scan_helpers\n' > "$WORK/strip-selftest.sh"
strip_shell_comments "$WORK/strip-selftest.sh" "$WORK/strip-selftest.code.sh"
if grep -Fq 'run-meta:' "$WORK/strip-selftest.code.sh" \
   || grep -Fq 'scan_helpers' "$WORK/strip-selftest.code.sh"; then
  bad "comment stripper self-test: a comment token survived into the code copy"
elif grep -Fq 'x=1' "$WORK/strip-selftest.code.sh"; then
  ok "comment stripper self-test: comments dropped, code kept"
else
  bad "comment stripper self-test: the stripper also dropped real code"
fi

# Executable-form scan for privileged or audio-daemon commands, built from
# adjacent strings so this file never contains the literal command lines. It
# runs on the stripped copies, i.e. on code that can actually execute.
t_sudo="su""do"
t_killall="kill""all"
for f in "$SOAK" "$START"; do
  if [ "$f" = "$SOAK" ]; then code="$SOAK_CODE"; else code="$START_CODE"; fi
  if grep -Eq "^[[:space:]]*${t_sudo}([[:space:]]|$)" "$code" 2>/dev/null; then
    bad "$(basename "$f") contains a privileged command"
  else
    ok "$(basename "$f") has no privileged command"
  fi
  if file_has "$code" "$t_killall"; then
    bad "$(basename "$f") contains an audio-daemon restart command"
  else
    ok "$(basename "$f") has no audio-daemon restart command"
  fi
done

# soak-30m.sh: one awk-based queue_tick, no synthetic 0 ms sample, atomic
# profile write, run-meta emission + precedence, frozen verdict inputs.
if [ -n "$(extract_fn "$SOAK_CODE" queue_tick)" ]; then
  ok "soak: queue_tick() defined at column 0"
else
  bad "soak: queue_tick() not found (the watcher must use one awk scan)"
fi
if [ -n "$(extract_fn "$SOAK_CODE" watch_helpers)" ]; then
  ok "soak: watch_helpers() defined at column 0"
else
  bad "soak: watch_helpers() not found"
fi
if [ -n "$(extract_fn "$SOAK_CODE" verdict)" ]; then
  ok "soak: verdict() defined at column 0"
else
  bad "soak: verdict() not found"
fi

qt_count="$(soak_count 'queue_tick')"
if [ "$qt_count" -eq 2 ]; then
  ok "soak: queue_tick appears twice (definition + one call)"
else
  bad "soak: queue_tick appears $qt_count times, expected 2 (definition + one call)"
fi

lm_count="$(soak_count 'latest_queue_ms')"
if [ "$lm_count" -eq 0 ]; then
  ok "soak: latest_queue_ms() removed"
else
  bad "soak: latest_queue_ms still present ($lm_count); the watcher must use queue_tick"
fi

if soak_has 'q="${q:-0}"'; then
  bad "soak: watcher still fabricates a 0 ms queue sample"
else
  ok "soak: no fabricated 0 ms queue sample"
fi

meta_count="$(soak_count 'run-meta:')"
if [ "$meta_count" -ge 2 ]; then
  ok "soak: run-meta written and parsed ($meta_count references)"
else
  bad "soak: run-meta references $meta_count, expected at least 2 (emit + parse)"
fi

mv_line="$(grep -F 'mv -f' "$SOAK_CODE" 2>/dev/null | grep -F 'PROFILE_FILE' | head -n 1)"
if [ -n "$mv_line" ]; then
  ok "soak: profile file replaced atomically with mv -f"
else
  bad "soak: no mv -f onto PROFILE_FILE (profile writes must be atomic)"
fi
if soak_has '> "$PROFILE_FILE"'; then
  bad "soak: still writes the profile file in place"
else
  ok "soak: no in-place profile write"
fi

if grep -Eq 'ELAPSED[[:space:]]*/[[:space:]]*7[[:space:]]*-[[:space:]]*3' "$SOAK_CODE" 2>/dev/null; then
  ok "soak: min_samples = ELAPSED/7 - 3 unchanged"
else
  bad "soak: min_samples formula changed (expected ELAPSED/7 - 3)"
fi
if soak_has 'STARTUP_SETTLE=3'; then
  ok "soak: STARTUP_SETTLE=3 unchanged"
else
  bad "soak: STARTUP_SETTLE=3 missing"
fi
if soak_has '--profile shirt --profile-file'; then
  ok "soak: helper argv keeps --profile shirt --profile-file"
else
  bad "soak: helper argv lost --profile shirt --profile-file"
fi
if soak_has '--monitor-idle-sleep'; then
  bad "soak: must not pass --monitor-idle-sleep (sleep is opt-in for the app only)"
else
  ok "soak: no --monitor-idle-sleep"
fi

# start-bridge.sh: single writer, bounded backoff, runtime scan.
if start_has 'PORT="${1:-17890}"'; then
  ok "start-bridge: PORT default kept verbatim"
else
  bad "start-bridge: PORT=\"\${1:-17890}\" changed"
fi
if start_has 'DEVICE="${2:-soundcore Work}"'; then
  ok "start-bridge: DEVICE default kept verbatim"
else
  bad "start-bridge: DEVICE default changed"
fi
if start_has 'nc -d'; then
  ok "start-bridge: nc -d kept"
else
  bad "start-bridge: nc -d missing (EOF half-close would drop the client)"
fi
for token in '--profile-file' '--tcp'; do
  if start_has "$token"; then
    bad "start-bridge: must stay stdin mode, found $token"
  else
    ok "start-bridge: no $token"
  fi
done
if start_has '--monitor-idle-sleep'; then
  bad "start-bridge: must not pass --monitor-idle-sleep (the helper stays always-on here)"
else
  ok "start-bridge: no --monitor-idle-sleep"
fi
for token in 'BRIDGE_HELPER_SCAN' \
             'refusing to start: another pcm2blackhole is already running' \
             'another pcm2blackhole appeared' \
             'giving up after'; do
  if start_has "$token"; then
    ok "start-bridge: contains \"$token\""
  else
    bad "start-bridge: missing \"$token\""
  fi
done
scan_fn="$(extract_fn "$START_CODE" scan_helpers)"
if [ -z "$scan_fn" ]; then
  bad "start-bridge: scan_helpers() not found"
else
  ok "start-bridge: scan_helpers() defined"
  # The default scan (no seam) must enumerate processes, match the helper by
  # argv[0] basename and skip this script's own pid. The behavioural proof is
  # the "own helper only" case in step 6; these tokens keep the shape pinned.
  for token in 'ps -axo' 'pcm2blackhole' '$$'; do
    if printf '%s' "$scan_fn" | grep -Fq -- "$token"; then
      ok "start-bridge: default scan shape uses $token"
    else
      bad "start-bridge: default scan shape is missing $token"
    fi
  done
  if printf '%s' "$scan_fn" | grep -Fq 'BRIDGE_HELPER_SCAN'; then
    ok "start-bridge: scan_helpers() honours the scan seam"
  else
    bad "start-bridge: scan_helpers() ignores BRIDGE_HELPER_SCAN"
  fi
fi
launch_fn="$(extract_fn "$START_CODE" launch_helper)"
if [ -z "$launch_fn" ]; then
  bad "start-bridge: launch_helper() not found"
elif printf '%s' "$launch_fn" | grep -Fq 'scan_helpers'; then
  ok "start-bridge: launch_helper() scans before every launch"
else
  bad "start-bridge: launch_helper() does not call scan_helpers"
fi

# ---------------------------------------------------------------------------
# 2. Processor hot-path shape
# ---------------------------------------------------------------------------

step "2/6 AudioProcessor hot-path shape"

DSP_CODE="$WORK/AudioProcessor.code.swift"
# Comments are dropped (full-line and trailing) so prose can neither satisfy
# nor break a check.
awk '{ sub(/(^|[[:space:]])\/\/.*$/, ""); print }' "$PROC" > "$DSP_CODE"

# Same self-test for the Swift stripper.
printf '// gateThresholdLinear\nlet x = 1 // agcBlockDesiredDb\n' > "$WORK/strip-selftest.swift"
awk '{ sub(/(^|[[:space:]])\/\/.*$/, ""); print }' "$WORK/strip-selftest.swift" \
  > "$WORK/strip-selftest.code.swift"
if grep -Fq 'gateThresholdLinear' "$WORK/strip-selftest.code.swift" \
   || grep -Fq 'agcBlockDesiredDb' "$WORK/strip-selftest.code.swift"; then
  bad "swift comment stripper self-test: a comment token survived into the code copy"
elif grep -Fq 'let x = 1' "$WORK/strip-selftest.code.swift"; then
  ok "swift comment stripper self-test: comments dropped, code kept"
else
  bad "swift comment stripper self-test: the stripper also dropped real code"
fi

dsp_has() { grep -Fq -- "$1" "$DSP_CODE" 2>/dev/null; }

if grep -Eq 'gainBlockSamples[[:space:]]*=[[:space:]]*4([^0-9]|$)' "$DSP_CODE" 2>/dev/null; then
  ok "gain updates scheduled every 4 samples"
else
  bad "gainBlockSamples = 4 not found"
fi
for token in 'gateThresholdLinear' 'limiterThreshold' \
             'agcBlockDesiredValid' 'agcBlockDesiredDb'; do
  if dsp_has "$token"; then
    ok "hot path keeps $token"
  else
    bad "hot path is missing $token"
  fi
done
for token in 'let threshold = pow(10, settings.limiterDb / 20)' \
             'x *= pow(10, agcGainDb / 20)' \
             'x *= pow(10, gateGainDb / 20)' \
             'fastEnvDb > settings.gateThresholdDb'; do
  if dsp_has "$token"; then
    bad "per-sample hot path still present: $token"
  else
    ok "per-sample hot path removed: $token"
  fi
done

reset_body="$(slice_method "$DSP_CODE" '    func reset() {')"
apply_body="$(slice_method "$DSP_CODE" '    private func apply(')"
if printf '%s' "$reset_body" | grep -Fq 'agcBlockDesiredValid'; then
  ok "reset() clears the extrapolation history"
else
  bad "reset() does not clear agcBlockDesiredValid"
fi
if printf '%s' "$reset_body" | grep -Fq 'agcBlockRemaining' \
   && printf '%s' "$reset_body" | grep -Fq 'gateBlockRemaining'; then
  ok "reset() clears both block counters"
else
  bad "reset() does not clear the AGC/gate block counters"
fi
if printf '%s' "$apply_body" | grep -Fq 'gateThresholdLinear' \
   && printf '%s' "$apply_body" | grep -Fq 'limiterThreshold'; then
  ok "apply() precomputes the linear thresholds"
else
  bad "apply() does not precompute gateThresholdLinear / limiterThreshold"
fi
if printf '%s' "$apply_body" | grep -Fq 'agcBlockDesiredValid = false'; then
  ok "apply() invalidates the extrapolation history"
else
  bad "apply() does not invalidate agcBlockDesiredValid"
fi

# ---------------------------------------------------------------------------
# 3. Sample-by-sample equivalence against the frozen reference
# ---------------------------------------------------------------------------

step "3/6 equivalence against the frozen reference"

for f in "$DSP_DIR/ReferenceAudioProcessor.swift" "$DSP_DIR/main.swift"; do
  if [ -f "$f" ]; then
    ok "present: bridge/tests/dsp/$(basename "$f")"
  else
    bad "missing: bridge/tests/dsp/$(basename "$f")"
  fi
done

# The reference implementation is the frozen baseline the whole comparison is
# measured against, so its bytes are pinned. Editing it changes what "within
# tolerance" means, which would otherwise silently absorb a real drift in the
# production processor; a deliberate baseline change must update this digest in
# the same change and say why in the commit message.
REFERENCE_SHA256="a3340329e713b4775956bae1e45816d9c56aec9ff78b523972874bdac904e5b2"
if [ ! -f "$DSP_DIR/ReferenceAudioProcessor.swift" ]; then
  bad "reference digest: bridge/tests/dsp/ReferenceAudioProcessor.swift is missing"
elif ! command -v shasum >/dev/null 2>&1; then
  bad "reference digest: shasum not found; the frozen baseline cannot be verified"
else
  reference_sum="$(shasum -a 256 "$DSP_DIR/ReferenceAudioProcessor.swift" 2>/dev/null \
    | awk '{ print $1 }')"
  if [ "$reference_sum" = "$REFERENCE_SHA256" ]; then
    ok "reference digest: frozen baseline matches its pinned sha256"
  else
    bad "reference digest: ReferenceAudioProcessor.swift changed (got ${reference_sum:-nothing}, pinned $REFERENCE_SHA256); update the digest only together with a deliberate baseline change"
  fi
fi

if [ -f "$DSP_DIR/ReferenceAudioProcessor.swift" ] && [ -f "$DSP_DIR/main.swift" ] \
   && command -v swiftc >/dev/null 2>&1; then
  if swiftc -O -swift-version 5 -o "$WORK/dsp_equivalence" \
       "$PROC" "$RESAMPLER" \
       "$DSP_DIR/ReferenceAudioProcessor.swift" "$DSP_DIR/main.swift" \
       2> "$WORK/dsp-build.err"; then
    ok "compiled AudioProcessor + DriftResampler + reference + driver"
  else
    bad "equivalence harness failed to compile"
    sed -n '1,40p' "$WORK/dsp-build.err" >&2
  fi
  if [ -x "$WORK/dsp_equivalence" ]; then
    if "$WORK/dsp_equivalence" 2>&1 | tee "$WORK/dsp-compare.log" \
       && grep -q '^DSP-COMPARE: PASS' "$WORK/dsp-compare.log"; then
      ok "sample-by-sample comparison passed"
    else
      bad "sample-by-sample comparison failed"
      grep '^  FAIL' "$WORK/dsp-compare.log" >&2 || true
    fi
    if grep -q '^scan: cases=240 ' "$WORK/dsp-compare.log"; then
      ok "step scan kept all 240 cases"
    else
      bad "step scan is not the full 240 cases"
    fi
  fi
else
  bad "equivalence harness cannot run (missing source or swiftc)"
fi

# ---------------------------------------------------------------------------
# 4. Soak log replay
# ---------------------------------------------------------------------------

step "4/6 soak log replay"

# Build a replay directory whose log matches the real run header shape: eight
# header lines with `duration=` on line 5, then the audio marker and one queue
# line every 5 s. qcounts is <elapsed> <queue-line-count> <latest queue ms>,
# where the count is strictly increasing (a constant second column reads as
# "queue telemetry stalled" and would mask the header checks).
write_fixture() {  # <dir> <duration> <short> <force> <with run-meta> <qcounts last> <drift ms>
  local dir="$1" duration="$2" short="$3" force="$4" meta="$5" last="$6" drift="$7"
  local audio="$dir/run.log" qcounts="$dir/qcounts" t v start end
  mkdir -p "$dir"
  start=$(( duration * 2 / 5 ))
  end=$(( start + 300 ))
  {
    printf '== soak run replay-%ss ==\n' "$duration"
    printf 'started=2026-01-01T00:00:00Z\n'
    printf 'helper=./pcm2blackhole\n'
    printf 'device=soundcore Work\n'
    printf 'duration=%ss short=%s force=%s\n' "$duration" "$short" "$force"
    printf 'drift=start=%ss duration=300s rate=1.0006 window=%s-%ss\n' "$start" "$(( start + 60 ))" "$end"
    printf 'profile-switch=%ss,%ss\n' "$(( duration / 3 ))" "$(( duration / 3 + 60 ))"
    printf 'pid=1\n'
    printf '== soak audio start ==\n'
    printf 'pcm2blackhole ready:\n'
    printf '[Bridge] audio profile=shirt\n'
    printf '[Bridge] monitor listening on soundcore Work 48000Hz/1ch\n'
    printf '[Bridge] audio profile=far (live)\n'
    printf '[Bridge] audio profile=shirt (live)\n'
  } > "$audio"
  t=0
  while [ "$t" -le "$duration" ]; do
    printf '[Bridge] queue=150ms\n' >> "$audio"
    t=$(( t + 5 ))
  done
  if [ "$meta" -eq 1 ]; then
    printf 'run-meta: elapsed=%ss audio_seconds=%ss\n' "$(( last + 5 ))" "$(( last + 5 ))" >> "$audio"
  fi
  : > "$qcounts"
  t=0
  while [ "$t" -le "$last" ]; do
    v=150
    if [ "$t" -ge "$(( start + 60 ))" ] && [ "$t" -le "$end" ]; then
      v="$drift"
    fi
    printf '%s %s %s\n' "$t" "$(( t / 5 + 1 ))" "$v" >> "$qcounts"
    t=$(( t + 5 ))
  done
}

replay_case() {  # <name> <dir> <expected exit> <expected text> [forbidden text]
  local name="$1" dir="$2" want_rc="$3" want="$4" forbid="${5:-}"
  local out="$WORK/replay-$name.out" rc=0
  bash "$SOAK" --verify-log "$dir" > "$out" 2>&1
  rc=$?
  if [ "$rc" -eq "$want_rc" ]; then
    ok "$name: exit $want_rc"
  else
    bad "$name: exit $rc, expected $want_rc"
    sed -n '1,12p' "$out" >&2
  fi
  if grep -Fq -- "$want" "$out"; then
    ok "$name: \"$want\""
  else
    bad "$name: missing \"$want\""
  fi
  if [ -n "$forbid" ] && grep -Fq -- "$forbid" "$out"; then
    bad "$name: unexpected \"$forbid\""
  fi
}

write_fixture "$WORK/fx-ok" 1800 0 0 1 1790 150
write_fixture "$WORK/fx-short" 120 1 0 0 120 150
write_fixture "$WORK/fx-forced" 1800 0 1 1 1790 150
write_fixture "$WORK/fx-driftbad" 1800 0 0 1 1790 300
write_fixture "$WORK/fx-nometa" 1800 0 0 0 1800 150

for fx in fx-ok fx-short fx-forced fx-driftbad fx-nometa; do
  line="$(grep -n '^duration=' "$WORK/$fx/run.log" 2>/dev/null | cut -d: -f1)"
  if [ "$line" = "5" ]; then
    ok "$fx: duration= is header line 5"
  else
    bad "$fx: duration= on line ${line:-?} of the fixture (must be 5)"
  fi
done

# The only difference between fx-ok and fx-nometa is the run-meta line, so the
# accepted verdict must come from run-meta for fx-ok and from qcounts for
# fx-nometa (whose last line reaches 1800).
replay_case "ok" "$WORK/fx-ok" 0 'RESULT: ACCEPTED' 'only 1790s elapsed'
replay_case "short" "$WORK/fx-short" 0 'RESULT: SHORT SOAK PASSED' 'expected 1800s'
replay_case "forced" "$WORK/fx-forced" 0 'RESULT: BENCH ONLY (not acceptance)' 'RESULT: ACCEPTED'
replay_case "driftbad" "$WORK/fx-driftbad" 1 'drift window queue outside 80-200ms'
replay_case "no-meta" "$WORK/fx-nometa" 0 'RESULT: ACCEPTED'

# Mutation check: replacing the duration-line lookup with `head -n 1` must make
# the short replay fail. Without this the fixture could pass on an
# implementation that never reads line 5.
MUTATED="$WORK/soak-mutated.sh"
sed "s|grep -m1 '\^duration='|head -n 1|" "$SOAK" > "$MUTATED"
if cmp -s "$SOAK" "$MUTATED"; then
  bad "mutation self-check: the duration= header lookup is missing"
else
  bash "$MUTATED" --verify-log "$WORK/fx-short" > "$WORK/replay-mutated.out" 2>&1
  rc=$?
  if grep -Fq 'RESULT: SHORT SOAK PASSED' "$WORK/replay-mutated.out"; then
    bad "mutation self-check: first-line lookup still accepts the short run"
  elif [ "$rc" -eq 0 ]; then
    bad "mutation self-check: first-line lookup exited 0 on the short run"
  elif grep -Fq 'only 120s elapsed' "$WORK/replay-mutated.out"; then
    ok "mutation self-check: first-line lookup fails the short run"
  else
    bad "mutation self-check: expected \"only 120s elapsed\" from the mutated copy"
  fi
fi

# ---------------------------------------------------------------------------
# 5. Watcher column behaviour (real functions, stubbed environment)
# ---------------------------------------------------------------------------

step "5/6 watcher column behaviour"

# Build a harness from the real queue_tick()/watch_helpers() bodies. The two
# functions are extracted verbatim and the rest of the soak script's
# environment is replaced by stubs, so the three scenarios below exercise the
# shipped column logic without starting a soak.
build_watcher_harness() {  # <source script> <harness output>
  local qfn wfn
  qfn="$(extract_fn "$1" queue_tick)"
  wfn="$(extract_fn "$1" watch_helpers)"
  [ -n "$qfn" ] && [ -n "$wfn" ] || return 1
  {
    printf '#!/bin/bash\n'
    printf 'set -uo pipefail\n'
    printf 'FAKE_LOG="$1"\n'
    printf 'QCOUNTS="$2"\n'
    printf 'HEARTBEAT="$3"\n'
    printf 'WATCH_STOP="$4"\n'
    printf 'ABORT_FILE="$5"\n'
    printf 'START_EPOCH="$6"\n'
    printf 'MODE="$7"\n'
    printf 'PROFILE_FILE="$8"\n'
    printf 'WRITER_STOP="$9"\n'
    printf 'BASELINE=""\n'
    printf 'MAIN_PID=$$\n'
    printf 'PROFILE_SWITCH_1=999999\n'
    printf 'PROFILE_SWITCH_2=999999\n'
    printf '\n'
    printf '%s\n' "$qfn"
    printf '\n'
    printf '%s\n' "$wfn"
    printf '\n'
    cat <<'HARNESS'
sleep() { command sleep 0.2; }
log_after_marker() { cat "$FAKE_LOG"; }
log_count_after_marker() { log_after_marker | grep -Fc -- "$1" || true; }
latest_queue_ms() {
  log_after_marker | grep -F 'queue=' | grep -Fv -- 'ms ->' | tail -n 1 \
    | awk -F'queue=' '{ split($2, a, "ms"); print a[1] + 0 }' || true
}
pgrep_pids() { :; }
ppid_of() { :; }

: > "$QCOUNTS"
: > "$HEARTBEAT"
rm -f "$WATCH_STOP" "$WRITER_STOP"

writer=""
case "$MODE" in
  A) limit=12 ;;
  B)
    limit=20
    (
      n=0
      while [ ! -f "$WRITER_STOP" ]; do
        v=$(( 150 + n ))
        [ "$v" -gt 200 ] && v=200
        printf '[Bridge] queue=%sms\n' "$v" >> "$FAKE_LOG"
        n=$(( n + 1 ))
        command sleep 0.03
      done
    ) &
    writer=$!
    ;;
  C) limit=20 ;;
  *) echo "unknown mode $MODE" >&2; exit 2 ;;
esac

(
  ticks=0
  while [ "$ticks" -lt "$limit" ]; do
    command sleep 0.1
    ticks=$(( ticks + 1 ))
  done
  : > "$WATCH_STOP"
) &
timer=$!

watch_helpers

: > "$WRITER_STOP"
wait "$timer" 2>/dev/null
[ -n "$writer" ] && wait "$writer" 2>/dev/null
exit 0
HARNESS
  } > "$2"
  return 0
}

run_watcher() {  # <harness> <prefix> <mode> <fake log>
  local harness="$1" prefix="$2" mode="$3" log="$4"
  printf '%s' "$log" > "$WORK/watch-$prefix.log"
  bash "$harness" "$WORK/watch-$prefix.log" "$WORK/watch-$prefix.qcounts" \
    "$WORK/watch-$prefix.heartbeat" "$WORK/watch-$prefix.stop" \
    "$WORK/watch-$prefix.abort" "$(date +%s)" "$mode" "$WORK/watch-$prefix.json" \
    "$WORK/watch-$prefix.writerstop" > "$WORK/watch-$prefix.out" 2>&1
  if [ -s "$WORK/watch-$prefix.qcounts" ]; then
    ok "watcher/$prefix: wrote $(wc -l < "$WORK/watch-$prefix.qcounts" | tr -d ' ') samples"
  else
    bad "watcher/$prefix: wrote no samples"
    sed -n '1,10p' "$WORK/watch-$prefix.out" >&2
  fi
}

STATIC_LOG='[Bridge] queue=150ms
[Bridge] queue=160ms
[Bridge] queue 90ms -> drop stale backlog (generation 2)
[Bridge] queue=155ms
'

# The three shapes required of the shipped watcher. Each returns non-zero when
# its log failed the shape, so the suite can be reused for the self-test below.
watcher_checks() {  # <prefix>
  local prefix="$1" rc=0 q

  # A: before the first queue= line every sample is two columns and the count
  # stays 0 (never a fabricated 0 ms).
  q="$WORK/watch-$prefix-empty.qcounts"
  if [ -s "$q" ] && [ "$(wc -l < "$q" | tr -d ' ')" -ge 2 ] \
     && awk 'NF != 2 { exit 1 } $2 != 0 { exit 1 }' "$q"; then
    ok "watcher/$prefix/empty: two columns, count 0, no queue value"
  else
    bad "watcher/$prefix/empty: expected every line to be \"<elapsed> 0\""
    sed -n '1,6p' "$q" >&2
    rc=1
  fi

  # B: a growing log yields three columns, a non-decreasing count and a fresh
  # value in 150..200 ms.
  q="$WORK/watch-$prefix-growing.qcounts"
  if [ -s "$q" ] && [ "$(wc -l < "$q" | tr -d ' ')" -ge 3 ] \
     && awk '
          NF != 3 { bad = 1 }
          {
            if (NR == 1) { first = $2; prev = $2 }
            else if ($2 < prev) { bad = 1 }
            prev = $2
            if ($3 < 150 || $3 > 200) { bad = 1 }
          }
          END { if (prev <= first) bad = 1; exit bad ? 1 : 0 }
        ' "$q"; then
    ok "watcher/$prefix/growing: three columns, increasing count, fresh queue value"
  else
    bad "watcher/$prefix/growing: expected three columns with an increasing count"
    sed -n '1,6p' "$q" >&2
    rc=1
  fi

  # C: the dropped-backlog line is not a sample; the first tick reports the
  # three queue lines and the last value, later ticks repeat neither. The
  # window is deliberately generous and only one follow-up sample is required,
  # so a loaded machine cannot make the shape check flaky; every line after the
  # first still has to be the two-column shape.
  q="$WORK/watch-$prefix-static.qcounts"
  if [ -s "$q" ] && [ "$(wc -l < "$q" | tr -d ' ')" -ge 2 ] \
     && awk '
          NR == 1 { if (NF != 3 || $2 != 3 || $3 != 155) bad = 1; next }
          { if (NF != 2 || $2 != 3) bad = 1 }
          END { exit bad ? 1 : 0 }
        ' "$q"; then
    ok "watcher/$prefix/static: count 3, latest 155, then two-column lines"
  else
    bad "watcher/$prefix/static: expected \"<elapsed> 3 155\" then \"<elapsed> 3\""
    sed -n '1,6p' "$q" >&2
    rc=1
  fi
  return $rc
}

watcher_suite() {  # <source script> <prefix>
  local src="$1" prefix="$2" harness="$WORK/watcher-$2.sh"
  if ! build_watcher_harness "$src" "$harness"; then
    bad "watcher/$prefix: queue_tick() or watch_helpers() not found at column 0"
    return 1
  fi
  run_watcher "$harness" "$prefix-empty" A ""
  run_watcher "$harness" "$prefix-growing" B ""
  run_watcher "$harness" "$prefix-static" C "$STATIC_LOG"
  watcher_checks "$prefix"
}

# Self-test: the same builder, stubs and assertions run against a synthetic
# contract-shaped pair. A failure here means the harness is wrong, not the
# soak script, and the message says so.
SELF_SRC="$WORK/watcher-selftest-source.sh"
cat > "$SELF_SRC" <<'SELF'
queue_tick() {
  local n v
  n=$(log_count_after_marker 'queue=')
  v=$(log_after_marker | grep -F 'queue=' | grep -Fv -- 'ms ->' | tail -n 1 \
      | awk -F'queue=' '{ split($2, a, "ms"); print a[1] + 0 }')
  printf '%s %s\n' "${n:-0}" "${v:-}"
}
watch_helpers() {
  local elapsed now n q prev_n=0
  set +e
  while [ ! -f "$WATCH_STOP" ]; do
    sleep 5
    [ -f "$WATCH_STOP" ] && break
    now=$(date +%s)
    elapsed=$((now - START_EPOCH))
    printf '%s\n' "$elapsed" >> "$HEARTBEAT"
    read -r n q <<< "$(queue_tick)"
    if [ "$n" -gt "$prev_n" ] && [ -n "$q" ]; then
      printf '%s %s %s\n' "$elapsed" "$n" "$q" >> "$QCOUNTS"
    else
      printf '%s %s\n' "$elapsed" "$n" >> "$QCOUNTS"
    fi
    prev_n=$n
  done
}
SELF
if watcher_suite "$SELF_SRC" selftest; then
  ok "watcher harness self-test: synthetic pair satisfies all three shapes"
else
  bad "watcher harness self-test failed: the harness is wrong, not the soak script"
fi

watcher_suite "$SOAK_CODE" real


# ---------------------------------------------------------------------------
# 6. start-bridge.sh single writer, bounded backoff, runtime scan
# ---------------------------------------------------------------------------

step "6/6 start-bridge single writer"

SB="$WORK/start-bridge"
SB2="$WORK/start-bridge-no-helper"
BIN="$WORK/bin"
mkdir -p "$SB" "$SB2" "$BIN"
cp "$START" "$SB/start-bridge.sh"
cp "$START" "$SB2/start-bridge.sh"

case "$WORK" in
  "$ROOT"/*) bad "temp directory is inside the repository";;
  *) ok "temp directory is outside the repository";;
esac

cat > "$BIN/nc" <<'STUB_NC'
#!/bin/bash
printf 'nc %s\n' "$*" >> "$NC_LOG"
if [ "${NC_LINGER:-0}" -eq 1 ]; then
  while [ ! -f "$STOP_FILE" ]; do command sleep 0.1; done
fi
exit 0
STUB_NC
chmod +x "$BIN/nc"

# Stand-in for `ps -axo pid=,comm=` used by the default (seamless) scan. The
# list stays empty until the helper records its pid, so the pre-launch scan
# cannot see it; afterwards it reports the helper (the way a real helper binary
# appears through argv[0]) plus the case's optional extra processes.
cat > "$BIN/ps" <<'STUB_PS'
#!/bin/bash
[ -n "${PS_CALL_LOG:-}" ] && printf 'ps\n' >> "$PS_CALL_LOG"
if [ -n "${HELPER_PID_FILE:-}" ] && [ -s "$HELPER_PID_FILE" ]; then
  if [ -n "${PS_LIST:-}" ] && [ -s "$PS_LIST" ]; then
    cat "$PS_LIST"
  fi
  printf '%s ./pcm2blackhole\n' "$(cat "$HELPER_PID_FILE")"
fi
exit 0
STUB_PS
chmod +x "$BIN/ps"

make_helper() {  # <directory> <linger 0|1>
  {
    printf '#!/bin/bash\n'
    printf 'printf "helper %%s\\n" "$*" >> "$HELPER_LOG"\n'
    cat <<'PIDFILE'
[ -n "${HELPER_PID_FILE:-}" ] && printf '%s\n' "$$" > "$HELPER_PID_FILE"
PIDFILE
    if [ "$2" -eq 1 ]; then
      cat <<'LINGER'
trap 'printf "terminated\n" >> "$HELPER_LOG"; exit 0' TERM
while [ ! -f "$STOP_FILE" ]; do command sleep 0.1; done
LINGER
    else
      # Give the start-bridge.sh nc stub a chance to log this attempt before
      # the helper vanishes. On a loaded runner a zero-linger helper can exit
      # before the stub has run, which makes backoff-linger report that nc was
      # never invoked even though the script did launch it.
      cat <<'WAIT_NC'
if [ -n "${NC_LOG:-}" ]; then
  want="$(grep -c '^helper ' "$HELPER_LOG" 2>/dev/null || true)"
  want="${want:-1}"
  i=0
  while [ "$i" -lt 40 ]; do
    got="$(grep -c '^nc ' "$NC_LOG" 2>/dev/null || true)"
    got="${got:-0}"
    [ "$got" -ge "$want" ] && break
    command sleep 0.05
    i=$(( i + 1 ))
  done
fi
WAIT_NC
    fi
    printf 'exit 0\n'
  } > "$1/pcm2blackhole"
  chmod +x "$1/pcm2blackhole"
}

# The scan seam receives the fake process list. "Hit once a helper was already
# launched" keeps cases 3 and 4 independent of how many times the script scans
# before its first launch.
SCAN_ALWAYS='printf "%s\n" 99997'
SCAN_AFTER_LAUNCH='if [ -s "$HELPER_LOG" ]; then printf "%s\n" 99997; fi'

sb_prepare() {  # <case> <linger>
  local case_dir="$WORK/$1"
  rm -rf "$case_dir"
  mkdir -p "$case_dir"
  : > "$case_dir/helper.log"
  : > "$case_dir/nc.log"
  # The stubs wait for this file to appear, so it must not exist while a case
  # runs.
  rm -f "$case_dir/stop"
  make_helper "$SB" "$2"
  STOP_FILE="$case_dir/stop"
  export STOP_FILE
}

sb_run() {  # <case> <seconds> <scan|-> [extra env assignments...]
  local case_dir="$WORK/$1" secs="$2" scan="$3"
  shift 3
  rm -f "$STOP_FILE"
  if [ "$scan" = "-" ]; then
    # No seam: the default scan must do the work through the ps stub.
    run_bounded "$secs" "$case_dir/out" \
      env PATH="$BIN:$PATH" \
      HELPER_LOG="$case_dir/helper.log" \
      NC_LOG="$case_dir/nc.log" \
      STOP_FILE="$STOP_FILE" \
      "$@" \
      bash "$SB/start-bridge.sh" 0
  else
    run_bounded "$secs" "$case_dir/out" \
      env PATH="$BIN:$PATH" \
      BRIDGE_HELPER_SCAN="$scan" \
      HELPER_LOG="$case_dir/helper.log" \
      NC_LOG="$case_dir/nc.log" \
      STOP_FILE="$STOP_FILE" \
      "$@" \
      bash "$SB/start-bridge.sh" 0
  fi
}

# Case 1: a helper is already running -> refuse before launching anything.
sb_prepare case-refuse 0
sb_run case-refuse 10 "$SCAN_ALWAYS"
rc=$?
if [ "$rc" -eq 1 ]; then
  ok "refuse: exit 1"
else
  bad "refuse: exit $rc, expected 1"
fi
if grep -Fq 'refusing to start: another pcm2blackhole is already running' "$WORK/case-refuse/out"; then
  ok "refuse: reported the second helper"
else
  bad "refuse: missing the refusal message"
  sed -n '1,8p' "$WORK/case-refuse/out" >&2
fi
if [ -s "$WORK/case-refuse/helper.log" ] || [ -s "$WORK/case-refuse/nc.log" ]; then
  bad "refuse: launched nc/helper despite the scan hit"
else
  ok "refuse: nothing launched"
fi

# Case 2: stub helper exits immediately -> bounded backoff, then give up.
# The stub can exit after the script's first liveness check, so each of the two
# failed sessions may legitimately wait one SCAN_INTERVAL (5 s) before the retry
# budget is charged; keep the runner budget well above that 2 x 5 s + backoff.
sb_prepare case-backoff 0
sb_run case-backoff 30 'true' MAX_FAILURES=2 BACKOFF_MAX=1
rc=$?
if [ "$rc" -eq 1 ]; then
  ok "backoff: exit 1"
else
  bad "backoff: exit $rc, expected 1 (infinite restart loop?)"
fi
if grep -Fq 'giving up after 2 consecutive failures' "$WORK/case-backoff/out"; then
  ok "backoff: gave up after 2 failures"
else
  bad "backoff: missing \"giving up after 2 consecutive failures\""
  sed -n '1,10p' "$WORK/case-backoff/out" >&2
fi
helper_launches="$(grep -c '^helper ' "$WORK/case-backoff/helper.log" || true)"
if [ "$helper_launches" -eq 2 ]; then
  ok "backoff: helper launched exactly twice"
else
  bad "backoff: helper launched $helper_launches times, expected exactly 2"
fi
if [ -s "$WORK/case-backoff/nc.log" ]; then
  ok "backoff: nc invoked"
else
  bad "backoff: nc was never invoked"
fi

# Case 2b: the helper dies immediately while nc keeps the tap connection open.
# `nc | helper` is one job, so waiting on the dead helper's pid would block
# until nc exits too, which can easily outlive the healthy-session window; the
# crash would then count as a healthy session, reset the budget and restart
# forever. The budget must still run out while nc stays up.
sb_prepare case-backoff-linger 0
sb_run case-backoff-linger 40 'true' MAX_FAILURES=2 BACKOFF_MAX=1 NC_LINGER=1
rc=$?
: > "$STOP_FILE"
command sleep 0.3
if [ "$rc" -eq 1 ]; then
  ok "backoff-linger: exit 1"
else
  bad "backoff-linger: exit $rc, expected 1 (retry loop stuck on the lingering nc?)"
  sed -n '1,10p' "$WORK/case-backoff-linger/out" >&2
fi
if grep -Fq 'giving up after 2 consecutive failures' "$WORK/case-backoff-linger/out"; then
  ok "backoff-linger: gave up after 2 failures while nc stayed up"
else
  bad "backoff-linger: missing \"giving up after 2 consecutive failures\" while nc stayed up"
  sed -n '1,10p' "$WORK/case-backoff-linger/out" >&2
fi
linger_launches="$(grep -c '^helper ' "$WORK/case-backoff-linger/helper.log" || true)"
if [ "$linger_launches" -eq 2 ]; then
  ok "backoff-linger: helper launched exactly twice"
else
  bad "backoff-linger: helper launched $linger_launches times, expected exactly 2"
fi
if [ -s "$WORK/case-backoff-linger/nc.log" ]; then
  ok "backoff-linger: nc invoked"
else
  bad "backoff-linger: nc was never invoked"
fi

# Case 3: a second helper appears while the first is down and the script backs
# off -> the retry must scan before launching again.
sb_prepare case-recheck 0
sb_run case-recheck 25 "$SCAN_AFTER_LAUNCH" MAX_FAILURES=5 BACKOFF_MAX=1
rc=$?
if [ "$rc" -eq 1 ]; then
  ok "recheck: exit 1"
else
  bad "recheck: exit $rc, expected 1"
fi
if grep -Fq 'refusing to start: another pcm2blackhole is already running' "$WORK/case-recheck/out"; then
  ok "recheck: refused the second helper after the backoff"
else
  bad "recheck: missing the refusal after backoff"
  sed -n '1,10p' "$WORK/case-recheck/out" >&2
fi
recheck_launches="$(grep -c '^helper ' "$WORK/case-recheck/helper.log" || true)"
if [ "$recheck_launches" -eq 1 ]; then
  ok "recheck: exactly one launch before refusing"
else
  bad "recheck: $recheck_launches launches, expected exactly 1"
fi

# Case 4: the helper stays up; a second pcm2blackhole shows up while it runs ->
# stop our own helper and exit, within the runtime scan interval.
sb_prepare case-runtime 1
sb_run case-runtime 25 "$SCAN_AFTER_LAUNCH" MAX_FAILURES=30 BACKOFF_MAX=1 NC_LINGER=1
rc=$?
: > "$STOP_FILE"
command sleep 0.3
if [ "$rc" -eq 1 ]; then
  ok "runtime: exit 1 within the 25 s budget"
else
  bad "runtime: exit $rc, expected 1 (no runtime scan?)"
fi
if grep -Fq 'another pcm2blackhole appeared' "$WORK/case-runtime/out"; then
  ok "runtime: reported the second helper while running"
else
  bad "runtime: missing \"another pcm2blackhole appeared\""
  sed -n '1,10p' "$WORK/case-runtime/out" >&2
fi
runtime_launches="$(grep -c '^helper ' "$WORK/case-runtime/helper.log" || true)"
if [ "$runtime_launches" -eq 1 ]; then
  ok "runtime: exactly one helper launch"
else
  bad "runtime: $runtime_launches launches, expected exactly 1"
fi
if grep -qx 'terminated' "$WORK/case-runtime/helper.log"; then
  ok "runtime: our helper was terminated before exit"
else
  bad "runtime: our helper was not terminated (double writer left running)"
fi

# Case 5: default scan (no seam) with only this script's own helper running.
# The runtime tick must go through ps and must skip the helper it launched
# itself: a scan that does not exclude its own child would flag it, stop it and
# exit, which is exactly the behaviour case 4 above cannot distinguish.
sb_prepare case-defscan-own 1
own_dir="$WORK/case-defscan-own"
own_ps=0
sb_run case-defscan-own 12 - \
  HELPER_PID_FILE="$own_dir/helper.pid" \
  PS_LIST="$own_dir/ps.list" \
  PS_CALL_LOG="$own_dir/ps.calls"
rc=$?
: > "$STOP_FILE"
command sleep 0.3
if [ -s "$own_dir/helper.pid" ]; then
  ok "default scan: own helper launched and recorded its pid"
else
  bad "default scan: no helper pid recorded; the case proves nothing"
fi
if [ "$rc" -eq 124 ]; then
  ok "default scan: script stayed up while only its own helper ran"
else
  bad "default scan: exit $rc, expected to keep running with only its own helper"
  sed -n '1,10p' "$own_dir/out" >&2
fi
if grep -Fq 'another pcm2blackhole appeared' "$own_dir/out"; then
  bad "default scan: treated its own helper as a second writer"
else
  ok "default scan: no false second-helper report"
fi
if [ -s "$own_dir/ps.calls" ]; then
  own_ps="$(grep -c '^ps$' "$own_dir/ps.calls" || true)"
fi
if [ "$own_ps" -ge 2 ]; then
  ok "default scan: ran through ps $own_ps times (pre-launch + runtime tick)"
else
  bad "default scan: ps was invoked $own_ps times, expected at least 2 (seam leaked or no default scan)"
  sed -n '1,10p' "$own_dir/out" >&2
fi

# Case 6: default scan sees a second helper once the first one is up. The
# runtime tick must report it, stop this script's own helper and exit 1; the
# fake process is a real sleep so the pid in the list exists.
sb_prepare case-defscan-second 1
second_dir="$WORK/case-defscan-second"
command sleep 30 &
fake_pid=$!
printf '%s ./pcm2blackhole\n' "$fake_pid" > "$second_dir/ps.list"
second_ps=0
sb_run case-defscan-second 25 - \
  HELPER_PID_FILE="$second_dir/helper.pid" \
  PS_LIST="$second_dir/ps.list" \
  PS_CALL_LOG="$second_dir/ps.calls"
rc=$?
kill "$fake_pid" 2>/dev/null || true
wait "$fake_pid" 2>/dev/null || true
: > "$STOP_FILE"
command sleep 0.3
if [ "$rc" -eq 1 ]; then
  ok "default scan: exit 1 within the 25 s budget"
else
  bad "default scan: exit $rc, expected 1 (second helper not detected without the seam?)"
  sed -n '1,10p' "$second_dir/out" >&2
fi
if grep -Fq 'another pcm2blackhole appeared' "$second_dir/out"; then
  ok "default scan: reported the second helper through ps"
else
  bad "default scan: missing \"another pcm2blackhole appeared\""
  sed -n '1,10p' "$second_dir/out" >&2
fi
if grep -qx 'terminated' "$second_dir/helper.log"; then
  ok "default scan: our helper was terminated before exit"
else
  bad "default scan: our helper was not terminated (double writer left running)"
fi
second_launches="$(grep -c '^helper ' "$second_dir/helper.log" || true)"
if [ "$second_launches" -eq 1 ]; then
  ok "default scan: exactly one helper launch"
else
  bad "default scan: $second_launches launches, expected exactly 1"
fi
if [ -s "$second_dir/ps.calls" ]; then
  second_ps="$(grep -c '^ps$' "$second_dir/ps.calls" || true)"
fi
if [ "$second_ps" -ge 2 ]; then
  ok "default scan: ran through ps $second_ps times before detecting"
else
  bad "default scan: ps was invoked $second_ps times, expected at least 2"
fi

# Control: the copy without a helper must fail on the missing-binary check, so
# the cases above provably ran the copy in its own directory, not a build
# artifact next to the repository script.
STOP_FILE="$WORK/control.stop"
export STOP_FILE
: > "$STOP_FILE"
rm -f "$WORK/control.nc.log"
run_bounded 10 "$WORK/case-control.out" \
  env PATH="$BIN:$PATH" BRIDGE_HELPER_SCAN='true' NC_LOG="$WORK/control.nc.log" \
  STOP_FILE="$STOP_FILE" bash "$SB2/start-bridge.sh" 0
rc=$?
if [ "$rc" -eq 1 ]; then
  ok "control: exit 1 without a helper"
else
  bad "control: exit $rc, expected 1"
fi
if grep -Fq 'pcm2blackhole missing' "$WORK/case-control.out"; then
  ok "control: missing helper reported"
else
  bad "control: missing \"pcm2blackhole missing\""
  sed -n '1,8p' "$WORK/case-control.out" >&2
fi
if [ -s "$WORK/control.nc.log" ]; then
  bad "control: launched nc without a helper"
else
  ok "control: nc never invoked"
fi

# ---------------------------------------------------------------------------
# Result
# ---------------------------------------------------------------------------

step "result"
if [ "$FAILS" -eq 0 ]; then
  echo "DSP-EQUIVALENCE: PASS"
  echo "(audible character, the 30-minute soak and the live profile reload still need a deployed machine)"
  exit 0
fi
echo "DSP-EQUIVALENCE: FAILED ($FAILS)"
exit 1
