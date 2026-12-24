#!/bin/bash
# PCM soak for the standalone bridge — deployment verification, NOT CI.
#
# Feeds DURATION seconds of 440 Hz / 48 kHz / mono PCM16 (default 1800 s) into a
# pcm2blackhole helper, which plays it into the "soundcore Work" virtual
# microphone at real time. This exercises the queue controller, the drift
# resampler and the readback watchdog for the length of a long meeting.
#
# Drift acceptance: a default run is three real-time ffmpeg segments:
#     0 .. DURATION*2/5             -readrate 1
#     DURATION*2/5 .. +300 s        -readrate 1.0006  (600 ppm fast source)
#     .. DURATION                   -readrate 1
# The 600 ppm segment forces the resampler off step 1.0; the queue settles at
# ~160 ms (bridge/main.swift: step = 1 + (queueMs-120)*1.5e-5). 1.002 would
# settle at ~253 ms and bust the 200 ms bound, so the rate is 1.0006. verdict()
# asserts on [start+60 s, start+300 s]: n >= 20 samples, every sample in
# 80..200 ms and the last sample >= 140 ms. Short runs (DURATION < 900 or the
# window does not fit) skip the segment and say so. Each segment is a
# background ffmpeg whose status is collected with wait; one failed middle
# segment is not masked by a successful last one. SIGTERM (143) is normalized
# only when this script aborted or cleaned up.
#
# Release-shaped run: the helper is started with
#     --profile shirt --profile-file <temporary JSON> --parent-pid $$
# i.e. the same DSP and parent-watchdog arguments the packaged app passes, with
# the profile file switched to "far" and back to "shirt" to exercise the 0.5 s
# hot-reload poll. The app's bridge is not involved: this is stdin mode, with no
# --tcp (would fight the app for port 17890).
#
# The helper is started first and left idle for STARTUP_SETTLE seconds before
# audio is fed. This mirrors the app (helper starts at launch, recording starts
# later) and lets macOS deliver its one-time AVAudioEngine configuration-change
# events, which the helper recovers from by re-arming its output and readback
# engines. Hard-failure log strings are counted only after the
# "== soak audio start ==" marker: a restart after measured audio begins still
# fails the run; the deterministic start-up re-arm does not.
#
# Logs and lock: every run writes its own
#     <script dir>/soak-30m-<UTC>-<DURATION>s[-force].log
# with a run header (run id, helper, device, duration, force, drift parameters)
# and every RESULT: line. bridge/soak-30m.log is only a symlink to the newest
# run for older tooling; the unique file is the authoritative evidence. A real
# run takes the directory lock ${TMPDIR:-/tmp}/pcm2blackhole-soak.lock (pid
# inside) and refuses to start while another run holds it. --check and
# --verify-log take no lock and never truncate a log. A lock whose pid is
# unreadable is treated as busy while its directory mtime is < 60 s, otherwise
# it is stale and removed; a live pid always refuses, a dead pid is cleared.
# cleanup releases only this run's lock.
#
# Offline replay: --verify-log DIR reads DIR/run.log and DIR/qcounts
# (<elapsed> <queue-line-count> [<latest queue ms>] per line), takes ELAPSED
# from the run-meta line when the log has one and from the last qcounts line
# otherwise, and runs the same verdict() without ffmpeg, a helper, a device or
# the lock. The run header's duration / short / force keys decide the bounds
# and the verdict. A real run persists its terminal state in run-meta (elapsed,
# audio_seconds, ffmpeg_exit, helper_exit, tee_exit, aborted, watcher_died,
# heartbeat) and appends a soak-abort line when aborted; replay restores those
# fields, honors an existing RESULT: FAILED line, and checks heartbeat evidence
# from run-meta or DIR/heartbeat when present. Legacy logs without the new
# fields still replay. Nothing is written into DIR.
#
# Usage: ./soak-30m.sh [--check] [--force] [--duration SECONDS] [--helper PATH]
#                      [--verify-log DIR] ["Device Name"]
#
#   --check        run every precondition, print the resolved plan and exit;
#                  nothing is played (safe to run on a dev machine)
#   --duration N   run N seconds (default 1800). Values below 1800 are a short
#                  smoke test and print SHORT SOAK PASSED, never the 30-minute
#                  acceptance result.
#   --force        override the two safety guards below; a forced run is never
#                  an acceptance result (the final line says bench only)
#   --helper PATH  helper binary to run (default: ./pcm2blackhole next to this
#                  script). A deployment machine without swiftc should point it
#                  at the packaged binary, e.g.
#                    --helper "/Applications/D3200 Bridge.app/Contents/Resources/pcm2blackhole"
#   --verify-log DIR
#                  replay DIR/run.log + DIR/qcounts through verdict() offline;
#                  starts no helper/ffmpeg, takes no lock, writes nothing
#
# Safety guards (exit 1 unless --force):
#   * another pcm2blackhole is already running. The menu-bar app's helper writes
#     the same "soundcore Work" virtual microphone, so two writers mix two
#     streams and the queue / readback numbers stop describing this run. A
#     second helper that appears during the run aborts it too (checked every 5 s
#     by watch_helpers).
#   * the device name is not "soundcore Work": the script would play a long
#     440 Hz tone into an unrelated output. Non-default devices are bench-only.
#
# Preconditions: ffmpeg with -readrate and -readrate_initial_burst (probed from
# `ffmpeg -h full`, then a 0.05 s lavfi sine smoke run); an executable helper; a
# helper newer than main.swift / BridgePolicy.swift / BridgeSelfTest.swift /
# AudioProcessor.swift / DriftResampler.swift
# when it lives in this directory (a stale binary is refused); "$DEVICE" present
# in `system_profiler SPAudioDataType`; and a helper that rejects
# `--parent-pid 0` with "[Bridge] bad --parent-pid value". That probe is what
# separates the current parser (the --parent-pid branch, which exits before
# findAudioDevice(named:)) from an old binary that treats unknown options as
# positional arguments — the last one wins as the device name, so a stale
# helper "runs" but silently drops --profile/--parent-pid and does not test the
# release path.
#
# The helper has READY_SECONDS=60 to print "pcm2blackhole ready:" after launch.
#
# When DEVICE is the default name, the installed HAL plug-in must be
# /Library/Audio/Plug-Ins/HAL/D3200Mic.driver with CFBundleIdentifier
# io.github.lionelsy.d3200mic.driver, and the legacy soundcoreWork.driver and
# AnkerMic.driver bundles must be absent. A name match in system_profiler
# proves nothing: the Bluetooth device also broadcasts "soundcore Work", and
# the earliest driver used that display name too.
#
# The D3200Mic driver must be installed (D3200Mic-Driver.pkg, or
# ./packaging/build-installer.sh). Without it the helper prints
# "device not found: soundcore Work" and exits 1. The terminal needs microphone
# permission: the readback monitor captures the device from the same process,
# and without permission it is silent, so the helper logs
# "monitor start failed" / "monitor stopped -> restart" and this script fails
# the run. --check cannot probe TCC and only prints a reminder.
#
# While it runs, helper stderr is both kept on the terminal and appended to the
# per-run log (terminal scrollback is not evidence). Expected lines:
#       [Bridge] queue=<n>ms                        every 5-6 s; near 120 ms
#       [Bridge] audio profile=shirt                at startup
#       [Bridge] audio profile=far (live)           at one-third of DURATION
#       [Bridge] audio profile=shirt (live)         at one-third + 60 s
#
# The script ends with one conclusion line:
#   ACCEPTED                    every hard rule below passed (exit 0; 1800 s only)
#   SHORT SOAK PASSED           short --duration run passed (exit 0; not acceptance)
#   BENCH ONLY (not acceptance) --force was used (exit 0)
#   FAILED (...)                at least one hard rule failed (exit 1)
# Hard failures after the audio-start marker: no-hear, drop stale backlog,
# restart engine (plus the other engine/monitor restart strings), queue max >
# 320 ms, too few queue samples, queue telemetry flat for > 15 s, a second
# pcm2blackhole, helper/tee exit != 0, ffmpeg exit not in {0,141}, elapsed <
# DURATION-5, missing ready/monitor/profile lines, a missing/duplicate marker,
# a dead watcher / stale heartbeat, or a drift-window sample outside 80-200 ms
# (or a drift window that never reaches 140 ms).
#
# A helper exit code of 0 does NOT mean the run was clean: in normal stdin use
# EOF goes through finishAfterDrain(), which sleeps 2.5 s and exit(0) even
# after a failed session. This harness uses a FIFO, gives the same 2.5 s drain,
# then terminates the helper (TERM, 2 s grace, KILL) because macOS does not
# reliably wake a DispatchSourceRead on FIFO close. Only the conclusion line
# written by verdict() counts.
#
# This script is not wired into `flutter test`; run it by hand on the deployment
# machine only. Ctrl-C stops both processes. --tcp is deliberately not covered
# (17890 belongs to the app); the parent-pid "parent dies -> helper exits" path is
# verified separately (packaging/README.md deployment section).

