#!/bin/bash
# Offline regression for bridge/soak-30m.sh --verify-log replay.
#
# A replay must never turn a failed soak log into a passing result. A real run
# records its failure conclusion in run.log ("RESULT: FAILED ..."), so replay
# must honor that line instead of re-judging only the numeric metrics. Newer
# logs also carry terminal state (exit codes, abort, watcher death, heartbeat)
# in the run-meta line and/or a soak-abort line; replay must restore those
# fields (fail-closed on malformed values) and check heartbeat evidence from
# the run-meta field or a heartbeat file when present. Legacy logs without the
# new fields stay replayable.
#
# Every case builds its own fixture directory under mktemp and calls
# `bash bridge/soak-30m.sh --verify-log DIR`. No helper, ffmpeg, audio device,
# lock or network port is used, and the repository is only read. The replay
# directory is snapshotted before and after to prove the replay is read-only.
#
# Final line: SOAK-VERIFY: PASS (exit 0) or SOAK-VERIFY: FAILED (<n>) (exit 1).

set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SOAK="$ROOT/bridge/soak-30m.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/soak-verify.XXXXXX")"
FAILS=0
PASSES=0
WATCHDOG_PID=""
RC=0
OUT=""

step() { printf '\n==> %s\n' "$*"; }
ok()   { PASSES=$(( PASSES + 1 )); printf 'OK    %s\n' "$*"; }
bad()  { FAILS=$(( FAILS + 1 )); printf 'BAD   %s\n' "$*"; }

cleanup() {
  [ -n "${WATCHDOG_PID:-}" ] && kill "$WATCHDOG_PID" 2>/dev/null || true
  rm -rf "$WORK" 2>/dev/null || true
  return 0
}
trap cleanup EXIT INT TERM

if [ ! -f "$SOAK" ]; then
  echo "SOAK-VERIFY: FAILED (bridge/soak-30m.sh missing)"
  exit 1
fi

# Hard stop for a hung child (bash 3.2 has no timeout command).
(
  ticks=0
  while [ "$ticks" -lt 1200 ]; do
    command sleep 0.1
    ticks=$(( ticks + 1 ))
  done
  echo "TIMEOUT: the soak replay runner exceeded 120 s" >&2
  kill -TERM $$ 2>/dev/null
) &
WATCHDOG_PID=$!

