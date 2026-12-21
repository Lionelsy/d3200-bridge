#!/bin/bash
# Offline regression for bridge/start-bridge.sh: every failed session must
# reap the nc client it opened against the PCM tap.
#
# When the app's tap accepts the connection but sends no PCM bytes, nc blocks
# on the socket instead of exiting on EPIPE. If the helper dies during
# start-up, the retry loop must stop that idle nc client before launching the
# next attempt; otherwise one connection per failure stays behind after the
# script gives up. This test stubs nc (logs its pid, ignores stdin, stays up
# until signalled) and pcm2blackhole (logs its pid and exits immediately), runs
# start-bridge.sh with the helper-scan seam on port 0, and asserts that no nc
# client survives after the script exits.
#
# Everything runs in a mktemp directory; the repository is only read. No real
# network, tap port, helper binary or audio device is touched. Stub processes
# are terminated by the trap on exit.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SRC="$ROOT/bridge/start-bridge.sh"
FAILS=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAILS=$(( FAILS + 1 )); }

if [ ! -f "$SRC" ]; then
  echo "START-BRIDGE-NC-CLEANUP: FAILED (bridge/start-bridge.sh missing)"
  exit 1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/start-bridge-nc.XXXXXX")"
SB="$WORK/sb"
BIN="$WORK/bin"
NC_LOG="$WORK/nc.log"
HELPER_LOG="$WORK/helper.log"
mkdir -p "$SB" "$BIN"
cp "$SRC" "$SB/start-bridge.sh"

cleanup() {
  if [ -f "$NC_LOG" ]; then
    local _tag p _rest
    while read -r _tag p _rest; do
      [ -n "${p:-}" ] && kill -TERM "$p" 2>/dev/null || true
    done < "$NC_LOG"
    command sleep 0.3
    while read -r _tag p _rest; do
      [ -n "${p:-}" ] && kill -KILL "$p" 2>/dev/null || true
    done < "$NC_LOG"
  fi
  rm -rf "$WORK" 2>/dev/null || true
  return 0
}
trap cleanup EXIT INT TERM

cat > "$SB/pcm2blackhole" <<'STUB_HELPER'
#!/bin/bash
printf 'helper %s %s\n' "$$" "$*" >> "$HELPER_LOG"
# Wait briefly until this attempt's nc stub has started and logged its pid so
# stop_helper tests reaping a live idle nc client rather than racing bash init.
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
exit 0
STUB_HELPER
chmod +x "$SB/pcm2blackhole"

# Models an idle tap client: never reads stdin, stays connected until told to
# stop.
cat > "$BIN/nc" <<'STUB_NC'
#!/bin/bash
trap 'exit 0' TERM
printf 'nc %s %s\n' "$$" "$*" >> "$NC_LOG"
while :; do command sleep 0.2; done
STUB_NC
chmod +x "$BIN/nc"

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

: > "$NC_LOG"
: > "$HELPER_LOG"
run_bounded 45 "$WORK/out" \
  env PATH="$BIN:$PATH" \
  BRIDGE_HELPER_SCAN=true \
  HELPER_LOG="$HELPER_LOG" \
  NC_LOG="$NC_LOG" \
  MAX_FAILURES=2 \
  BACKOFF_MAX=1 \
  bash "$SB/start-bridge.sh" 0
rc=$?

if [ "$rc" -eq 1 ] && grep -Fq 'giving up after 2 consecutive failures' "$WORK/out"; then
  ok "start-bridge gave up after 2 consecutive failures"
else
  bad "start-bridge did not give up after 2 failures (exit $rc)"
  sed -n '1,10p' "$WORK/out" >&2
fi
helper_launches="$(grep -c '^helper ' "$HELPER_LOG" || true)"
nc_launches="$(grep -c '^nc ' "$NC_LOG" || true)"
if [ "$helper_launches" -eq 2 ]; then
  ok "helper launched exactly twice"
else
  bad "helper launched $helper_launches times, expected exactly 2"
fi
if [ "$nc_launches" -eq 2 ]; then
  ok "nc launched exactly twice"
else
  bad "nc launched $nc_launches times, expected exactly 2"
fi

# Give a TERM-handling stub a moment to finish exiting if cleanup killed it.
command sleep 0.5

alive=0
alive_pids=""
while read -r _tag p _rest; do
  [ -n "${p:-}" ] || continue
  if kill -0 "$p" 2>/dev/null; then
    alive=$(( alive + 1 ))
    alive_pids="$alive_pids $p"
    printf 'LINGERING nc: pid=%s cmd=%s\n' "$p" \
      "$(ps -o args= -p "$p" 2>/dev/null | tr -d '\n')"
  fi
done < "$NC_LOG"
if [ "$alive" -eq 0 ]; then
  ok "no nc client left running after start-bridge exited"
else
  bad "$alive nc client(s) still alive after start-bridge exited ($alive_pids )"
fi

if [ "$FAILS" -eq 0 ]; then
  echo "START-BRIDGE-NC-CLEANUP: PASS"
  exit 0
fi
echo "START-BRIDGE-NC-CLEANUP: FAILED ($FAILS)"
exit 1