set -euo pipefail
cd "$(dirname "$0")"
SCRIPT_DIR="$(pwd)"

DEVICE="soundcore Work"
HELPER="./pcm2blackhole"
HELPER_EXPLICIT=0
CHECK=0
FORCE=0
DURATION=1800
SHORT=0
VERIFY_MODE=0
VERIFY_LOG_DIR=""
# Idle time before audio is fed. The helper's AVAudioEngine graph receives one
# configuration change immediately after first start on macOS 27; its existing
# watchdog re-arms both engines within ~1 s. Three seconds gives that transition
# room without materially changing the run time.
STARTUP_SETTLE=3
# Explicit readiness budget. The helper normally prints its ready line
# within a second; a slow CoreAudio start is allowed up to 60 s. The loop is
# bounded by wall clock, not by an iteration count, so per-iteration overhead
# (grep/command substitution) cannot stretch the budget.
READY_SECONDS=60
AUDIO_MARKER="== soak audio start =="

# Drift window. Replaced below after argument parsing.
DRIFT_SECONDS=300
DRIFT_SETTLE=60
DRIFT_RATE="1.0006"
DRIFT_START=0
DRIFT_ENABLED=0
DRIFT_DESC=""
RUN_ID=""
LOG=""
LOG_WRITABLE=0

# Lock. Computed before acquire_lock() runs.
LOCK_ROOT="${TMPDIR:-/tmp}"
LOCK_ROOT="${LOCK_ROOT%/}"
LOCK_DIR="$LOCK_ROOT/pcm2blackhole-soak.lock"
LOCK_HELD=0

# Run-time state referenced by cleanup()/verdict(); keep them initialized so
# `set -u` can never abort the EXIT trap (the old script had that bug class).
TMP_DIR=""
WATCH_STOP=""
WATCHER=""
HELPER_PID=""
TEE_PID=""
FFMPEG_PID=""
FFMPEG_KILLED=0
FF_STATUS_LIST=""
FFMPEG_SIGTERM=0
ABORT_FILE=""
HEARTBEAT=""
QCOUNTS=""
ELAPSED=0
helper_status=1
ff_status=0
tee_status=0
ABORTED=0
ABORT_MSG=""
WATCHER_DIED=0
HEARTBEAT_LAST=""
failures=""

# --- error handling conventions (bash 3.2 + set -euo pipefail) --------------
# Every command substitution that can exit non-zero is guarded with `|| true`.
# Failures accumulate in a string, never in an array: an empty array expanded
# under `set -u` aborts bash 3.2. No arrays are used at all.
# Match the process *name* (argv[0] basename), not the whole command line:
# pgrep -x only matches the exact name `pcm2blackhole`, so a renamed/copied
# helper (e.g. the manual `pcm2blackhole-wdtest`) was invisible and a
# second writer could still hold "soundcore Work". `comm` is the executable path,
# so `--helper /path/pcm2blackhole` in this script's own argv cannot self-match.
pgrep_pids() {
  local pid comm base
  ps -axo pid=,comm= 2>/dev/null | while read -r pid comm; do
    [ -n "$pid" ] || continue
    base="${comm##*/}"
    case "$base" in
      pcm2blackhole*) printf '%s\n' "$pid" ;;
    esac
  done || true
}
ppid_of()      { ps -o ppid= -p "$1" 2>/dev/null | tr -d ' ' || true; }
log_count()    { grep -Fc -- "$1" "$LOG" 2>/dev/null || true; }
log_count_re() { grep -Ec -- "$1" "$LOG" 2>/dev/null || true; }
# The runtime verdict must not count the deterministic engine re-arm that the
# first AVAudioEngine start triggers. Everything after this marker is the
# measured audio phase; startup is still kept in the log for evidence.
log_after_marker() {
  awk -v marker="$AUDIO_MARKER" '$0 == marker { seen = 1; next } seen' \
    "$LOG" 2>/dev/null || true
}
log_count_after_marker() { log_after_marker | grep -Fc -- "$1" || true; }
log_count_re_after_marker() { log_after_marker | grep -Ec -- "$1" || true; }
# The profile file is how the running helper is told to switch scenes. The
# helper watches the directory for renames, so the file is always replaced
# whole: a same-directory temp file plus an atomic rename. An in-place rewrite
# would let the helper read a half-written file and is not supported.
write_profile_file() {
  local tmp="$PROFILE_FILE.tmp.$$"
  printf '{"profile":"%s"}\n' "$1" > "$tmp"
  mv -f "$tmp" "$PROFILE_FILE"
}
# One pass over the log for the watcher: the number of queue= samples after the
# audio marker and the latest value. The value is empty before the first sample
# so the watcher never fabricates a 0 ms reading.
queue_tick() {
  log_after_marker | awk '
    /queue=/ && !/ms ->/ {
      n++
      split($0, a, "queue=")
      v = a[2] + 0
    }
    END { printf "%d %s\n", n + 0, (n > 0 ? v : "") }
  '
}
fail() { failures="${failures}$1
"; }
# Every RESULT: line goes to stdout and, during a real run, to the per-run log.
# --check/--verify-log leave LOG_WRITABLE=0 so they never write anywhere.
result_line() {
  if [ "${LOG_WRITABLE:-0}" -eq 1 ]; then
    printf '%s\n' "$*" | tee -a "$LOG" || true
  else
    printf '%s\n' "$*"
  fi
}

# TERM, 2 s grace, KILL. Used for the helper on every exit path and for the
# current ffmpeg segment from cleanup(). Plain `kill -TERM` + wait can leave a
# wedged helper/ffmpeg behind a FIFO.
stop_ffmpeg() {
  local i
  [ -n "${FFMPEG_PID:-}" ] || return 0
  kill -0 "$FFMPEG_PID" 2>/dev/null || return 0
  FFMPEG_KILLED=1
  kill -TERM "$FFMPEG_PID" 2>/dev/null || true
  i=0
  while [ "$i" -lt 8 ]; do
    kill -0 "$FFMPEG_PID" 2>/dev/null || return 0
    sleep 0.25
    i=$(( i + 1 ))
  done
  kill -KILL "$FFMPEG_PID" 2>/dev/null || true
  return 0
}
stop_helper() {
  local i
  [ -n "${HELPER_PID:-}" ] || return 0
  kill -0 "$HELPER_PID" 2>/dev/null || return 0
  kill -TERM "$HELPER_PID" 2>/dev/null || true
  i=0
  while [ "$i" -lt 8 ]; do
    kill -0 "$HELPER_PID" 2>/dev/null || return 0
    sleep 0.25
    i=$(( i + 1 ))
  done
  kill -KILL "$HELPER_PID" 2>/dev/null || true
  return 0
}

release_lock() {
  local owner
  [ "${LOCK_HELD:-0}" -eq 1 ] || return 0
  owner="$(cat "$LOCK_DIR/pid" 2>/dev/null | tr -dc '0-9' || true)"
  if [ "$owner" = "$$" ]; then
    rm -rf "$LOCK_DIR" 2>/dev/null || true
  fi
  LOCK_HELD=0
  return 0
}

acquire_lock() {
  local owner mtime now age attempt
  attempt=0
  while [ "$attempt" -lt 2 ]; do
    if mkdir "$LOCK_DIR" 2>/dev/null; then
      printf '%s\n' "$$" > "$LOCK_DIR/pid" 2>/dev/null || true
      LOCK_HELD=1
      return 0
    fi
    owner="$(cat "$LOCK_DIR/pid" 2>/dev/null | tr -dc '0-9' || true)"
    if [ -n "$owner" ] && kill -0 "$owner" 2>/dev/null; then
      echo "REFUSED: another soak is already running (pid $owner); lock: $LOCK_DIR" >&2
      echo "  concurrent runs write the same \"$DEVICE\" and invalidate both results." >&2
      return 1
    fi
    now="$(date +%s)"
    mtime="$(stat -f %m "$LOCK_DIR" 2>/dev/null || true)"
    mtime="${mtime:-0}"
    case "$mtime" in
      ''|*[!0-9]*) mtime=0 ;;
    esac
    age=$(( now - mtime ))
    # TOCTOU: a lock directory created a moment ago may not have its pid file
    # yet. Treat that window as busy; only an older pid-less lock is stale.
    if [ -z "$owner" ] && [ "$mtime" -gt 0 ] && [ "$age" -lt 60 ]; then
      echo "REFUSED: soak lock $LOCK_DIR has no readable pid and is ${age}s old (<60s); another run may be starting." >&2
      return 1
    fi
    echo "WARN: removing stale soak lock $LOCK_DIR (pid=${owner:-unreadable}, age=${age}s)" >&2
    rm -rf "$LOCK_DIR" 2>/dev/null || true
    attempt=$(( attempt + 1 ))
  done
  echo "REFUSED: could not acquire soak lock $LOCK_DIR" >&2
  return 1
}

