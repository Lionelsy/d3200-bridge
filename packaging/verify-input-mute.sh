#!/bin/bash
# R7: prove that the "soundcore Work" virtual microphone input does not depend
# on the device's output mute/volume controls.
#
#   ./packaging/verify-input-mute.sh --source-only
#       Read-only static checks: the BlackHole.c ReadInput block and a static
#       audit of this script. Never touches audio or system state.
#
#   ./packaging/verify-input-mute.sh --self-test
#       Negative self-test of the source checker: a fixed fixture must pass and
#       mute/volume/freshness mutations must fail. Also runs --source-only with
#       ffmpeg/osascript/afplay/say/swiftc stubs that must never be invoked.
#
#   ./packaging/verify-input-mute.sh --check [--expect-buggy] [--device NAME]
#       [--driver BUNDLE]
#       Read-only deployment preflight: target device, ffmpeg avfoundation,
#       current default output/system output/input, installed HAL bundle
#       identity and hash, mutation plan. Changes nothing.
#
#   ./packaging/verify-input-mute.sh --run --yes [--expect-buggy]
#       [--driver BUNDLE] [--device NAME] [--require-sout]
#       Deployment proof. Writes a 440 Hz tone into the target and captures it
#       back. P2/P3 make the target the default output and mute / set volume 0;
#       P5 then puts dOut back on another output device, keeps the target as
#       sOut, writes the target's own output mute/volume directly, and requires
#       the input to survive that reported topology. Saves and restores the
#       target's own controls, the previous default output/system output, and
#       the original output's volume/mute. Requires explicit --yes; refuses if
#       the App, bridge helper, Typeless, TCP 17890 or another copy of this
#       script is active. Mutating modes hold a lock; a pending (not verified)
#       state file blocks a new run until --restore recovers it.
#
#   ./packaging/verify-input-mute.sh --restore <state-file>
#       Re-applies the saved state after a kill -9 skipped the exit trap.
#       Refuses a state file already marked completed.
#
# --expect-buggy selects a historical driver by bundle ID, never by display
# name. It defaults to the "Anker Mic" device name; pass
# --device "soundcore Work" for the oldest historical generation.
#
# Exit codes: 0 = pass, 1 = product/static fail, 2 = invalid/precondition or
# usage, 3 = restore failed, 130/143/129 = interrupted by INT/TERM/HUP after
# restore (or 3 if restore failed). "Invalid" is deliberately distinct from
# "broken" so a bad harness can never be reported as a product pass.
#
# Safety: refuses to run as root, never escalates privileges, never installs
# anything, never writes under /Library/Audio/Plug-Ins/HAL, never reloads
# coreaudiod, never opens TCP 17890, never starts the App or Typeless.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
SRC="$ROOT/blackhole-src/BlackHole/BlackHole.c"
BUILD_ROOT="$ROOT/build-packaging-r7"
PRODUCT_ENV="$ROOT/packaging/product.env"
if [ ! -f "$PRODUCT_ENV" ]; then
  printf 'missing required file: %s\n' "$PRODUCT_ENV" >&2
  exit 2
fi
# shellcheck disable=SC1090
. "$PRODUCT_ENV"
# App identity used only to detect a running copy; the driver/device identity
# checks below use the virtual-microphone display name and the plug-in ID.
APP_PROCESS="${APP_NAME%.app}"
DIST_DRIVER="$ROOT/dist/r4/$DRIVER_NAME"
HAL_DIR="/Library/Audio/Plug-Ins/HAL"

TARGET_DEFAULT="$DRIVER_DISPLAY_NAME"
# The historical bundle whose display name is not "soundcore Work"; it is the
# only one that can still be named on the command line without also matching
# the current driver's name.
LEGACY_TARGET="Anker Mic"
FIXED_BUNDLE_ID="$DRIVER_BUNDLE_ID"
LEGACY_BUNDLE_ID="$LEGACY_DRIVER_ID_B"

EXIT_PASS=0
EXIT_FAIL=1
EXIT_INVALID=2
EXIT_RESTORE=3

MODE=""
YES=0
DRIVER_ARG=""
DEVICE_ARG=""
REQUIRE_SOUT=0
EXPECT_BUGGY=0
STATE_FILE_ARG=""
RESTORE_FILE=""

TARGET_NAME="$TARGET_DEFAULT"
TARGET_UID=""
TARGET_MODE="fixed"
FFMPEG_AUDIO_INDEX=""

TMP=""
HELPER=""
WRITER=""
WRITER_PID=""
RUN_ACTIVE=0
MUTATED=0
RESTORE_DONE=0
RESTORE_OK=1
SOUT_COVERED=0
SOUT_CHANGED=0
BUNDLES=""
RESOLVED_DRIVER=""
PHASE_DB=""
PHASE_CLASS=""

ST_TARGET_UID=""
ST_TARGET_NAME=""
ST_TARGET_OUT_VOL=""
ST_TARGET_OUT_MUTE=""
ST_TARGET_IN_VOL=""
ST_TARGET_IN_MUTE=""
ST_ORIG_OUT_UID=""
ST_ORIG_OUT_NAME=""
ST_ORIG_SOUT_UID=""
ST_OSA_VOLUME=""
ST_OSA_MUTED=""
ST_COMPLETED="0"
STATE_FILE=""
STATE_OWNED=0
DEFAULT_STATE_FILE="${TMPDIR:-/tmp}/r7-input-mute.state"
LOCK_DIR="${TMPDIR:-/tmp}/r7-input-mute.lock"
LOCK_GRACE="${LOCK_GRACE:-5}"
RECLAIM_GRACE="${RECLAIM_GRACE:-5}"
RECLAIM_OWNER_TOKEN=""
RECLAIM_BUSY=0
LOCK_HELD=0
SOUT_ONLY_COVERED=0
SOUT_ONLY_DOUT_UID=""
P5A_CLASS=""
P5B_CLASS=""
P5C_CLASS=""
P5D_CLASS=""

usage() {
  sed -n '2,48p' "$SELF"
}

section() { printf '\n[%s] %s\n' "$1" "$2"; }
ok()      { printf '  ok    %s\n' "$*"; }
warn()    { printf '  warn  %s\n' "$*"; }
failmsg() { printf '  FAIL  %s\n' "$*"; }
info()    { printf '  info  %s\n' "$*"; }

check_root() {
  if [ "$(id -u)" -eq 0 ]; then
    printf 'refusing to run as root: this test never needs privileges\n' >&2
    exit "$EXIT_INVALID"
  fi
}

need_tool() {
  if ! command -v "$1" >/dev/null 2>&1; then
    printf 'missing required tool: %s\n' "$1" >&2
    return 1
  fi
  return 0
}

make_tmp() {
  TMP="$(mktemp -d "${TMPDIR:-/tmp}/r7-input-mute.XXXXXX")" || exit "$EXIT_INVALID"
}

cleanup_tmp() {
  if [ -n "$TMP" ]; then
    case "$TMP" in
      "${TMPDIR:-/tmp}"/r7-input-mute.*) rm -rf -- "$TMP" ;;
      *) : ;;
    esac
  fi
}

# Mutating modes (--run/--restore) take an exclusive lock. The App/bridge
# concurrency check below cannot see a second copy of this script, so without
# this lock two runs could save each other's mutated state as "original" and
# restore the wrong device afterwards.
read_lock_pid() {
  [ -f "$LOCK_DIR/pid" ] || return 1
  sed -n '1p' "$LOCK_DIR/pid" 2>/dev/null | tr -dc '0-9'
}

lock_owner_is_live() { # <pid>
  local pid="$1" cmd
  [ -n "$pid" ] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  # A recycled PID must not keep a stale lock alive forever: only a process
  # whose command line still names this script is the run that owns the lock.
  cmd="$(ps -p "$pid" -o command= 2>/dev/null || true)"
  case "$cmd" in
    *verify-input-mute*) return 0 ;;
  esac
  return 1
}

lock_dir_age() { # <dir>; prints age in seconds (missing dir = very old)
  local dir="$1" now mtime
  now="$(date +%s)"
  mtime="$(stat -f '%m' "$dir" 2>/dev/null || echo 0)"
  case "$mtime" in ''|*[!0-9]*) mtime=0 ;; esac
  if [ "$mtime" -gt "$now" ]; then now="$mtime"; fi
  printf '%s\n' "$((now - mtime))"
}

write_lock_pid() { # <lock-dir>
  local dir="$1" tmp="$1/pid.$$"
  printf '%s\n' "$$" >"$tmp" 2>/dev/null || { rm -f -- "$tmp" 2>/dev/null || true; return 1; }
  chmod 600 "$tmp" 2>/dev/null || true
  mv -f -- "$tmp" "$dir/pid" 2>/dev/null || { rm -f -- "$tmp" 2>/dev/null || true; return 1; }
  return 0
}

new_lock_token() {
  printf '%s-%s-%s\n' "$$" "$(date +%s)" "${RANDOM:-0}${RANDOM:-0}"
}

reclaim_owner_field() { # <owner-file> <key>
  [ -f "$1" ] || return 1
  sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1
}

write_reclaim_owner() { # <reclaim-dir> <token>
  local rdir="$1" token="$2" tmp="$LOCK_DIR.reclaim.owner.$$"
  (
    umask 077
    {
      printf 'pid=%s\n' "$$"
      printf 'started=%s\n' "$(date +%s)"
      printf 'token=%s\n' "$token"
    } >"$tmp"
  ) || { rm -f -- "$tmp" 2>/dev/null || true; return 1; }
  chmod 600 "$tmp" 2>/dev/null || { rm -f -- "$tmp" 2>/dev/null || true; return 1; }
  mv -f -- "$tmp" "$rdir/owner" 2>/dev/null || { rm -f -- "$tmp" 2>/dev/null || true; return 1; }
  return 0
}

release_reclaim() {
  local token="${1:-$RECLAIM_OWNER_TOKEN}" cur
  [ -n "$token" ] || return 0
  if [ -d "$LOCK_DIR.reclaim" ] && [ -f "$LOCK_DIR.reclaim/owner" ]; then
    cur="$(reclaim_owner_field "$LOCK_DIR.reclaim/owner" token 2>/dev/null || true)"
    if [ "$cur" = "$token" ]; then
      rm -rf -- "$LOCK_DIR.reclaim" 2>/dev/null || true
    fi
  fi
  if [ "$RECLAIM_OWNER_TOKEN" = "$token" ]; then
    RECLAIM_OWNER_TOKEN=""
  fi
  return 0
}

# Serialize stale-lock reclamation through $LOCK_DIR.reclaim. Its owner file
# carries pid/started/token; live holders are never deleted, and a stale
# reclaim is only removed after an atomic rename plus a re-read snapshot check.
acquire_reclaim() {
  local rdir="$LOCK_DIR.reclaim" tries=0 busy_tries=0 max_tries=50 token
  local age now ostarted oage opid snap_token snap_pid snap_started
  local moved_token moved_pid moved_started stale_dest
  local backoff=0
  RECLAIM_OWNER_TOKEN=""
  RECLAIM_BUSY=0
  while [ "$tries" -lt "$max_tries" ]; do
    token="$(new_lock_token)"
    if mkdir "$rdir" 2>/dev/null; then
      if write_reclaim_owner "$rdir" "$token"; then
        RECLAIM_OWNER_TOKEN="$token"
        return 0
      fi
      rmdir "$rdir" 2>/dev/null || rm -rf -- "$rdir" 2>/dev/null || true
      return 1
    fi
    # Once this invocation has seen a fresh or live reclaim, keep backing off
    # instead of letting elapsed time turn it into a stale reclaim mid-call.
    if [ "$backoff" -eq 1 ]; then
      busy_tries=$((busy_tries + 1))
      if [ "$busy_tries" -ge 5 ]; then
        RECLAIM_BUSY=1
        return 1
      fi
      sleep 0.2
      tries=$((tries + 1))
      continue
    fi
    if [ ! -f "$rdir/owner" ]; then
      age="$(lock_dir_age "$rdir")"
      if [ "$age" -lt "$RECLAIM_GRACE" ]; then
        backoff=1
        busy_tries=$((busy_tries + 1))
        if [ "$busy_tries" -ge 5 ]; then
          RECLAIM_BUSY=1
          return 1
        fi
        sleep 0.2
        tries=$((tries + 1))
        continue
      fi
    else
      opid="$(reclaim_owner_field "$rdir/owner" pid 2>/dev/null || true)"
      if lock_owner_is_live "$opid"; then
        backoff=1
        busy_tries=$((busy_tries + 1))
        if [ "$busy_tries" -ge 5 ]; then
          RECLAIM_BUSY=1
          return 1
        fi
        sleep 0.2
        tries=$((tries + 1))
        continue
      fi
      ostarted="$(reclaim_owner_field "$rdir/owner" started 2>/dev/null || true)"
      age="$(lock_dir_age "$rdir")"
      if printf '%s\n' "$ostarted" | grep -Eq '^[0-9]+$'; then
        now="$(date +%s)"
        oage=$((now - ostarted))
        [ "$oage" -gt "$age" ] && age="$oage"
      fi
      if [ "$age" -lt "$RECLAIM_GRACE" ]; then
        backoff=1
        busy_tries=$((busy_tries + 1))
        if [ "$busy_tries" -ge 5 ]; then
          RECLAIM_BUSY=1
          return 1
        fi
        sleep 0.2
        tries=$((tries + 1))
        continue
      fi
    fi
    # Stale reclaim: snapshot its owner, then move the directory out of the
    # way atomically. Re-read the moved directory to make sure we did not grab
    # a freshly created reclaim.
    snap_token="$(reclaim_owner_field "$rdir/owner" token 2>/dev/null || true)"
    snap_pid="$(reclaim_owner_field "$rdir/owner" pid 2>/dev/null || true)"
    snap_started="$(reclaim_owner_field "$rdir/owner" started 2>/dev/null || true)"
    if [ -n "$snap_pid" ] && lock_owner_is_live "$snap_pid"; then
      sleep 0.2
      tries=$((tries + 1))
      continue
    fi
    age="$(lock_dir_age "$rdir")"
    if printf '%s\n' "$snap_started" | grep -Eq '^[0-9]+$'; then
      now="$(date +%s)"
      oage=$((now - snap_started))
      [ "$oage" -gt "$age" ] && age="$oage"
    fi
    if [ "$age" -lt "$RECLAIM_GRACE" ]; then
      sleep 0.2
      tries=$((tries + 1))
      continue
    fi
    stale_dest="$LOCK_DIR/reclaim.stale.$$.$tries"
    if ! mv "$rdir" "$stale_dest" 2>/dev/null; then
      sleep 0.2
      tries=$((tries + 1))
      continue
    fi
    moved_token=""; moved_pid=""; moved_started=""
    if [ -f "$stale_dest/owner" ]; then
      moved_token="$(reclaim_owner_field "$stale_dest/owner" token 2>/dev/null || true)"
      moved_pid="$(reclaim_owner_field "$stale_dest/owner" pid 2>/dev/null || true)"
      moved_started="$(reclaim_owner_field "$stale_dest/owner" started 2>/dev/null || true)"
    fi
    if [ "$moved_token" != "$snap_token" ] || [ "$moved_pid" != "$snap_pid" ] || [ "$moved_started" != "$snap_started" ]; then
      mv "$stale_dest" "$rdir" 2>/dev/null || rm -rf -- "$stale_dest" 2>/dev/null || true
      sleep 0.2
      tries=$((tries + 1))
      continue
    fi
    if [ -n "$moved_pid" ] && lock_owner_is_live "$moved_pid"; then
      mv "$stale_dest" "$rdir" 2>/dev/null || rm -rf -- "$stale_dest" 2>/dev/null || true
      sleep 0.2
      tries=$((tries + 1))
      continue
    fi
    if [ ! -f "$stale_dest/owner" ] && [ "$(lock_dir_age "$stale_dest")" -lt "$RECLAIM_GRACE" ]; then
      mv "$stale_dest" "$rdir" 2>/dev/null || rm -rf -- "$stale_dest" 2>/dev/null || true
      sleep 0.2
      tries=$((tries + 1))
      continue
    fi
    rm -rf -- "$stale_dest" 2>/dev/null || true
    tries=$((tries + 1))
  done
  return 1
}

