#!/bin/bash
# Connects to D3200 Bridge's PCM tap and plays it into the
# "soundcore Work" virtual audio device.
#
# Single writer: the menu-bar app always starts its own helper, and two
# helpers writing the same virtual microphone mix two streams. This script
# therefore refuses to start while another pcm2blackhole is already running,
# refuses again before every retry (including after a backoff sleep), and stops
# its own helper if a second one shows up while it runs.
#
# Usage: ./start-bridge.sh [port] [device-name]
set -uo pipefail
cd "$(dirname "$0")"

PORT="${1:-17890}"
DEVICE="${2:-soundcore Work}"

# A helper that stayed up at least this long counts as a successful session, so
# the retry budget covers start-up failures rather than every reconnect. A
# session shorter than this cannot be told apart from a failure, so debugging
# with repeated short sessions does consume the budget; the budget is finite,
# so that never turns into a tight restart loop.
HEALTHY_SECONDS=10
MAX_FAILURES="${MAX_FAILURES:-30}"
BACKOFF_MAX="${BACKOFF_MAX:-8}"
SCAN_INTERVAL=5

if [ ! -x ./pcm2blackhole ]; then
  echo "pcm2blackhole missing; build it with:"
  echo "  swiftc -swift-version 5 -o pcm2blackhole main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift -framework AVFoundation -framework CoreAudio"
  exit 1
fi

# Every pcm2blackhole process except this script and its own helper, one pid
# per line. Matched by argv[0] basename, so a renamed or copied helper (and the
# packaged app path with spaces) is found; the full command line is never
# matched, so this script's own arguments cannot self-match.
scan_helpers() {
  if [ -n "${BRIDGE_HELPER_SCAN:-}" ]; then
    sh -c "$BRIDGE_HELPER_SCAN"
    return 0
  fi
  local pid comm base
  ps -axo pid=,comm= 2>/dev/null | while read -r pid comm; do
    [ -n "$pid" ] || continue
    base="${comm##*/}"
    case "$base" in
      pcm2blackhole*) ;;
      *) continue ;;
    esac
    if [ "$pid" = "$$" ]; then
      continue
    fi
    if [ -n "${HELPER_PID:-}" ] && [ "$pid" = "$HELPER_PID" ]; then
      continue
    fi
    printf '%s\n' "$pid"
  done || true
}

# Scan before every launch, including the retry after a backoff sleep: a helper
# that appeared while this script was waiting must not be joined by a second
# writer.
launch_helper() {
  local running pid
  running="$(scan_helpers)"
  if [ -n "$running" ]; then
    pid="$(printf '%s\n' "$running" | head -n 1)"
    echo "refusing to start: another pcm2blackhole is already running (pid $pid)" >&2
    echo "  two helpers writing \"$DEVICE\" mix two streams; quit the app or the other helper first." >&2
    exit 1
  fi
  # -d: don't read stdin (a pipe that immediately EOFs would half-close the
  # socket and make the app drop us). Restart to pick up the next app run.
  #
  # A named pipe connects nc to the helper while exposing both pids: with
  # `nc ... | helper &` bash only reports the last pipeline member, so a tap
  # client that stays idle after the helper dies would leak one connection per
  # retry. With a fifo, stop_helper can terminate the client as well.
  rm -f "$FIFO"
  if ! mkfifo "$FIFO"; then
    echo "could not create the helper input pipe at $FIFO" >&2
    exit 1
  fi
  ./pcm2blackhole "$DEVICE" < "$FIFO" &
  HELPER_PID=$!
  nc -d 127.0.0.1 "$PORT" > "$FIFO" &
  NC_PID=$!
}

stop_pid() {
  local pid i
  pid="${1:-}"
  [ -n "$pid" ] || return 0
  kill -0 "$pid" 2>/dev/null || return 0
  kill -TERM "$pid" 2>/dev/null || true
  i=0
  while [ "$i" -lt 20 ]; do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
    i=$(( i + 1 ))
  done
  kill -KILL "$pid" 2>/dev/null || true
  return 0
}

stop_helper() {
  stop_pid "${HELPER_PID:-}"
  stop_pid "${NC_PID:-}"
  HELPER_PID=""
  NC_PID=""
  return 0
}

cleanup() {
  stop_helper
  if [ -n "${FIFO:-}" ]; then
    rm -f "$FIFO" 2>/dev/null || true
  fi
  return 0
}
trap cleanup EXIT
trap 'exit 1' INT TERM

HELPER_PID=""
NC_PID=""
FIFO="${TMPDIR:-/tmp}/pcm2blackhole.$$.fifo"
failures=0
echo "Waiting for D3200 Bridge on 127.0.0.1:$PORT ..." >&2
while :; do
  launch_helper
  started="$(date +%s)"
  # The helper and its nc client are separate processes, so watching the
  # helper pid never blocks on a lingering tap connection. Once the helper
  # exits, terminate the client too before deciding whether the session was
  # healthy: an idle nc would otherwise stay connected to the app's tap and
  # accumulate across failed sessions. The exit status is not used: the
  # survival time below decides whether the session was a failure.
  while :; do
    if ! kill -0 "$HELPER_PID" 2>/dev/null; then
      break
    fi
    sleep "$SCAN_INTERVAL"
    if ! kill -0 "$HELPER_PID" 2>/dev/null; then
      break
    fi
    extra="$(scan_helpers)"
    if [ -n "$extra" ]; then
      pid="$(printf '%s\n' "$extra" | head -n 1)"
      echo "another pcm2blackhole appeared (pid $pid); stopping this helper" >&2
      stop_helper
      exit 1
    fi
  done
  stop_helper
  if [ $(( $(date +%s) - started )) -ge "$HEALTHY_SECONDS" ]; then
    failures=0
    continue
  fi
  failures=$(( failures + 1 ))
  if [ "$failures" -ge "$MAX_FAILURES" ]; then
    echo "giving up after $failures consecutive failures (max $MAX_FAILURES)" >&2
    echo "  check the app's tap (port $PORT), this device (\"$DEVICE\") and the helper output." >&2
    exit 1
  fi
  delay=$(( 2 ** (failures - 1) ))
  if [ "$delay" -gt "$BACKOFF_MAX" ]; then
    delay="$BACKOFF_MAX"
  fi
  sleep "$delay"
done