# ---------------------------------------------------------------------------
# Fixture builder
# ---------------------------------------------------------------------------
# Header line 5 carries duration/short/force, matching the real run header.
# qcounts is "<elapsed> <queue-line-count> <latest queue ms>" with a strictly
# increasing second column so the telemetry-liveness check stays quiet.
write_fixture() {  # <dir> <duration> <short> <force> <qcounts last> <drift ms>
  local dir="$1" duration="$2" short="$3" force="$4" last="$5" drift="$6"
  local audio qcounts t v start end
  mkdir -p "$dir"
  audio="$dir/run.log"
  qcounts="$dir/qcounts"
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

meta_fields() {  # <elapsed> <audio_seconds> <ffmpeg> <helper> <tee> <aborted> <watcher> <heartbeat>
  printf 'elapsed=%ss audio_seconds=%ss ffmpeg_exit=%s helper_exit=%s tee_exit=%s aborted=%s watcher_died=%s heartbeat=%ss' \
    "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8"
}

append_log() { printf '%s\n' "$2" >> "$1/run.log"; }
append_meta() { printf 'run-meta: %s\n' "$2" >> "$1/run.log"; }
add_abort_file() { printf '%s' "$2" > "$1/abort"; }

# ---------------------------------------------------------------------------
# Replay assertions
# ---------------------------------------------------------------------------
dump_out() { sed -n '1,30p' "$OUT" >&2; }

run_replay() {  # <case name> <fixture dir>
  local name="$1" dir="$2"
  OUT="$WORK/out-$name.log"
  RC=0
  bash "$SOAK" --verify-log "$dir" > "$OUT" 2>&1 || RC=$?
}

expect_rc() {  # <case name> <expected exit>
  local name="$1" want="$2"
  if [ "$RC" -eq "$want" ]; then
    ok "$name: exit $want"
  else
    bad "$name: exit $RC, expected $want"
    dump_out
  fi
}

expect_has() {  # <case name> <required text>
  local name="$1" text="$2"
  if grep -Fq -- "$text" "$OUT" 2>/dev/null; then
    ok "$name: has \"$text\""
  else
    bad "$name: missing \"$text\""
    dump_out
  fi
}

expect_lacks() {  # <case name> <forbidden text>
  local name="$1" text="$2"
  if grep -Fq -- "$text" "$OUT" 2>/dev/null; then
    bad "$name: unexpected \"$text\""
    dump_out
  else
    ok "$name: lacks \"$text\""
  fi
}

expect_pass() {  # <case name>
  local name="$1"
  expect_rc "$name" 0
  expect_has "$name" "RESULT: ACCEPTED"
  expect_lacks "$name" "RESULT: FAILED"
}

expect_fail() {  # <case name>
  local name="$1"
  expect_rc "$name" 1
  expect_has "$name" "RESULT: FAILED"
  expect_lacks "$name" "RESULT: ACCEPTED"
}

snapshot_tree() {  # <dir>
  (
    cd "$1" || exit 1
    find . -print | LC_ALL=C sort
    find . -type f -print | LC_ALL=C sort | while IFS= read -r f; do
      printf '%s ' "$f"
      shasum -a 256 "$f" | awk '{print $1}'
    done
  )
}

# ---------------------------------------------------------------------------
# 1. Healthy and legacy logs
# ---------------------------------------------------------------------------
step "1/6 healthy and legacy logs still replay as passed"

write_fixture "$WORK/old-ok" 1800 0 0 1800 150
run_replay old-ok "$WORK/old-ok"
expect_pass old-ok
expect_has old-ok "ELAPSED=1800s from qcounts"
expect_has old-ok "exit codes: ffmpeg=0 helper=0 tee=0"
expect_has old-ok "abort: none"
expect_has old-ok "watcher heartbeat: skipped (--verify-log)"

# A legacy run-meta with only elapsed/audio_seconds (and no heartbeat file or
# terminal-state fields) must still replay as passed and keep the skipped
# heartbeat path. qcounts stops short of the duration so ELAPSED has to come
# from the two-field run-meta line.
write_fixture "$WORK/legacy-meta" 1800 0 0 1790 150
append_meta "$WORK/legacy-meta" "elapsed=1800s audio_seconds=1800s"
run_replay legacy-meta "$WORK/legacy-meta"
expect_pass legacy-meta
expect_has legacy-meta "ELAPSED=1800s from run-meta"
expect_has legacy-meta "exit codes: ffmpeg=0 helper=0 tee=0"
expect_has legacy-meta "abort: none"
expect_has legacy-meta "watcher heartbeat: skipped (--verify-log)"

write_fixture "$WORK/healthy-meta" 1800 0 0 1800 150
append_meta "$WORK/healthy-meta" "$(meta_fields 1800 1800 0 0 0 0 0 1800)"
append_log "$WORK/healthy-meta" "RESULT: ACCEPTED"
printf '1800\n' > "$WORK/healthy-meta/heartbeat"
run_replay healthy-meta "$WORK/healthy-meta"
expect_pass healthy-meta
expect_has healthy-meta "ELAPSED=1800s from run-meta"
expect_has healthy-meta "exit codes: ffmpeg=0 helper=0 tee=0"
expect_has healthy-meta "abort: none"
expect_has healthy-meta "watcher heartbeat last=1800s"

write_fixture "$WORK/healthy-141" 1800 0 0 1800 150
append_meta "$WORK/healthy-141" "$(meta_fields 1800 1800 141 0 0 0 0 1800)"
append_log "$WORK/healthy-141" "RESULT: ACCEPTED"
run_replay healthy-141 "$WORK/healthy-141"
expect_pass healthy-141
expect_has healthy-141 "exit codes: ffmpeg=141 helper=0 tee=0"
expect_has healthy-141 "note: ffmpeg exited 141"

write_fixture "$WORK/healthy-hb-edge" 1800 0 0 1800 150
append_meta "$WORK/healthy-hb-edge" "$(meta_fields 1800 1800 0 0 0 0 0 1785)"
run_replay healthy-hb-edge "$WORK/healthy-hb-edge"
expect_pass healthy-hb-edge
expect_has healthy-hb-edge "watcher heartbeat last=1785s"

write_fixture "$WORK/healthy-elapsed-src" 1800 0 0 1790 150
append_meta "$WORK/healthy-elapsed-src" "$(meta_fields 1800 1800 0 0 0 0 0 1800)"
run_replay healthy-elapsed-src "$WORK/healthy-elapsed-src"
expect_pass healthy-elapsed-src
expect_has healthy-elapsed-src "ELAPSED=1800s from run-meta"

write_fixture "$WORK/healthy-meta-hb" 1800 0 0 1800 150
append_meta "$WORK/healthy-meta-hb" "$(meta_fields 1800 1800 0 0 0 0 0 1800)"
printf '300\n' > "$WORK/healthy-meta-hb/heartbeat"
run_replay healthy-meta-hb "$WORK/healthy-meta-hb"
expect_pass healthy-meta-hb
expect_has healthy-meta-hb "watcher heartbeat last=1800s"

write_fixture "$WORK/legacy-hb-file" 1800 0 0 1800 150
printf '10\n1800\n' > "$WORK/legacy-hb-file/heartbeat"
run_replay legacy-hb-file "$WORK/legacy-hb-file"
expect_pass legacy-hb-file
expect_has legacy-hb-file "watcher heartbeat last=1800s"

# ---------------------------------------------------------------------------
# 2. Existing failure conclusions in run.log
# ---------------------------------------------------------------------------
step "2/6 replay honors an existing RESULT: FAILED line"

# Only a column-0 RESULT: FAILED line is a recorded failure conclusion. The
# same text inside another line (indented or quoted mid-line) must not fail an
# otherwise healthy replay.
write_fixture "$WORK/non-anchored" 1800 0 0 1800 150
append_meta "$WORK/non-anchored" "$(meta_fields 1800 1800 0 0 0 0 0 1800)"
append_log "$WORK/non-anchored" "  RESULT: FAILED (indented text, not a result line)"
append_log "$WORK/non-anchored" "[Bridge] diagnostic: quoted RESULT: FAILED in a message"
run_replay non-anchored "$WORK/non-anchored"
expect_pass non-anchored
expect_lacks non-anchored "run log already recorded failure"

write_fixture "$WORK/prior-fail" 1800 0 0 1800 150
append_meta "$WORK/prior-fail" "$(meta_fields 1800 1800 0 0 0 0 0 1800)"
append_log "$WORK/prior-fail" "RESULT: FAILED (pcm2blackhole exited 1)"
run_replay prior-fail "$WORK/prior-fail"
expect_fail prior-fail
expect_has prior-fail "run log already recorded failure: RESULT: FAILED"

write_fixture "$WORK/prior-mixed" 1800 0 0 1800 150
append_meta "$WORK/prior-mixed" "$(meta_fields 1800 1800 0 0 0 0 0 1800)"
append_log "$WORK/prior-mixed" "RESULT: ACCEPTED"
append_log "$WORK/prior-mixed" "RESULT: FAILED (tee exited 1)"
append_log "$WORK/prior-mixed" "RESULT: FAILED (helper exited 1)"
append_log "$WORK/prior-mixed" "RESULT: ACCEPTED"
run_replay prior-mixed "$WORK/prior-mixed"
expect_fail prior-mixed
expect_has prior-mixed "run log already recorded failure: RESULT: FAILED (tee exited 1)"

write_fixture "$WORK/prior-force" 1800 0 1 1800 150
append_meta "$WORK/prior-force" "$(meta_fields 1800 1800 0 0 0 0 0 1800)"
append_log "$WORK/prior-force" "RESULT: FAILED (helper exited 1)"
run_replay prior-force "$WORK/prior-force"
expect_fail prior-force
expect_has prior-force "run log already recorded failure"
expect_lacks prior-force "RESULT: BENCH ONLY"

write_fixture "$WORK/prior-short" 120 1 0 120 150
append_meta "$WORK/prior-short" "$(meta_fields 120 120 0 0 0 0 0 120)"
append_log "$WORK/prior-short" "RESULT: FAILED (helper exited 1)"
run_replay prior-short "$WORK/prior-short"
expect_fail prior-short
expect_has prior-short "run log already recorded failure"
expect_lacks prior-short "RESULT: SHORT SOAK PASSED"

mkdir -p "$WORK/startup-fail"
{
  printf '== soak run startup-1800s ==\n'
  printf 'started=2026-01-01T00:00:00Z\n'
  printf 'helper=./pcm2blackhole\n'
  printf 'device=soundcore Work\n'
  printf 'duration=1800s short=0 force=0\n'
  printf 'drift=start=720s duration=300s rate=1.0006 window=780-1020s\n'
  printf 'profile-switch=600s,660s\n'
  printf 'pid=1\n'
  printf 'RESULT: FAILED (helper did not become ready; helper exit=1)\n'
} > "$WORK/startup-fail/run.log"
: > "$WORK/startup-fail/qcounts"
run_replay startup-fail "$WORK/startup-fail"
expect_fail startup-fail
expect_has startup-fail "run log already recorded failure: RESULT: FAILED"
expect_has startup-fail "audio-start marker count 0 != 1"

# ---------------------------------------------------------------------------
# 3. Abort evidence (abort file, run-meta, soak-abort line)
# ---------------------------------------------------------------------------
step "3/6 abort evidence survives replay"

write_fixture "$WORK/abort-empty" 1800 0 0 1800 150
append_meta "$WORK/abort-empty" "$(meta_fields 1800 1800 0 0 0 0 0 10)"
: > "$WORK/abort-empty/abort"
run_replay abort-empty "$WORK/abort-empty"
expect_fail abort-empty
expect_has abort-empty "abort: unknown"
expect_has abort-empty "second pcm2blackhole appeared: unknown"
expect_lacks abort-empty "watcher heartbeat stopped"

write_fixture "$WORK/abort-msg" 1800 0 0 1800 150
printf '10\n' > "$WORK/abort-msg/heartbeat"
add_abort_file "$WORK/abort-msg" "second pcm2blackhole appeared: pid 4242 (ours=4241)"
run_replay abort-msg "$WORK/abort-msg"
expect_fail abort-msg
expect_has abort-msg "abort: second pcm2blackhole appeared: pid 4242 (ours=4241)"
expect_lacks abort-msg "watcher heartbeat stopped"

write_fixture "$WORK/abort-meta" 1800 0 0 1800 150
append_meta "$WORK/abort-meta" "$(meta_fields 1800 1800 0 0 0 1 0 0)"
append_log "$WORK/abort-meta" "soak-abort: second pcm2blackhole appeared: pid 4242 (ours=4241)"
run_replay abort-meta "$WORK/abort-meta"
expect_fail abort-meta
expect_has abort-meta "abort: second pcm2blackhole appeared: pid 4242 (ours=4241)"
expect_has abort-meta "second pcm2blackhole appeared"
expect_has abort-meta "pid 4242"
expect_lacks abort-meta "abort: none"
expect_lacks abort-meta "abort: unknown"
expect_lacks abort-meta "watcher heartbeat stopped"

write_fixture "$WORK/abort-meta-only" 1800 0 0 1800 150
append_meta "$WORK/abort-meta-only" "$(meta_fields 1800 1800 0 0 0 1 0 0)"
run_replay abort-meta-only "$WORK/abort-meta-only"
expect_fail abort-meta-only
expect_has abort-meta-only "abort: unknown"
expect_has abort-meta-only "second pcm2blackhole appeared: unknown"
expect_lacks abort-meta-only "watcher heartbeat stopped"

write_fixture "$WORK/abort-both" 1800 0 0 1800 150
append_meta "$WORK/abort-both" "$(meta_fields 1800 1800 0 0 0 1 0 0)"
append_log "$WORK/abort-both" "soak-abort: log-abort-marker"
add_abort_file "$WORK/abort-both" "file-abort-marker"
run_replay abort-both "$WORK/abort-both"
expect_fail abort-both
expect_has abort-both "abort: file-abort-marker"
expect_lacks abort-both "log-abort-marker"
expect_lacks abort-both "watcher heartbeat stopped"

write_fixture "$WORK/abort-line" 1800 0 0 1800 150
append_meta "$WORK/abort-line" "$(meta_fields 1800 1800 0 0 0 0 0 1800)"
append_log "$WORK/abort-line" "soak-abort: second pcm2blackhole appeared: pid 5151 (ours=1)"
run_replay abort-line "$WORK/abort-line"
expect_fail abort-line
expect_has abort-line "abort: second pcm2blackhole appeared: pid 5151 (ours=1)"
expect_has abort-line "second pcm2blackhole appeared"
expect_has abort-line "pid 5151"
expect_lacks abort-line "abort: none"
expect_lacks abort-line "watcher heartbeat stopped"

# ---------------------------------------------------------------------------
# 4. Recorded exit codes, watcher state and heartbeat
# ---------------------------------------------------------------------------
step "4/6 recorded exit codes, watcher death and heartbeat are enforced"

write_fixture "$WORK/exit-helper" 1800 0 0 1800 150
append_meta "$WORK/exit-helper" "$(meta_fields 1800 1800 0 1 0 0 0 1800)"
run_replay exit-helper "$WORK/exit-helper"
expect_fail exit-helper
expect_has exit-helper "exit codes: ffmpeg=0 helper=1 tee=0"
expect_has exit-helper "pcm2blackhole exited 1"

write_fixture "$WORK/exit-ffmpeg" 1800 0 0 1800 150
append_meta "$WORK/exit-ffmpeg" "$(meta_fields 1800 1800 1 0 0 0 0 1800)"
run_replay exit-ffmpeg "$WORK/exit-ffmpeg"
expect_fail exit-ffmpeg
expect_has exit-ffmpeg "exit codes: ffmpeg=1 helper=0 tee=0"
expect_has exit-ffmpeg "ffmpeg exited 1"

write_fixture "$WORK/exit-ffmpeg-143" 1800 0 0 1800 150
append_meta "$WORK/exit-ffmpeg-143" "$(meta_fields 1800 1800 143 0 0 0 0 1800)"
run_replay exit-ffmpeg-143 "$WORK/exit-ffmpeg-143"
expect_fail exit-ffmpeg-143
expect_has exit-ffmpeg-143 "exit codes: ffmpeg=143 helper=0 tee=0"
expect_has exit-ffmpeg-143 "ffmpeg exited 143"

write_fixture "$WORK/exit-tee" 1800 0 0 1800 150
append_meta "$WORK/exit-tee" "$(meta_fields 1800 1800 0 0 1 0 0 1800)"
run_replay exit-tee "$WORK/exit-tee"
expect_fail exit-tee
expect_has exit-tee "exit codes: ffmpeg=0 helper=0 tee=1"
expect_has exit-tee "tee exited 1 (log incomplete)"

write_fixture "$WORK/exit-all" 1800 0 0 1800 150
append_meta "$WORK/exit-all" "$(meta_fields 1800 1800 1 1 1 0 0 1800)"
run_replay exit-all "$WORK/exit-all"
expect_fail exit-all
expect_has exit-all "pcm2blackhole exited 1"
expect_has exit-all "tee exited 1 (log incomplete)"
expect_has exit-all "ffmpeg exited 1"

write_fixture "$WORK/watcher-died" 1800 0 0 1800 150
append_meta "$WORK/watcher-died" "$(meta_fields 1800 1800 0 0 0 0 1 1800)"
append_log "$WORK/watcher-died" "RESULT: ACCEPTED"
run_replay watcher-died "$WORK/watcher-died"
expect_fail watcher-died
expect_has watcher-died "concurrent-helper watcher died (watchdog not enforced)"

write_fixture "$WORK/watcher-abort" 1800 0 0 1800 150
append_meta "$WORK/watcher-abort" "$(meta_fields 1800 1800 0 0 0 1 1 0)"
append_log "$WORK/watcher-abort" "soak-abort: second pcm2blackhole appeared: pid 6001 (ours=1)"
run_replay watcher-abort "$WORK/watcher-abort"
expect_fail watcher-abort
expect_has watcher-abort "concurrent-helper watcher died (watchdog not enforced)"
expect_has watcher-abort "second pcm2blackhole appeared"
expect_has watcher-abort "pid 6001"
expect_lacks watcher-abort "watcher heartbeat stopped"

write_fixture "$WORK/hb-meta-10" 1800 0 0 1800 150
append_meta "$WORK/hb-meta-10" "$(meta_fields 1800 1800 0 0 0 0 0 10)"
run_replay hb-meta-10 "$WORK/hb-meta-10"
expect_fail hb-meta-10
expect_has hb-meta-10 "watcher heartbeat last=10s"
expect_has hb-meta-10 "watcher heartbeat stopped at 10s (elapsed 1800s)"

write_fixture "$WORK/hb-meta-0" 1800 0 0 1800 150
append_meta "$WORK/hb-meta-0" "$(meta_fields 1800 1800 0 0 0 0 0 0)"
run_replay hb-meta-0 "$WORK/hb-meta-0"
expect_fail hb-meta-0
expect_has hb-meta-0 "watcher heartbeat last=0s"
expect_has hb-meta-0 "watcher heartbeat stopped at 0s (elapsed 1800s)"

write_fixture "$WORK/hb-meta-1784" 1800 0 0 1800 150
append_meta "$WORK/hb-meta-1784" "$(meta_fields 1800 1800 0 0 0 0 0 1784)"
run_replay hb-meta-1784 "$WORK/hb-meta-1784"
expect_fail hb-meta-1784
expect_has hb-meta-1784 "watcher heartbeat last=1784s"
expect_has hb-meta-1784 "watcher heartbeat stopped at 1784s (elapsed 1800s)"

write_fixture "$WORK/hb-file-stale" 1800 0 0 1800 150
printf '10\n300\n' > "$WORK/hb-file-stale/heartbeat"
run_replay hb-file-stale "$WORK/hb-file-stale"
expect_fail hb-file-stale
expect_has hb-file-stale "watcher heartbeat last=300s"
expect_has hb-file-stale "watcher heartbeat stopped at 300s (elapsed 1800s)"

write_fixture "$WORK/hb-file-empty" 1800 0 0 1800 150
: > "$WORK/hb-file-empty/heartbeat"
run_replay hb-file-empty "$WORK/hb-file-empty"
expect_fail hb-file-empty
expect_has hb-file-empty "watcher heartbeat last=0s"
expect_has hb-file-empty "watcher heartbeat stopped at 0s (elapsed 1800s)"

write_fixture "$WORK/hb-meta-over-file" 1800 0 0 1800 150
append_meta "$WORK/hb-meta-over-file" "$(meta_fields 1800 1800 0 0 0 0 0 10)"
printf '1800\n' > "$WORK/hb-meta-over-file/heartbeat"
run_replay hb-meta-over-file "$WORK/hb-meta-over-file"
expect_fail hb-meta-over-file
expect_has hb-meta-over-file "watcher heartbeat last=10s"
expect_has hb-meta-over-file "watcher heartbeat stopped at 10s (elapsed 1800s)"

write_fixture "$WORK/hb-elapsed-meta" 1800 0 0 1500 150
append_meta "$WORK/hb-elapsed-meta" "$(meta_fields 1800 1800 0 0 0 0 0 1600)"
run_replay hb-elapsed-meta "$WORK/hb-elapsed-meta"
expect_fail hb-elapsed-meta
expect_has hb-elapsed-meta "ELAPSED=1800s from run-meta"
expect_has hb-elapsed-meta "watcher heartbeat last=1600s"
expect_has hb-elapsed-meta "watcher heartbeat stopped at 1600s (elapsed 1800s)"

# ---------------------------------------------------------------------------
# 5. Malformed run-meta values must fail closed
# ---------------------------------------------------------------------------
step "5/6 malformed run-meta fields fail closed"

malformed_case() {  # <case name> <run-meta fields>
  local name="$1" fields="$2" dir
  dir="$WORK/$name"
  write_fixture "$dir" 1800 0 0 1800 150
  append_meta "$dir" "$fields"
  run_replay "$name" "$dir"
  expect_fail "$name"
  expect_has "$name" "malformed run-meta"
}

malformed_case "mal-helper-abc" \
  "elapsed=1800s audio_seconds=1800s ffmpeg_exit=0 helper_exit=abc tee_exit=0 aborted=0 watcher_died=0 heartbeat=1800s"
malformed_case "mal-aborted-2" \
  "elapsed=1800s audio_seconds=1800s ffmpeg_exit=0 helper_exit=0 tee_exit=0 aborted=2 watcher_died=0 heartbeat=1800s"
malformed_case "mal-watcher-yes" \
  "elapsed=1800s audio_seconds=1800s ffmpeg_exit=0 helper_exit=0 tee_exit=0 aborted=0 watcher_died=yes heartbeat=1800s"
malformed_case "mal-heartbeat-nan" \
  "elapsed=1800s audio_seconds=1800s ffmpeg_exit=0 helper_exit=0 tee_exit=0 aborted=0 watcher_died=0 heartbeat=NaN"
malformed_case "mal-ffmpeg-empty" \
  "elapsed=1800s audio_seconds=1800s ffmpeg_exit= helper_exit=0 tee_exit=0 aborted=0 watcher_died=0 heartbeat=1800s"
malformed_case "mal-helper-negative" \
  "elapsed=1800s audio_seconds=1800s ffmpeg_exit=0 helper_exit=-1 tee_exit=0 aborted=0 watcher_died=0 heartbeat=1800s"

# ---------------------------------------------------------------------------
# 6. Replay is read-only
# ---------------------------------------------------------------------------
step "6/6 replay leaves the log directory untouched"

write_fixture "$WORK/ro-ok" 1800 0 0 1800 150
append_meta "$WORK/ro-ok" "$(meta_fields 1800 1800 0 0 0 0 0 1800)"
append_log "$WORK/ro-ok" "RESULT: ACCEPTED"
printf '1800\n' > "$WORK/ro-ok/heartbeat"
snapshot_tree "$WORK/ro-ok" > "$WORK/ro-ok.before"
run_replay ro-ok "$WORK/ro-ok"
expect_pass ro-ok
snapshot_tree "$WORK/ro-ok" > "$WORK/ro-ok.after"
if cmp -s "$WORK/ro-ok.before" "$WORK/ro-ok.after"; then
  ok "ro-ok: passing replay does not modify its directory"
else
  bad "ro-ok: passing replay modified its directory"
  diff "$WORK/ro-ok.before" "$WORK/ro-ok.after" >&2 || true
fi

write_fixture "$WORK/ro-fail" 1800 0 0 1800 150
append_meta "$WORK/ro-fail" "$(meta_fields 1800 1800 0 0 0 1 0 10)"
append_log "$WORK/ro-fail" "soak-abort: second pcm2blackhole appeared: pid 9001 (ours=1)"
printf '10\n' > "$WORK/ro-fail/heartbeat"
add_abort_file "$WORK/ro-fail" "second pcm2blackhole appeared: pid 9001 (ours=1)"
snapshot_tree "$WORK/ro-fail" > "$WORK/ro-fail.before"
run_replay ro-fail "$WORK/ro-fail"
expect_fail ro-fail
snapshot_tree "$WORK/ro-fail" > "$WORK/ro-fail.after"
if cmp -s "$WORK/ro-fail.before" "$WORK/ro-fail.after"; then
  ok "ro-fail: failing replay does not modify its directory"
else
  bad "ro-fail: failing replay modified its directory"
  diff "$WORK/ro-fail.before" "$WORK/ro-fail.after" >&2 || true
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
printf '\n'
if [ "$FAILS" -eq 0 ]; then
  echo "SOAK-VERIFY: PASS ($PASSES checks)"
  exit 0
else
  echo "SOAK-VERIFY: FAILED ($FAILS failed, $PASSES passed)"
  exit 1
fi