cleanup() {
  [ -n "${WATCH_STOP:-}" ] && : > "$WATCH_STOP" 2>/dev/null || true
  [ -n "${WATCHER:-}" ] && kill "$WATCHER" 2>/dev/null || true
  stop_ffmpeg
  stop_helper
  [ -n "${TEE_PID:-}" ] && kill "$TEE_PID" 2>/dev/null || true
  release_lock
  [ -n "${TMP_DIR:-}" ] && rm -rf "$TMP_DIR" 2>/dev/null || true
  return 0
}
trap cleanup EXIT
trap 'exit 130' INT TERM

usage() {
  cat <<'EOF'
usage: ./soak-30m.sh [--check] [--force] [--duration SECONDS] [--helper PATH]
                     [--verify-log DIR] ["Device Name"]
  default device: soundcore Work; plays 1800 s of 440 Hz (48 kHz mono PCM16)
  helper args:    --profile shirt --profile-file <tmp JSON> --parent-pid $$
  log:            bridge/soak-30m-<UTC>-<DURATION>s[-force].log
                  (bridge/soak-30m.log is a symlink to the newest run)
  startup:        helper runs idle for 3 s before the measured audio phase;
                  it has 60 s to print "pcm2blackhole ready:"
  drift window:   default 1800 s run: 300 s at -readrate 1.0006 starting at
                  DURATION*2/5, judged on [start+60 s, start+300 s]
  --check    validate preconditions only (ffmpeg capabilities, helper, device,
             helper args); play nothing and take no lock
  --duration N
             run N seconds (default 1800); N < 1800 prints SHORT SOAK PASSED,
             not the 30-minute acceptance result
  --force    bypass the concurrent-helper and non-default-device guards; a forced
             run is reported as bench-only and is never an acceptance result
  --verify-log DIR
             replay DIR/run.log + DIR/qcounts through the same verdict offline;
             the run header's duration/short/force keys decide the bounds;
             ELAPSED comes from the run-meta line, or the last qcounts line;
             restores exit codes/abort/watcher/heartbeat recorded in run-meta
             and soak-abort, and honors an existing RESULT: FAILED line;
             starts no helper/ffmpeg, takes no lock, writes nothing
  final line is one of: ACCEPTED (exit 0) / SHORT SOAK PASSED (exit 0) /
                        BENCH ONLY (exit 0) / FAILED (exit 1)
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --check)
      CHECK=1
      ;;
    --force)
      FORCE=1
      ;;
    --verify-log)
      if [ "$#" -lt 2 ]; then
        echo "--verify-log needs a DIR" >&2
        exit 2
      fi
      VERIFY_LOG_DIR="$2"
      VERIFY_MODE=1
      shift
      ;;
    --verify-log=*)
      VERIFY_LOG_DIR="${1#--verify-log=}"
      VERIFY_MODE=1
      ;;
    --duration)
      if [ "$#" -lt 2 ]; then
        echo "--duration needs SECONDS" >&2
        exit 2
      fi
      DURATION="$2"
      shift
      ;;
    --duration=*)
      DURATION="${1#--duration=}"
      ;;
    --helper)
      if [ "$#" -lt 2 ]; then
        echo "--helper needs a PATH" >&2
        exit 2
      fi
      HELPER="$2"
      HELPER_EXPLICIT=1
      shift
      ;;
    --helper=*)
      HELPER="${1#--helper=}"
      HELPER_EXPLICIT=1
      ;;
    -*)
      echo "unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [ "$#" -gt 1 ]; then
        echo "unexpected extra argument: $1" >&2
        usage >&2
        exit 2
      fi
      DEVICE="$1"
      ;;
  esac
  shift
done

case "$DURATION" in
  ''|*[!0-9]*)
    echo "--duration must be an integer number of seconds" >&2
    exit 2
    ;;
esac
if [ "$DURATION" -lt 60 ] || [ "$DURATION" -gt 1800 ]; then
  echo "--duration must be between 60 and 1800 seconds" >&2
  exit 2
fi
if [ "$DURATION" -lt 1800 ]; then
  SHORT=1
fi
if [ "$VERIFY_MODE" -eq 1 ]; then
  if [ -z "$VERIFY_LOG_DIR" ]; then
    echo "--verify-log needs a non-empty DIR" >&2
    exit 2
  fi
  if [ "$CHECK" -eq 1 ]; then
    echo "--check and --verify-log cannot be combined" >&2
    exit 2
  fi
  if [ "$FORCE" -eq 1 ]; then
    echo "--force cannot be combined with --verify-log" >&2
    exit 2
  fi
fi
# --verify-log replay: the run header records the planned duration and the
# short/force flags, and they decide every bound below. The header is eight
# lines with `duration=` on the fifth, so read that line and never the first
# one. A missing or unreadable header keeps the command-line defaults.
if [ "$VERIFY_MODE" -eq 1 ] && [ -f "$VERIFY_LOG_DIR/run.log" ]; then
  header_line="$(grep -m1 '^duration=' "$VERIFY_LOG_DIR/run.log" 2>/dev/null || true)"
  case "$header_line" in
    duration=*)
      for tok in $header_line; do
        case "$tok" in
          duration=*s)
            header_duration="${tok#duration=}"
            header_duration="${header_duration%s}"
            case "$header_duration" in
              ''|*[!0-9]*) ;;
              *) DURATION="$header_duration" ;;
            esac
            ;;
          short=0) SHORT=0 ;;
          short=1) SHORT=1 ;;
          force=0) FORCE=0 ;;
          force=1) FORCE=1 ;;
        esac
      done
      ;;
    *)
      echo "WARN: no duration= line in $VERIFY_LOG_DIR/run.log; replaying with the defaults (${DURATION}s)" >&2
      ;;
  esac
fi
PROFILE_SWITCH_1=$(( DURATION / 3 ))
PROFILE_SWITCH_2=$(( PROFILE_SWITCH_1 + 60 ))
if [ "$PROFILE_SWITCH_2" -ge "$DURATION" ]; then
  PROFILE_SWITCH_2=$(( DURATION - 10 ))
fi
MIN_ELAPSED=$(( DURATION - 5 ))

# Drift window: start at 2/5 of the run, keep 300 s. Skipped when the run is
# short or the window would not fit (DURATION 900 is the first that fits).
DRIFT_START=$(( DURATION * 2 / 5 ))
if [ "$DURATION" -ge 900 ] && [ $(( DRIFT_START + DRIFT_SECONDS )) -le "$DURATION" ]; then
  DRIFT_ENABLED=1
  DRIFT_DESC="start=${DRIFT_START}s duration=${DRIFT_SECONDS}s rate=${DRIFT_RATE} window=$(( DRIFT_START + DRIFT_SETTLE ))-$(( DRIFT_START + DRIFT_SECONDS ))s"
else
  DRIFT_DESC="skipped (DURATION=${DURATION}s < 900 or window does not fit)"
fi

RUN_UTC="$(date -u +%Y%m%dT%H%M%SZ)"
if [ "$FORCE" -eq 1 ]; then
  RUN_SUFFIX="-force"
else
  RUN_SUFFIX=""
fi
RUN_ID="${RUN_UTC}-${DURATION}s${RUN_SUFFIX}"
LOG="$SCRIPT_DIR/soak-30m-${RUN_ID}.log"