acquire_run_lock() {
  local tries=0 pid age fresh_tries=0 max_tries=50 still_stale=1 stale_lock_dest
  local fresh_seen=0
  while [ "$tries" -lt "$max_tries" ]; do
    if mkdir "$LOCK_DIR" 2>/dev/null; then
      if ! write_lock_pid "$LOCK_DIR"; then
        rm -rf -- "$LOCK_DIR" 2>/dev/null || true
        return 1
      fi
      printf '%s\n' "$SELF" >"$LOCK_DIR/self" 2>/dev/null || true
      chmod 700 "$LOCK_DIR" 2>/dev/null || true
      LOCK_HELD=1
      return 0
    fi
    pid="$(read_lock_pid || true)"
    if [ -n "$pid" ]; then
      if lock_owner_is_live "$pid"; then
        printf 'refusing to mutate audio state: another verify-input-mute.sh is already running (pid %s, lock %s)\n' "$pid" "$LOCK_DIR" >&2
        printf 'two writers make any PASS/FAIL meaningless; wait for it to finish (or restore its state) first\n' >&2
        return 1
      fi
    else
      age="$(lock_dir_age "$LOCK_DIR")"
      if [ "$age" -lt "$LOCK_GRACE" ]; then
        fresh_seen=1
      fi
      if [ "$fresh_seen" -eq 1 ]; then
        fresh_tries=$((fresh_tries + 1))
        if [ "$fresh_tries" -ge 5 ]; then
          printf 'refusing to mutate audio state: lock %s is being acquired (no pid yet)\n' "$LOCK_DIR" >&2
          return 1
        fi
        sleep 0.2
        tries=$((tries + 1))
        continue
      fi
    fi
    if ! acquire_reclaim; then
      if [ "$RECLAIM_BUSY" -eq 1 ]; then
        printf 'refusing to mutate audio state: the run lock reclaim is held by another verify-input-mute.sh (%s)\n' "$LOCK_DIR.reclaim" >&2
        return 1
      fi
      sleep 0.2
      tries=$((tries + 1))
      continue
    fi
    # Hold the reclaim right: re-read the lock pid and confirm it is still stale.
    pid="$(read_lock_pid || true)"
    still_stale=1
    if [ -n "$pid" ]; then
      if lock_owner_is_live "$pid"; then
        still_stale=0
      fi
    else
      age="$(lock_dir_age "$LOCK_DIR")"
      if [ "$age" -lt "$LOCK_GRACE" ]; then
        still_stale=0
      fi
    fi
    if [ "$still_stale" -eq 1 ]; then
      # Move the stale lock out of the way atomically before deleting it. A
      # plain rm -rf after the re-read would race with a new owner that creates
      # $LOCK_DIR in between; the atomic mv never removes a freshly created
      # lock (if someone already replaced it, mv fails and we do not delete).
      stale_lock_dest="$LOCK_DIR.discard.$$.$tries"
      if mv "$LOCK_DIR" "$stale_lock_dest" 2>/dev/null; then
        rm -rf -- "$stale_lock_dest" 2>/dev/null || true
      fi
    fi
    release_reclaim
    if [ "$still_stale" -eq 0 ]; then
      sleep 0.1
    fi
    tries=$((tries + 1))
  done
  printf 'cannot acquire the run lock: %s\n' "$LOCK_DIR" >&2
  return 1
}

release_run_lock() {
  [ "$LOCK_HELD" -eq 1 ] || return 0
  if [ "$(read_lock_pid || true)" = "$$" ]; then
    rm -rf -- "$LOCK_DIR" 2>/dev/null || true
  fi
  LOCK_HELD=0
}

verify_instances() {
  local pid out="" p pp
  while IFS= read -r pid; do
    [ -n "$pid" ] || continue
    [ "$pid" = "$$" ] && continue
    # A wrapper shell (`bash -c '... verify-input-mute.sh ...'`) has the same
    # text in its command line; it is an ancestor, not a second run.
    p="$$"
    while [ -n "$p" ] && [ "$p" -gt 1 ]; do
      [ "$p" = "$pid" ] && break
      pp="$(ps -p "$p" -o ppid= 2>/dev/null | tr -d ' ')"
      [ -n "$pp" ] || break
      p="$pp"
    done
    [ "$p" = "$pid" ] && continue
    out="${out}${pid} "
  done < <(pgrep -f '[v]erify-input-mute\.sh' 2>/dev/null || true)
  printf '%s' "$out"
}

count_fixed() { # <needle> <text>
  printf '%s\n' "$2" | grep -Fc -- "$1" || true
}

count_regex() { # <ere> <text>
  printf '%s\n' "$2" | grep -Ec -- "$1" || true
}

file_count() { grep -Fc -- "$1" "$SRC" 2>/dev/null || true; }
file_regex_count() { grep -Ec -- "$1" "$SRC" 2>/dev/null || true; }

# ---------------------------------------------------------------------------
# Static source checks
# ---------------------------------------------------------------------------

read_input_block() {
  awk '
    /if\(inOperationID == kAudioServerPlugInIOOperationReadInput\)/ { inside=1 }
    inside { print }
    inside && /From Application to BlackHole/ { exit }
  ' "$SRC"
}

check_read_input_block() { # <block> [quiet]
  local block="$1" quiet="${2:-0}" fails=0
  local open close n code codetext
  if [ -z "$block" ]; then
    [ "$quiet" -eq 1 ] || failmsg "ReadInput block not found"
    return 1
  fi
  open=$(printf '%s' "$block" | tr -cd '{' | wc -c | tr -d ' ')
  close=$(printf '%s' "$block" | tr -cd '}' | wc -c | tr -d ' ')
  if [ "$open" -eq "$close" ] && [ "$open" -ge 2 ]; then
    [ "$quiet" -eq 1 ] || ok "ReadInput block present and brace-balanced ($open open / $close close)"
  else
    fails=$((fails + 1))
    [ "$quiet" -eq 1 ] || failmsg "ReadInput block is truncated or unbalanced ($open open / $close close)"
  fi

  n=$(count_fixed 'lastOutputSampleTime' "$block")
  if [ "$n" -ge 1 ]; then
    [ "$quiet" -eq 1 ] || ok "no-writer freshness guard (lastOutputSampleTime) retained"
  else
    fails=$((fails + 1))
    [ "$quiet" -eq 1 ] || failmsg "ReadInput lost the lastOutputSampleTime freshness guard"
  fi

  n=$(count_regex 'lastOutputSampleTime[^<]*<[^;]*mInputTime' "$block")
  if [ "$n" -eq 1 ]; then
    [ "$quiet" -eq 1 ] || ok "freshness guard is a real comparison against mInputTime"
  else
    fails=$((fails + 1))
    [ "$quiet" -eq 1 ] || failmsg "freshness guard comparison count is $n, expected 1"
  fi

  n=$(count_fixed 'gMute_Master_Value' "$block")
  if [ "$n" -eq 0 ]; then
    [ "$quiet" -eq 1 ] || ok "output mute is not consulted by ReadInput"
  else
    fails=$((fails + 1))
    [ "$quiet" -eq 1 ] || failmsg "ReadInput still consults gMute_Master_Value ($n hit(s))"
  fi

  n=$(count_fixed 'vDSP_vsmul' "$block")
  if [ "$n" -eq 0 ]; then
    [ "$quiet" -eq 1 ] || ok "output volume multiply removed from ReadInput"
  else
    fails=$((fails + 1))
    [ "$quiet" -eq 1 ] || failmsg "ReadInput still calls vDSP_vsmul ($n hit(s))"
  fi

  n=$(count_fixed 'gVolume_Master_Value' "$block")
  if [ "$n" -eq 0 ]; then
    [ "$quiet" -eq 1 ] || ok "gVolume_Master_Value absent from ReadInput"
  else
    fails=$((fails + 1))
    [ "$quiet" -eq 1 ] || failmsg "ReadInput still references gVolume_Master_Value ($n hit(s))"
  fi

  # Strip // comments so an explanatory comment about mute/volume cannot fail
  # the fix, then require no residual gating identifier in executable code.
  codetext=$(printf '%s\n' "$block" | sed 's|//.*||')
  n=$(printf '%s\n' "$codetext" | grep -Ec 'gMute_Master_Value|gVolume_Master_Value|vDSP_vsmul|kEnableVolumeControl' || true)
  if [ "$n" -eq 0 ]; then
    [ "$quiet" -eq 1 ] || ok "no residual mute/volume identifier in ReadInput code"
  else
    fails=$((fails + 1))
    [ "$quiet" -eq 1 ] || failmsg "residual gating identifier in ReadInput code ($n line(s))"
  fi

  n=$(count_fixed 'memcpy' "$block")
  if [ "$n" -ge 1 ]; then
    [ "$quiet" -eq 1 ] || ok "ring buffer copy path retained"
  else
    fails=$((fails + 1))
    [ "$quiet" -eq 1 ] || failmsg "ReadInput no longer copies the ring buffer"
  fi

  n=$(count_fixed 'vDSP_vclr' "$block")
  if [ "$n" -ge 1 ]; then
    [ "$quiet" -eq 1 ] || ok "no-writer silence clearing retained"
  else
    fails=$((fails + 1))
    [ "$quiet" -eq 1 ] || failmsg "ReadInput no longer clears silence when no app writes"
  fi

  if [ "$fails" -eq 0 ]; then return 0; fi
  return 1
}

