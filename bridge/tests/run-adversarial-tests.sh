#!/bin/bash
# Adversarial offline tests for the bridge: the idle-sleep state machine, the
# pre-roll gate, the configuration-change / self-check / queue-log policies,
# the PCM buffer pool, the DSP facade's byte equivalence, the
# `--monitor-idle-sleep` command-line surface and the race guards that a
# black-box harness cannot reach.
#
# Everything here is read-only for the repo and the system:
#   * builds happen inside one mktemp directory;
#   * the compiled helper is only ever started with `--self-test`, which exits
#     before CoreAudio is touched, so no audio device, driver or engine is used;
#   * no TCP listener is created and no real network address is contacted;
#   * nothing is installed and no privilege is requested.
#
# Two compile sets:
#   1. adversarial_bridge_harness.swift + the pure decision declarations the
#      runner extracts from the combined bridge sources (bridge/main.swift,
#      bridge/BridgePolicy.swift and bridge/BridgeSelfTest.swift; Foundation
#      plus the AVFoundation type alias the buffer-capacity helper returns) +
#      AudioProcessor.swift. The combined sources include a program entry
#      point and cannot be linked into a second executable, so the declarations
#      are copied into the scratch directory verbatim.
#   2. The full helper, for the command-line checks.
#
# Run: bash bridge/tests/run-adversarial-tests.sh
# Final line: ADVERSARIAL TESTS: ALL PASS | ADVERSARIAL TESTS: FAILURES PRESENT
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/adversarial-tests.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0

step() { printf '\n==> %s\n' "$*"; }
ok()   { printf 'OK    %s\n' "$*"; }
bad()  { printf 'BAD   %s\n' "$*"; FAIL=1; }
info() { printf '      %s\n' "$*"; }

SRC="$ROOT/bridge/main.swift"
POLICY_SRC="$ROOT/bridge/BridgePolicy.swift"
SELFTEST_SRC="$ROOT/bridge/BridgeSelfTest.swift"
HARNESS_SRC="$ROOT/bridge/tests/adversarial_bridge_harness.swift"

command -v swiftc >/dev/null 2>&1 || { echo "swiftc not found" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "python3 not found (needed to extract the pure declarations)" >&2; exit 2; }
[ -f "$SRC" ] || { echo "missing $SRC" >&2; exit 2; }
[ -f "$POLICY_SRC" ] || { echo "missing $POLICY_SRC" >&2; exit 2; }
[ -f "$SELFTEST_SRC" ] || { echo "missing $SELFTEST_SRC" >&2; exit 2; }
[ -f "$HARNESS_SRC" ] || { echo "missing $HARNESS_SRC" >&2; exit 2; }

# Read-only combined bridge source for the declaration extractor and the
# source-order checks; AudioProcessor.swift and DriftResampler.swift are
# compiled separately and are intentionally not concatenated here.
BRIDGE_SOURCES="$WORK/bridge-sources.swift"
cat "$SRC" "$POLICY_SRC" "$SELFTEST_SRC" > "$BRIDGE_SOURCES"
SRC="$BRIDGE_SOURCES"

# ---------------------------------------------------------------------------
# Source helpers (comments are stripped before matching so a mention inside a
# comment can never satisfy a check; helpers_self_test() below proves it).
# ---------------------------------------------------------------------------
strip_comments() { sed -e 's|//.*||'; }

code_lines() { strip_comments < "$SRC"; }

# A slice anchor must match exactly one declaration. The match is recorded in
# a file instead of being reported with `bad` inside the slice helper: the
# helpers are called through `$(...)`, so a `bad` there would die with the
# command substitution. The result step turns every recorded anchor into a
# failure, and a duplicated anchor is never sliced ("take the first match" is
# exactly what the uniqueness rule forbids).
DUP_LOG="$WORK/anchor-duplicates.log"
: > "$DUP_LOG"

anchor_count() { # literal
  NEEDLE="$1" awk '
    { code = $0; sub(/\/\/.*/, "", code) }
    index(code, ENVIRON["NEEDLE"]) > 0 { n++ }
    END { print n + 0 }
  ' "$SRC"
}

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

# The matchers below strip `//` inside awk and read through a here-string, so
# `set -o pipefail` plus an early match can never turn success into SIGPIPE.
# The needle is passed via the environment because awk unescapes backslashes
# in `-v` values and would rewrite literals that contain `\(` or `\[`.
match_literal() { # literal text
  NEEDLE="$1" awk '
    { code = $0; sub(/\/\/.*/, "", code) }
    index(code, ENVIRON["NEEDLE"]) > 0 { found = 1 }
    END { exit(found ? 0 : 1) }
  ' <<< "$2"
}

have_in() { # literal text label
  if match_literal "$1" "$2"; then
    ok "$3"
  else
    bad "$3 (missing \`$1\`)"
  fi
}