# --- verdict ----------------------------------------------------------------
# Top-level function with a fixed name: anything that reads this script as
# text (a log reader, a grep, a later gate) expects the conclusion strings to
# live in this function. Keep the name, the column-0 definition and the
# closing brace at column 0. Do not put those strings in usage() or comments.
verdict() {
  local c n rest qstats qmax qn qmean min_samples span hb_last
  local profile_start profile_far profile_back ready_count monitor_count
  local marker_count startup_lines drift_start drift_end drift_stats
  local drift_n drift_bad drift_last drift_mean prior_failure

  if [ "$ABORTED" -eq 1 ]; then
    fail "second pcm2blackhole appeared: ${ABORT_MSG:-unknown pid}"
  fi
  if [ "$helper_status" -ne 0 ]; then
    fail "pcm2blackhole exited ${helper_status}"
    echo "  'device not found: ${DEVICE}' -> install the D3200Mic driver first." >&2
    echo "  'engine start failed' -> the device exists but CoreAudio refused to start it." >&2
  fi
  if [ "$tee_status" -ne 0 ]; then
    fail "tee exited ${tee_status} (log incomplete)"
  fi
  case "$ff_status" in
    0) ;;
    141)
      echo "note: ffmpeg exited 141 (SIGPIPE); expected only when the helper stopped reading first." >&2
      ;;
    *)
      fail "ffmpeg exited ${ff_status}"
      ;;
  esac
  if [ "$WATCHER_DIED" -eq 1 ]; then
    fail "concurrent-helper watcher died (watchdog not enforced)"
  fi
  # A replay must not overturn a failure conclusion the run already wrote.
  if [ "$VERIFY_MODE" -eq 1 ]; then
    prior_failure="$(grep -m1 '^RESULT: FAILED' "$LOG" 2>/dev/null || true)"
    if [ -n "$prior_failure" ]; then
      fail "run log already recorded failure: ${prior_failure}"
    fi
  fi

  echo "== soak verdict inputs =="
  echo "log: $LOG"
  echo "elapsed: ${ELAPSED}s (required >= ${MIN_ELAPSED})"
  echo "exit codes: ffmpeg=${ff_status} helper=${helper_status} tee=${tee_status}"
  if [ "$ABORTED" -eq 1 ]; then
    echo "abort: ${ABORT_MSG:-unknown}"
  else
    echo "abort: none"
  fi

  # The start-up phase is deliberately excluded from the runtime failure scan.
  # Keep it visible so the log can still prove what happened before audio.
  marker_count="$(log_count "$AUDIO_MARKER")"
  marker_count="${marker_count:-0}"
  startup_lines="$(awk -v marker="$AUDIO_MARKER" '$0 == marker { exit } { n++ } END { print n + 0 }' "$LOG" 2>/dev/null || true)"
  startup_lines="${startup_lines:-0}"
  echo "audio marker: ${marker_count} (startup log lines before it: ${startup_lines})"
  if [ "$marker_count" -ne 1 ]; then
    fail "audio-start marker count ${marker_count} != 1 (verdict boundary invalid)"
  fi

  # Any of these strings after the marker means the measured run was not clean,
  # regardless of exit codes. The same strings before the marker are the
  # deterministic AVAudioEngine start-up re-arm and are not runtime failures.
  for c in "no-hear" "drop stale backlog" "restart engine" \
           "engine not running -> restart" "no render time -> restart" \
           "render stalled -> restart" "engine stopped -> restart" \
           "engine restart failed" "configuration change -> restarting engine" \
           "monitor start failed" "monitor stopped -> restart"; do
    n="$(log_count_after_marker "$c")"
    n="${n:-0}"
    printf 'log[%s] after audio start = %s\n' "$c" "$n"
    if [ "$n" -gt 0 ]; then
      fail "log contains \"$c\" after audio start (${n}x)"
      # A sandboxed or unauthorized readback monitor is silent. This hint does
      # not change the FAIL, it only points at the usual cause.
      case "$c" in
        "no-hear"|"monitor start failed")
          echo "  hint: the readback monitor needs terminal microphone permission (System Settings > Privacy & Security > Microphone); without it this FAIL is expected. --check cannot probe TCC." >&2
          ;;
      esac
    fi
  done

  # queue= lines are emitted by a 1 s Timer with a >= 5 s threshold in
  # bridge/main.swift, so the real spacing is 5-6 s (up to ~6.2 s under load);
  # never assume exactly one line per 5 s.
  qstats="$(log_after_marker | grep -F 'queue=' | grep -Fv -- 'ms ->' \
    | awk -F'queue=' '{split($2,a,"ms"); v=a[1]+0; if (v>max) max=v; n++; sum+=v} END{if (n>0) printf "%d %d %.0f\n", max, n, sum/n; else print "0 0 0"}' || true)"
  qstats="${qstats:-0 0 0}"
  qmax="${qstats%% *}"
  rest="${qstats#* }"
  qn="${rest%% *}"
  qmean="${rest#* }"
  min_samples=$(( ELAPSED / 7 - 3 ))
  if [ "$min_samples" -lt 1 ]; then
    min_samples=1
  fi
  echo "queue: samples=${qn} max=${qmax}ms mean=${qmean}ms min-samples=${min_samples}"
  if [ "$qmax" -gt 320 ]; then
    fail "queue max ${qmax}ms > 320ms"
  fi
  if [ "$qn" -lt "$min_samples" ]; then
    fail "queue log mostly missing (${qn} samples < ${min_samples})"
  fi

  # Drift window: the third QCOUNTS column is the latest queue ms at
  # each 5 s watcher sample. Judge only after the settle period so the first
  # 60 s of the ramp (which may still be below 80 ms) is not a false red.
  if [ "$DRIFT_ENABLED" -eq 1 ]; then
    drift_start=$(( DRIFT_START + DRIFT_SETTLE ))
    drift_end=$(( DRIFT_START + DRIFT_SECONDS ))
    drift_stats="$(awk -v s="$drift_start" -v e="$drift_end" '
      NF >= 3 {
        t = $1 + 0; v = $3 + 0
        if (t >= s && t <= e) {
          n++; sum += v; last = v
          if (v < 80 || v > 200) bad++
        }
      }
      END { printf "%d %d %d %.0f\n", n + 0, bad + 0, last + 0, (n > 0 ? sum / n : 0) }
    ' "$QCOUNTS" 2>/dev/null || true)"
    drift_stats="${drift_stats:-0 0 0 0}"
    drift_n=""; drift_bad=""; drift_last=""; drift_mean=""
    read -r drift_n drift_bad drift_last drift_mean <<< "$drift_stats" || true
    drift_n="${drift_n:-0}"
    drift_bad="${drift_bad:-0}"
    drift_last="${drift_last:-0}"
    drift_mean="${drift_mean:-0}"
    echo "drift window: ${drift_start}-${drift_end}s samples=${drift_n} bad=${drift_bad} last=${drift_last}ms mean=${drift_mean}ms (require n>=20, every 80-200, last>=140)"
    if [ "$drift_n" -lt 20 ]; then
      fail "drift window ${drift_start}-${drift_end}s has too few queue samples (${drift_n} < 20)"
    else
      if [ "$drift_bad" -gt 0 ]; then
        fail "drift window queue outside 80-200ms (${drift_bad}/${drift_n} samples)"
      fi
      if [ "$drift_last" -lt 140 ]; then
        fail "drift window did not settle at >= 140ms (last=${drift_last}ms)"
      fi
    fi
  else
    echo "drift window: ${DRIFT_DESC}"
  fi

  # Queue telemetry liveness: longest wall-clock span with a non-growing counter.
  # Sampled every 5 s, so spans are quantised in 5 s steps; failing at >15 s
  # needs at least four unchanged samples in a row (a ~20 s detection floor).
  # A frozen counter still passes the sample rate check above; this is the check
  # that catches it.
  span=""
  if [ -s "$QCOUNTS" ]; then
    span="$(awk 'NR==1{prev=$2;last_change=$1;maxspan=0;next}{if($2!=prev){last_change=$1;prev=$2}else{span=$1-last_change;if(span>maxspan)maxspan=span}}END{print maxspan+0}' "$QCOUNTS" 2>/dev/null || true)"
  fi
  span="${span:-0}"
  if [ "$ELAPSED" -ge 30 ]; then
    echo "queue telemetry: max no-growth span=${span}s (fail if > 15s)"
    if [ "$span" -gt 15 ]; then
      fail "queue telemetry stalled ${span}s (> 15s)"
    fi
  else
    echo "queue telemetry: max no-growth span=${span}s (skipped: run under 30s)"
  fi

  # Anchored EREs: the startup line is exactly "audio profile=shirt"; the live
  # switches carry " (live)". A substring search would count both twice.
  profile_start="$(log_count_re '^\[Bridge\] audio profile=shirt$')"
  profile_start="${profile_start:-0}"
  profile_far="$(log_count_re_after_marker '^\[Bridge\] audio profile=far \(live\)$')"
  profile_far="${profile_far:-0}"
  profile_back="$(log_count_re_after_marker '^\[Bridge\] audio profile=shirt \(live\)$')"
  profile_back="${profile_back:-0}"
  ready_count="$(log_count 'pcm2blackhole ready:')"
  ready_count="${ready_count:-0}"
  monitor_count="$(log_count '[Bridge] monitor listening on')"
  monitor_count="${monitor_count:-0}"
  echo "profile lines: start(shirt)=${profile_start} far(live)=${profile_far} shirt(live)=${profile_back}"
  echo "positive lines: ready=${ready_count} monitor-listening=${monitor_count}"
  if [ "$profile_start" -lt 1 ]; then
    fail "missing startup line: [Bridge] audio profile=shirt"
  fi
  if [ "$profile_far" -lt 1 ]; then
    fail "missing live switch: [Bridge] audio profile=far (live)"
  fi
  if [ "$profile_back" -lt 1 ]; then
    fail "missing live switch back: [Bridge] audio profile=shirt (live)"
  fi
  if [ "$ready_count" -lt 1 ]; then
    fail "missing pcm2blackhole ready line"
  fi
  if [ "$monitor_count" -lt 1 ]; then
    fail "missing [Bridge] monitor listening line"
  fi

  # The watcher must have run to the end. Skip on abort: it returned by design
  # and the abort itself already fails the run. --verify-log has no live
  # watcher; it checks recorded heartbeat evidence when the log or DIR carries
  # any and stays compatible with legacy/synthetic logs that carry none.
  if [ "$ABORTED" -eq 1 ]; then
    if [ "$VERIFY_MODE" -eq 1 ]; then
      echo "watcher heartbeat: skipped (--verify-log; run aborted)"
    fi
  elif [ "$VERIFY_MODE" -eq 0 ]; then
    hb_last=""
    if [ -s "$HEARTBEAT" ]; then
      hb_last="$(tail -n 1 "$HEARTBEAT" 2>/dev/null | tr -dc '0-9' || true)"
    fi
    hb_last="${hb_last:-0}"
    echo "watcher heartbeat last=${hb_last}s"
    if [ "$hb_last" -lt $(( ELAPSED - 15 )) ]; then
      fail "watcher heartbeat stopped at ${hb_last}s (elapsed ${ELAPSED}s)"
    fi
  else
    hb_last=""
    if [ -n "$HEARTBEAT_LAST" ]; then
      hb_last="$HEARTBEAT_LAST"
    elif [ -f "$HEARTBEAT" ]; then
      hb_last="$(tail -n 1 "$HEARTBEAT" 2>/dev/null | tr -dc '0-9' || true)"
      hb_last="${hb_last:-0}"
    fi
    if [ -n "$hb_last" ]; then
      echo "watcher heartbeat last=${hb_last}s"
      if [ "$hb_last" -lt $(( ELAPSED - 15 )) ]; then
        fail "watcher heartbeat stopped at ${hb_last}s (elapsed ${ELAPSED}s)"
      fi
    else
      echo "watcher heartbeat: skipped (--verify-log)"
    fi
  fi

  if [ "$ELAPSED" -lt "$MIN_ELAPSED" ]; then
    fail "only ${ELAPSED}s elapsed (expected ${DURATION}s)"
  fi

  echo "== soak result =="
  if [ -n "$failures" ]; then
    printf '%s' "$failures" | sed 's/^/  - /'
    result_line "RESULT: FAILED ($(printf '%s' "$failures" | tr '\n' ';' | sed 's/;$//; s/;/; /g'))"
    return 1
  fi
  if [ "$FORCE" -eq 1 ]; then
    result_line "RESULT: BENCH ONLY (not acceptance)"
    echo "  --force was used; this run is never an acceptance result."
    return 0
  fi
  if [ "$SHORT" -eq 1 ]; then
    result_line "RESULT: SHORT SOAK PASSED (not 30-minute acceptance)"
    echo "  ${DURATION}s < 1800s; run the default 30-minute soak for release acceptance."
    return 0
  fi
  result_line "RESULT: ACCEPTED"
  return 0
}