check_whole_file() {
  local fails=0 n
  section "source" "whole-file invariants"

  n=$(file_count 'lastOutputSampleTime = inIOCycleInfo->mOutputTime.mSampleTime + inIOBufferFrameSize;')
  if [ "$n" -eq 1 ]; then
    ok "WriteMix still feeds lastOutputSampleTime exactly once"
  else
    fails=$((fails + 1)); failmsg "WriteMix lastOutputSampleTime assignment count is $n, expected 1"
  fi

  if [ "$(file_regex_count "#define[[:space:]]+kDriver_Name[[:space:]]+\"$DEVICE_NAME\"")" -eq 1 ]; then
    ok "driver name is \"$DEVICE_NAME\""
  else
    fails=$((fails + 1)); failmsg "kDriver_Name \"$DEVICE_NAME\" invariant changed"
  fi
  if [ "$(file_regex_count '#define[[:space:]]+kHas_Driver_Name_Format[[:space:]]+false')" -eq 1 ]; then
    ok "single-device naming mode unchanged"
  else
    fails=$((fails + 1)); failmsg "kHas_Driver_Name_Format false invariant changed"
  fi
  if [ "$(file_regex_count '#define[[:space:]]+kNumber_Of_Channels[[:space:]]+2[[:space:]]*$')" -eq 1 ]; then
    ok "channel count is still 2"
  else
    fails=$((fails + 1)); failmsg "kNumber_Of_Channels 2 invariant changed"
  fi
  if [ "$(file_regex_count 'gDevice_SampleRate[[:space:]]*=[[:space:]]*48000\.0;')" -eq 1 ]; then
    ok "device sample rate is still 48000.0"
  else
    fails=$((fails + 1)); failmsg "gDevice_SampleRate 48000.0 invariant changed"
  fi
  if [ "$(file_regex_count 'kRing_Buffer_Frame_Size[[:space:]]+\(\(65536')" -eq 1 ]; then
    ok "ring buffer sizing unchanged"
  else
    fails=$((fails + 1)); failmsg "kRing_Buffer_Frame_Size sizing changed"
  fi

  if [ "$(file_count 'kObjectID_Volume_Output_Master')" -ge 1 ]; then
    ok "output volume control object retained"
  else
    fails=$((fails + 1)); failmsg "kObjectID_Volume_Output_Master missing"
  fi
  if [ "$(file_count 'kObjectID_Mute_Output_Master')" -ge 1 ]; then
    ok "output mute control object retained"
  else
    fails=$((fails + 1)); failmsg "kObjectID_Mute_Output_Master missing"
  fi

  if [ "$fails" -eq 0 ]; then return 0; fi
  return 1
}

static_audit() {
  section "audit" "script static safety"
  local self="$1" fails=0 code
  code=$(awk '{ line=$0; sub(/^[[:space:]]*#.*/, "", line); sub(/[[:space:]]+#.*/, "", line); print line }' "$self")

  # Build the forbidden tokens from split strings so this audit's own source
  # cannot satisfy its own grep.
  local t_sudo="su""do"
  local t_killall="kill""all"
  local t_coreaudiod="core""audiod"
  local t_installer="instal""ler"
  local t_launchctl="launch""ctl"
  local t_pkg_install="--inst""all"
  local op_cp="c""p"
  local op_mv="m""v"
  local op_rm="r""m"
  local op_ditto="dit""to"
  local op_tee="te""e"
  local op_install="inst""all"
  local op_chmod="ch""mod"
  local op_chown="ch""own"
  local hal_path_expr='(\$HAL_DIR|/Library/Audio/Plug-Ins/HAL)'

  if printf '%s\n' "$code" | grep -qE -- "(^|[[:space:];&|(])${t_sudo}([[:space:]]|$)"; then
    fails=$((fails + 1)); failmsg "script must never escalate privileges"
  else
    ok "no privilege-escalation command"
  fi
  if printf '%s\n' "$code" | grep -qE -- "${t_killall}[[:space:]]+${t_coreaudiod}"; then
    fails=$((fails + 1)); failmsg "script must never reload coreaudiod"
  else
    ok "no coreaudiod reload"
  fi
  if printf '%s\n' "$code" | grep -qE -- "${t_pkg_install}|(^|[[:space:];&|(])${t_installer}([[:space:]]|$)|(^|[[:space:];&|(])${t_launchctl}([[:space:]]|$)"; then
    fails=$((fails + 1)); failmsg "script must never install or load anything"
  else
    ok "no installer/pkgutil-install/launchctl"
  fi
  if printf '%s\n' "$code" | grep -qE "(^|[;&|(])[[:space:]]*(${op_cp}|${op_mv}|${op_rm}|${op_ditto}|${op_tee}|${op_install}|${op_chmod}|${op_chown})[[:space:]][^;|]*${hal_path_expr}"; then
    fails=$((fails + 1)); failmsg "script must never write under the HAL plug-in directory"
  else
    ok "no write operation against the HAL plug-in directory"
  fi
  if printf '%s\n' "$code" | grep -qE ">[[:space:]]*${hal_path_expr}"; then
    fails=$((fails + 1)); failmsg "script must never redirect output into the HAL plug-in directory"
  else
    ok "no redirection into the HAL plug-in directory"
  fi

  if grep -qE '^[[:space:]]*if \[ "\$\(id -u\)" -eq 0 \]' "$self"; then
    ok "root refusal guard present"
  else
    fails=$((fails + 1)); failmsg "root refusal guard missing"
  fi
  if grep -qE '^[[:space:]]*if \[ "\$YES" -ne 1 \]' "$self"; then
    ok "--yes guard present for --run"
  else
    fails=$((fails + 1)); failmsg "--yes guard missing"
  fi
  if grep -qE '^[[:space:]]*trap[[:space:]]+[A-Za-z_]' "$self"; then
    ok "exit/signal trap present"
  else
    fails=$((fails + 1)); failmsg "restore trap missing"
  fi
  if grep -qE '^[[:space:]]*(if )?lsof -nP -iTCP:17890' "$self"; then
    ok "TCP 17890 concurrency guard present"
  else
    fails=$((fails + 1)); failmsg "TCP 17890 concurrency guard missing"
  fi
  if grep -qE '^[[:space:]]*chmod 600 ' "$self"; then
    ok "state file is chmod 600"
  else
    fails=$((fails + 1)); failmsg "state file chmod 600 missing"
  fi

  if [ "$fails" -eq 0 ]; then return 0; fi
  return 1
}

source_only() {
  local fails=0 block
  section "source" "$SRC"
  if [ ! -f "$SRC" ]; then
    failmsg "missing source $SRC"
    printf 'summary: source-only FAILED\n' >&2
    exit "$EXIT_FAIL"
  fi
  block="$(read_input_block)"
  check_read_input_block "$block" 0 || fails=$((fails + 1))
  check_whole_file || fails=$((fails + 1))
  static_audit "$SELF" || fails=$((fails + 1))

  printf '\n'
  if [ "$fails" -eq 0 ]; then
    printf 'summary: source-only PASS (input read path is independent of output mute/volume)\n'
    exit "$EXIT_PASS"
  fi
  printf 'summary: source-only FAIL (%s check group(s) failed)\n' "$fails" >&2
  exit "$EXIT_FAIL"
}

# ---------------------------------------------------------------------------
# Negative self-test
# ---------------------------------------------------------------------------

self_test() {
  local fails=0 block mut dirs shim tool
  make_tmp
  trap cleanup_tmp EXIT
  section "self-test" "source checker must detect the defect and accept the fix"
  if [ ! -f "$SRC" ]; then
    printf 'missing source %s\n' "$SRC" >&2
    exit "$EXIT_INVALID"
  fi
  block="$(read_input_block)"
  if [ -z "$block" ]; then
    failmsg "cannot extract ReadInput block"
    exit "$EXIT_FAIL"
  fi

  if check_read_input_block "$block" 1; then
    ok "current fixed fixture passes"
  else
    fails=$((fails + 1)); failmsg "current fixed fixture should pass"
  fi

  mut=$(printf '%s\n' "$block" | sed 's/if (lastOutputSampleTime/if (gMute_Master_Value || lastOutputSampleTime/')
  if check_read_input_block "$mut" 1; then
    fails=$((fails + 1)); failmsg "mute-injected fixture should fail but passed"
  else
    ok "mute-injected fixture fails as expected"
  fi

  mut=$(printf '%s\n' "$block" | sed 's|// The output volume is deliberately not applied here: the input|vDSP_vsmul(ioMainBuffer, 1, \&gVolume_Master_Value, ioMainBuffer, 1, 1);|')
  if check_read_input_block "$mut" 1; then
    fails=$((fails + 1)); failmsg "volume-injected fixture should fail but passed"
  else
    ok "volume-injected fixture fails as expected"
  fi

  mut=$(printf '%s\n' "$block" | sed 's/lastOutputSampleTime - inIOBufferFrameSize < inIOCycleInfo->mInputTime.mSampleTime/false/')
  if check_read_input_block "$mut" 1; then
    fails=$((fails + 1)); failmsg "freshness-removed fixture should fail but passed"
  else
    ok "freshness-removed fixture fails as expected"
  fi

  mut=$(printf '%s\n' "$block" | sed -n '1p')
  if check_read_input_block "$mut" 1; then
    fails=$((fails + 1)); failmsg "truncated fixture should fail but passed"
  else
    ok "truncated fixture fails as expected"
  fi

  shim="$TMP/shim"
  mkdir -p "$shim"
  for tool in ffmpeg osascript afplay say swiftc; do
    cat >"$shim/$tool" <<'R7_SHIM'
#!/bin/bash
echo "FORBIDDEN $0" >>"$R7_SHIM_MARKER"
exit 99
R7_SHIM
    chmod +x "$shim/$tool"
  done
  if PATH="$shim:$PATH" R7_SHIM_MARKER="$TMP/invoked" bash "$SELF" --source-only >"$TMP/source-only.log" 2>&1; then
    ok "--source-only passes with audio tools stubbed out"
  else
    fails=$((fails + 1)); failmsg "--source-only failed under the PATH shim"
    sed -n '1,20p' "$TMP/source-only.log"
  fi
  if [ -f "$TMP/invoked" ]; then
    fails=$((fails + 1)); failmsg "--source-only invoked an audio tool: $(tr '\n' ' ' <"$TMP/invoked")"
  else
    ok "--source-only never invoked ffmpeg/osascript/afplay/say/swiftc"
  fi

  printf '\n'
  if [ "$fails" -eq 0 ]; then
    printf 'summary: self-test PASS\n'
    exit "$EXIT_PASS"
  fi
  printf 'summary: self-test FAIL (%s case(s))\n' "$fails" >&2
  exit "$EXIT_FAIL"
}

# ---------------------------------------------------------------------------
# CoreAudio helper (compiled into TMPDIR, never installed or signed)
# ---------------------------------------------------------------------------

build_helper() {
  HELPER="$TMP/helper"
  cat >"$TMP/helper.swift" <<'R7_HELPER_SWIFT'
// R7 CoreAudio helper: read/write device roles and device-owned volume/mute.
import Foundation
import CoreAudio

func addr(_ sel: AudioObjectPropertySelector,
          _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
          _ elem: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
    return AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: elem)
}

func systemObject() -> AudioObjectID { AudioObjectID(kAudioObjectSystemObject) }

func deviceIDs() -> [AudioDeviceID] {
    var a = addr(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    if AudioObjectGetPropertyDataSize(systemObject(), &a, 0, nil, &size) != noErr { return [] }
    let n = Int(size) / MemoryLayout<AudioDeviceID>.size
    if n == 0 { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: n)
    let st = ids.withUnsafeMutableBufferPointer { buf -> OSStatus in
        AudioObjectGetPropertyData(systemObject(), &a, 0, nil, &size, buf.baseAddress!)
    }
    return st == noErr ? ids : []
}

func cfString(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
    var a = addr(sel)
    var value: CFString? = nil
    var size = UInt32(MemoryLayout<CFString?>.size)
    let st = withUnsafeMutablePointer(to: &value) { p -> OSStatus in
        AudioObjectGetPropertyData(id, &a, 0, nil, &size, UnsafeMutableRawPointer(p))
    }
    guard st == noErr, let s = value else { return nil }
    return s as String
}

func uid(of id: AudioObjectID) -> String? { cfString(id, kAudioDevicePropertyDeviceUID) }
func name(of id: AudioObjectID) -> String? { cfString(id, kAudioObjectPropertyName) }

func deviceID(forUID u: String) -> AudioDeviceID? {
    for id in deviceIDs() where uid(of: id) == u { return id }
    return nil
}

func pluginID(forBundleID bundleID: String) -> AudioObjectID? {
    var a = addr(kAudioHardwarePropertyPlugInForBundleID)
    var cf: CFString = bundleID as CFString
    var plugin: AudioObjectID = 0
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let st = withUnsafePointer(to: &cf) { p in
        AudioObjectGetPropertyData(systemObject(), &a,
                                   UInt32(MemoryLayout<CFString>.size), p,
                                   &size, &plugin)
    }
    return st == noErr && plugin != 0 ? plugin : nil
}

func pluginDeviceIDs(_ plugin: AudioObjectID) -> [AudioDeviceID] {
    var a = addr(kAudioPlugInPropertyDeviceList)
    var size: UInt32 = 0
    if AudioObjectGetPropertyDataSize(plugin, &a, 0, nil, &size) != noErr { return [] }
    let n = Int(size) / MemoryLayout<AudioDeviceID>.size
    if n == 0 { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: n)
    let st = ids.withUnsafeMutableBufferPointer { buf -> OSStatus in
        AudioObjectGetPropertyData(plugin, &a, 0, nil, &size, buf.baseAddress!)
    }
    return st == noErr ? ids : []
}

func defaultDevice(_ sel: AudioObjectPropertySelector) -> AudioDeviceID? {
    var a = addr(sel)
    var dev: AudioDeviceID = 0
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let st = AudioObjectGetPropertyData(systemObject(), &a, 0, nil, &size, &dev)
    guard st == noErr, dev != 0 else { return nil }
    return dev
}

func readFloat32(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector,
                 _ scope: AudioObjectPropertyScope) -> Float32? {
    var a = addr(sel, scope)
    guard AudioObjectHasProperty(id, &a) else { return nil }
    var v: Float32 = 0
    var size = UInt32(MemoryLayout<Float32>.size)
    let st = AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v)
    return st == noErr ? v : nil
}

func readUInt32(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector,
                _ scope: AudioObjectPropertyScope) -> UInt32? {
    var a = addr(sel, scope)
    guard AudioObjectHasProperty(id, &a) else { return nil }
    var v: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    let st = AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v)
    return st == noErr ? v : nil
}

func isSettable(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector,
                _ scope: AudioObjectPropertyScope) -> Bool {
    var a = addr(sel, scope)
    guard AudioObjectHasProperty(id, &a) else { return false }
    var s: DarwinBoolean = false
    return AudioObjectIsPropertySettable(id, &a, &s) == noErr && s.boolValue
}

func channelCount(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
    var a = addr(kAudioDevicePropertyStreamConfiguration, scope)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size),
                                               alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return 0 }
    let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    var total = 0
    for buffer in list { total += Int(buffer.mNumberChannels) }
    return total
}

func setFloat32(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector,
                _ scope: AudioObjectPropertyScope, _ v: Float32) -> OSStatus {
    var a = addr(sel, scope)
    var x = v
    return AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &x)
}

func setUInt32(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector,
               _ scope: AudioObjectPropertyScope, _ v: UInt32) -> OSStatus {
    var a = addr(sel, scope)
    var x = v
    return AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &x)
}

func fail(_ msg: String) -> Never {
    print("error|\(msg)")
    exit(2)
}

func scopeFor(_ s: String) -> AudioObjectPropertyScope {
    if s == "out" { return kAudioObjectPropertyScopeOutput }
    if s == "in" { return kAudioObjectPropertyScopeInput }
    fail("scope must be out or in, got \(s)")
}

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else { fail("usage: helper list|roles|controls|caps|plugin-devices|set-default|set-volume|set-mute") }

switch cmd {
case "list":
    for id in deviceIDs() {
        print("device|\(uid(of: id) ?? "?")|\(name(of: id) ?? "?")")
    }

case "roles":
    let roles: [(String, AudioObjectPropertySelector)] = [
        ("default_out", kAudioHardwarePropertyDefaultOutputDevice),
        ("default_sout", kAudioHardwarePropertyDefaultSystemOutputDevice),
        ("default_in", kAudioHardwarePropertyDefaultInputDevice),
    ]
    for (label, sel) in roles {
        if let d = defaultDevice(sel) {
            print("\(label)|\(uid(of: d) ?? "?")|\(name(of: d) ?? "?")")
        } else {
            print("\(label)|?|?")
        }
    }

case "controls":
    guard args.count >= 2 else { fail("controls <uid>") }
    guard let id = deviceID(forUID: args[1]) else { fail("device not found: \(args[1])") }
    let ov = readFloat32(id, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput)
    let om = readUInt32(id, kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
    let iv = readFloat32(id, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeInput)
    let im = readUInt32(id, kAudioDevicePropertyMute, kAudioObjectPropertyScopeInput)
    print("uid=\(args[1])")
    print("name=\(name(of: id) ?? "?")")
    print("out_vol=\(ov.map { String(format: "%.6f", $0) } ?? "NA")")
    print("out_vol_settable=\(isSettable(id, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput) ? 1 : 0)")
    print("out_mute=\(om.map { String($0) } ?? "NA")")
    print("out_mute_settable=\(isSettable(id, kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput) ? 1 : 0)")
    print("in_vol=\(iv.map { String(format: "%.6f", $0) } ?? "NA")")
    print("in_vol_settable=\(isSettable(id, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeInput) ? 1 : 0)")
    print("in_mute=\(im.map { String($0) } ?? "NA")")
    print("in_mute_settable=\(isSettable(id, kAudioDevicePropertyMute, kAudioObjectPropertyScopeInput) ? 1 : 0)")

case "caps":
    guard args.count >= 2 else { fail("caps <uid>") }
    guard let id = deviceID(forUID: args[1]) else { fail("device not found: \(args[1])") }
    print("out_channels=\(channelCount(id, kAudioObjectPropertyScopeOutput))")
    print("in_channels=\(channelCount(id, kAudioObjectPropertyScopeInput))")

case "plugin-devices":
    guard args.count >= 2 else { fail("plugin-devices <bundle-id>") }
    guard let plugin = pluginID(forBundleID: args[1]) else {
        fail("plugin not loaded: \(args[1])")
    }
    let ids = pluginDeviceIDs(plugin)
    print("plugin|\(args[1])|ok|\(ids.count)")
    for id in ids {
        print("device|\(uid(of: id) ?? "?")|\(name(of: id) ?? "?")")
    }

case "set-default":
    guard args.count >= 3 else { fail("set-default <dOut|sOut|dIn> <uid>") }
    let sel: AudioObjectPropertySelector
    switch args[1] {
    case "dOut": sel = kAudioHardwarePropertyDefaultOutputDevice
    case "sOut": sel = kAudioHardwarePropertyDefaultSystemOutputDevice
    case "dIn": sel = kAudioHardwarePropertyDefaultInputDevice
    default: fail("role must be dOut, sOut or dIn")
    }
    guard let id = deviceID(forUID: args[2]) else { fail("device not found: \(args[2])") }
    var a = addr(sel)
    var dev = id
    let st = AudioObjectSetPropertyData(systemObject(), &a, 0, nil,
                                        UInt32(MemoryLayout<AudioDeviceID>.size), &dev)
    if st != noErr { fail("set-default \(args[1]) failed status=\(st)") }
    print("set-default|\(args[1])|\(args[2])|ok")

case "set-volume":
    guard args.count >= 4 else { fail("set-volume <uid> <out|in> <float>") }
    guard let id = deviceID(forUID: args[1]) else { fail("device not found: \(args[1])") }
    guard let v = Float32(args[3]) else { fail("bad volume: \(args[3])") }
    let st = setFloat32(id, kAudioDevicePropertyVolumeScalar, scopeFor(args[2]), v)
    if st != noErr { fail("set-volume failed status=\(st)") }
    print("set-volume|\(args[1])|\(args[2])|\(v)|ok")

case "set-mute":
    guard args.count >= 4 else { fail("set-mute <uid> <out|in> <0|1>") }
    guard let id = deviceID(forUID: args[1]) else { fail("device not found: \(args[1])") }
    guard let v = UInt32(args[3]), v == 0 || v == 1 else { fail("bad mute: \(args[3])") }
    let st = setUInt32(id, kAudioDevicePropertyMute, scopeFor(args[2]), v)
    if st != noErr { fail("set-mute failed status=\(st)") }
    print("set-mute|\(args[1])|\(args[2])|\(v)|ok")

default:
    fail("unknown command: \(cmd)")
}
R7_HELPER_SWIFT
  if ! swiftc -swift-version 5 -O -o "$HELPER" "$TMP/helper.swift" \
       -framework CoreAudio -framework Foundation >"$TMP/helper-build.log" 2>&1; then
    failmsg "CoreAudio helper failed to compile"
    sed -n '1,25p' "$TMP/helper-build.log"
    return 1
  fi
  return 0
}

build_writer() {
  WRITER="$TMP/writer"
  cat >"$TMP/writer.swift" <<'R7_WRITER_SWIFT'
// R7 tone writer: 440 Hz, 48 kHz, 2 ch, Float32, amplitude 0.5, into one
// CoreAudio device selected by UID. It never consults the device volume.
import Foundation
import AudioToolbox
import CoreAudio

let args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 2, let seconds = Double(args[1]), seconds > 0 else {
    FileHandle.standardError.write("usage: writer <device-uid> <seconds>\n".data(using: .utf8)!)
    exit(2)
}
let wantedUID = args[0]

func addr(_ sel: AudioObjectPropertySelector,
          _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
          _ elem: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
    return AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: elem)
}

func systemObject() -> AudioObjectID { AudioObjectID(kAudioObjectSystemObject) }