# Top-level or nested declaration located by a literal prefix, printed through
# its balanced closing brace. Only whole lines are considered; the output is
# comment-stripped, so a literal inside a comment is neither a declaration nor
# part of the returned body. A prefix that matches more than one declaration is
# reported by the result step and yields no slice.
slice_block() { # prefix-literal
  local n
  n=$(anchor_count "$1")
  if [ "$n" -gt 1 ]; then
    note_duplicate_anchor "$1"
    return 0
  fi
  awk -v pat="$1" '
    { line[NR] = $0 }
    END {
      for (i = 1; i <= NR; i++) {
        code = line[i]
        sub(/\/\/.*/, "", code)
        if (!found && code ~ ("^[[:space:]]*((private|fileprivate|internal|public)[[:space:]]+)?(@discardableResult[[:space:]]+)?(final[[:space:]]+)?(static[[:space:]]+)?" pat "([[:space:]<{(:]|$)")) {
          found = i
          break
        }
      }
      if (found == 0) exit
      depth = 0
      seen = 0
      for (j = found; j <= NR; j++) {
        code = line[j]
        sub(/\/\/.*/, "", code)
        print code
        text = code
        opened = gsub(/\{/, "{", text)
        closed = gsub(/\}/, "}", text)
        depth += opened - closed
        if (opened > 0) seen = 1
        if (seen && depth <= 0) exit
      }
    }
  ' "$SRC"
}

# Line number of the first match of an extended regex inside a text block.
first_line_re() { # text regex
  RE="$2" awk '
    { code = $0; sub(/\/\/.*/, "", code) }
    code ~ ENVIRON["RE"] { print NR; exit }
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

# Runs a binary in the background with a wall-clock limit (exit 124 on timeout),
# so a hung state machine fails the suite instead of blocking it.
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

# Every helper invocation must include --self-test: that path exits before
# CoreAudio is touched, so a parse regression here can never grab the audio
# device.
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

# Self-test of the source helpers: a needle that only appears in a `//` comment
# must fail every matcher and slice, while the same needle in code must match
# (positive control, so this cannot pass vacuously).
helpers_self_test() {
  local saved_src="$SRC"
  local synth="$WORK/helpers-self-test.swift"
  cat > "$synth" <<'SWIFT'
struct SampleState {
    // shuttingDown
    let realValue = 1 // trailingMention
}
func sampleFunc() {
    // shuttingDown
    // .waking
    realCall()
}
func duplicateAnchor() {
    duplicateBodyA
}
func duplicateAnchor() {
    duplicateBodyB
}
let trailingSlice = 2 // struct PhantomState {
SWIFT
  SRC="$synth"
  local state fn phantom dup_slice dup_count state_count
  state=$(slice_block 'struct SampleState')
  fn=$(slice_block 'func sampleFunc')
  phantom=$(slice_block 'struct PhantomState')
  dup_slice=$(slice_block 'func duplicateAnchor')
  dup_count=$(anchor_count 'func duplicateAnchor')
  state_count=$(anchor_count 'struct SampleState')
  SRC="$saved_src"

  if match_literal 'shuttingDown' '// shuttingDown'; then
    bad "helper self-test: a comment-only literal must not match"
  else
    ok "helper self-test: a comment-only literal does not match"
  fi
  if match_literal 'shuttingDown' 'guard !shuttingDown else { return }'; then
    ok "helper self-test: a code literal still matches"
  else
    bad "helper self-test: a code literal must match"
  fi
  if [ -n "$fn" ] \
     && ! grep -Fq 'shuttingDown' <<< "$fn" \
     && ! grep -Fq '.waking' <<< "$fn" \
     && grep -Fq 'realCall()' <<< "$fn"; then
    ok "helper self-test: slice_block drops comment-only mentions"
  else
    bad "helper self-test: slice_block leaked a comment"
  fi
  if [ -n "$state" ] \
     && ! grep -Fq 'shuttingDown' <<< "$state" \
     && ! grep -Fq 'trailingMention' <<< "$state" \
     && grep -Fq 'realValue' <<< "$state"; then
    ok "helper self-test: slice_block drops trailing comments"
  else
    bad "helper self-test: slice_block kept a trailing comment"
  fi
  if [ -z "$(first_line_re $'// shuttingDown\ncode\n' 'shuttingDown')" ] \
     && [ "$(first_line_re $'real\n// needle\n' 'real')" = "1" ]; then
    ok "helper self-test: order matching ignores comment-only lines"
  else
    bad "helper self-test: order matching sees comment-only lines"
  fi
  if [ -z "$phantom" ]; then
    ok "helper self-test: a trailing-comment literal cannot start a slice"
  else
    bad "helper self-test: a trailing comment started a slice"
  fi
  # Uniqueness: the positive control counts exactly one declaration, while a
  # duplicated anchor yields no slice and is recorded for the result step.
  if [ "$state_count" = "1" ] && [ "$dup_count" = "2" ] \
     && [ -z "$dup_slice" ] \
     && grep -Fq 'func duplicateAnchor' "$DUP_LOG"; then
    ok "helper self-test: a duplicated anchor is reported, not sliced"
  else
    bad "helper self-test: duplicated-anchor detection is broken"
  fi
  # The intentional duplicate above must not fail the real run.
  : > "$DUP_LOG"
}

helpers_self_test

# ---------------------------------------------------------------------------
# Step 1: extract the pure decision declarations and report what is missing.
# ---------------------------------------------------------------------------
step "1/4 extract the pure decision declarations from the bridge sources"

EXTRACT_RC=0
if python3 "$ROOT/bridge/tests/adversarial_extract_decls.py" "$SRC" "$WORK/adversarial_decls.swift" > "$WORK/extract.log" 2>&1; then
  EXTRACT_RC=0
else
  EXTRACT_RC=$?
fi
cat "$WORK/extract.log"

MISSING_COUNT=0
while IFS= read -r line; do
  case "$line" in
    MISSING\ *)
      bad "missing decision declaration: ${line#MISSING }"
      MISSING_COUNT=$((MISSING_COUNT + 1))
      ;;
    DUPLICATE\ *)
      bad "duplicated decision declaration: ${line#DUPLICATE }"
      MISSING_COUNT=$((MISSING_COUNT + 1))
      ;;
  esac
