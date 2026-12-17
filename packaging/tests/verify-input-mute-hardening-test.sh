#!/bin/bash
# Behaviour tests for verify-input-mute.sh hardening:
#   - with_timeout kills the whole command tree on timeout and never leaks its
#     watcher sleep;
#   - ffmpeg_audio_index anchors the device name at the end of the line;
#   - write_state_file never overwrites a pending state file, replaces
#     completed files atomically, keeps mode 0600 and preserves the old file on
#     failure without leaving .tmp files;
#   - the run lock tolerates a fresh acquiring window, reclaims stale locks,
#     serializes stale reclaim through $LOCK_DIR.reclaim, never steals a fresh
#     or live reclaim, and recovers dead/no-owner stale reclaims.
#
# All functions are lifted verbatim from packaging/verify-input-mute.sh and run
# in throwaway temp directories; no audio device or system setting is touched.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
VIM="$ROOT/packaging/verify-input-mute.sh"
[ -f "$VIM" ] || { echo "missing verify-input-mute.sh: $VIM" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/verify-input-mute-hardening-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

extract_func() { # <name>
  awk -v fn="$1" '
    $0 ~ "^" fn "\\(\\) \\{" { flag=1 }
    flag { print }
    flag && /^\}$/ { exit }
  ' "$VIM"
}

FUNCS="$WORK/vim-funcs.sh"
: > "$FUNCS"
for fn in \
  kill_tree with_timeout ffmpeg_audio_index \
  state_file_completed write_state_file \
  read_lock_pid lock_owner_is_live lock_dir_age write_lock_pid new_lock_token \
  reclaim_owner_field write_reclaim_owner release_reclaim acquire_reclaim \
  acquire_run_lock release_run_lock; do
  body="$(extract_func "$fn")"
  if [ -z "$body" ]; then
    echo "cannot extract $fn from verify-input-mute.sh" >&2
    exit 2
  fi
  printf '%s\n\n' "$body" >> "$FUNCS"
done

# Static expectations in the script.
CASES=$((CASES + 1))
if grep -qF 'LOCK_GRACE="${LOCK_GRACE:-5}"' "$VIM" \
   && grep -qF 'RECLAIM_GRACE="${RECLAIM_GRACE:-5}"' "$VIM"; then
  ok "lock and reclaim grace defaults are 5 seconds"
else
  bad "lock/reclaim grace defaults changed"
fi

CASES=$((CASES + 1))
stale_block="$(awk '
  /if \[ "\$still_stale" -eq 1 \]; then/ { flag=1 }
  flag { print }
  flag && /^    fi$/ { exit }
' "$VIM")"
if grep -qF 'stale_lock_dest="$LOCK_DIR.discard.$$.$tries"' "$VIM" \
   && printf '%s\n' "$stale_block" | grep -qF 'if mv "$LOCK_DIR" "$stale_lock_dest"' \
   && ! printf '%s\n' "$stale_block" | grep -qF 'rm -rf -- "$LOCK_DIR"'; then
  ok "stale lock removal is an atomic move, never a blind rm of a fresh lock"
else
  bad "stale lock removal can still delete a concurrent fresh lock"
fi

# ---- 1. with_timeout ---------------------------------------------------------
CASES=$((CASES + 1))
set +e
( . "$FUNCS"; with_timeout 5 sh -c 'exit 0' )
rc_fast0=$?
( . "$FUNCS"; with_timeout 5 sh -c 'exit 7' )
rc_fast7=$?
set -e
if [ "$rc_fast0" -eq 0 ] && [ "$rc_fast7" -eq 7 ]; then
  ok "with_timeout returns the command exit status for fast commands"
else
  bad "with_timeout returned $rc_fast0/$rc_fast7 instead of 0/7"
fi

# A sleep stub logs every sleep PID so leftover watcher/command sleeps are
# detectable after with_timeout returns.
SLEEP_STUB="$WORK/sleepbin"
mkdir -p "$SLEEP_STUB"
cat > "$SLEEP_STUB/sleep" <<'EOF'
#!/bin/bash
printf '%s %s\n' "$$" "$*" >> "${SLEEP_LOG:?}"
exec /bin/sleep "$@"
EOF
chmod +x "$SLEEP_STUB/sleep"