func deviceIDs() -> [AudioDeviceID] {
    var a = addr(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    if AudioObjectGetPropertyDataSize(systemObject(), &a, 0, nil, &size) != noErr { return [] }
    let n = Int(size) / MemoryLayout<AudioDeviceID>.size
    if n == 0 { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: n)
    let st = ids.withUnsafeMutableBufferPointer { buf -> OSStatus in
        AudioObjectGetPropertyData(systemObject(), &a, 0, nil, &size, buf.baseAddress!)
    }
    return st == noErr ? ids : []
}

func uid(of id: AudioObjectID) -> String? {
    var a = addr(kAudioDevicePropertyDeviceUID)
    var value: CFString? = nil
    var size = UInt32(MemoryLayout<CFString?>.size)
    let st = withUnsafeMutablePointer(to: &value) { p -> OSStatus in
        AudioObjectGetPropertyData(id, &a, 0, nil, &size, UnsafeMutableRawPointer(p))
    }
    guard st == noErr, let s = value else { return nil }
    return s as String
}

func deviceID(forUID u: String) -> AudioDeviceID? {
    for id in deviceIDs() where uid(of: id) == u { return id }
    return nil
}

guard let deviceID = deviceID(forUID: wantedUID) else {
    FileHandle.standardError.write("writer: device not found: \(wantedUID)\n".data(using: .utf8)!)
    exit(2)
}

let sampleRate = 48000.0
let frequency = 440.0
let amplitude = 0.5
var phase = 0.0
let twoPi = 2.0 * Double.pi
let step = twoPi * frequency / sampleRate

let callback: AURenderCallback = { _, _, _, _, frameCount, ioData in
    guard let ioData = ioData else { return noErr }
    let bufferList = UnsafeMutableAudioBufferListPointer(ioData)
    let frames = Int(frameCount)
    for buffer in bufferList {
        guard let data = buffer.mData else { continue }
        let capacity = Int(buffer.mDataByteSize) / MemoryLayout<Float32>.size
        let out = data.assumingMemoryBound(to: Float32.self)
        var i = 0
        var f = 0
        while f < frames {
            let sample = Float32(sin(phase) * amplitude)
            phase += step
            if phase > twoPi { phase -= twoPi }
            if i + 1 < capacity {
                out[i] = sample
                out[i + 1] = sample
            }
            i += 2
            f += 1
        }
    }
    return noErr
}

var desc = AudioComponentDescription(
    componentType: kAudioUnitType_Output,
    componentSubType: kAudioUnitSubType_HALOutput,
    componentManufacturer: kAudioUnitManufacturer_Apple,
    componentFlags: 0,
    componentFlagsMask: 0)
guard let component = AudioComponentFindNext(nil, &desc) else {
    FileHandle.standardError.write("writer: HAL output unit not found\n".data(using: .utf8)!)
    exit(2)
}
var unit: AudioComponentInstance? = nil
guard AudioComponentInstanceNew(component, &unit) == noErr, let audioUnit = unit else {
    FileHandle.standardError.write("writer: cannot instantiate HAL output unit\n".data(using: .utf8)!)
    exit(2)
}

var dev = deviceID
var st = AudioUnitSetProperty(audioUnit, kAudioOutputUnitProperty_CurrentDevice,
                              kAudioUnitScope_Global, 0, &dev,
                              UInt32(MemoryLayout<AudioDeviceID>.size))
if st != noErr {
    FileHandle.standardError.write("writer: cannot select device status=\(st)\n".data(using: .utf8)!)
    exit(2)
}

var format = AudioStreamBasicDescription(
    mSampleRate: sampleRate,
    mFormatID: kAudioFormatLinearPCM,
    mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
    mBytesPerPacket: 8,
    mFramesPerPacket: 1,
    mBytesPerFrame: 8,
    mChannelsPerFrame: 2,
    mBitsPerChannel: 32,
    mReserved: 0)
st = AudioUnitSetProperty(audioUnit, kAudioUnitProperty_StreamFormat,
                          kAudioUnitScope_Input, 0, &format,
                          UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
if st != noErr {
    FileHandle.standardError.write("writer: cannot set stream format status=\(st)\n".data(using: .utf8)!)
    exit(2)
}

var cb = AURenderCallbackStruct(inputProc: callback, inputProcRefCon: &phase)
st = AudioUnitSetProperty(audioUnit, kAudioUnitProperty_SetRenderCallback,
                          kAudioUnitScope_Input, 0, &cb,
                          UInt32(MemoryLayout<AURenderCallbackStruct>.size))
if st != noErr {
    FileHandle.standardError.write("writer: cannot set render callback status=\(st)\n".data(using: .utf8)!)
    exit(2)
}

st = AudioUnitInitialize(audioUnit)
if st != noErr {
    FileHandle.standardError.write("writer: AudioUnitInitialize status=\(st)\n".data(using: .utf8)!)
    exit(2)
}
st = AudioOutputUnitStart(audioUnit)
if st != noErr {
    FileHandle.standardError.write("writer: AudioOutputUnitStart status=\(st)\n".data(using: .utf8)!)
    exit(2)
}
print("writer|started|\(wantedUID)|\(seconds)")
fflush(stdout)
Thread.sleep(forTimeInterval: seconds)
AudioOutputUnitStop(audioUnit)
AudioUnitUninitialize(audioUnit)
AudioComponentInstanceDispose(audioUnit)
print("writer|stopped")
R7_WRITER_SWIFT
  if ! swiftc -swift-version 5 -O -o "$WRITER" "$TMP/writer.swift" \
       -framework AudioToolbox -framework CoreAudio -framework Foundation >"$TMP/writer-build.log" 2>&1; then
    failmsg "tone writer failed to compile"
    sed -n '1,25p' "$TMP/writer-build.log"
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Device / bundle / ffmpeg queries
# ---------------------------------------------------------------------------

# Every CoreAudio helper read is bounded. The P0-P5 stimuli run after the
# default output/volume were already changed, so a wedged coreaudiod/HAL must
# not hang the test before its INT/TERM trap can restore the system. with_timeout
# is defined below but only resolved when these functions are called.
helper_list() { with_timeout 10 "$HELPER" list; }

helper_roles() { with_timeout 10 "$HELPER" roles; }

role_uid() { # <roles-text> <label>
  printf '%s\n' "$1" | awk -F'|' -v l="$2" '$1==l {print $2; exit}'
}

role_name() { # <roles-text> <label>
  printf '%s\n' "$1" | awk -F'|' -v l="$2" '$1==l {print $3; exit}'
}

control_field() { # <controls-text> <key>
  printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1
}

device_uids_by_name() { # <name>
  helper_list | awk -F'|' -v n="$1" '$1=="device" && $3==n {print $2}'
}

device_name_by_uid() { # <uid>
  helper_list | awk -F'|' -v u="$1" '$1=="device" && $2==u {print $3; exit}'
}

device_out_channels() { # <uid>
  local caps
  caps="$(with_timeout 5 "$HELPER" caps "$1" 2>/dev/null || true)"
  control_field "$caps" out_channels
}

device_has_output() { # <uid>
  local n
  n="$(device_out_channels "$1")"
  case "$n" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$n" -gt 0 ]
}

choose_alternate_output() { # <exclude-uid>; echoes a different output device uid
  local exclude="$1" candidate
  if [ -n "$ST_ORIG_OUT_UID" ] && [ "$ST_ORIG_OUT_UID" != "$exclude" ] &&
     device_has_output "$ST_ORIG_OUT_UID"; then
    printf '%s\n' "$ST_ORIG_OUT_UID"
    return 0
  fi
  while IFS='|' read -r _ candidate _; do
    [ -n "$candidate" ] || continue
    [ "$candidate" = "?" ] && continue
    [ "$candidate" = "$exclude" ] && continue
    if device_has_output "$candidate"; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done < <(helper_list)
  return 1
}

ffmpeg_audio_index() { # <name>
  local name="$1" listing line
  # Enumeration can block forever when TCC is undecided or coreaudiod is wedged;
  # --check must fail rather than hang before it ever mutates anything.
  listing="$(with_timeout 15 ffmpeg -nostdin -hide_banner -f avfoundation -list_devices true -i '' 2>&1 || true)"
  line="$(printf '%s\n' "$listing" | sed -n '/AVFoundation audio devices:/,$p' \
    | awk -v suffix="] $name" 'length($0) >= length(suffix) && substr($0, length($0) - length(suffix) + 1) == suffix { print; exit }')"
  [ -n "$line" ] || return 1
  printf '%s\n' "$line" | sed -n 's/.*\[\([0-9][0-9]*\)\].*/\1/p' | head -1
}

ffmpeg_has_avfoundation() {
  ffmpeg -hide_banner -devices 2>/dev/null | grep -Eq '^ *D +avfoundation'
}

bundle_field() { # <bundle> <plist-key>; prints the raw value, nothing when unreadable
  local value
  # Exit status is the only proof a value was read: macOS 14/15 print a
  # missing-key error to STDOUT, which `|| true` would pass off as the value.
  value="$(plutil -extract "$2" raw -o - "$1/Contents/Info.plist" 2>/dev/null)" || return 0
  printf '%s\n' "$value"
}

bundle_exec_path() { # <bundle>
  local b="$1" e
  e="$(bundle_field "$b" CFBundleExecutable)"
  [ -n "$e" ] || e=BlackHole
  printf '%s/Contents/MacOS/%s' "$b" "$e"
}

bundle_sha() { # <bundle>
  local exe
  exe="$(bundle_exec_path "$1")"
  [ -f "$exe" ] || return 1
  shasum -a 256 "$exe" | awk '{print $1}'
}

inspect_bundles() {
  local b n i sha out=""
  for b in "$HAL_DIR"/*.driver; do
    [ -d "$b" ] || continue
    [ -f "$b/Contents/Info.plist" ] || continue
    n="$(bundle_field "$b" CFBundleName)"
    i="$(bundle_field "$b" CFBundleIdentifier)"
    sha="$(bundle_sha "$b" 2>/dev/null || true)"
    out="${out}${b}|${n}|${i}|${sha}"$'\n'
  done
  BUNDLES="$out"
}

bundles_by_name() { # <name>
  printf '%s\n' "$BUNDLES" | awk -F'|' -v n="$1" 'NF>=4 && $2==n {print}'
}

bundles_by_id() { # <bundle-id>
  printf '%s\n' "$BUNDLES" | awk -F'|' -v i="$1" 'NF>=4 && $3==i {print}'
}

is_legacy_id() { # <bundle-id>
  local want="$1" id
  for id in $LEGACY_DRIVER_IDS; do
    [ "$want" = "$id" ] && return 0
  done
  return 1
}

bundles_with_legacy_ids() { # prints installed bundles whose ID is a legacy one
  local id
  for id in $LEGACY_DRIVER_IDS; do
    bundles_by_id "$id"
  done
}

plugin_uids() { # <bundle-id>; prints the CoreAudio UIDs owned by that HAL plug-in
  with_timeout 10 "$HELPER" plugin-devices "$1" 2>/dev/null \
    | awk -F'|' '$1 == "device" {print $2}'
}

plugin_has_uid() { # <bundle-id> <uid>
  plugin_uids "$1" | grep -qxF "$2"
}

resolve_driver() {
  RESOLVED_DRIVER=""
  if [ -n "$DRIVER_ARG" ]; then
    if [ -d "$DRIVER_ARG" ]; then
      RESOLVED_DRIVER="$DRIVER_ARG"
      return 0
    fi
    return 1
  fi
  local c
  # Prefer the signed, installable dist bundle. A raw xcodebuild product is
  # only linker-signed, so its executable hash differs from the signed bundle
  # that is actually installed; using it by default makes --check fail after
  # the signed dist bundle was installed.
  for c in \
    "$DIST_DRIVER" \
    "$BUILD_ROOT/Release/BlackHole.driver" \
    "$BUILD_ROOT/BlackHole.driver"; do
    if [ -d "$c" ]; then
      RESOLVED_DRIVER="$c"
      return 0
    fi
  done
  c="$(find "$BUILD_ROOT" -maxdepth 3 -name '*.driver' -type d 2>/dev/null | head -1)"
  if [ -n "$c" ]; then
    RESOLVED_DRIVER="$c"
    return 0
  fi
  return 1
}

concurrency_hits() {
  local hits="" others
  others="$(verify_instances)"
  if [ -n "$others" ]; then
    hits="${hits}another verify-input-mute.sh (pid(s) $others); "
  fi
  if lsof -nP -iTCP:17890 -sTCP:LISTEN >/dev/null 2>&1; then
    hits="${hits}TCP 17890 listener (lsof); "
  fi
  if pgrep -x pcm2blackhole >/dev/null 2>&1; then
    hits="${hits}pcm2blackhole; "
  fi
  if pgrep -f '[p]cm2blackhole --tcp' >/dev/null 2>&1; then
    hits="${hits}pcm2blackhole --tcp; "
  fi
  if pgrep -x "$APP_PROCESS" >/dev/null 2>&1; then
    hits="${hits}${APP_PROCESS}; "
  fi
  if pgrep -f "[${APP_PROCESS:0:1}]${APP_PROCESS:1}.app/Contents/MacOS/$APP_PROCESS" >/dev/null 2>&1; then
    hits="${hits}${APP_PROCESS}.app; "
  fi
  if pgrep -f '[/]Applications/Typeless.app/Contents/MacOS/Typeless' >/dev/null 2>&1; then
    hits="${hits}Typeless; "
  fi
  printf '%s' "$hits"
}

# ---------------------------------------------------------------------------
# Audio measurement
# ---------------------------------------------------------------------------

# Recursively signal a process and all of its descendants (no pgrep needed).
kill_tree() { # <signal> <pid>
  local sig="$1" pid="$2" child
  [ -n "$pid" ] || return 0
  for child in $(ps -axo pid=,ppid= 2>/dev/null | awk -v p="$pid" '$2==p {print $1}'); do
    kill_tree "$sig" "$child"
  done
  kill -"$sig" "$pid" 2>/dev/null || true
  return 0
}

with_timeout() { # <seconds> <command...>
  local secs="$1"; shift
  local marker rc
  marker="$(mktemp "${TMPDIR:-/tmp}/with-timeout.XXXXXX")" || marker=""
  ( "$@" ) &
  local pid=$!
  (
    sleeppid=""
    trap 'if [ -n "$sleeppid" ]; then kill -TERM "$sleeppid" 2>/dev/null || true; fi; jobs -p 2>/dev/null | while IFS= read -r p; do kill -TERM "$p" 2>/dev/null || true; done; exit 0' TERM
    sleep "$secs" &
    sleeppid=$!
    if ! wait "$sleeppid" 2>/dev/null; then
      exit 0
    fi
    if [ -n "$marker" ]; then
      printf 'timeout\n' > "$marker" 2>/dev/null || true
    fi
    kill_tree TERM "$pid"
    sleep 2 &
    sleeppid=$!
    if ! wait "$sleeppid" 2>/dev/null; then
      exit 0
    fi
    kill_tree KILL "$pid"
  ) >/dev/null 2>&1 &
  local watcher=$!
  wait "$pid"
  rc=$?
  kill -TERM "$watcher" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true
  # Fallback if the watcher somehow outlived its TERM trap: kill its tree too.
  kill_tree KILL "$watcher" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true
  # If the watcher had to be killed or left anything behind, make sure the
  # command's whole tree is gone as well.
  kill_tree KILL "$pid"
  # A timed-out child may exit 0 after its descendants are killed (for example
  # a shell whose `wait` returns once the background sleep is terminated).
  # Report the timeout distinctly so callers never mistake it for success.
  if [ -n "$marker" ] && [ -s "$marker" ]; then
    rc=124
  fi
  if [ -n "$marker" ]; then
    rm -f "$marker" 2>/dev/null || true
  fi
  return "$rc"
}

capture_audio() { # <seconds> <outfile>
  local secs="$1" out="$2"
  rm -f -- "$out"
  with_timeout $((secs + 15)) ffmpeg -nostdin -hide_banner -loglevel error \
    -f avfoundation -i ":${FFMPEG_AUDIO_INDEX}" -t "$secs" \
    -ar 48000 -ac 2 -c:a pcm_s16le -y "$out" >"$TMP/capture.log" 2>&1
}

measure_max_db() { # <wav>
  local wav="$1" log="$TMP/measure.log" db
  : >"$log"
  with_timeout 20 ffmpeg -nostdin -hide_banner -i "$wav" \
    -af 'bandpass=f=440:width_type=h:w=40,volumedetect' -f null - \
    >/dev/null 2>"$log"
  db="$(sed -n 's/.*max_volume: \(-\{0,1\}[0-9.]*\) dB.*/\1/p' "$log" | tail -1)"
  printf '%s' "$db"
}

classify_db() { # <db>
  awk -v v="$1" 'BEGIN { if (v > -30) print "signal"; else if (v <= -70) print "silence"; else print "invalid" }'
}

float_eq() { # <a> <b> [tol]
  awk -v a="$1" -v b="$2" -v t="${3:-0.0001}" 'BEGIN { d=a-b; if (d<0) d=-d; exit !(d<=t) }'
}

wait_control() { # <uid> <key> <want> [seconds]
  local uid="$1" key="$2" want="$3" secs="${4:-3}" i=0 max val ctl
  max=$((secs * 4))
  while [ "$i" -lt "$max" ]; do
    ctl="$(with_timeout 5 "$HELPER" controls "$uid" 2>/dev/null)" || ctl=""
    val="$(control_field "$ctl" "$key")"
    if [ -n "$val" ] && [ "$val" != "NA" ]; then
      case "$key" in
        out_mute|in_mute)
          [ "$val" = "$want" ] && return 0 ;;
        *)
          float_eq "$val" "$want" 0.0001 && return 0 ;;
      esac
    fi
    sleep 0.25
    i=$((i + 1))
  done
  return 1
}