# --- offline replay --------------------------------------------------------
# Runs before every ffmpeg/helper/device precondition: replaying a log needs
# none of them and must not take the lock or touch the files in DIR.
if [ "$VERIFY_MODE" -eq 1 ]; then
  if [ ! -d "$VERIFY_LOG_DIR" ]; then
    echo "REFUSED: --verify-log DIR not found: $VERIFY_LOG_DIR" >&2
    exit 1
  fi
  LOG="$VERIFY_LOG_DIR/run.log"
  if [ ! -f "$LOG" ]; then
    echo "REFUSED: --verify-log needs $LOG" >&2
    exit 1
  fi
  QCOUNTS="$VERIFY_LOG_DIR/qcounts"
  if [ ! -f "$QCOUNTS" ]; then
    echo "WARN: $QCOUNTS missing; the drift window cannot be verified" >&2
    QCOUNTS=/dev/null
  fi
  ABORT_FILE="$VERIFY_LOG_DIR/abort"
  HEARTBEAT="$VERIFY_LOG_DIR/heartbeat"
  WATCH_STOP=""
  TMP_DIR=""
  LOG_WRITABLE=0
  ABORTED=0
  ABORT_MSG=""
  WATCHER_DIED=0
  HEARTBEAT_LAST=""
  helper_status=0
  ff_status=0
  tee_status=0
  AUDIO_SECONDS=0
  # ELAPSED: prefer the machine-readable run-meta line, which is written from
  # the same clock the run ended on. Only a log without it falls back to the
  # last qcounts sample, which can lag the run by one sampling interval.
  ELAPSED=""
  ELAPSED_SOURCE="qcounts"
  run_meta_line="$(grep -m1 '^run-meta:' "$LOG" 2>/dev/null || true)"
  if [ -n "$run_meta_line" ]; then
    meta_ff="unset"
    meta_helper="unset"
    meta_tee="unset"
    meta_aborted="unset"
    meta_watcher="unset"
    meta_hb="unset"
    for tok in $run_meta_line; do
      case "$tok" in
        elapsed=*)
          ELAPSED="${tok#elapsed=}"
          ELAPSED="${ELAPSED%s}"
          ;;
        audio_seconds=*)
          AUDIO_SECONDS="${tok#audio_seconds=}"
          AUDIO_SECONDS="${AUDIO_SECONDS%s}"
          ;;
        ffmpeg_exit=*) meta_ff="${tok#ffmpeg_exit=}" ;;
        helper_exit=*) meta_helper="${tok#helper_exit=}" ;;
        tee_exit=*) meta_tee="${tok#tee_exit=}" ;;
        aborted=*) meta_aborted="${tok#aborted=}" ;;
        watcher_died=*) meta_watcher="${tok#watcher_died=}" ;;
        heartbeat=*)
          meta_hb="${tok#heartbeat=}"
          meta_hb="${meta_hb%s}"
          ;;
      esac
    done
    case "$ELAPSED" in
      ''|*[!0-9]*) ELAPSED="" ;;
    esac
    case "$AUDIO_SECONDS" in
      ''|*[!0-9]*) AUDIO_SECONDS="" ;;
    esac
    if [ -n "$ELAPSED" ]; then
      ELAPSED_SOURCE="run-meta"
    fi
    # Terminal-state fields are optional (legacy logs only carry elapsed and
    # audio_seconds), but a present field must parse cleanly: anything else is
    # fail-closed evidence and must never be treated as a healthy default.
    if [ "$meta_ff" != "unset" ]; then
      case "$meta_ff" in
        ''|*[!0-9]*)
          fail "malformed run-meta field ffmpeg_exit='${meta_ff}'"
          ff_status=1
          ;;
        *) ff_status="$meta_ff" ;;
      esac
    fi
    if [ "$meta_helper" != "unset" ]; then
      case "$meta_helper" in
        ''|*[!0-9]*)
          fail "malformed run-meta field helper_exit='${meta_helper}'"
          helper_status=1
          ;;
        *) helper_status="$meta_helper" ;;
      esac
    fi
    if [ "$meta_tee" != "unset" ]; then
      case "$meta_tee" in
        ''|*[!0-9]*)
          fail "malformed run-meta field tee_exit='${meta_tee}'"
          tee_status=1
          ;;
        *) tee_status="$meta_tee" ;;
      esac
    fi
    if [ "$meta_aborted" != "unset" ]; then
      case "$meta_aborted" in
        0) ABORTED=0 ;;
        1) ABORTED=1 ;;
        *)
          fail "malformed run-meta field aborted='${meta_aborted}'"
          ABORTED=1
          ;;
      esac
    fi
    if [ "$meta_watcher" != "unset" ]; then
      case "$meta_watcher" in
        0) WATCHER_DIED=0 ;;
        1) WATCHER_DIED=1 ;;
        *)
          fail "malformed run-meta field watcher_died='${meta_watcher}'"
          WATCHER_DIED=1
          ;;
      esac
    fi
    if [ "$meta_hb" != "unset" ]; then
      case "$meta_hb" in
        ''|*[!0-9]*)
          fail "malformed run-meta field heartbeat='${meta_hb}'"
          HEARTBEAT_LAST=0
          ;;
        *) HEARTBEAT_LAST="$meta_hb" ;;
      esac
    fi
  fi
  if [ -z "$ELAPSED" ]; then
    ELAPSED="$(awk 'NF { last = $1 + 0 } END { print last + 0 }' "$QCOUNTS" 2>/dev/null || true)"
    ELAPSED="${ELAPSED:-0}"
  fi
  if [ -z "$AUDIO_SECONDS" ]; then
    AUDIO_SECONDS="$ELAPSED"
  fi
  # Abort evidence survives in the log (soak-abort line with the watcher
  # message) and in DIR/abort when the directory was kept. A non-empty abort
  # file message takes precedence over the logged one.
  abort_log_line="$(grep -m1 '^soak-abort:' "$LOG" 2>/dev/null || true)"
  if [ -n "$abort_log_line" ]; then
    ABORTED=1
    ABORT_MSG="${abort_log_line#soak-abort:}"
    ABORT_MSG="${ABORT_MSG# }"
  fi
  if [ -f "$ABORT_FILE" ]; then
    ABORTED=1
    abort_file_msg="$(cat "$ABORT_FILE" 2>/dev/null || true)"
    if [ -n "$abort_file_msg" ]; then
      ABORT_MSG="$abort_file_msg"
    fi
  fi
  echo "== verify-log replay: $VERIFY_LOG_DIR =="
  echo "run.log: $LOG"
  echo "qcounts: $QCOUNTS (ELAPSED=${ELAPSED}s from ${ELAPSED_SOURCE})"
  echo "drift: $DRIFT_DESC"
  if verdict; then
    exit 0
  else
    exit 1
  fi