done < "$WORK/extract.log"
if [ "$EXTRACT_RC" -eq 0 ] && [ "$MISSING_COUNT" -eq 0 ]; then
  ok "all decision declarations are present"
else
  bad "decision declarations missing or extraction failed (exit $EXTRACT_RC)"
fi

# ---------------------------------------------------------------------------
# Step 2: adversarial pure-function harness.
# ---------------------------------------------------------------------------
step "2/4 adversarial pure-function harness (state machine, gates, facade, pool)"

HARNESS_BUILT=0
if [ "$EXTRACT_RC" -eq 0 ] && [ "$MISSING_COUNT" -eq 0 ]; then
  if swiftc -swift-version 5 -o "$WORK/adversarial_harness" \
       "$ROOT/bridge/AudioProcessor.swift" \
       "$WORK/adversarial_decls.swift" \
       "$HARNESS_SRC" \
       -framework AVFoundation 2> "$WORK/harness-build.err"; then
    ok "adversarial harness compiled"
    HARNESS_BUILT=1
  else
    bad "adversarial harness compiled"
    sed -n '1,40p' "$WORK/harness-build.err" >&2
  fi
else
  info "skipped the harness build because the declarations it attacks are absent"
fi

if [ "$HARNESS_BUILT" -eq 1 ]; then
  harness_rc=0
  if run_with_limit "$WORK/harness.log" 180 "$WORK/adversarial_harness"; then
    harness_rc=0
  else
    harness_rc=$?
  fi
  cat "$WORK/harness.log"
  if [ "$harness_rc" -eq 124 ]; then
    bad "adversarial harness timed out (a state machine that never terminates)"
  elif [ "$harness_rc" -eq 0 ] && grep -q '^ADVERSARIAL HARNESS PASS$' "$WORK/harness.log"; then
    ok "adversarial harness passed"
  else
    bad "adversarial harness failed (exit $harness_rc, $(grep -c '^FAIL' "$WORK/harness.log" || true) failing checks)"
  fi
else
  bad "adversarial harness did not run"
fi

# ---------------------------------------------------------------------------
# Step 3: command-line surface of the compiled helper.
# ---------------------------------------------------------------------------
step "3/4 idle-sleep command-line surface (compiled helper, --self-test only)"

HELPER_RC=0
if swiftc -swift-version 5 -o "$WORK/pcm2blackhole" \
     "$ROOT/bridge/main.swift" \
     "$ROOT/bridge/BridgePolicy.swift" \
     "$ROOT/bridge/BridgeSelfTest.swift" \
     "$ROOT/bridge/AudioProcessor.swift" \
     "$ROOT/bridge/DriftResampler.swift" \
     -framework AVFoundation -framework CoreAudio 2> "$WORK/bridge-build.err"; then
  ok "helper compiled"
  HELPER_RC=0
else
  bad "helper compiled"
  sed -n '1,40p' "$WORK/bridge-build.err" >&2
  HELPER_RC=1
fi

expect_cli() { # label expected-exit pattern args...
  local label="$1"
  local want="$2"
  local pattern="$3"
  shift 3
  local out="$WORK/cli-$(printf '%s' "$label" | tr ' /()=.' '_____').log"
  local rc=0
  if run_cli "$out" 5 "$@"; then rc=0; else rc=$?; fi
  if [ "$rc" = "$want" ] && grep -Fq -- "$pattern" "$out"; then
    ok "$label"
  else
    bad "$label (exit $rc, expected $want; first line: $(head -n 1 "$out" 2>/dev/null || true))"
  fi
}