assert_role() { # <role-label> <uid>
  local roles
  roles="$(helper_roles)"
  [ "$(role_uid "$roles" "$1")" = "$2" ]
}

# ---------------------------------------------------------------------------
# Check mode (read-only)
# ---------------------------------------------------------------------------

check_mode() {
  local fails=0 uids count roles dout_uid dout_name sout_uid din_uid din_name alt alt_name
  local ctl exe sha bundles install_hint driver_path driver_sha driver_id
  local new_bundles new_count legacy_bundles legacy_count
  local osa volume muted audio_index
  section "preflight" "tools and temporary helper"
  need_tool swiftc || fails=$((fails + 1))
  need_tool ffmpeg || fails=$((fails + 1))
  need_tool osascript || fails=$((fails + 1))
  need_tool plutil || fails=$((fails + 1))
  need_tool shasum || fails=$((fails + 1))
  need_tool lsof || fails=$((fails + 1))
  need_tool pgrep || fails=$((fails + 1))
  if [ "$fails" -ne 0 ]; then
    printf 'summary: check INVALID (missing tools)\n' >&2
    exit "$EXIT_INVALID"
  fi
  make_tmp
  trap cleanup_tmp EXIT
  if ! build_helper; then
    printf 'summary: check INVALID (helper compile failed)\n' >&2
    exit "$EXIT_INVALID"
  fi
  ok "CoreAudio helper compiled in $TMP"

  section "device" "target '$TARGET_NAME'"
  uids="$(device_uids_by_name "$TARGET_NAME")"
  count=$(printf '%s\n' "$uids" | grep -c . || true)
  if [ "$count" -eq 1 ]; then
    TARGET_UID="$(printf '%s\n' "$uids" | head -1)"
    ok "exactly one CoreAudio device named '$TARGET_NAME' (uid $TARGET_UID)"
  else
    fails=$((fails + 1))
    failmsg "$count CoreAudio devices named '$TARGET_NAME', expected exactly 1"
    printf '  devices:\n'
    helper_list | sed 's/^/    /'
  fi

  if [ -n "$TARGET_UID" ]; then
    ctl="$("$HELPER" controls "$TARGET_UID" 2>/dev/null || true)"
    if [ -n "$ctl" ]; then
      ok "target controls readable (out_vol=$(control_field "$ctl" out_vol) out_mute=$(control_field "$ctl" out_mute) in_vol=$(control_field "$ctl" in_vol) in_mute=$(control_field "$ctl" in_mute))"
      if [ "$(control_field "$ctl" out_vol_settable)" = "1" ] && [ "$(control_field "$ctl" out_mute_settable)" = "1" ]; then
        ok "target output volume/mute are settable"
      else
        fails=$((fails + 1)); failmsg "target output volume/mute are not both settable"
      fi
    else
      fails=$((fails + 1)); failmsg "target controls unreadable"
    fi
  fi

  section "roles" "current default audio devices"
  roles="$(helper_roles)"
  dout_uid="$(role_uid "$roles" default_out)"
  dout_name="$(role_name "$roles" default_out)"
  sout_uid="$(role_uid "$roles" default_sout)"
  din_uid="$(role_uid "$roles" default_in)"
  din_name="$(role_name "$roles" default_in)"
  info "default output: ${dout_name:-?} (${dout_uid:-?})"
  info "default system output: $(role_name "$roles" default_sout) (${sout_uid:-?})"
  info "default input: ${din_name:-?} (${din_uid:-?})"
  if [ -n "$TARGET_UID" ] && [ "$din_uid" != "$TARGET_UID" ]; then
    warn "default input is not the target; Typeless Auto-detect would follow the other device"
  fi
  ST_ORIG_OUT_UID="$dout_uid"
  alt="$(choose_alternate_output "$TARGET_UID" 2>/dev/null || true)"
  if [ -n "$alt" ]; then
    alt_name="$(device_name_by_uid "$alt")"
    info "P5 alternate default output: ${alt_name:-?} ($alt)"
  else
    if [ "$TARGET_MODE" = "fixed" ]; then
      fails=$((fails + 1))
      failmsg "no non-target output device is available for the P5 sOut-only topology"
    else
      warn "no non-target output device; P5 sOut-only coverage will be skipped"
    fi
  fi

  section "ffmpeg" "AVFoundation capture"
  if ffmpeg_has_avfoundation; then
    ok "ffmpeg supports the avfoundation input device"
  else
    fails=$((fails + 1)); failmsg "ffmpeg has no avfoundation demuxer"
  fi
  audio_index="$(ffmpeg_audio_index "$TARGET_NAME" 2>/dev/null || true)"
  if [ -n "$audio_index" ]; then
    ok "ffmpeg lists '$TARGET_NAME' as audio device index $audio_index"
  else
    fails=$((fails + 1)); failmsg "ffmpeg does not list '$TARGET_NAME'"
  fi

  section "bundles" "installed HAL drivers"
  inspect_bundles
  printf '%s' "$BUNDLES" | while IFS='|' read -r b n i sha; do
    [ -n "$b" ] || continue
    printf '  info  %s name=%s\n' "$b" "$n"
  done
  if [ -n "$TARGET_UID" ]; then
    new_bundles="$(bundles_by_id "$FIXED_BUNDLE_ID")"
    new_count=$(printf '%s\n' "$new_bundles" | grep -c . || true)
    legacy_bundles="$(bundles_with_legacy_ids)"
    legacy_count=$(printf '%s\n' "$legacy_bundles" | grep -c . || true)
    if [ "$TARGET_MODE" = "buggy" ]; then
      # Historical bundle: selected explicitly with --expect-buggy, never by
      # display name. The target UID must belong to that HAL plug-in.
      if [ "$new_count" -eq 0 ] && [ "$legacy_count" -eq 1 ]; then
        local target_id
        target_id="$(printf '%s\n' "$legacy_bundles" | awk -F'|' '{print $3; exit}')"
        ok "installed bundle is a historical driver ($target_id): old read path, not certifiable as fixed"
        if plugin_has_uid "$target_id" "$TARGET_UID"; then
          ok "target uid $TARGET_UID is provided by HAL plug-in $target_id"
        else
          fails=$((fails + 1))
          failmsg "target uid $TARGET_UID is not in the device list of HAL plug-in $target_id"
        fi
      else
        fails=$((fails + 1))
        failmsg "target '$TARGET_NAME': expected 0 current and 1 historical driver bundle (got $new_count/$legacy_count)"
      fi
    else
      # Current driver, selected by bundle ID; the display name alone is not
      # unique (the oldest historical bundle shares "soundcore Work").
      if [ "$new_count" -eq 1 ]; then
        ok "exactly one installed bundle carries $FIXED_BUNDLE_ID"
        if plugin_has_uid "$FIXED_BUNDLE_ID" "$TARGET_UID"; then
          ok "target uid $TARGET_UID is provided by HAL plug-in $FIXED_BUNDLE_ID"
        else
          fails=$((fails + 1))
          failmsg "target uid $TARGET_UID is not in the device list of HAL plug-in $FIXED_BUNDLE_ID"
        fi
      else
        fails=$((fails + 1)); failmsg "$new_count installed bundles carry $FIXED_BUNDLE_ID, expected exactly 1"
      fi
      if [ "$legacy_count" -eq 0 ]; then
        ok "no historical driver bundle is installed"
      else
        fails=$((fails + 1))
        failmsg "$legacy_count historical driver bundle(s) still installed: $(printf '%s\n' "$legacy_bundles" | awk -F'|' '{printf "%s(%s) ", $1, $3}')"
      fi
    fi
  fi

  driver_path=""
  driver_sha=""
  driver_id=""
  if resolve_driver; then
    driver_path="$RESOLVED_DRIVER"
    driver_sha="$(bundle_sha "$driver_path" 2>/dev/null || true)"
    driver_id="$(bundle_field "$driver_path" CFBundleIdentifier)"
    info "candidate --driver: $driver_path (id=$driver_id sha=${driver_sha:0:12})"
    case "$TARGET_MODE" in
      buggy)
        if is_legacy_id "$driver_id"; then
          ok "--driver bundle identity '$driver_id' is a historical driver"
        else
          fails=$((fails + 1)); failmsg "--driver bundle id '$driver_id' is not a historical driver"
        fi
        ;;
      *)
        if [ "$driver_id" = "$FIXED_BUNDLE_ID" ]; then
          ok "--driver bundle identity is $FIXED_BUNDLE_ID"
        else
          fails=$((fails + 1)); failmsg "--driver bundle id '$driver_id' is not $FIXED_BUNDLE_ID"
        fi
        ;;
    esac
    if [ -n "$TARGET_UID" ] && [ "$TARGET_MODE" = "fixed" ]; then
      local installed_sha
      installed_sha="$(printf '%s\n' "$new_bundles" | awk -F'|' '{print $4; exit}')"
      if [ -n "$installed_sha" ] && [ -n "$driver_sha" ]; then
        if [ "$installed_sha" = "$driver_sha" ]; then
          ok "installed executable hash matches the candidate --driver"
        else
          fails=$((fails + 1))
          failmsg "installed hash ${installed_sha:0:12} != --driver hash ${driver_sha:0:12}; pass --driver <installed bundle> or reinstall"
        fi
      fi
    fi
  else
    if [ -n "$DRIVER_ARG" ]; then
      fails=$((fails + 1)); failmsg "explicit --driver is not a bundle directory: $DRIVER_ARG"
    else
      warn "no candidate driver bundle; fixed --run needs --driver <installed bundle>"
    fi
  fi

  section "system" "current output settings (read-only)"
  osa="$(with_timeout 10 osascript -e 'get volume settings' 2>/dev/null || true)"
  volume="$(printf '%s\n' "$osa" | sed -n 's/.*output volume:\([0-9][0-9]*\).*/\1/p')"
  muted="$(printf '%s\n' "$osa" | sed -n -E 's/.*output muted:(true|false).*/\1/p')"
  if [ -n "$volume" ] && [ -n "$muted" ]; then
    ok "osascript output volume=$volume muted=$muted"
  else
    warn "could not read 'get volume settings'"
  fi

  section "plan" "what --run would change and restore"
  printf '  info  save: target out_vol/out_mute/in_vol/in_mute, target uid/name\n'
  printf '  info  save: original default output uid/name, original system output uid\n'
  printf '  info  save: osascript output volume=%s muted=%s\n' "${volume:-?}" "${muted:-?}"
  printf '  info  mutate: target becomes default output (+ system output when the OS allows)\n'
  printf '  info  phases: P0 no-writer silence; P1 tone+100/unmuted signal; P2 output mute signal;\n'
  printf '  info          P3 volume 0 signal; P4 restore-100 signal; P5 dOut=another output,\n'
  printf '  info          target=sOut, target mute/volume written directly, input must survive\n'
  printf '  info  restore: default output, system output, osascript volume/mute, then target controls\n'

  local hits
  hits="$(concurrency_hits)"
  if [ -n "$hits" ]; then
    warn "concurrent writer(s) running: $hits (--run will refuse until they quit)"
  fi

  printf '\n'
  if [ "$fails" -eq 0 ]; then
    printf 'summary: check PASS (deployment test looks runnable for %s)\n' "$TARGET_NAME"
    exit "$EXIT_PASS"
  fi
  printf 'summary: check INVALID (%s issue(s)); nothing was changed\n' "$fails" >&2
  exit "$EXIT_INVALID"
}

# ---------------------------------------------------------------------------
# State save / restore
# ---------------------------------------------------------------------------

state_file_completed() { # <file>
  grep -qx 'completed=1' "$1" 2>/dev/null
}

write_state_file() {
  local f="${STATE_FILE_ARG:-$DEFAULT_STATE_FILE}" allow_overwrite=0 tmpf
  STATE_FILE="$f"
  if [ "$STATE_OWNED" -eq 1 ]; then
    allow_overwrite=1
  fi
  if [ -e "$f" ] && [ "$allow_overwrite" -ne 1 ]; then
    if state_file_completed "$f"; then
      : # A completed run may be replaced; it no longer needs recovery.
    else
      printf 'refusing to overwrite pending state file: %s\n' "$f" >&2
      printf 'a previous run did not verify its restore; recover it first:\n' >&2
      printf '  %s --restore %s\n' "$SELF" "$f" >&2
      return 2
    fi
  fi
  # Write to a same-directory temp file, restrict it, then replace atomically;
  # a failure leaves the old state file untouched and removes the temp file.
  tmpf="$f.tmp.$$"
  (
    umask 077
    {
      printf 'format=1\n'
      printf 'completed=0\n'
      printf 'mode=%s\n' "$TARGET_MODE"
      printf 'target_uid=%s\n' "$ST_TARGET_UID"
      printf 'target_name=%s\n' "$ST_TARGET_NAME"
      printf 'target_out_vol=%s\n' "$ST_TARGET_OUT_VOL"
      printf 'target_out_mute=%s\n' "$ST_TARGET_OUT_MUTE"
      printf 'target_in_vol=%s\n' "$ST_TARGET_IN_VOL"
      printf 'target_in_mute=%s\n' "$ST_TARGET_IN_MUTE"
      printf 'orig_out_uid=%s\n' "$ST_ORIG_OUT_UID"
      printf 'orig_out_name=%s\n' "$ST_ORIG_OUT_NAME"
      printf 'orig_sout_uid=%s\n' "$ST_ORIG_SOUT_UID"
      printf 'sout_changed=%s\n' "$SOUT_CHANGED"
      printf 'osascript_output_volume=%s\n' "$ST_OSA_VOLUME"
      printf 'osascript_output_muted=%s\n' "$ST_OSA_MUTED"
    } >"$tmpf"
  ) || { rm -f -- "$tmpf" 2>/dev/null || true; return 1; }
  chmod 600 "$tmpf" || { rm -f -- "$tmpf" 2>/dev/null || true; return 1; }
  mv -f -- "$tmpf" "$f" 2>/dev/null || { rm -f -- "$tmpf" 2>/dev/null || true; return 1; }
  STATE_OWNED=1
  return 0
}

mark_state_completed() {
  [ -n "$STATE_FILE" ] && [ -f "$STATE_FILE" ] || return 0
  [ "$STATE_OWNED" -eq 1 ] || return 0
  local tmpf="$STATE_FILE.tmp.$$"
  if grep -q '^completed=' "$STATE_FILE" 2>/dev/null; then
    sed 's/^completed=.*/completed=1/' "$STATE_FILE" >"$tmpf" 2>/dev/null || { rm -f -- "$tmpf"; return 1; }
  else
    { cat "$STATE_FILE"; printf 'completed=1\n'; } >"$tmpf" 2>/dev/null || { rm -f -- "$tmpf"; return 1; }
  fi
  chmod 600 "$tmpf" 2>/dev/null || { rm -f -- "$tmpf"; return 1; }
  mv -f -- "$tmpf" "$STATE_FILE" 2>/dev/null || { rm -f -- "$tmpf"; return 1; }
  return 0
}