fi

# --- ffmpeg preconditions --------------------------------------------------
if ! command -v ffmpeg >/dev/null 2>&1; then
  echo "ffmpeg not found; install it (e.g. brew install ffmpeg) and retry." >&2
  exit 1
fi
# Capture the help once and match it in the shell. A `... | grep -q` pipeline
# under pipefail can fail on SIGPIPE when grep exits early (see the
# system_profiler block below for the same pit).
FFMPEG_HELP="$(ffmpeg -hide_banner -h full 2>/dev/null || true)"
FFMPEG_MISSING=""
case "$FFMPEG_HELP" in
  *readrate_initial_burst*) ;;
  *) FFMPEG_MISSING="readrate_initial_burst" ;;
esac
case "$FFMPEG_HELP" in
  *"-readrate "*) ;;
  *) FFMPEG_MISSING="${FFMPEG_MISSING:+$FFMPEG_MISSING, }readrate" ;;
esac
if [ -n "$FFMPEG_MISSING" ]; then
  echo "REFUSED: ffmpeg lacks required option(s): $FFMPEG_MISSING" >&2
  echo "  the soak needs -readrate/-readrate_initial_burst for the drift window; update ffmpeg." >&2
  exit 1
fi
# The option text alone does not prove the build can render the source we feed.
if ! ffmpeg -nostdin -hide_banner -loglevel error \
    -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=0.05" \
    -ac 1 -ar 48000 -f null - >/dev/null 2>&1; then
  echo "REFUSED: ffmpeg cannot render the 48 kHz lavfi sine (capability smoke failed)." >&2
  exit 1
fi

if [ ! -x "$HELPER" ]; then
  echo "helper not executable: $HELPER" >&2
  if [ "$HELPER_EXPLICIT" -eq 0 ]; then
    echo "build it from the current source first (needs Xcode command line tools):" >&2
    echo "  swiftc -swift-version 5 -o pcm2blackhole main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift -framework AVFoundation -framework CoreAudio" >&2
    echo "or test a packaged helper:" >&2
    echo "  --helper \"/Applications/D3200 Bridge.app/Contents/Resources/pcm2blackhole\"" >&2
  fi
  exit 1
fi
HELPER_DIR="$(cd "$(dirname "$HELPER")" && pwd)"
HELPER="$HELPER_DIR/$(basename "$HELPER")"

# A helper built here must postdate the sources it claims to test. The packaged
# binary (--helper .../Contents/Resources/pcm2blackhole) is exempt: its build
# time is recorded by the installer, not by these files.
if [ "$HELPER_DIR" = "$SCRIPT_DIR" ]; then
  stale=""
  for src in main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift; do
    if [ "$src" -nt "$HELPER" ]; then
      stale="$stale $src"
    fi
  done
  if [ -n "$stale" ]; then
    echo "REFUSED: $HELPER is older than:$stale" >&2
    echo "  a stale binary does not match the source; rebuild it:" >&2
    echo "    swiftc -swift-version 5 -o pcm2blackhole main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift -framework AVFoundation -framework CoreAudio" >&2
    echo "  or test the packaged helper instead:" >&2
    echo "    --helper \"/Applications/D3200 Bridge.app/Contents/Resources/pcm2blackhole\"" >&2
    exit 1
  fi
fi

# --- driver identity gate ---------------------------------------------------
# The virtual microphone and the Bluetooth device share the name "soundcore
# Work", and the earliest driver used the same display name. Decide identity by
# HAL bundle file name and bundle identifier only; never by display name.
HAL_DIR="/Library/Audio/Plug-Ins/HAL"
DRIVER_BUNDLE="$HAL_DIR/D3200Mic.driver"
DRIVER_ID="io.github.lionelsy.d3200mic.driver"
if [ "$DEVICE" = "soundcore Work" ]; then
  legacy=""
  if [ -e "$HAL_DIR/soundcoreWork.driver" ] || [ -L "$HAL_DIR/soundcoreWork.driver" ]; then
    legacy="soundcoreWork.driver"
  fi
  if [ -e "$HAL_DIR/AnkerMic.driver" ] || [ -L "$HAL_DIR/AnkerMic.driver" ]; then
    legacy="${legacy:+$legacy and }AnkerMic.driver"
  fi
  if [ -n "$legacy" ]; then
    echo "REFUSED: legacy HAL driver(s) present in $HAL_DIR: $legacy" >&2
    echo "  a legacy bundle may coexist with D3200Mic.driver and publish a stale virtual microphone." >&2
    echo "  the earliest one even reuses the same display name and UID, so a name match proves nothing." >&2
    echo "  remove legacy bundles by bundle file name and bundle ID, never by display name." >&2
    echo "  run the project uninstaller with --legacy as root, then restart CoreAudio (the installer/uninstaller does this)." >&2
    exit 1
  fi
  if [ ! -d "$DRIVER_BUNDLE" ]; then
    echo "REFUSED: $DRIVER_BUNDLE is not installed." >&2
    echo "  install D3200Mic-Driver.pkg (or ./packaging/build-installer.sh) and restart CoreAudio." >&2
    exit 1
  fi
  # Only a zero plutil exit yields an ID: macOS 14/15 print a missing-key
  # error to STDOUT, which `|| true` would report as the installed bundle ID.
  installed_id="$(plutil -extract CFBundleIdentifier raw -o - "$DRIVER_BUNDLE/Contents/Info.plist" 2>/dev/null)" \
    || installed_id=""
  if [ "$installed_id" != "$DRIVER_ID" ]; then
    echo "REFUSED: $DRIVER_BUNDLE has CFBundleIdentifier \"${installed_id:-<unreadable>}\", expected $DRIVER_ID." >&2
    echo "  reinstall the driver from this repository; do not rename or re-sign a legacy bundle." >&2
    exit 1
  fi
fi

# The device must exist before anything is played. Capture the profiler
# output first and match it in the shell — piping into `grep -q` under pipefail
# can fail on SIGPIPE when grep exits early.
audio_hw="$(system_profiler SPAudioDataType 2>/dev/null || true)"
case "$audio_hw" in
  *"$DEVICE"*)
    ;;
  *)
    echo "REFUSED: \"$DEVICE\" not found in system_profiler SPAudioDataType." >&2
    echo "  install the D3200Mic driver (D3200Mic-Driver.pkg) and restart CoreAudio." >&2
    echo "  this run would otherwise play ${DURATION} s of 440 Hz into whatever device opens." >&2
    exit 1
    ;;
esac

if [ "$DEVICE" != "soundcore Work" ]; then
  if [ "$FORCE" -eq 0 ]; then
    echo "REFUSED: \"$DEVICE\" is not the soundcore Work virtual microphone." >&2
    echo "  this run would play 1800 s of 440 Hz into an unrelated output device." >&2
    echo "  pass --force only for bench debugging; never use it for soak acceptance." >&2
    exit 1
  fi
  echo "WARN: --force: playing 1800 s of 440 Hz into \"$DEVICE\" (not the soundcore Work virtual microphone)." >&2
fi

# The helper must be the current parser. `--parent-pid 0` is rejected
# by the --parent-pid branch, strictly before findAudioDevice(named:), so this
# probe never opens the audio device. An old helper treats the flag as a
# positional argument and silently drops it (plus --profile), which is exactly
# the mix this soak must not accept as release evidence.
probe="$("$HELPER" --parent-pid 0 </dev/null 2>&1 || true)"
case "$probe" in
  *"bad --parent-pid value"*)
    ;;
  *)
    echo "REFUSED: helper does not reject --parent-pid (stale binary?): $HELPER" >&2
    printf '  probe output: %s\n' "${probe:-<empty>}" >&2
    echo "  rebuild from current source, or point --helper at the packaged app helper." >&2
    exit 1
    ;;
esac

# pgrep_pids matches by executable basename and accepts renamed helpers
# (pcm2blackhole-wdtest, a copied package helper, …). It does not scan the
# command line, so this script's own `--helper .../pcm2blackhole` cannot
# self-match.
BASELINE_PIDS="$(pgrep_pids)"
BASELINE=" $(printf '%s' "$BASELINE_PIDS" | tr '\n' ' ') "
if [ -n "$BASELINE_PIDS" ]; then
  if [ "$FORCE" -eq 0 ]; then
    echo "REFUSED: pcm2blackhole is already running; it may be writing \"soundcore Work\" too:" >&2
    printf '  pid %s\n' $BASELINE_PIDS >&2
    echo "  quit the menu-bar app and stop any other soak, or pass --force." >&2
    echo "  with two writers an ACCEPTED result here would not be a valid soak." >&2
    exit 1
  fi
  echo "WARN: --force: other pcm2blackhole processes are running:" >&2
  printf '  pid %s\n' $BASELINE_PIDS >&2
  echo "WARN: two writers on one device make any result from this run invalid." >&2
fi