all_dead() { # <logfile>
  local log="$1" pid i alive
  [ -f "$log" ] || return 0
  while IFS=' ' read -r pid _; do
    [ -n "$pid" ] || continue
    alive=1
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
      if ! kill -0 "$pid" 2>/dev/null; then
        alive=0
        break
      fi
      /bin/sleep 0.05
    done
    if [ "$alive" -eq 1 ]; then
      echo "      still alive: $pid" >&2
      return 1
    fi
  done < "$log"
  return 0
}

FAST_LOG="$WORK/sleep-fast.log"
rm -f "$FAST_LOG"
CASES=$((CASES + 1))
set +e
(
  export PATH="$SLEEP_STUB:$PATH" SLEEP_LOG="$FAST_LOG"
  . "$FUNCS"
  with_timeout 5 sh -c 'sleep 0.1; exit 0'
)
rc_fast=$?
set -e
if [ "$rc_fast" -eq 0 ] && all_dead "$FAST_LOG"; then
  ok "with_timeout fast path leaves no watcher/command sleep behind"
else
  bad "with_timeout fast path returned $rc_fast or leaked a sleep process"
  cat "$FAST_LOG" 2>/dev/null | sed 's/^/      /' || true
fi

TO_LOG="$WORK/sleep-timeout.log"
rm -f "$TO_LOG"
CHILD_PIDFILE="$WORK/timeout-child.pid"
rm -f "$CHILD_PIDFILE"
CASES=$((CASES + 1))
set +e
(
  export PATH="$SLEEP_STUB:$PATH" SLEEP_LOG="$TO_LOG"
  . "$FUNCS"
  with_timeout 1 sh -c 'sleep 30 & echo $! > "$1"; wait' _ "$CHILD_PIDFILE"
)
rc_timeout=$?
set -e
child_pid="$(cat "$CHILD_PIDFILE" 2>/dev/null || true)"
if [ "$rc_timeout" -ne 0 ] && [ -n "$child_pid" ] \
   && ! kill -0 "$child_pid" 2>/dev/null \
   && all_dead "$TO_LOG"; then
  ok "with_timeout timeout kills the command tree (background sleep) and watcher sleep"
else
  bad "with_timeout timeout left processes alive (rc=$rc_timeout child='${child_pid:-}')"
  cat "$TO_LOG" 2>/dev/null | sed 's/^/      /' || true
fi

# ---- 2. ffmpeg_audio_index line-end anchoring --------------------------------
FF_STUB="$WORK/ffbin"
mkdir -p "$FF_STUB"
cat > "$FF_STUB/ffmpeg" <<'EOF'
#!/bin/bash
if [ "${FFMPEG_MODE:-exact}" = "exact" ]; then
  cat >&2 <<'LIST'
[AVFoundation indev @ 0x1] AVFoundation video devices:
[AVFoundation indev @ 0x1] [0] FaceTime HD Camera
[AVFoundation indev @ 0x1] AVFoundation audio devices:
[AVFoundation indev @ 0x1] [1] soundcore Work 2
[AVFoundation indev @ 0x1] [2] soundcore Work
[AVFoundation indev @ 0x1] [3] soundcore Works
LIST
else
  cat >&2 <<'LIST'
[AVFoundation indev @ 0x1] AVFoundation audio devices:
[AVFoundation indev @ 0x1] [1] soundcore Work 2
[AVFoundation indev @ 0x1] [3] soundcore Works
LIST
fi
exit 0
EOF
chmod +x "$FF_STUB/ffmpeg"

CASES=$((CASES + 1))
set +e
idx_out="$( ( export PATH="$FF_STUB:$PATH" FFMPEG_MODE=exact; . "$FUNCS"; ffmpeg_audio_index "soundcore Work" ) )"
idx_rc=$?
set -e
if [ "$idx_rc" -eq 0 ] && [ "$idx_out" = "2" ]; then
  ok "ffmpeg_audio_index selects the exact 'soundcore Work' index (2), ignoring Work 2 / Works"
else
  bad "ffmpeg_audio_index picked '${idx_out:-}' (rc=$idx_rc); expected 2"
fi

CASES=$((CASES + 1))
set +e
idx_out2="$( ( export PATH="$FF_STUB:$PATH" FFMPEG_MODE=nomatch; . "$FUNCS"; ffmpeg_audio_index "soundcore Work" ) )"
idx_rc2=$?
set -e
if [ "$idx_rc2" -ne 0 ] && [ -z "$idx_out2" ]; then
  ok "ffmpeg_audio_index rejects suffix-extended devices only"
else
  bad "ffmpeg_audio_index matched a non-exact device ('$idx_out2', rc=$idx_rc2)"
fi