load_state_file() { # <file>
  local f="$1" line k v
  ST_FORMAT=""
  ST_COMPLETED="0"
  ST_MODE=""
  ST_TARGET_UID=""; ST_TARGET_NAME=""
  ST_TARGET_OUT_VOL=""; ST_TARGET_OUT_MUTE=""
  ST_TARGET_IN_VOL=""; ST_TARGET_IN_MUTE=""
  ST_ORIG_OUT_UID=""; ST_ORIG_OUT_NAME=""
  ST_ORIG_SOUT_UID=""; SOUT_CHANGED="0"
  ST_OSA_VOLUME=""; ST_OSA_MUTED=""
  [ -f "$f" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      ''|'#'*) continue ;;
    esac
    k="${line%%=*}"
    v="${line#*=}"
    case "$k" in
      format) ST_FORMAT="$v" ;;
      completed) ST_COMPLETED="$v" ;;
      mode) ST_MODE="$v" ;;
      target_uid) ST_TARGET_UID="$v" ;;
      target_name) ST_TARGET_NAME="$v" ;;
      target_out_vol) ST_TARGET_OUT_VOL="$v" ;;
      target_out_mute) ST_TARGET_OUT_MUTE="$v" ;;
      target_in_vol) ST_TARGET_IN_VOL="$v" ;;
      target_in_mute) ST_TARGET_IN_MUTE="$v" ;;
      orig_out_uid) ST_ORIG_OUT_UID="$v" ;;
      orig_out_name) ST_ORIG_OUT_NAME="$v" ;;
      orig_sout_uid) ST_ORIG_SOUT_UID="$v" ;;
      sout_changed) SOUT_CHANGED="$v" ;;
      osascript_output_volume) ST_OSA_VOLUME="$v" ;;
      osascript_output_muted) ST_OSA_MUTED="$v" ;;
      *) warn "ignoring unknown state key: $k" ;;
    esac
  done <"$f"
  [ "$ST_FORMAT" = "1" ] || return 1
  [ -n "$ST_TARGET_UID" ] || return 1
  [ -n "$ST_ORIG_OUT_UID" ] || return 1
  return 0
}

state_value_ok() {
  case "$1" in
    ''|*[!0-9.]*) return 1 ;;
  esac
  return 0
}

restore_controls_from_vars() {
  local uid="$ST_TARGET_UID" rc=0
  case "$ST_TARGET_OUT_VOL" in ''|*[!0-9.]*) return 1 ;; esac
  case "$ST_TARGET_OUT_MUTE" in 0|1) ;; *) return 1 ;; esac
  with_timeout 10 "$HELPER" set-volume "$uid" out "$ST_TARGET_OUT_VOL" >/dev/null || rc=1
  with_timeout 10 "$HELPER" set-mute "$uid" out "$ST_TARGET_OUT_MUTE" >/dev/null || rc=1
  case "$ST_TARGET_IN_VOL" in
    ''|NA) ;;
    *[!0-9.]*) rc=1 ;;
    *) with_timeout 10 "$HELPER" set-volume "$uid" in "$ST_TARGET_IN_VOL" >/dev/null || rc=1 ;;
  esac
  case "$ST_TARGET_IN_MUTE" in
    ''|NA) ;;
    0|1) with_timeout 10 "$HELPER" set-mute "$uid" in "$ST_TARGET_IN_MUTE" >/dev/null || rc=1 ;;
    *) rc=1 ;;
  esac
  return "$rc"
}

restore_defaults_from_vars() {
  local rc=0
  with_timeout 15 "$HELPER" set-default dOut "$ST_ORIG_OUT_UID" >/dev/null || rc=1
  if [ "$SOUT_CHANGED" = "1" ] && [ -n "$ST_ORIG_SOUT_UID" ] && [ "$ST_ORIG_SOUT_UID" != "?" ]; then
    with_timeout 15 "$HELPER" set-default sOut "$ST_ORIG_SOUT_UID" >/dev/null || rc=1
  fi
  return "$rc"
}

restore_osascript_from_vars() {
  local rc=0
  case "$ST_OSA_VOLUME" in ''|*[!0-9]*) return 1 ;; esac
  case "$ST_OSA_MUTED" in true|false) ;; *) return 1 ;; esac
  with_timeout 10 osascript -e "set volume output volume $ST_OSA_VOLUME" >/dev/null 2>&1 || rc=1
  with_timeout 10 osascript -e "set volume output muted $ST_OSA_MUTED" >/dev/null 2>&1 || rc=1
  return "$rc"
}

verify_restored_state() {
  local rc=0 roles ctl osa vol muted uid
  roles="$(with_timeout 10 "$HELPER" roles || true)"
  uid="$(role_uid "$roles" default_out)"
  if [ "$uid" != "$ST_ORIG_OUT_UID" ]; then
    failmsg "default output is $uid, expected $ST_ORIG_OUT_UID"
    rc=1
  fi
  if [ "$SOUT_CHANGED" = "1" ]; then
    uid="$(role_uid "$roles" default_sout)"
    if [ "$uid" != "$ST_ORIG_SOUT_UID" ]; then
      failmsg "default system output is $uid, expected $ST_ORIG_SOUT_UID"
      rc=1
    fi
  fi
  ctl="$(with_timeout 10 "$HELPER" controls "$ST_TARGET_UID" || true)"
  if [ -z "$ctl" ]; then
    failmsg "cannot read target controls after restore"
    rc=1
  else
    if ! float_eq "$(control_field "$ctl" out_vol)" "$ST_TARGET_OUT_VOL"; then
      failmsg "target out_vol is $(control_field "$ctl" out_vol), expected $ST_TARGET_OUT_VOL"; rc=1
    fi
    if [ "$(control_field "$ctl" out_mute)" != "$ST_TARGET_OUT_MUTE" ]; then
      failmsg "target out_mute is $(control_field "$ctl" out_mute), expected $ST_TARGET_OUT_MUTE"; rc=1
    fi
    if [ "$ST_TARGET_IN_VOL" != "NA" ] && ! float_eq "$(control_field "$ctl" in_vol)" "$ST_TARGET_IN_VOL"; then
      failmsg "target in_vol is $(control_field "$ctl" in_vol), expected $ST_TARGET_IN_VOL"; rc=1
    fi
    if [ "$ST_TARGET_IN_MUTE" != "NA" ] && [ "$(control_field "$ctl" in_mute)" != "$ST_TARGET_IN_MUTE" ]; then
      failmsg "target in_mute is $(control_field "$ctl" in_mute), expected $ST_TARGET_IN_MUTE"; rc=1
    fi
  fi
  osa="$(with_timeout 10 osascript -e 'get volume settings' 2>/dev/null || true)"
  vol="$(printf '%s\n' "$osa" | sed -n 's/.*output volume:\([0-9][0-9]*\).*/\1/p')"
  muted="$(printf '%s\n' "$osa" | sed -n -E 's/.*output muted:(true|false).*/\1/p')"
  if [ "$vol" != "$ST_OSA_VOLUME" ] || [ "$muted" != "$ST_OSA_MUTED" ]; then
    failmsg "osascript settings are volume=$vol muted=$muted, expected volume=$ST_OSA_VOLUME muted=$ST_OSA_MUTED"
    rc=1
  fi
  return "$rc"
}

restore_all() {
  local rc=0
  [ "$RESTORE_OK" -eq 1 ] || return 1
  section "restore" "saved target controls, default devices and output settings"
  # Order matters when the target was also the original default output:
  # osascript only accepts integer percentages, so the precise 6-decimal
  # target controls must be written last. Otherwise a saved 0.812500 becomes
  # 0.81 and the 1e-4 restore verification fails (or, worse, reports success
  # while the target volume was rounded).
  restore_defaults_from_vars || { failmsg "could not restore default output/system output"; rc=1; }
  restore_osascript_from_vars || { failmsg "could not restore original output volume/mute"; rc=1; }
  restore_controls_from_vars || { failmsg "could not restore target controls"; rc=1; }
  if [ "$rc" -eq 0 ] && verify_restored_state; then
    ok "restore verified (default output, system output, osascript settings, target controls)"
    RESTORE_OK=1
    if ! mark_state_completed; then
      warn "restore verified but the state file could not be marked completed; remove $STATE_FILE before the next --run"
    fi
  else
    RESTORE_OK=0
    if [ -n "$STATE_FILE" ]; then
      printf '  state file: %s\n' "$STATE_FILE"
      printf '  retry with: %s --restore %s\n' "$SELF" "$STATE_FILE"
    fi
  fi
  return "$rc"
}

install_signal_traps() {
  # A trapped signal does not set $? to 128+signal (on macOS bash 3.2 it is
  # commonly 0). Exit explicitly so the EXIT trap sees the signal status;
  # otherwise an interrupted --run would clean up successfully and exit 0,
  # which automation would read as a product PASS.
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
}

run_cleanup() {
  local code=$?
  trap - EXIT INT TERM HUP
  set +e
  if [ -n "$WRITER_PID" ]; then
    kill -TERM "$WRITER_PID" 2>/dev/null
    wait "$WRITER_PID" 2>/dev/null
    WRITER_PID=""
  fi
  if [ "$RUN_ACTIVE" -eq 1 ] && [ "$MUTATED" -eq 1 ] && [ "$RESTORE_DONE" -eq 0 ]; then
    restore_all
    RESTORE_DONE=1
  fi
  cleanup_tmp
  release_run_lock
  if [ "$RUN_ACTIVE" -eq 1 ] && [ "$RESTORE_OK" -eq 0 ]; then
    exit "$EXIT_RESTORE"
  fi
  exit "$code"
}

restore_cleanup() {
  local code=$?
  trap - EXIT INT TERM HUP
  cleanup_tmp
  release_run_lock
  exit "$code"
}

finish_run() { # <verdict> <summary-line>
  local verdict="$1" summary_line="$2"
  stop_writer
  restore_all
  RESTORE_DONE=1
  if [ "$RESTORE_OK" -eq 0 ]; then
    exit "$EXIT_RESTORE"
  fi
  if [ "$verdict" -eq "$EXIT_PASS" ]; then
    printf '%s\n' "$summary_line"
  else
    printf '%s\n' "$summary_line" >&2
  fi
  exit "$verdict"
}

abort_invalid() {
  printf '  INVALID  %s\n' "$*" >&2
  exit "$EXIT_INVALID"
}

stop_writer() {
  if [ -n "$WRITER_PID" ]; then
    kill -TERM "$WRITER_PID" 2>/dev/null
    wait "$WRITER_PID" 2>/dev/null
    WRITER_PID=""
  fi
}

start_writer() {
  local secs="$1"
  "$WRITER" "$TARGET_UID" "$secs" >"$TMP/writer.log" 2>&1 &
  WRITER_PID=$!
  sleep 0.7
  if ! kill -0 "$WRITER_PID" 2>/dev/null; then
    sed -n '1,10p' "$TMP/writer.log" >&2
    return 1
  fi
  return 0
}

writer_alive() {
  [ -n "$WRITER_PID" ] && kill -0 "$WRITER_PID" 2>/dev/null
}

phase_capture() { # <label> <seconds>
  local label="$1" secs="$2" out="$TMP/$1.wav" db cls
  if ! capture_audio "$secs" "$out"; then
    sed -n '1,15p' "$TMP/capture.log" >&2
    abort_invalid "$label: ffmpeg capture failed (Microphone TCC denied?)"
  fi
  db="$(measure_max_db "$out")"
  if [ -z "$db" ]; then
    abort_invalid "$label: could not measure the capture"
  fi
  cls="$(classify_db "$db")"
  if [ "$cls" = "invalid" ]; then
    abort_invalid "$label: max_volume ${db} dB is between -70 and -30 dB; refusing to guess"
  fi
  PHASE_DB="$db"
  PHASE_CLASS="$cls"
  info "$label: capture max_volume ${db} dB -> $cls"
}

# ---------------------------------------------------------------------------
# Run mode (deployment proof)
# ---------------------------------------------------------------------------