if [ "$CHECK" -eq 1 ]; then
  echo "CHECK OK: helper=$HELPER device=\"$DEVICE\" force=$FORCE duration=${DURATION}s"
  echo "CHECK: \"$DEVICE\" present in system_profiler SPAudioDataType"
  if [ "$DEVICE" = "soundcore Work" ]; then
    echo "CHECK: HAL identity: $DRIVER_BUNDLE has $DRIVER_ID; no legacy bundles"
  fi
  echo "CHECK: helper rejects --parent-pid 0 (current parser, before findAudioDevice)"
  echo "CHECK: helper args: --profile shirt --profile-file <tmp JSON> --parent-pid \$\$"
  echo "CHECK: ffmpeg has -readrate/-readrate_initial_burst; 0.05s lavfi sine OK"
  echo "CHECK: profile hot switch: far at ${PROFILE_SWITCH_1}s, shirt at ${PROFILE_SWITCH_2}s"
  echo "CHECK: startup settle: ${STARTUP_SETTLE}s idle; ready budget ${READY_SECONDS}s"
  if [ "$DRIFT_ENABLED" -eq 1 ]; then
    echo "CHECK: drift window: ${DRIFT_DESC}; assert every sample 80-200ms, last>=140ms"
  else
    echo "CHECK: drift window: ${DRIFT_DESC}"
  fi
  echo "CHECK: lock: $LOCK_DIR (a real run takes it; --check does not)"
  echo "CHECK: log: $LOG"
  echo "CHECK: TCC/microphone permission NOT probed; without terminal microphone permission the readback monitor is silent and the run fails"
  echo "CHECK: preconditions passed; nothing was played."
  exit 0
fi

# A real run takes the per-machine lock. --check and --verify-log already
# exited above, so they never take it and never truncate a log.
if ! acquire_lock; then
  exit 1
fi

# --- run context -----------------------------------------------------------
# Every variable is initialized explicitly: `set -u` plus an unset WATCHER used
# to abort the script on the first trap.
TMP_DIR="$(mktemp -d -t soak30m.XXXXXX)"
PROFILE_FILE="$TMP_DIR/profile.json"
# A failed initial write is harmless: the helper starts on its default profile
# and the watcher's first switch writes the file again.
write_profile_file shirt || true
ABORT_FILE="$TMP_DIR/abort"
WATCH_STOP="$TMP_DIR/stop"
HEARTBEAT="$TMP_DIR/heartbeat"
QCOUNTS="$TMP_DIR/qcounts"
: > "$HEARTBEAT"
: > "$QCOUNTS"
MAIN_PID=$$
START_EPOCH="$(date +%s)"
WATCHER=""
HELPER_PID=""
TEE_PID=""
FFMPEG_PID=""
FFMPEG_KILLED=0
FF_STATUS_LIST=""
FFMPEG_SIGTERM=0

# Truncate only this run's unique log, then record the run header. Older
# runs keep their own files. bridge/soak-30m.log is a relative symlink to this
# run for older tooling; the unique file is the evidence.
: > "$LOG"
{
  printf '== soak run %s ==\n' "$RUN_ID"
  printf 'started=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'helper=%s\n' "$HELPER"
  printf 'device=%s\n' "$DEVICE"
  printf 'duration=%ss short=%s force=%s\n' "$DURATION" "$SHORT" "$FORCE"
  printf 'drift=%s\n' "$DRIFT_DESC"
  printf 'profile-switch=%ss,%ss\n' "$PROFILE_SWITCH_1" "$PROFILE_SWITCH_2"
  printf 'pid=%s\n' "$$"
} >> "$LOG"
LOG_WRITABLE=1
if ln -sfn "$(basename "$LOG")" "$SCRIPT_DIR/soak-30m.log" 2>/dev/null; then
  echo "log: $LOG (bridge/soak-30m.log -> $(basename "$LOG"))"
else
  echo "WARN: could not update bridge/soak-30m.log symlink; use $LOG" >&2
  echo "log: $LOG"
fi

# Poll for a second helper and drive the profile hot switch. Written as a
# function because bash 3.2 only allows `local` inside a function. Only cheap,
# non-blocking commands are allowed here (pgrep/ps/kill/printf/date/grep/tr/
# awk/tail/sleep, all `|| true`): system_profiler, ffmpeg, the helper, or
# anything that can stall for >1 s would break the heartbeat and be reported as
# a dead watcher.
watch_helpers() {
  local switched_far=0 switched_back=0 pids p ours extra now elapsed n f q prev_n=0
  set +e
  while [ ! -f "$WATCH_STOP" ]; do
    sleep 5
    [ -f "$WATCH_STOP" ] && break
    now=$(date +%s)
    elapsed=$((now - START_EPOCH))
    printf '%s\n' "$elapsed" >> "$HEARTBEAT"
    read -r n q <<< "$(queue_tick)"
    n="${n:-0}"
    if [ "$n" -gt "$prev_n" ] && [ -n "$q" ]; then
      printf '%s %s %s\n' "$elapsed" "$n" "$q" >> "$QCOUNTS"
    else
      printf '%s %s\n' "$elapsed" "$n" >> "$QCOUNTS"
    fi
    prev_n=$n
    pids="$(pgrep_pids)"
    ours=""
    extra=""
    for p in $pids; do
      case " $BASELINE " in *" $p "*) continue ;; esac
      if [ "$(ppid_of "$p")" = "$MAIN_PID" ]; then
        ours="$p"
      else
        extra="$p"
      fi
    done
    if [ -n "$extra" ]; then
      printf 'second pcm2blackhole appeared: pid %s (ours=%s)\n' "$extra" "${ours:-?}" > "$ABORT_FILE"
      [ -n "$ours" ] && kill -TERM "$ours" 2>/dev/null
      for f in $(pgrep -P "$MAIN_PID" -x ffmpeg 2>/dev/null || true); do
        kill -TERM "$f" 2>/dev/null || true
      done
      return
    fi
    if [ "$elapsed" -ge "$PROFILE_SWITCH_1" ] && [ "$switched_far" -eq 0 ]; then
      write_profile_file far
      switched_far=1
    fi
    if [ "$elapsed" -ge "$PROFILE_SWITCH_2" ] && [ "$switched_back" -eq 0 ]; then
      write_profile_file shirt
      switched_back=1
    fi
  done
}

echo "== ${DURATION}s soak: 440 Hz / 48 kHz / mono PCM16 -> \"$DEVICE\" =="
echo "helper: $HELPER"
echo "helper args: --profile shirt --profile-file $PROFILE_FILE --parent-pid $MAIN_PID \"$DEVICE\""
echo "log: $LOG (helper stderr, also on this terminal)"
echo "expected PCM: $(( DURATION * 96000 )) bytes (~$(( DURATION * 96000 / 1024 / 1024 )) MB at 96000 B/s) over ${DURATION} s"
echo "profile hot switch: far at ${PROFILE_SWITCH_1} s, shirt at ${PROFILE_SWITCH_2} s"
if [ "$DRIFT_ENABLED" -eq 1 ]; then
  echo "drift window: ${DRIFT_START}-$(( DRIFT_START + DRIFT_SECONDS )) s at -readrate ${DRIFT_RATE} (judged from +${DRIFT_SETTLE}s)"
else
  echo "drift window: ${DRIFT_DESC}"
fi
echo "startup settle: ${STARTUP_SETTLE}s idle before measured audio; ready budget ${READY_SECONDS}s"
echo "this is a deployment check, not CI; Ctrl-C aborts both processes."
if [ "$SHORT" -eq 1 ]; then
  echo "NOTE: short run (${DURATION}s < 1800s): result is a smoke test, not 30-minute acceptance."
fi
echo

# The helper is started first, reading PCM from a FIFO that stays open but empty.
# It is a direct child of this shell, so watch_helpers can tell it apart from a
# second pcm2blackhole by PPID. Its stderr goes through a second FIFO to tee:
# ordinary pipelines put the helper in a subshell and break that PPID check.
PCM_FIFO="$TMP_DIR/pcm.fifo"
ERR_FIFO="$TMP_DIR/stderr.fifo"
mkfifo "$PCM_FIFO" "$ERR_FIFO"

tee -a "$LOG" < "$ERR_FIFO" >&2 &
TEE_PID=$!

# One physical line: GATE_CONTRACT pins "$HELPER" + all release args together.
"$HELPER" --profile shirt --profile-file "$PROFILE_FILE" --parent-pid "$$" "$DEVICE" < "$PCM_FIFO" 2> "$ERR_FIFO" &
HELPER_PID=$!

# Opening the writer unblocks the helper's stdin and keeps the FIFO open until
# the measured audio phase ends; closing fd 3 is what sends EOF.
exec 3>"$PCM_FIFO"

# Wait for the helper to prove it found the device and started its engines.
# READY_SECONDS is the explicit wall-clock budget (60 s).
READY_COUNT=0
ready_deadline=$(( $(date +%s) + READY_SECONDS ))
while :; do
  READY_COUNT="$(log_count 'pcm2blackhole ready:')"
  READY_COUNT="${READY_COUNT:-0}"
  [ "$READY_COUNT" -ge 1 ] && break
  if ! kill -0 "$HELPER_PID" 2>/dev/null; then
    break
  fi
  [ "$(date +%s)" -ge "$ready_deadline" ] && break
  sleep 1