# ---- 3. write_state_file -----------------------------------------------------
STATE_TEST="$WORK/state-tests"
mkdir -p "$STATE_TEST"

run_write_state() { # <state-file> <owned> <stderr-file>
  local f="$1" owned="$2" err="$3"
  (
    set -uo pipefail
    . "$FUNCS"
    STATE_FILE_ARG="$f"
    STATE_OWNED="$owned"
    DEFAULT_STATE_FILE="$STATE_TEST/default.state"
    TARGET_MODE=fixed
    ST_TARGET_UID=uid-1
    ST_TARGET_NAME="soundcore Work"
    ST_TARGET_OUT_VOL=0.75
    ST_TARGET_OUT_MUTE=0
    ST_TARGET_IN_VOL=NA
    ST_TARGET_IN_MUTE=NA
    ST_ORIG_OUT_UID=orig-out
    ST_ORIG_OUT_NAME="Built-in Output"
    ST_ORIG_SOUT_UID=orig-sout
    SOUT_CHANGED=0
    ST_OSA_VOLUME=50
    ST_OSA_MUTED=false
    SELF="$WORK/verify-input-mute.sh"
    write_state_file
  ) 2>"$err"
}

# 3a. pending state file is refused (even with --state) and stays byte-identical.
F="$STATE_TEST/pending.state"
printf 'format=1\ncompleted=0\nsentinel=pending\n' > "$F"
cp "$F" "$STATE_TEST/pending.before"
CASES=$((CASES + 1))
set +e
run_write_state "$F" 0 "$STATE_TEST/pending.err"
rc=$?
set -e
if [ "$rc" -eq 2 ] && cmp -s "$F" "$STATE_TEST/pending.before" \
   && grep -qF -- '--restore' "$STATE_TEST/pending.err"; then
  ok "write_state_file refuses to overwrite a pending state file via --state"
else
  bad "pending state file was not protected (rc=$rc)"
  cat "$STATE_TEST/pending.err" | sed 's/^/      /'
fi

# 3b. completed state file may be replaced atomically with mode 0600.
F="$STATE_TEST/completed.state"
printf 'format=1\ncompleted=1\nold=1\n' > "$F"
CASES=$((CASES + 1))
set +e
run_write_state "$F" 0 "$STATE_TEST/completed.err"
rc=$?
set -e
mode="$(stat -f '%Lp' "$F" 2>/dev/null || true)"
if [ "$rc" -eq 0 ] && grep -qx 'completed=0' "$F" && grep -qx 'target_uid=uid-1' "$F" \
   && [ "$mode" = "600" ] \
   && [ -z "$(find "$STATE_TEST" -maxdepth 1 -name 'completed.state.tmp.*' -print -quit)" ]; then
  ok "write_state_file replaces a completed state file atomically with mode 600"
else
  bad "completed state file replacement failed (rc=$rc mode=$mode)"
  cat "$STATE_TEST/completed.err" | sed 's/^/      /'
fi

# 3c. own-process refresh (STATE_OWNED=1) may replace a pending file.
F="$STATE_TEST/owned.state"
printf 'format=1\ncompleted=0\nold=1\n' > "$F"
CASES=$((CASES + 1))
set +e
run_write_state "$F" 1 "$STATE_TEST/owned.err"
rc=$?
set -e
if [ "$rc" -eq 0 ] && grep -qx 'completed=0' "$F" && grep -qx 'target_uid=uid-1' "$F"; then
  ok "write_state_file allows the owning process to refresh its own pending state"
else
  bad "owning-process state refresh failed (rc=$rc)"
  cat "$STATE_TEST/owned.err" | sed 's/^/      /'
fi

# 3d. write failure keeps the old file and leaves no .tmp file.
RO="$STATE_TEST/ro"
mkdir -p "$RO"
F="$RO/state"
chmod 755 "$RO"
printf 'format=1\ncompleted=1\nold=keep\n' > "$F"
cp "$F" "$STATE_TEST/ro.before"
CASES=$((CASES + 1))
chmod 555 "$RO"
set +e
run_write_state "$F" 0 "$STATE_TEST/ro.err"
rc=$?
set -e
chmod 755 "$RO"
if [ "$rc" -ne 0 ] && cmp -s "$F" "$STATE_TEST/ro.before" \
   && [ -z "$(find "$RO" -maxdepth 1 -name 'state.tmp.*' -print -quit)" ]; then
  ok "write_state_file write failure preserves the old file and removes temp files"