# The user-visible failing configuration is "the virtual microphone is the
# default system output (sOut), while the default output (dOut) is a physical
# device such as EarPods". P2/P3 deliberately make the target dOut, which does
# not exercise that topology. P5 keeps a different device as dOut, makes the
# target sOut, and writes the target's own output mute/volume controls through
# CoreAudio (the same shared driver globals the OS/app would write); it then
# requires the input to survive.
phase_sout_only() { # <alternate-dout-uid>
  local alt="$1" roles orig_sout_now name
  section "P5" "reported topology: dOut is another device, target is only sOut"
  roles="$(helper_roles)"
  orig_sout_now="$(role_uid "$roles" default_sout)"
  if [ "$orig_sout_now" != "$TARGET_UID" ]; then
    if [ -z "$ST_ORIG_SOUT_UID" ] || [ "$ST_ORIG_SOUT_UID" = "?" ]; then
      abort_invalid "P5: original system output is unreadable; refusing to change sOut without a restore target"
    fi
    # Persist the change before mutating: a kill -9 right after the CoreAudio
    # call must still leave --restore a record that sOut moved.
    SOUT_CHANGED=1
    write_state_file || abort_invalid "P5: cannot record the sOut change before mutating the system output"
    if ! with_timeout 15 "$HELPER" set-default sOut "$TARGET_UID" >/dev/null; then
      with_timeout 15 "$HELPER" set-default sOut "$ST_ORIG_SOUT_UID" >/dev/null 2>&1 || true
      abort_invalid "P5: could not set '$TARGET_NAME' as the default system output"
    fi
  fi
  if ! with_timeout 15 "$HELPER" set-default dOut "$alt" >/dev/null; then
    abort_invalid "P5: could not set a non-target default output ($alt)"
  fi
  if ! assert_role default_out "$alt"; then
    abort_invalid "P5: default output readback is not the alternate device ($alt)"
  fi
  if ! assert_role default_sout "$TARGET_UID"; then
    abort_invalid "P5: default system output readback is not the target"
  fi
  if assert_role default_out "$TARGET_UID"; then
    abort_invalid "P5: target is still the default output; sOut-only topology was not constructed"
  fi
  SOUT_ONLY_DOUT_UID="$alt"
  SOUT_ONLY_COVERED=1
  SOUT_COVERED=1
  write_state_file || warn "could not update the state file with sOut-only coverage"
  name="$(role_name "$(helper_roles)" default_out)"
  ok "topology: default output=${name:-?} ($alt), default system output=$TARGET_NAME"
  info "the target's own output mute/volume are written directly; osascript output always means dOut"

  stop_writer
  start_writer 30 || abort_invalid "P5: tone writer died at startup"
  with_timeout 10 "$HELPER" set-volume "$TARGET_UID" out 1.0 >/dev/null || abort_invalid "P5: cannot set target volume 1.0"
  with_timeout 10 "$HELPER" set-mute "$TARGET_UID" out 0 >/dev/null || abort_invalid "P5: cannot unmute target"
  wait_control "$TARGET_UID" out_vol 1.0 3 || abort_invalid "P5: target out_vol readback is not 1.0"
  wait_control "$TARGET_UID" out_mute 0 3 || abort_invalid "P5: target out_mute readback is not 0"

  phase_capture P5a 3 "$TMP/p5a.wav"
  P5A_CLASS="$PHASE_CLASS"
  if [ "$PHASE_CLASS" != "signal" ]; then
    abort_invalid "P5a: no signal in the sOut-only topology before muting (max_volume $PHASE_DB dB)"
  fi
  ok "P5a: baseline signal with dOut != target ($PHASE_DB dB)"

  assert_role default_out "$alt" || abort_invalid "P5b: default output changed before the mute stimulus"
  assert_role default_sout "$TARGET_UID" || abort_invalid "P5b: target is no longer the system output"
  with_timeout 10 "$HELPER" set-mute "$TARGET_UID" out 1 >/dev/null || abort_invalid "P5b: cannot mute the target output"
  if ! wait_control "$TARGET_UID" out_mute 1 3; then
    abort_invalid "P5b: target out_mute readback is not 1; the stimulus was never applied"
  fi
  writer_alive || abort_invalid "P5b: tone writer died before the capture"
  phase_capture P5b 3 "$TMP/p5b.wav"
  P5B_CLASS="$PHASE_CLASS"
  if [ "$TARGET_MODE" = "fixed" ]; then
    if [ "$PHASE_CLASS" = "signal" ]; then
      ok "P5b: signal survives target output mute while dOut is another device ($PHASE_DB dB)"
    else
      failmsg "P5b: capture is silent while the target (sOut) is muted (product fail)"
    fi
  else
    if [ "$PHASE_CLASS" = "silence" ]; then
      ok "P5b: legacy driver goes silent on target output mute in sOut-only mode ($PHASE_DB dB)"
    else
      failmsg "P5b: legacy driver still passes signal on target output mute; root cause not reproduced"
    fi
  fi

  assert_role default_out "$alt" || abort_invalid "P5c: default output changed before the volume-0 stimulus"
  assert_role default_sout "$TARGET_UID" || abort_invalid "P5c: target is no longer the system output"
  with_timeout 10 "$HELPER" set-mute "$TARGET_UID" out 0 >/dev/null || abort_invalid "P5c: cannot unmute the target output"
  with_timeout 10 "$HELPER" set-volume "$TARGET_UID" out 0.0 >/dev/null || abort_invalid "P5c: cannot set target volume 0.0"
  if ! wait_control "$TARGET_UID" out_mute 0 3; then
    abort_invalid "P5c: target out_mute readback is not 0"
  fi
  if ! wait_control "$TARGET_UID" out_vol 0.0 3; then
    abort_invalid "P5c: target out_vol readback is not 0.0; the stimulus was never applied"
  fi
  writer_alive || abort_invalid "P5c: tone writer died before the capture"
  phase_capture P5c 3 "$TMP/p5c.wav"
  P5C_CLASS="$PHASE_CLASS"
  if [ "$TARGET_MODE" = "fixed" ]; then
    if [ "$PHASE_CLASS" = "signal" ]; then
      ok "P5c: signal survives target output volume 0 while dOut is another device ($PHASE_DB dB)"
    else
      failmsg "P5c: capture is silent at target output volume 0 in sOut-only mode (product fail)"
    fi
  else
    if [ "$PHASE_CLASS" = "silence" ]; then
      ok "P5c: legacy driver goes silent at target volume 0 in sOut-only mode ($PHASE_DB dB)"
    else
      failmsg "P5c: legacy driver still passes signal at target volume 0; root cause not reproduced"
    fi
  fi

  assert_role default_out "$alt" || abort_invalid "P5d: default output changed before the recovery check"
  assert_role default_sout "$TARGET_UID" || abort_invalid "P5d: target is no longer the system output"
  with_timeout 10 "$HELPER" set-volume "$TARGET_UID" out 1.0 >/dev/null || abort_invalid "P5d: cannot restore target volume 1.0"
  with_timeout 10 "$HELPER" set-mute "$TARGET_UID" out 0 >/dev/null || abort_invalid "P5d: cannot unmute the target output"
  if ! wait_control "$TARGET_UID" out_vol 1.0 3; then
    abort_invalid "P5d: target out_vol readback is not 1.0"
  fi
  if ! wait_control "$TARGET_UID" out_mute 0 3; then
    abort_invalid "P5d: target out_mute readback is not 0"
  fi
  writer_alive || abort_invalid "P5d: tone writer died before the capture"
  phase_capture P5d 3 "$TMP/p5d.wav"
  P5D_CLASS="$PHASE_CLASS"
  if [ "$PHASE_CLASS" = "signal" ]; then
    ok "P5d: signal after restoring target 100/unmuted in sOut-only mode ($PHASE_DB dB)"
  else
    failmsg "P5d: no signal after restoring the target in sOut-only mode"
  fi
}

run_mode() {
  local roles orig_out_uid orig_out_name orig_sout_uid ctl osa vol muted
  local driver_path driver_sha installed_sha bundles bundle_count
  local target_id legacy_bundles legacy_count
  local p0 p1 p2 p3 p4 p5a p5b p5c p5d alt hits stale summary_line
  section "preconditions" "explicit deployment test"
  if [ "$YES" -ne 1 ]; then
    printf 'refusing --run without --yes: the test changes the default output and volume for ~30 s\n' >&2
    exit "$EXIT_INVALID"
  fi
  # The fixed/buggy mode was selected by --expect-buggy in the argument
  # parser; it is never inferred from the display name.

  need_tool swiftc || exit "$EXIT_INVALID"
  need_tool ffmpeg || exit "$EXIT_INVALID"
  need_tool osascript || exit "$EXIT_INVALID"
  need_tool plutil || exit "$EXIT_INVALID"
  need_tool shasum || exit "$EXIT_INVALID"
  need_tool lsof || exit "$EXIT_INVALID"
  need_tool pgrep || exit "$EXIT_INVALID"

  # Serialize mutating runs before reading or writing any system state. The
  # App/bridge check below only sees other audio writers, not a second copy of
  # this script.
  acquire_run_lock || exit "$EXIT_INVALID"
  trap run_cleanup EXIT
  install_signal_traps

  hits="$(concurrency_hits)"
  if [ -n "$hits" ]; then
    printf 'refusing --run: another writer is active: %s\n' "$hits" >&2
    printf 'quit the App, pcm2blackhole, Typeless and free TCP 17890 first; two writers make any verdict meaningless\n' >&2
    exit "$EXIT_INVALID"
  fi

  make_tmp
  RUN_ACTIVE=1
  build_helper || abort_invalid "CoreAudio helper failed to compile"
  build_writer || abort_invalid "tone writer failed to compile"

  section "identity" "target device and installed driver"
  local uids count
  uids="$(device_uids_by_name "$TARGET_NAME")"
  count=$(printf '%s\n' "$uids" | grep -c . || true)
  if [ "$count" -ne 1 ]; then
    abort_invalid "$count CoreAudio devices named '$TARGET_NAME', expected exactly 1"
  fi
  TARGET_UID="$(printf '%s\n' "$uids" | head -1)"
  ok "target '$TARGET_NAME' uid $TARGET_UID"

  ctl="$("$HELPER" controls "$TARGET_UID" 2>/dev/null || true)"
  [ -n "$ctl" ] || abort_invalid "target controls unreadable"
  if [ "$(control_field "$ctl" out_vol_settable)" != "1" ] || [ "$(control_field "$ctl" out_mute_settable)" != "1" ]; then
    abort_invalid "target output volume/mute are not settable; P2/P3 cannot be validated"
  fi

  inspect_bundles
  case "$TARGET_MODE" in
    buggy)
      # Select the legacy bundle by bundle ID, never by CFBundleName/display
      # name. The target UID must belong to that HAL plug-in.
      bundles="$(bundles_with_legacy_ids)"
      bundle_count=$(printf '%s\n' "$bundles" | grep -c . || true)
      [ "$bundle_count" -eq 1 ] \
        || abort_invalid "$bundle_count historical HAL bundles installed, expected exactly 1"
      target_id="$(printf '%s\n' "$bundles" | awk -F'|' '{print $3; exit}')"
      installed_sha="$(printf '%s\n' "$bundles" | awk -F'|' '{print $4; exit}')"
      is_legacy_id "$target_id" \
        || abort_invalid "target bundle id '$target_id' is not a historical driver"
      plugin_has_uid "$target_id" "$TARGET_UID" \
        || abort_invalid "target uid $TARGET_UID is not in the device list of HAL plug-in $target_id"
      ok "historical bundle $target_id (sha ${installed_sha:0:12}): expecting the old read path"
      ;;
    fixed)
      bundles="$(bundles_by_id "$FIXED_BUNDLE_ID")"
      bundle_count=$(printf '%s\n' "$bundles" | grep -c . || true)
      [ "$bundle_count" -eq 1 ] \
        || abort_invalid "$bundle_count installed HAL bundles carry $FIXED_BUNDLE_ID, expected exactly 1"
      target_id="$(printf '%s\n' "$bundles" | awk -F'|' '{print $3; exit}')"
      installed_sha="$(printf '%s\n' "$bundles" | awk -F'|' '{print $4; exit}')"
      [ "$target_id" = "$FIXED_BUNDLE_ID" ] \
        || abort_invalid "target bundle id '$target_id' is not $FIXED_BUNDLE_ID"
      plugin_has_uid "$FIXED_BUNDLE_ID" "$TARGET_UID" \
        || abort_invalid "target uid $TARGET_UID is not in the device list of HAL plug-in $FIXED_BUNDLE_ID"
      # A historical bundle may share the display name (and therefore the
      # derived CoreAudio UID) with the current one. A fixed certification is
      # only meaningful when none is installed.
      legacy_bundles="$(bundles_with_legacy_ids)"
      legacy_count=$(printf '%s\n' "$legacy_bundles" | grep -c . || true)
      [ "$legacy_count" -eq 0 ] \
        || abort_invalid "$legacy_count historical driver bundle(s) still installed; uninstall them before a fixed run"
      resolve_driver || abort_invalid "no --driver bundle (build build-packaging-r7 or pass dist/r4/$DRIVER_NAME)"
      driver_path="$RESOLVED_DRIVER"
      driver_sha="$(bundle_sha "$driver_path" 2>/dev/null || true)"
      [ -n "$driver_sha" ] || abort_invalid "cannot hash --driver executable at $driver_path"
      if [ "$(bundle_field "$driver_path" CFBundleIdentifier)" != "$FIXED_BUNDLE_ID" ]; then
        abort_invalid "--driver bundle is not $FIXED_BUNDLE_ID"
      fi
      if [ "$installed_sha" != "$driver_sha" ]; then
        abort_invalid "installed sha ${installed_sha:0:12} != --driver sha ${driver_sha:0:12}; pass the exact installed bundle or reinstall"
      fi
      ok "installed executable hash matches $driver_path"
      ;;
  esac

  local idx
  idx="$(ffmpeg_audio_index "$TARGET_NAME" 2>/dev/null || true)"
  [ -n "$idx" ] || abort_invalid "ffmpeg does not list '$TARGET_NAME'"
  FFMPEG_AUDIO_INDEX="$idx"
  ok "ffmpeg audio device index $idx"

  section "state" "saving prior system state"
  roles="$(helper_roles)"
  orig_out_uid="$(role_uid "$roles" default_out)"
  orig_out_name="$(role_name "$roles" default_out)"
  orig_sout_uid="$(role_uid "$roles" default_sout)"
  [ -n "$orig_out_uid" ] && [ "$orig_out_uid" != "?" ] || abort_invalid "cannot read the current default output; refusing to mutate the system"
  osa="$(with_timeout 10 osascript -e 'get volume settings' 2>/dev/null || true)"
  vol="$(printf '%s\n' "$osa" | sed -n 's/.*output volume:\([0-9][0-9]*\).*/\1/p')"
  muted="$(printf '%s\n' "$osa" | sed -n -E 's/.*output muted:(true|false).*/\1/p')"
  [ -n "$vol" ] && [ -n "$muted" ] || abort_invalid "cannot read the original output volume/muted state"

  ST_TARGET_UID="$TARGET_UID"
  ST_TARGET_NAME="$TARGET_NAME"
  ST_TARGET_OUT_VOL="$(control_field "$ctl" out_vol)"
  ST_TARGET_OUT_MUTE="$(control_field "$ctl" out_mute)"
  ST_TARGET_IN_VOL="$(control_field "$ctl" in_vol)"
  ST_TARGET_IN_MUTE="$(control_field "$ctl" in_mute)"
  for v in "$ST_TARGET_OUT_VOL" "$ST_TARGET_OUT_MUTE"; do
    case "$v" in ''|NA) abort_invalid "target output volume/mute unreadable; cannot save/restore" ;; esac
  done
  for v in "$ST_TARGET_IN_VOL" "$ST_TARGET_IN_MUTE"; do
    case "$v" in ''|NA) warn "target input-scope control unreadable; it aliases the same driver global" ;; esac
  done
  ST_ORIG_OUT_UID="$orig_out_uid"
  ST_ORIG_OUT_NAME="$orig_out_name"
  ST_ORIG_SOUT_UID=""
  [ "$orig_sout_uid" != "?" ] && ST_ORIG_SOUT_UID="$orig_sout_uid"
  ST_OSA_VOLUME="$vol"
  ST_OSA_MUTED="$muted"
  SOUT_CHANGED=0
  write_state_file || abort_invalid "cannot write the restore state file (see message above)"
  ok "state saved to $STATE_FILE (chmod 600, completed=0)"
  info "original default output: $orig_out_name ($orig_out_uid)"
  info "original output settings: volume=$vol muted=$muted"

  section "mutate" "make the target the default output"
  MUTATED=1
  if ! with_timeout 15 "$HELPER" set-default dOut "$TARGET_UID" >/dev/null; then
    abort_invalid "could not set '$TARGET_NAME' as the default output"
  fi
  if ! assert_role default_out "$TARGET_UID"; then
    abort_invalid "default-output readback is not the target; the system refused the switch"
  fi
  ok "default output readback = target"

  if [ -n "$ST_ORIG_SOUT_UID" ]; then
    if [ "$ST_ORIG_SOUT_UID" != "$TARGET_UID" ]; then
      # Record the sOut change before mutating it. A kill -9 between the
      # CoreAudio call and the later rewrite must still leave --restore a
      # record that sOut moved away from $ST_ORIG_SOUT_UID.
      SOUT_CHANGED=1
      write_state_file || abort_invalid "cannot record the sOut change before mutating the system output"
    fi
    if with_timeout 15 "$HELPER" set-default sOut "$TARGET_UID" >/dev/null 2>&1 &&
       assert_role default_sout "$TARGET_UID"; then
      SOUT_COVERED=1
      ok "default system output readback = target (sOut coverage)"
    else
      # Put the original system output back if the switch half-applied.
      # SOUT_CHANGED stays 1: the restore is idempotent and must also cover a
      # switch that applied but failed its readback.
      with_timeout 15 "$HELPER" set-default sOut "$ST_ORIG_SOUT_UID" >/dev/null 2>&1 || true
      SOUT_COVERED=0
      warn "sOut=not-exercised (the OS refused the system-output switch)"
    fi
  else
    SOUT_COVERED=0
    warn "sOut=not-exercised (kAudioHardwarePropertyDefaultSystemOutputDevice unreadable)"
  fi
  # Refresh the crash-recovery state now that sOut coverage is known.
  write_state_file || warn "could not update the state file with sOut coverage"
  if [ "$REQUIRE_SOUT" -eq 1 ] && [ "$SOUT_COVERED" -ne 1 ]; then
    info "--require-sout: the final P5 phase must still prove dOut!=target with target as sOut"
  fi

  section "P0" "no writer must be silent"
  assert_role default_out "$TARGET_UID" || abort_invalid "P0: target is no longer the default output"
  with_timeout 10 "$HELPER" set-volume "$TARGET_UID" out 1.0 >/dev/null || abort_invalid "P0: cannot set target volume 1.0"
  with_timeout 10 "$HELPER" set-mute "$TARGET_UID" out 0 >/dev/null || abort_invalid "P0: cannot unmute target"
  wait_control "$TARGET_UID" out_vol 1.0 3 || abort_invalid "P0: target out_vol readback is not 1.0"
  wait_control "$TARGET_UID" out_mute 0 3 || abort_invalid "P0: target out_mute readback is not 0"
  sleep 2.0   # ring = 65536/48000 = 1.3653 s; drain any just-quit bridge data
  capture_audio 1 "$TMP/p0-warmup.wav" || abort_invalid "P0: warm-up capture failed"
  phase_capture P0 3 "$TMP/p0.wav"
  if [ "$PHASE_CLASS" != "silence" ]; then
    printf '  diagnostics: writers=%s default_out=%s default_sout=%s\n' \
      "$(concurrency_hits)" \
      "$(role_uid "$(helper_roles)" default_out)" \
      "$(role_uid "$(helper_roles)" default_sout)"
    abort_invalid "P0: something is already writing to the target before the tone (max_volume $PHASE_DB dB)"
  fi
  p0="$PHASE_CLASS"
  ok "P0: silence with no writer ($PHASE_DB dB)"

  section "P1" "tone with output at 100/unmuted must be signal"
  assert_role default_out "$TARGET_UID" || abort_invalid "P1: target is no longer the default output"
  start_writer 32 || abort_invalid "P1: tone writer died at startup"
  sleep 0.5
  phase_capture P1 3 "$TMP/p1.wav"
  if [ "$PHASE_CLASS" != "signal" ]; then
    printf '  hint: Terminal needs Microphone permission (System Settings > Privacy & Security > Microphone);\n' >&2
    printf '        a denied grant reads silence. Target=%s uid=%s installed_sha=%s\n' "$TARGET_NAME" "$TARGET_UID" "${installed_sha:0:12}" >&2
    abort_invalid "P1: no signal with a live writer at volume 1.0/unmuted"
  fi
  p1="$PHASE_CLASS"
  ok "P1: signal ($PHASE_DB dB)"

  section "P2" "output mute must not gate the input"
  assert_role default_out "$TARGET_UID" || abort_invalid "P2: target is no longer the default output"
  with_timeout 10 osascript -e 'set volume output muted true' >/dev/null 2>&1 || abort_invalid "P2: osascript could not mute the output"
  if ! wait_control "$TARGET_UID" out_mute 1 3; then
    abort_invalid "P2: target out_mute readback is not 1; the stimulus was never applied"
  fi
  ok "P2: target out_mute readback = 1"
  writer_alive || abort_invalid "P2: tone writer died before the capture"
  phase_capture P2 3 "$TMP/p2.wav"
  p2="$PHASE_CLASS"
  if [ "$TARGET_MODE" = "fixed" ]; then
    if [ "$PHASE_CLASS" = "signal" ]; then
      ok "P2: signal survives output mute ($PHASE_DB dB)"
    else
      failmsg "P2: capture is silent while the target is muted (product fail)"
      printf '  hint: the read path no longer gates on mute; a silent capture here means the HAL\n' >&2
      printf '        stopped calling WriteMix while the plugin output mute is set (residual risk).\n' >&2
    fi
  else
    if [ "$PHASE_CLASS" = "silence" ]; then
      ok "P2: legacy driver goes silent on output mute (expected reproduction, $PHASE_DB dB)"
    else
      failmsg "P2: legacy driver still passes signal on output mute; root cause not reproduced"
    fi
  fi

  section "P3" "output volume 0 must not gate the input"
  assert_role default_out "$TARGET_UID" || abort_invalid "P3: target is no longer the default output"
  with_timeout 10 osascript -e 'set volume output muted false' >/dev/null 2>&1 || abort_invalid "P3: osascript could not unmute"
  with_timeout 10 osascript -e 'set volume output volume 0' >/dev/null 2>&1 || abort_invalid "P3: osascript could not set volume 0"
  if ! wait_control "$TARGET_UID" out_mute 0 3; then
    abort_invalid "P3: target out_mute readback is not 0"
  fi
  if ! wait_control "$TARGET_UID" out_vol 0.0 3; then
    abort_invalid "P3: target out_vol readback is not 0.0; the stimulus was never applied"
  fi
  ok "P3: target out_vol readback = 0.0 and out_mute = 0"
  writer_alive || abort_invalid "P3: tone writer died before the capture"
  phase_capture P3 3 "$TMP/p3.wav"
  p3="$PHASE_CLASS"
  if [ "$TARGET_MODE" = "fixed" ]; then
    if [ "$PHASE_CLASS" = "signal" ]; then
      ok "P3: signal survives output volume 0 ($PHASE_DB dB)"
    else
      failmsg "P3: capture is silent at output volume 0 (product fail)"
      printf '  hint: if the target out_vol readback was 0.0 and the source has no volume multiply,\n' >&2
      printf '        the HAL may be applying volume upstream; the fix would be incomplete for this path.\n' >&2
    fi
  else
    if [ "$PHASE_CLASS" = "silence" ]; then
      ok "P3: legacy driver goes silent at volume 0 (expected reproduction, $PHASE_DB dB)"
    else
      failmsg "P3: legacy driver still passes signal at volume 0; root cause not reproduced"
    fi
  fi

  section "P4" "restore output 100/unmuted and re-check"
  with_timeout 10 osascript -e 'set volume output volume 100' >/dev/null 2>&1 || abort_invalid "P4: osascript could not set volume 100"
  with_timeout 10 osascript -e 'set volume output muted false' >/dev/null 2>&1 || abort_invalid "P4: osascript could not unmute"
  if ! wait_control "$TARGET_UID" out_vol 1.0 3; then
    abort_invalid "P4: target out_vol readback is not 1.0"
  fi
  if ! wait_control "$TARGET_UID" out_mute 0 3; then
    abort_invalid "P4: target out_mute readback is not 0"
  fi
  if ! writer_alive; then
    abort_invalid "P4: tone writer is no longer running"
  fi
  phase_capture P4 3 "$TMP/p4.wav"
  p4="$PHASE_CLASS"
  if [ "$PHASE_CLASS" = "signal" ]; then
    ok "P4: signal after restoring 100/unmuted ($PHASE_DB dB)"
  else
    failmsg "P4: no signal after restoring the output (writer still alive)"
  fi

  # The actual report: target is sOut, dOut is a physical device. Without
  # this phase the run only proves the "target is dOut" configuration.
  alt="$(choose_alternate_output "$TARGET_UID" || true)"
  if [ -z "$alt" ]; then
    SOUT_ONLY_COVERED=0
    if [ "$TARGET_MODE" = "fixed" ] || [ "$REQUIRE_SOUT" -eq 1 ]; then
      abort_invalid "P5: no second output device is available to construct dOut!=target, sOut=target; the reported topology cannot be proven"
    fi
    section "P5" "reported topology: dOut is another device, target is only sOut"
    warn "sOut-only topology not exercised (no alternate output device)"
  else
    phase_sout_only "$alt"
    p5a="$P5A_CLASS"; p5b="$P5B_CLASS"; p5c="$P5C_CLASS"; p5d="$P5D_CLASS"
  fi

  section "verdict" "mode=$TARGET_MODE coverage=$([ "$SOUT_COVERED" -eq 1 ] && echo dOut+sOut || echo dOut) target=$TARGET_NAME"
  printf '  phases: P0=%s P1=%s P2=%s P3=%s P4=%s\n' "$p0" "$p1" "$p2" "$p3" "$p4"
  if [ "$SOUT_ONLY_COVERED" -eq 1 ]; then
    printf '  sOut-only (dOut != target): P5a=%s P5b=%s P5c=%s P5d=%s (dOut %s)\n' \
      "$p5a" "$p5b" "$p5c" "$p5d" "$SOUT_ONLY_DOUT_UID"
  fi
  local verdict="$EXIT_PASS"
  if [ "$TARGET_MODE" = "fixed" ]; then
    if [ "$p1" != "signal" ] || [ "$p2" != "signal" ] || [ "$p3" != "signal" ] || [ "$p4" != "signal" ]; then
      verdict="$EXIT_FAIL"
    fi
    if [ "$SOUT_ONLY_COVERED" -eq 1 ]; then
      if [ "$p5a" != "signal" ] || [ "$p5b" != "signal" ] || [ "$p5c" != "signal" ] || [ "$p5d" != "signal" ]; then
        verdict="$EXIT_FAIL"
      fi
    else
      verdict="$EXIT_FAIL"
    fi
  else
    if [ "$p1" != "signal" ] || [ "$p4" != "signal" ] || [ "$p2" != "silence" ] || [ "$p3" != "silence" ]; then
      verdict="$EXIT_FAIL"
    fi
    if [ "$SOUT_ONLY_COVERED" -eq 1 ]; then
      if [ "$p5a" != "signal" ] || [ "$p5d" != "signal" ] || [ "$p5b" != "silence" ] || [ "$p5c" != "silence" ]; then
        verdict="$EXIT_FAIL"
      fi
    fi
  fi
  if [ "$SOUT_COVERED" -ne 1 ] || [ "$SOUT_ONLY_COVERED" -ne 1 ]; then
    printf '  note: full sOut coverage requires both set/readback and the dOut!=target P5 stimulus\n'
  fi

  if [ "$verdict" -eq "$EXIT_PASS" ]; then
    summary_line="summary: $TARGET_MODE PASS (target $TARGET_NAME, coverage $([ "$SOUT_COVERED" -eq 1 ] && [ "$SOUT_ONLY_COVERED" -eq 1 ] && echo dOut+sOut || echo dOut))"
  else
    summary_line="summary: $TARGET_MODE FAIL (see phases above)"
  fi
  finish_run "$verdict" "$summary_line"
}