done
if [ "$READY_COUNT" -lt 1 ]; then
  echo "ERROR: helper did not become ready within ${READY_SECONDS}s; see $LOG" >&2
  set +e
  exec 3>&-
  stop_helper
  wait "$HELPER_PID" 2>/dev/null
  helper_status=$?
  wait "$TEE_PID" 2>/dev/null
  set -e
  result_line "RESULT: FAILED (helper did not become ready; helper exit=${helper_status:-1})"
  exit 1
fi

# Let the one-time AVAudioEngine configuration change run its course before the
# measured phase. The helper's own watchdog re-arms output and monitor here.
sleep "$STARTUP_SETTLE"

if ! kill -0 "$HELPER_PID" 2>/dev/null; then
  echo "ERROR: helper exited during startup; see $LOG" >&2
  set +e
  exec 3>&-
  stop_helper
  wait "$HELPER_PID" 2>/dev/null
  helper_status=$?
  wait "$TEE_PID" 2>/dev/null
  set -e
  result_line "RESULT: FAILED (helper exited ${helper_status:-1} during startup)"
  exit 1
fi

# Everything after this marker is the measured audio phase. A restart string
# before it is the deterministic startup re-arm; after it, it is a failure.
printf '%s\n' "$AUDIO_MARKER" >> "$LOG"
START_EPOCH="$(date +%s)"
# 3>&- is required: the watcher must not inherit the PCM FIFO writer, or the
# helper never sees EOF after ffmpeg exits and the script hangs in wait.
watch_helpers 3>&- &
WATCHER=$!

# `-re` is deliberate: without it ffmpeg pushes the whole run as fast as the
# pipe accepts it, which triggers the >2 s stale-tail drop and the 320 ms queue
# jump. That would measure burst handling, not real-time stability.
# `-readrate_initial_burst 0.001` suppresses ffmpeg's own ~0.25 s generator
# burst, which is not device input and would otherwise trip the queue jump on
# the first sample. `-nostdin` keeps ffmpeg from consuming the terminal's stdin.
# Each segment runs in the background so cleanup() can TERM/KILL the current
# one; the status is collected with wait.
run_segment() {
  local secs="$1" rate="$2" st
  ffmpeg -nostdin -hide_banner -loglevel error -re \
    -readrate "$rate" -readrate_initial_burst 0.001 \
    -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=${secs}" \
    -ac 1 -ar 48000 -f s16le - >&3 2>/dev/null &
  FFMPEG_PID=$!
  wait "$FFMPEG_PID"
  st=$?
  FFMPEG_PID=""
  FF_STATUS_LIST="${FF_STATUS_LIST} ${st}"
  return 0
}

set +e
AUDIO_START="$(date +%s)"
if [ "$DRIFT_ENABLED" -eq 1 ]; then
  echo "audio segment 1: 0-${DRIFT_START}s at -readrate 1"
  run_segment "$DRIFT_START" "1"
  # The watcher aborts by TERMing the helper and this segment's ffmpeg; do not
  # start another segment after that (it would play into a dead helper).
  if [ ! -f "$ABORT_FILE" ]; then
    echo "audio segment 2: ${DRIFT_START}-$(( DRIFT_START + DRIFT_SECONDS ))s at -readrate ${DRIFT_RATE} (drift window)"
    run_segment "$DRIFT_SECONDS" "$DRIFT_RATE"
  fi
  if [ ! -f "$ABORT_FILE" ]; then
    echo "audio segment 3: $(( DRIFT_START + DRIFT_SECONDS ))-${DURATION}s at -readrate 1"
    run_segment "$(( DURATION - DRIFT_START - DRIFT_SECONDS ))" "1"
  fi
else
  echo "audio: 0-${DURATION}s at -readrate 1 (drift window skipped)"
  run_segment "$DURATION" "1"
fi
AUDIO_SECONDS=$(( $(date +%s) - AUDIO_START ))

# One failed middle segment must not be masked by a successful last one. A 143
# is remembered separately: it is only normalized below when this run aborted
# (the watcher TERMs ffmpeg) or cleanup killed the current segment.
ff_status=0
FFMPEG_SIGTERM=0
for st in $FF_STATUS_LIST; do
  if [ "$st" -eq 0 ]; then
    continue
  fi
  if [ "$st" -eq 143 ]; then
    FFMPEG_SIGTERM=1
    continue
  fi
  if [ "$ff_status" -eq 0 ]; then
    ff_status="$st"
  fi
done
exec 3>&-
# Closing a FIFO does not reliably wake the helper's DispatchSourceRead on
# macOS (the same binary exits correctly on a pipe EOF). Give the already
# scheduled audio the same 2.5 s finishAfterDrain would, then terminate the
# helper deliberately: TERM, up to 2 s grace, then KILL. A crash before this
# point still yields its real exit status; only our own SIGTERM is normalized
# to 0 (a KILL after the grace is reported as a failed helper).
sleep 2.5
if kill -0 "$HELPER_PID" 2>/dev/null; then
  stop_helper
  wait "$HELPER_PID"
  helper_status=$?
  case "$helper_status" in
    143|0) helper_status=0 ;;
  esac
else
  wait "$HELPER_PID"
  helper_status=$?
fi
wait "$TEE_PID"
tee_status=$?
set -e
helper_status="${helper_status:-1}"
tee_status="${tee_status:-1}"

ELAPSED=$(( $(date +%s) - START_EPOCH ))

# Pre-read the abort marker before probing the watcher: a watcher that aborted
# returned by design, and its exit must not be reported as a dead watcher.
ABORTED=0
ABORT_MSG=""
if [ -f "$ABORT_FILE" ]; then
  ABORTED=1
  ABORT_MSG="$(cat "$ABORT_FILE" 2>/dev/null || true)"
fi

if [ "$ABORTED" -eq 0 ]; then
  if [ -n "$WATCHER" ]; then
    if ! kill -0 "$WATCHER" 2>/dev/null; then
      # It may have written the abort marker and returned in the last moment.
      if [ -f "$ABORT_FILE" ]; then
        ABORTED=1
        ABORT_MSG="$(cat "$ABORT_FILE" 2>/dev/null || true)"
      else
        WATCHER_DIED=1
      fi
    fi
  fi
fi
: > "$WATCH_STOP" 2>/dev/null || true
if [ -n "$WATCHER" ]; then
  wait "$WATCHER" 2>/dev/null || true
fi
# Re-read after the watcher is gone: an abort in its last sampling window must
# still fail the run.
if [ -f "$ABORT_FILE" ]; then
  ABORTED=1
  ABORT_MSG="$(cat "$ABORT_FILE" 2>/dev/null || true)"
fi

# 143 from ffmpeg is only expected when we aborted (the watcher TERMs it) or
# cleanup killed the current segment. Anything else is a real anomaly and must
# fail the run, not be silently normalized.
if [ "$ff_status" -eq 0 ] && [ "$FFMPEG_SIGTERM" -eq 1 ] && [ "$ABORTED" -eq 0 ] && [ "$FFMPEG_KILLED" -eq 0 ]; then
  ff_status=143
fi

# Persist the terminal state before verdict so --verify-log restores the same
# inputs after TMP_DIR is cleaned up: a soak-abort line carries the abort
# message, and run-meta extends the original elapsed/audio_seconds pair with
# the recorded exit codes, abort/watcher state and last watcher heartbeat.
if [ "$ABORTED" -eq 1 ]; then
  abort_log_msg="$(printf '%s' "${ABORT_MSG:-unknown}" | tr '\n' ' ' | tr -d '\r')"
  [ -n "$abort_log_msg" ] || abort_log_msg="unknown"
  printf 'soak-abort: %s\n' "$abort_log_msg" >> "$LOG"
fi
HEARTBEAT_LAST=""
if [ -s "$HEARTBEAT" ]; then
  HEARTBEAT_LAST="$(tail -n 1 "$HEARTBEAT" 2>/dev/null | tr -dc '0-9' || true)"
fi
HEARTBEAT_LAST="${HEARTBEAT_LAST:-0}"
printf 'run-meta: elapsed=%ss audio_seconds=%ss ffmpeg_exit=%s helper_exit=%s tee_exit=%s aborted=%s watcher_died=%s heartbeat=%ss\n' \
  "$ELAPSED" "$AUDIO_SECONDS" "$ff_status" "$helper_status" "$tee_status" "$ABORTED" "$WATCHER_DIED" "$HEARTBEAT_LAST" >> "$LOG"

echo
echo "== ended after ${ELAPSED}s (audio ${AUDIO_SECONDS}s): ffmpeg exit=${ff_status} helper exit=${helper_status} tee exit=${tee_status} =="

if verdict; then
  exit 0
else
  exit 1
fi