else
  bad "write_state_file failure handling failed (rc=$rc)"
  find "$RO" -maxdepth 1 | sed 's/^/      /'
fi

# ---- 4. run lock + reclaim ---------------------------------------------------
LOCK_WORK="$WORK/lock-tests"
mkdir -p "$LOCK_WORK"

live_holder_script="$WORK/verify-input-mute-holder.sh"
cat > "$live_holder_script" <<'EOF'
#!/bin/bash
while :; do
  sleep 1
done
EOF
chmod +x "$live_holder_script"

contender="$WORK/verify-input-mute-contender.sh"
cat > "$contender" <<'EOF'
#!/bin/bash
set -uo pipefail
. "$FUNCS_FILE"
LOCK_DIR="$1"
SELF="$2"
ACTION="$3"
LOCK_GRACE=2
RECLAIM_GRACE=2
RECLAIM_OWNER_TOKEN=""
RECLAIM_BUSY=0
LOCK_HELD=0
if [ "$ACTION" = "lock" ]; then
  if acquire_run_lock 2>/dev/null; then
    sleep 1.2
    release_run_lock
    echo WIN
    exit 0
  fi
  exit 1
else
  if acquire_reclaim 2>/dev/null; then
    sleep 3
    release_reclaim
    echo WIN
    exit 0
  fi
  exit 1
fi
EOF
chmod +x "$contender"
export FUNCS_FILE="$FUNCS"

dead_pid() {
  local p
  ( exit 0 ) &
  p=$!
  wait "$p" 2>/dev/null || true
  printf '%s\n' "$p"
}

write_owner() { # <reclaim-dir> <pid> <started> <token>
  mkdir -p "$1"
  printf 'pid=%s\nstarted=%s\ntoken=%s\n' "$2" "$3" "$4" > "$1/owner"
}

run_lock_subshell() { # <lock-dir> <outfile>
  local ld="$1" out="$2"
  : > "$out"
  (
    set -uo pipefail
    . "$FUNCS"
    LOCK_DIR="$ld"
    SELF="$WORK/verify-input-mute.sh"
    LOCK_GRACE=2
    RECLAIM_GRACE=2
    RECLAIM_OWNER_TOKEN=""
    RECLAIM_BUSY=0
    LOCK_HELD=0
    if acquire_run_lock 2>>"$out.err"; then
      echo GOT >>"$out"
      printf 'pid=%s\n' "$(read_lock_pid || true)" >>"$out"
      echo "held=$LOCK_HELD" >>"$out"
      release_run_lock
      [ -d "$LOCK_DIR" ] && echo LOCK_STILL_THERE >>"$out" || echo RELEASED >>"$out"
      exit 0
    fi
    echo BUSY >>"$out"
    exit 1
  )
}

# 4a. fresh lock directory with no pid is not stolen.
LD="$LOCK_WORK/fresh-empty"
mkdir -p "$LD"
CASES=$((CASES + 1))
set +e
run_lock_subshell "$LD" "$LOCK_WORK/fresh-empty.out" 2>/dev/null
rc=$?
set -e
if [ "$rc" -ne 0 ] && [ -d "$LD" ] && [ ! -e "$LD/reclaim.stale.$$" ] \
   && [ -z "$(find "$LOCK_WORK" -maxdepth 2 -name 'reclaim.stale.*' -print -quit)" ]; then
  ok "a fresh lock directory without a pid is not stolen"
else
  bad "fresh empty-pid lock was stolen (rc=$rc)"
  find "$LOCK_WORK" -maxdepth 2 | sed 's/^/      /'
fi
rm -rf "$LD"

# 4b. stale lock with a dead pid is reclaimed and released.
LD="$LOCK_WORK/stale-dead"
mkdir -p "$LD"
dp="$(dead_pid)"
printf '%s\n' "$dp" > "$LD/pid"
touch -t 202001010000 "$LD"
CASES=$((CASES + 1))
set +e
run_lock_subshell "$LD" "$LOCK_WORK/stale-dead.out" 2>>"$LOCK_WORK/stale-dead.err"
rc=$?
set -e
if [ "$rc" -eq 0 ] && grep -qx 'GOT' "$LOCK_WORK/stale-dead.out" \
   && grep -qx 'held=1' "$LOCK_WORK/stale-dead.out" \
   && grep -qx 'RELEASED' "$LOCK_WORK/stale-dead.out" \
   && [ ! -e "$LD" ] && [ ! -e "$LD.reclaim" ]; then
  ok "stale lock with a dead pid is reclaimed, held and released cleanly"