# ---------------------------------------------------------------------------
# Restore mode
# ---------------------------------------------------------------------------

restore_mode() {
  section "restore" "$RESTORE_FILE"
  [ -n "$RESTORE_FILE" ] || { printf 'usage: %s --restore <state-file>\n' "$SELF" >&2; exit "$EXIT_INVALID"; }
  [ -f "$RESTORE_FILE" ] || { printf 'no such state file: %s\n' "$RESTORE_FILE" >&2; exit "$EXIT_INVALID"; }
  need_tool swiftc || exit "$EXIT_INVALID"
  need_tool osascript || exit "$EXIT_INVALID"
  acquire_run_lock || exit "$EXIT_INVALID"
  make_tmp
  trap restore_cleanup EXIT
  install_signal_traps
  build_helper || { printf 'helper compile failed\n' >&2; exit "$EXIT_INVALID"; }
  if ! load_state_file "$RESTORE_FILE"; then
    printf 'unusable state file: %s\n' "$RESTORE_FILE" >&2
    exit "$EXIT_INVALID"
  fi
  if [ "$ST_COMPLETED" = "1" ]; then
    printf 'state file is already marked completed: %s\n' "$RESTORE_FILE" >&2
    printf 'refusing to re-apply stale values over the current system state\n' >&2
    exit "$EXIT_INVALID"
  fi
  case "$ST_TARGET_OUT_VOL" in ''|*[!0-9.]*) printf 'bad target_out_vol\n' >&2; exit "$EXIT_INVALID" ;; esac
  case "$ST_TARGET_OUT_MUTE" in 0|1) ;; *) printf 'bad target_out_mute\n' >&2; exit "$EXIT_INVALID" ;; esac
  case "$ST_TARGET_IN_VOL" in NA) ;; ''|*[!0-9.]*) printf 'bad target_in_vol\n' >&2; exit "$EXIT_INVALID" ;; esac
  case "$ST_TARGET_IN_MUTE" in NA|0|1) ;; *) printf 'bad target_in_mute\n' >&2; exit "$EXIT_INVALID" ;; esac
  case "$ST_OSA_VOLUME" in ''|*[!0-9]*) printf 'bad osascript_output_volume\n' >&2; exit "$EXIT_INVALID" ;; esac
  case "$ST_OSA_MUTED" in true|false) ;; *) printf 'bad osascript_output_muted\n' >&2; exit "$EXIT_INVALID" ;; esac

  # Mark this file completed after a verified restore, so a later --run does
  # not treat it as an unrecovered crash state.
  STATE_FILE="$RESTORE_FILE"
  STATE_OWNED=1
  restore_all
  if [ "$RESTORE_OK" -eq 1 ]; then
    printf 'summary: restore PASS\n'
    exit "$EXIT_PASS"
  fi
  printf 'summary: restore FAILED; manual values:\n' >&2
  printf '  target %s: out_vol=%s out_mute=%s in_vol=%s in_mute=%s\n' \
    "$ST_TARGET_UID" "$ST_TARGET_OUT_VOL" "$ST_TARGET_OUT_MUTE" "$ST_TARGET_IN_VOL" "$ST_TARGET_IN_MUTE" >&2
  printf '  default output uid: %s\n' "$ST_ORIG_OUT_UID" >&2
  printf '  default system output uid: %s\n' "$ST_ORIG_SOUT_UID" >&2
  printf '  output volume=%s muted=%s\n' "$ST_OSA_VOLUME" "$ST_OSA_MUTED" >&2
  exit "$EXIT_RESTORE"
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

while [ $# -gt 0 ]; do
  case "$1" in
    --source-only) MODE=source ;;
    --self-test) MODE=selftest ;;
    --check) MODE=check ;;
    --run) MODE=run ;;
    --restore)
      MODE=restore
      if [ $# -lt 2 ]; then
        printf '--restore needs a state file\n' >&2
        exit "$EXIT_INVALID"
      fi
      RESTORE_FILE="$2"
      shift
      ;;
    --yes) YES=1 ;;
    --driver)
      if [ $# -lt 2 ]; then printf '--driver needs a bundle path\n' >&2; exit "$EXIT_INVALID"; fi
      DRIVER_ARG="$2"; shift ;;
    --device)
      if [ $# -lt 2 ]; then printf -- '--device needs a name\n' >&2; exit "$EXIT_INVALID"; fi
      DEVICE_ARG="$2"; shift ;;
    --require-sout) REQUIRE_SOUT=1 ;;
    --expect-buggy) EXPECT_BUGGY=1 ;;

    --state)
      if [ $# -lt 2 ]; then printf '--state needs a file path\n' >&2; exit "$EXIT_INVALID"; fi
      STATE_FILE_ARG="$2"; shift ;;
    -h|--help) usage; exit "$EXIT_PASS" ;;
    *)
      printf 'unknown argument: %s\n' "$1" >&2
      usage >&2
      exit "$EXIT_INVALID"
      ;;
  esac
  shift
done

if [ -z "$MODE" ]; then
  usage >&2
  exit "$EXIT_INVALID"
fi

# Flags that only make sense for --run can silently change nothing in other
# modes; reject them instead of ignoring them.
if [ "$MODE" != "run" ]; then
  if [ "$YES" -eq 1 ] || [ "$REQUIRE_SOUT" -eq 1 ] || [ -n "$STATE_FILE_ARG" ]; then
    printf -- '--yes/--require-sout/--state are only valid with --run\n' >&2
    exit "$EXIT_INVALID"
  fi
fi
if [ "$EXPECT_BUGGY" -eq 1 ] && [ "$MODE" != "run" ] && [ "$MODE" != "check" ]; then
  printf -- '--expect-buggy is only valid with --check or --run\n' >&2
  exit "$EXIT_INVALID"
fi
if [ -n "$DRIVER_ARG" ] && [ "$MODE" != "run" ] && [ "$MODE" != "check" ]; then
  printf -- '--driver is only valid with --check or --run\n' >&2
  exit "$EXIT_INVALID"
fi

check_root

# The fixed/buggy mode is an explicit switch, never inferred from the display
# name: the current driver and the oldest historical driver share the name
# "soundcore Work". The display name is only used to find the CoreAudio device
# and the ffmpeg avfoundation input.
if [ "$EXPECT_BUGGY" -eq 1 ]; then
  TARGET_MODE="buggy"
fi
if [ -n "$DEVICE_ARG" ]; then
  TARGET_NAME="$DEVICE_ARG"
elif [ "$TARGET_MODE" = "buggy" ]; then
  TARGET_NAME="$LEGACY_TARGET"
fi
if [ "$TARGET_MODE" = "fixed" ] && [ "$TARGET_NAME" = "$LEGACY_TARGET" ]; then
  printf 'target "%s" is the historical display name; pass --expect-buggy to test a legacy driver\n' \
    "$TARGET_NAME" >&2
  exit "$EXIT_INVALID"
fi

case "$MODE" in
  source)
    source_only ;;
  selftest)
    self_test ;;
  check)
    check_mode ;;
  run)
    run_mode ;;
  restore)
    restore_mode ;;
esac