if [ "$HELPER_RC" -eq 0 ]; then
  # The flag alone, last argument: a value-taking parser would report a
  # missing value instead of accepting the flag.
  expect_cli "flag accepted last, self-test passes" 0 "SELF-TEST PASS" \
    --self-test --monitor-idle-sleep
  # The flag first, with a bogus device name as a safety net: if the parser
  # swallowed --self-test as a value the helper stops at `device not found`
  # before any audio device is opened.
  expect_cli "flag first does not consume --self-test" 0 "SELF-TEST PASS" \
    --monitor-idle-sleep --self-test device-that-does-not-exist
  # Repeating the boolean flag must stay idempotent.
  expect_cli "repeated flag stays idempotent" 0 "SELF-TEST PASS" \
    --self-test --monitor-idle-sleep --monitor-idle-sleep
  # An inline value must not be accepted: the flag takes no value.
  expect_cli "inline value is rejected" 1 "unknown option: --monitor-idle-sleep=1" \
    --self-test --monitor-idle-sleep=1
  expect_cli "inline true is rejected" 1 "unknown option: --monitor-idle-sleep=true" \
    --self-test --monitor-idle-sleep=true
  # The flag must not smuggle in a replacement for the never-supported option.
  expect_cli "monitor-always stays unknown" 1 "unknown option: --monitor-always" \
    --self-test --monitor-always
  # Coexistence with a value option, in both orders.
  expect_cli "flag before --tcp coexists" 0 "SELF-TEST PASS" \
    --monitor-idle-sleep --self-test --tcp 127.0.0.1:0
  expect_cli "flag after --tcp coexists" 0 "SELF-TEST PASS" \
    --self-test --tcp 127.0.0.1:0 --monitor-idle-sleep
  # A positional device name between the flag and --self-test.
  expect_cli "flag and positional device name coexist" 0 "SELF-TEST PASS" \
    --monitor-idle-sleep device-that-does-not-exist --self-test
else
  bad "command-line checks need a compiled helper"
fi

# ---------------------------------------------------------------------------
# Step 4: race guards that a black-box harness cannot reach.
# ---------------------------------------------------------------------------
step "4/4 race guards around the sleep transition and the wake path"

PERFORM_SLEEP=$(slice_block 'func performMonitorSleep')
if [ -n "$PERFORM_SLEEP" ]; then
  ok "performMonitorSleep definition found"
  order_ok '\.sleeping' 'monitor\.stop\(\)' "$PERFORM_SLEEP" \
    "the sleep transition re-checks .sleeping before it stops the monitor"
else
  bad "performMonitorSleep definition not found"
fi

PERFORM_WAKE=$(slice_block 'func performMonitorWake')
if [ -n "$PERFORM_WAKE" ]; then
  ok "performMonitorWake definition found"
  have_in '.waking' "$PERFORM_WAKE" \
    "a wake only completes while the state machine is waking"
else
  bad "performMonitorWake definition not found"
fi

REQUEST_WAKE=$(slice_block 'func requestMonitorWake')
if [ -n "$REQUEST_WAKE" ]; then
  ok "requestMonitorWake definition found"
  have_in 'shuttingDown' "$REQUEST_WAKE" \
    "a wake request is ignored while the helper is shutting down"
else
  bad "requestMonitorWake definition not found"
fi

# The 20 s idle threshold is the contract value; the harness above already
# proves the boundary behaviour, this pins the constant it is derived from.
IDLE_CONST=$(code_lines \
  | grep -E '^[[:space:]]*((private|fileprivate|internal|public)[[:space:]]+)?let[[:space:]]+monitorIdleSleepSeconds([[:space:]]*:[^=]*)?[[:space:]]*=' \
  | head -1 | cut -d= -f2- | tr -d ' _' || true)
if [ -n "$IDLE_CONST" ] && awk -v a="$IDLE_CONST" 'BEGIN { exit !(a + 0 == 20) }'; then
  ok "the idle threshold is 20 s (= $IDLE_CONST)"
else
  bad "the idle threshold is 20 s (found '${IDLE_CONST:-none}')"
fi

# ---------------------------------------------------------------------------
step "result"
report_duplicate_anchors
info "audible behaviour, the orange microphone light, a real sleep/wake cycle"
info "and the 30 min soak are NOT covered here; they need a deployed machine."
if [ "$FAIL" -eq 0 ]; then
  echo "ADVERSARIAL TESTS: ALL PASS"
else
  echo "ADVERSARIAL TESTS: FAILURES PRESENT" >&2
  exit 1
fi