else
  bad "stale dead-pid lock was not reclaimed cleanly (rc=$rc)"
  cat "$LOCK_WORK/stale-dead.out" "$LOCK_WORK/stale-dead.err" 2>/dev/null | sed 's/^/      /'
fi

# 4c. concurrent stale-lock reclaim: exactly one contender wins per round.
race_ok=1
for round in 1 2 3; do
  LD="$LOCK_WORK/race-lock-$round"
  rm -rf "$LD" "$LD.reclaim" "$LOCK_WORK"/race-*.out "$LOCK_WORK"/race-*.err
  mkdir -p "$LD"
  printf '%s\n' "$(dead_pid)" > "$LD/pid"
  touch -t 202001010000 "$LD"
  bash "$contender" "$LD" "$contender" lock > "$LOCK_WORK/race-a-$round.out" 2>"$LOCK_WORK/race-a-$round.err" &
  pa=$!
  bash "$contender" "$LD" "$contender" lock > "$LOCK_WORK/race-b-$round.out" 2>"$LOCK_WORK/race-b-$round.err" &
  pb=$!
  wait "$pa" || true
  wait "$pb" || true
  wins=$(grep -l '^WIN$' "$LOCK_WORK/race-a-$round.out" "$LOCK_WORK/race-b-$round.out" 2>/dev/null | wc -l | tr -d ' ')
  if [ "$wins" -ne 1 ] || [ -e "$LD" ] || [ -e "$LD.reclaim" ]; then
    race_ok=0
    echo "      round $round wins=$wins lock=$([ -e "$LD" ] && echo yes || echo no) reclaim=$([ -e "$LD.reclaim" ] && echo yes || echo no)" >&2
  fi
done
CASES=$((CASES + 1))
if [ "$race_ok" -eq 1 ]; then
  ok "concurrent stale-lock reclaim has exactly one winner in each round"
else
  bad "concurrent stale-lock reclaim had multiple or zero winners"
fi

# 4d. fresh reclaim directory without an owner is not stolen.
LD="$LOCK_WORK/fresh-reclaim"
rm -rf "$LD" "$LD.reclaim"
mkdir -p "$LD" "$LD.reclaim"
printf '%s\n' "$(dead_pid)" > "$LD/pid"
touch -t 202001010000 "$LD"
CASES=$((CASES + 1))
set +e
run_lock_subshell "$LD" "$LOCK_WORK/fresh-reclaim.out" 2>/dev/null
rc=$?
set -e
if [ "$rc" -ne 0 ] && [ -d "$LD" ] && [ -d "$LD.reclaim" ] && [ ! -f "$LD.reclaim/owner" ] \
   && [ -z "$(find "$LOCK_WORK" -maxdepth 2 -name 'reclaim.stale.*' -print -quit)" ]; then
  ok "a fresh reclaim directory without an owner is not stolen"
else
  bad "fresh no-owner reclaim was stolen (rc=$rc)"
  find "$LOCK_WORK" -maxdepth 2 | sed 's/^/      /'
fi
rm -rf "$LD" "$LD.reclaim"

# 4e. stale reclaim with a dead owner past grace is recovered.
LD="$LOCK_WORK/stale-owner"
rm -rf "$LD" "$LD.reclaim"
mkdir -p "$LD"
printf '%s\n' "$(dead_pid)" > "$LD/pid"
touch -t 202001010000 "$LD"
write_owner "$LD.reclaim" "$(dead_pid)" 1577836800 stale-token-1
touch -t 202001010000 "$LD.reclaim"
CASES=$((CASES + 1))
set +e
run_lock_subshell "$LD" "$LOCK_WORK/stale-owner.out" 2>>"$LOCK_WORK/stale-owner.err"
rc=$?
set -e
if [ "$rc" -eq 0 ] && grep -qx 'GOT' "$LOCK_WORK/stale-owner.out" \
   && grep -qx 'RELEASED' "$LOCK_WORK/stale-owner.out" \
   && [ ! -e "$LD" ] && [ ! -e "$LD.reclaim" ]; then
  ok "stale reclaim with a dead owner past grace is recovered"
else
  bad "stale reclaim with dead owner was not recovered (rc=$rc)"
  cat "$LOCK_WORK/stale-owner.out" "$LOCK_WORK/stale-owner.err" 2>/dev/null | sed 's/^/      /'
fi

# 4f. stale reclaim with no owner past grace is recovered.
LD="$LOCK_WORK/stale-noowner"
rm -rf "$LD" "$LD.reclaim"
mkdir -p "$LD" "$LD.reclaim"
printf '%s\n' "$(dead_pid)" > "$LD/pid"
touch -t 202001010000 "$LD" "$LD.reclaim"
CASES=$((CASES + 1))
set +e
run_lock_subshell "$LD" "$LOCK_WORK/stale-noowner.out" 2>>"$LOCK_WORK/stale-noowner.err"
rc=$?
set -e
if [ "$rc" -eq 0 ] && grep -qx 'GOT' "$LOCK_WORK/stale-noowner.out" \
   && grep -qx 'RELEASED' "$LOCK_WORK/stale-noowner.out" \
   && [ ! -e "$LD" ] && [ ! -e "$LD.reclaim" ]; then
  ok "stale reclaim without an owner past grace is recovered"
else
  bad "stale no-owner reclaim was not recovered (rc=$rc)"
  cat "$LOCK_WORK/stale-noowner.out" "$LOCK_WORK/stale-noowner.err" 2>/dev/null | sed 's/^/      /'
fi

# 4g. a live reclaim holder blocks and its reclaim is not deleted.
LD="$LOCK_WORK/live-reclaim"
rm -rf "$LD" "$LD.reclaim"
mkdir -p "$LD"
printf '%s\n' "$(dead_pid)" > "$LD/pid"
touch -t 202001010000 "$LD"
bash "$live_holder_script" >/dev/null 2>&1 &
holder_pid=$!
write_owner "$LD.reclaim" "$holder_pid" "$(date +%s)" live-token
CASES=$((CASES + 1))
set +e
run_lock_subshell "$LD" "$LOCK_WORK/live-reclaim.out" 2>>"$LOCK_WORK/live-reclaim.err"
rc=$?
set -e
if [ "$rc" -ne 0 ] && grep -qx 'BUSY' "$LOCK_WORK/live-reclaim.out" \
   && [ -d "$LD.reclaim" ] \
   && grep -qx 'token=live-token' "$LD.reclaim/owner" \
   && [ -d "$LD" ]; then
  ok "a live reclaim holder blocks without its reclaim being deleted"
else
  bad "live reclaim holder was not respected (rc=$rc)"
  cat "$LOCK_WORK/live-reclaim.out" "$LOCK_WORK/live-reclaim.err" 2>/dev/null | sed 's/^/      /'
  find "$LD" "$LD.reclaim" -maxdepth 2 2>/dev/null | sed 's/^/      /' || true
fi
kill -TERM "$holder_pid" 2>/dev/null || true
wait "$holder_pid" 2>/dev/null || true
rm -rf "$LD" "$LD.reclaim"

# 4h. concurrent stale reclaim: only one process acquires it.
LD="$LOCK_WORK/reclaim-race"
rm -rf "$LD" "$LD.reclaim" "$LOCK_WORK"/reclaim-race-*.out
mkdir -p "$LD"
write_owner "$LD.reclaim" "$(dead_pid)" 1577836800 race-stale-token
touch -t 202001010000 "$LD.reclaim"
CASES=$((CASES + 1))
bash "$contender" "$LD" "$contender" reclaim > "$LOCK_WORK/reclaim-race-a.out" 2>"$LOCK_WORK/reclaim-race-a.err" &
pa=$!
bash "$contender" "$LD" "$contender" reclaim > "$LOCK_WORK/reclaim-race-b.out" 2>"$LOCK_WORK/reclaim-race-b.err" &
pb=$!
wait "$pa" || true
wait "$pb" || true
wins=$(grep -l '^WIN$' "$LOCK_WORK/reclaim-race-a.out" "$LOCK_WORK/reclaim-race-b.out" 2>/dev/null | wc -l | tr -d ' ')
if [ "$wins" -eq 1 ] && [ ! -e "$LD.reclaim" ]; then
  ok "concurrent stale reclaim succeeds for exactly one process"
else
  bad "concurrent stale reclaim had $wins winner(s)"
  cat "$LOCK_WORK/reclaim-race-a.out" "$LOCK_WORK/reclaim-race-b.out" 2>/dev/null | sed 's/^/      /'
fi

if [ "$FAIL" -eq 0 ]; then
  echo "VERIFY-INPUT-MUTE HARDENING TESTS: ALL PASS ($CASES checks, lifted functions, temp state only)"
else
  echo "VERIFY-INPUT-MUTE HARDENING TESTS: FAILURES PRESENT" >&2
  exit 1
fi
