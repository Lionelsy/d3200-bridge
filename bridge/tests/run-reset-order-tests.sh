#!/bin/bash
# Offline test entry for the bridge's long-pause reset ordering, the readback
# monitor's idle-sleep contract and the audio hot path.
#
# Runs a helper self-test, then ten steps, all read-only for the repo and the
# system:
#   0. helper self-test — a needle that only appears in a `//` comment must
#      never satisfy a matcher or slice, while the same needle in code must.
#   1. reset_state_harness  — pure-function Swift harness: reset
#      semantics, the `.off` carry across fragmented reads, and the
#      production chain's PCM16 alignment at every supported drift step.
#   2. full bridge compile + --self-test — main.swift regression.
#   3. dsp_probe selftest — DSP probe regression, built with
#      -D DSP_PROBE_WITH_RESAMPLER so the DriftResampler checks run too.
#   4. stable helper strings — the health markers the App parses and the
#      installer greps must survive in the compiled helper.
#   5. monitor recovery contract — a monitor that stayed running while a start
#      failed still re-logs `monitor listening on` when it recovers.
#   6. idle sleep: CLI flag, default-off wiring and watchdog invariants.
#   7. wake / pre-roll / self-check / profile-watch / hot-path source contract.
#   8. wake timeout fuse — compiled harness driving the production wake and
#      pre-roll functions with real timers: the 2 s bound must fire even after
#      the 300 ms pre-roll cap released the gate, a completed wake must not
#      be fused, and a release must never schedule more than the newest
#      200 ms of buffered audio.
#   9. idle self-check behaviour harness — compiled harness with a stubbed
#      output engine: the window opens only while the engine renders, a
#      restart inside the window is abandoned without fusing, and a silent
#      tap never counts as readback while the engine is stopped.
#  10. adversarial decision harness — the sibling suite that attacks the state
#      machine, the pre-roll gate, the policies, the buffer pool, the DSP
#      facade and the profile reload reader with stale callbacks, boundary
#      instants and notification storms.
#
# The source-ORDER half of the reset proof (长停顿判断与 reset 位于 process 之前)
# lives in soundcore-manager/test/tooling/bridge_schedule_order_test.dart and runs
# with `flutter test`. Steps 6-8 are read-only greps over the bridge sources
# plus one hermetic Swift build: they pin the shape of the idle-sleep path
# (default path unchanged, wake on the first PCM block, pre-roll cap in time
# and bytes, fuse on wake failure, directory-level profile watch, queue-log
# gate) without starting any audio device.
#
# Constraints honoured: builds happen only inside a mktemp directory; nothing
# is installed, dist/ is not touched, /Library/Audio/Plug-Ins/HAL is not
# touched, no sudo. Audible behaviour, the true orange-light sampling and the
# 30 min soak still need a deployed machine and are NOT claimed here.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/reset-order-tests.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0

step() { printf '\n==> %s\n' "$*"; }
ok()   { printf 'OK    %s\n' "$*"; }
bad()  { printf 'BAD   %s\n' "$*"; FAIL=1; }

command -v swiftc >/dev/null 2>&1 || { echo "swiftc not found" >&2; exit 2; }

# ---------------------------------------------------------------------------
# Source-contract helpers. Every assertion targets one literal anchor that the
# implementation contract names; a missing or duplicated anchor is a failure,
# never "take the first match". Every helper works on comment-stripped text, so
# a mention inside `//` can never satisfy a check; helpers_self_test() below
# proves that both for the predicates and for the slice extractors.
# ---------------------------------------------------------------------------
[ -f "$ROOT/bridge/main.swift" ] || { echo "missing bridge/main.swift" >&2; exit 2; }
[ -f "$ROOT/bridge/BridgePolicy.swift" ] || { echo "missing bridge/BridgePolicy.swift" >&2; exit 2; }
[ -f "$ROOT/bridge/BridgeSelfTest.swift" ] || { echo "missing bridge/BridgeSelfTest.swift" >&2; exit 2; }
BRIDGE_SOURCES="$WORK/bridge-sources.swift"
cat "$ROOT/bridge/main.swift" \
    "$ROOT/bridge/BridgePolicy.swift" \
    "$ROOT/bridge/BridgeSelfTest.swift" > "$BRIDGE_SOURCES"
SRC="$BRIDGE_SOURCES"

strip_comments() { sed -e 's|//.*||'; }

code_lines() { strip_comments < "$SRC"; }

# A slice anchor must match exactly one declaration. The match is recorded in
# a file rather than reported with `bad` inside the slice helper: the helpers
# run through `$(...)`, where a `bad` call would die with the command
# substitution. The result step turns every recorded anchor into a failure and
# a duplicated anchor is never sliced ("take the first match" is exactly what
# the uniqueness rule forbids).
ANCHOR_DUP_LOG="$WORK/anchor-duplicates.log"
: > "$ANCHOR_DUP_LOG"

anchor_count() { # literal
  NEEDLE="$1" awk '
    { code = $0; sub(/\/\/.*/, "", code) }
    index(code, ENVIRON["NEEDLE"]) > 0 { n++ }
    END { print n + 0 }
  ' "$SRC"
}

note_duplicate_anchor() { # literal
  printf '%s\n' "$1" >> "$ANCHOR_DUP_LOG"
}

report_duplicate_anchors() {
  local anchor
  while IFS= read -r anchor; do
    bad "source anchor is not unique: \`$anchor\`"
  done < <(sort -u "$ANCHOR_DUP_LOG")
  : > "$ANCHOR_DUP_LOG"
}

# The matchers below read their input through a here-string and strip `//`
# inside awk, so `set -o pipefail` + an early `grep -q` exit can never turn a
# found match into a SIGPIPE failure. The needle/regex is passed via the
# environment, not `-v`, because awk unescapes backslashes in `-v` values and
# would silently rewrite regexes like `\[` or literals like `\(`.
match_literal() { # literal text
  NEEDLE="$1" awk '
    { code = $0; sub(/\/\/.*/, "", code) }
    index(code, ENVIRON["NEEDLE"]) > 0 { found = 1 }
    END { exit(found ? 0 : 1) }
  ' <<< "$2"
}

match_regex() { # regex text
  RE="$1" awk '
    { code = $0; sub(/\/\/.*/, "", code) }
    code ~ ENVIRON["RE"] { found = 1 }
    END { exit(found ? 0 : 1) }
  ' <<< "$2"
}

count_code() {
  local n
  n=$(code_lines | grep -F -c -- "$1" || true)
  printf '%s' "${n:-0}"
}

expect_count_code() { # literal expected label
  local n
  n=$(count_code "$1")
  if [ "$n" = "$2" ]; then
    ok "$3"
  else
    bad "$3 (found $n, expected $2)"
  fi
}

expect_min_count() { # literal minimum label
  local n
  n=$(count_code "$1")
  if [ "$n" -ge "$2" ]; then
    ok "$3"
  else
    bad "$3 (found $n, expected at least $2)"
  fi
}

# Top-level definition whose code part contains the literal, printed through
# the first closing brace in column 0. Both the start anchor and the output are
# comment-stripped, so a literal that only exists inside a `//` comment (alone
# on a line or trailing real code) can neither start nor appear in a slice.
slice_def() {
  local n
  n=$(anchor_count "$1")
  if [ "$n" -gt 1 ]; then
    note_duplicate_anchor "$1"
    return 0
  fi
  awk -v pat="$1" '
    {
      line = $0
      sub(/\/\/.*/, "", line)
      if (!found && index(line, pat) > 0) found = 1
      if (found) {
        print line
        if (started && line ~ /^}[[:space:]]*$/) exit
        started = 1
      }
    }
  ' "$SRC"
}

# Nested definition (methods, struct members) located by literal, ended by
# brace counting so indented closing braces are handled. Start anchor and
# output are comment-stripped; braces inside comments never affect the extent.
slice_block() {
  local n
  n=$(anchor_count "$1")
  if [ "$n" -gt 1 ]; then
    note_duplicate_anchor "$1"
    return 0
  fi
  awk -v pat="$1" '
    {
      line = $0
      sub(/\/\/.*/, "", line)
      if (!found && index(line, pat) > 0) found = 1
      if (found) {
        print line
        text = line
        opened = gsub(/\{/, "{", text)
        closed = gsub(/\}/, "}", text)
        depth += opened - closed
        if (opened > 0) seen = 1
        if (seen && depth <= 0) exit
      }
    }
  ' "$SRC"
}

# Body of the definition slice_block() would return: the signature lines up to
# and including the first `{` are dropped, so a check cannot be satisfied by a
# parameter label alone. Empty when the definition does not exist.
slice_body() {
  slice_block "$1" | awk '
    !started {
      pos = index($0, "{")
      if (pos > 0) {
        started = 1
        rest = substr($0, pos + 1)
        if (rest != "") print rest
      }
      next
    }
    { print }
  '
}

# Nested block inside a snippet: the line containing the literal opens the
# block and brace counting ends it. The literal must appear exactly once in
# the snippet; zero or duplicated anchors yield no slice.
slice_nested_block() { # literal text
  local n
  n=$(NEEDLE="$1" awk '
    index($0, ENVIRON["NEEDLE"]) > 0 { n++ }
    END { print n + 0 }
  ' <<< "$2")
  if [ "$n" -ne 1 ]; then
    return 0
  fi
  NEEDLE="$1" awk '
    {
      if (!found && index($0, ENVIRON["NEEDLE"]) > 0) found = 1
      if (found) {
        print
        text = $0
        opened = gsub(/\{/, "{", text)
        closed = gsub(/\}/, "}", text)
        depth += opened - closed
        if (opened > 0) seen = 1
        if (seen && depth <= 0) exit
      }
    }
  ' <<< "$2"
}

first_line_re() { # text regex
  RE="$2" awk '
    { code = $0; sub(/\/\/.*/, "", code) }
    code ~ ENVIRON["RE"] { print NR; exit }
  ' <<< "$1"
}

have_in() { # literal text label
  if match_literal "$1" "$2"; then
    ok "$3"
  else
    bad "$3 (missing \`$1\`)"
  fi
}

have_re() { # regex text label
  if match_regex "$1" "$2"; then
    ok "$3"
  else
    bad "$3"
  fi
}

expect_one_in() { # literal text label
  local n
  n=$(NEEDLE="$1" awk '
    { code = $0; sub(/\/\/.*/, "", code) }
    index(code, ENVIRON["NEEDLE"]) > 0 { n++ }
    END { print n + 0 }
  ' <<< "$2")
  if [ "$n" = "1" ]; then
    ok "$3"
  else
    bad "$3 (found $n in scope, expected 1)"
  fi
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

# Numeric literal of a `let <name>[: Type] = <number>` declaration.
const_number() {
  code_lines \
    | grep -E "^[[:space:]]*((private|fileprivate|internal|public|static|final)[[:space:]]+)*(let|var)[[:space:]]+$1([[:space:]]*:[^=]*)?[[:space:]]*=" \
    | head -1 | cut -d= -f2- | tr -d ' _' || true
}

expect_number() { # name expected label
  local v
  v=$(const_number "$1")
  if [ -n "$v" ] && awk -v a="$v" -v b="$2" 'BEGIN { exit !(a + 0 == b + 0) }'; then
    ok "$3 (= $v)"
  else
    bad "$3 (found '${v:-none}', expected $2)"
  fi
}

# Every non-comment, non-definition occurrence of the literal must sit inside
# a block opened by `if options.monitorIdleSleep ... {`, so the default path
# (no flag) registers nothing. Lines are comment-stripped before matching, so
# a mention in a trailing `//` comment neither counts as a use nor opens a
# block.
inside_flag_block() {
  awk -v needle="$1" '
    { line[NR] = $0 }
    END {
      for (i = 1; i <= NR; i++) {
        code = line[i]
        sub(/\/\/.*/, "", code)
        codeLine[i] = code
      }
      ranges = 0
      for (i = 1; i <= NR; i++) {
        if (line[i] !~ /^[[:space:]]*\/\// &&
            codeLine[i] ~ /^[[:space:]]*if[[:space:]]+options\.monitorIdleSleep.*\{/) {
          depth = 0
          for (j = i; j <= NR; j++) {
            text = codeLine[j]
            opened = gsub(/\{/, "{", text)
            closed = gsub(/\}/, "}", text)
            depth += opened - closed
            if (depth <= 0) { ranges++; lo[ranges] = i; hi[ranges] = j; break }
          }
        }
      }
      found = 0
      guarded = 0
      for (i = 1; i <= NR; i++) {
        if (line[i] ~ /^[[:space:]]*((private|fileprivate|internal|public|static|final)[[:space:]]+)*(func|class|struct|enum)[[:space:]]/) continue
        if (line[i] ~ /^[[:space:]]*\/\//) continue
        if (index(codeLine[i], needle) > 0) {
          found++
          for (k = 1; k <= ranges; k++) {
            if (i >= lo[k] && i <= hi[k]) { guarded++; break }
          }
        }
      }
      exit(found > 0 && guarded == found ? 0 : 1)
    }
  ' "$SRC"
}

expect_guarded() { # literal label
  if inside_flag_block "$1"; then
    ok "$2"
  else
    bad "$2"
  fi
}

# Body of the function whose definition is the nearest one above the first
# non-comment, non-declaration use of the literal. Output is comment-stripped.
func_containing() {
  awk -v pat="$1" '
    { line[NR] = $0 }
    END {
      for (i = 1; i <= NR; i++) {
        code = line[i]
        sub(/\/\/.*/, "", code)
        codeLine[i] = code
      }
      target = 0
      for (i = 1; i <= NR; i++) {
        if (line[i] ~ /^[[:space:]]*\/\//) continue
        if (line[i] ~ /^[[:space:]]*((private|fileprivate|internal|public|static|final)[[:space:]]+)*(let|var)[[:space:]]/) continue
        if (index(codeLine[i], pat) > 0) { target = i; break }
      }
      if (target == 0) exit 1
      start = 0
      for (i = target; i >= 1; i--) {
        if (codeLine[i] ~ /^[[:space:]]*((private|fileprivate|internal|public|static|final)[[:space:]]+)*func[[:space:]]/) {
          start = i
          break
        }
      }
      if (start == 0) exit 1
      depth = 0
      seen = 0
      for (j = start; j <= NR; j++) {
        print codeLine[j]
        text = codeLine[j]
        opened = gsub(/\{/, "{", text)
        closed = gsub(/\}/, "}", text)
        depth += opened - closed
        if (opened > 0) seen = 1
        if (seen && depth <= 0) exit
      }
    }
  ' "$SRC"
}

# Self-test of the helpers themselves, run before any contract check: a needle
# that only appears in a `//` comment must fail every matcher and slice, while
# the same needle in code must match (positive control, so this cannot pass
# vacuously). Exits non-zero through `bad` when the extractors leak comments.
helpers_self_test() {
  local saved_src="$SRC"
  local synth="$WORK/helpers-self-test.swift"
  cat > "$synth" <<'SWIFT'
struct SampleState {
    // enabled && !fused && mode == .awake
    let realValue = 1 // trailingMention
}
func sampleFunc() {
    // requestMonitorWake()
    // prerollGate
    realCall()
}
func multiLine(
    firstArgument: Int,
    secondArgument: Int
) -> Bool {
    // bodyComment
    bodyGuard
    return true
}
let trailingSlice = 2 // struct PhantomState {
let trailingFunc = 3 // func phantomFunc() {
func duplicateAnchor() {
    duplicateBodyA
}
func duplicateAnchor() {
    duplicateBodyB
}
struct DuplicateState {
    let valueA = 1
}
struct DuplicateState {
    let valueB = 2
}
SWIFT
  SRC="$synth"
  local state fn body phantom_state phantom_func
  local dup_block dup_def dup_block_count dup_def_count single_count
  state=$(slice_def 'struct SampleState {')
  fn=$(slice_block 'func sampleFunc()')
  body=$(slice_body 'func multiLine(')
  phantom_state=$(slice_block 'struct PhantomState')
  phantom_func=$(slice_def 'func phantomFunc()')
  dup_block=$(slice_block 'func duplicateAnchor')
  dup_def=$(slice_def 'struct DuplicateState {')
  dup_block_count=$(anchor_count 'func duplicateAnchor')
  dup_def_count=$(anchor_count 'struct DuplicateState {')
  single_count=$(anchor_count 'struct SampleState')
  SRC="$saved_src"

  if match_literal 'requestMonitorWake()' '// requestMonitorWake()'; then
    bad "helper self-test: a comment-only literal must not match"
  else
    ok "helper self-test: a comment-only literal does not match"
  fi
  if match_literal 'requestMonitorWake()' 'requestMonitorWake()'; then
    ok "helper self-test: a code literal still matches"
  else
    bad "helper self-test: a code literal must match"
  fi
  if match_regex 'prerollGate' '// prerollGate'; then
    bad "helper self-test: a comment-only regex must not match"
  else
    ok "helper self-test: a comment-only regex does not match"
  fi
  if match_regex 'prerollGate' 'if prerollGate.isArmed {'; then
    ok "helper self-test: a code regex still matches"
  else
    bad "helper self-test: a code regex must match"
  fi
  if [ -n "$state" ] \
     && ! grep -Fq 'enabled && !fused' <<< "$state" \
     && ! grep -Fq 'trailingMention' <<< "$state" \
     && grep -Fq 'realValue' <<< "$state"; then
    ok "helper self-test: slice_def drops comment-only mentions"
  else
    bad "helper self-test: slice_def leaked a comment"
  fi
  if [ -n "$fn" ] \
     && ! grep -Fq 'requestMonitorWake' <<< "$fn" \
     && ! grep -Fq 'prerollGate' <<< "$fn" \
     && grep -Fq 'realCall()' <<< "$fn"; then
    ok "helper self-test: slice_block drops comment-only mentions"
  else
    bad "helper self-test: slice_block leaked a comment"
  fi
  if [ -n "$body" ] \
     && ! grep -Fq 'firstArgument' <<< "$body" \
     && ! grep -Fq 'bodyComment' <<< "$body" \
     && grep -Fq 'bodyGuard' <<< "$body"; then
    ok "helper self-test: slice_body skips the signature and comments"
  else
    bad "helper self-test: slice_body kept the signature or a comment"
  fi
  if [ -z "$(first_line_re $'// needle\ncode\n' 'needle')" ] \
     && [ "$(first_line_re $'real\n// needle\n' 'real')" = "1" ]; then
    ok "helper self-test: order matching ignores comment-only lines"
  else
    bad "helper self-test: order matching sees comment-only lines"
  fi
  if [ -z "$phantom_state" ] && [ -z "$phantom_func" ]; then
    ok "helper self-test: a trailing-comment literal cannot start a slice"
  else
    bad "helper self-test: a trailing comment started a slice"
  fi
  # Uniqueness: one declaration counts as one, a duplicated anchor is recorded
  # and yields no slice for either extractor.
  if [ "$single_count" = "1" ] \
     && [ "$dup_block_count" = "2" ] && [ "$dup_def_count" = "2" ] \
     && [ -z "$dup_block" ] && [ -z "$dup_def" ] \
     && grep -Fq 'func duplicateAnchor' "$ANCHOR_DUP_LOG" \
     && grep -Fq 'struct DuplicateState {' "$ANCHOR_DUP_LOG"; then
    ok "helper self-test: a duplicated anchor is reported, not sliced"
  else
    bad "helper self-test: duplicated-anchor detection is broken"
  fi
  # The intentional duplicates above must not fail the real run.
  : > "$ANCHOR_DUP_LOG"
}

helpers_self_test

step "1/10 reset-state pure-function harness (AudioProcessor + DriftResampler)"
if swiftc -swift-version 5 -o "$WORK/reset_state_harness" \
     "$ROOT/bridge/tests/reset_state_harness.swift" \
     "$ROOT/bridge/AudioProcessor.swift" \
     "$ROOT/bridge/DriftResampler.swift" 2> "$WORK/harness-build.err"; then
  ok "harness compiled"
else
  bad "harness compiled"
  cat "$WORK/harness-build.err" >&2
fi
if "$WORK/reset_state_harness" 2>&1 | tee "$WORK/harness.log" \
   && grep -q '^RESET-STATE HARNESS PASS$' "$WORK/harness.log"; then
  ok "reset-state harness ran"
else
  bad "reset-state harness ran"
fi

step "2/10 full bridge compile + --self-test (main.swift regression)"
if swiftc -swift-version 5 -o "$WORK/pcm2blackhole-test" \
     "$ROOT/bridge/main.swift" \
     "$ROOT/bridge/BridgePolicy.swift" \
     "$ROOT/bridge/BridgeSelfTest.swift" \
     "$ROOT/bridge/AudioProcessor.swift" \
     "$ROOT/bridge/DriftResampler.swift" \
     -framework AVFoundation -framework CoreAudio 2> "$WORK/bridge-build.err"; then
  ok "bridge compiled"
else
  bad "bridge compiled"
  cat "$WORK/bridge-build.err" >&2
fi
# --self-test never touches CoreAudio; safe on a machine
# without the virtual device.
if "$WORK/pcm2blackhole-test" --self-test 2>&1 | tee "$WORK/selftest.log" \
   && grep -q '^SELF-TEST PASS$' "$WORK/selftest.log"; then
  ok "bridge --self-test"
else
  bad "bridge --self-test"
fi
# The self-test writes one line through the asynchronous log writer. With
# stderr closed the writer must fail quietly (EBADF) instead of aborting the
# process, which is what `FileHandle` does when a pipe reader goes away.
if [ -x "$WORK/pcm2blackhole-test" ] \
   && "$WORK/pcm2blackhole-test" --self-test 2>&- > "$WORK/selftest-closed.log" \
   && grep -q '^SELF-TEST PASS$' "$WORK/selftest-closed.log"; then
  ok "bridge --self-test with closed stderr"
else
  bad "bridge --self-test with closed stderr"
fi

step "3/10 dsp_probe selftest (with resampler)"
if swiftc -O -swift-version 5 -D DSP_PROBE_WITH_RESAMPLER \
     -o "$WORK/dsp_probe" \
     "$ROOT/bridge/AudioProcessor.swift" \
     "$ROOT/bridge/DriftResampler.swift" \
     "$ROOT/bridge/tests/main.swift" 2> "$WORK/probe-build.err"; then
  ok "dsp_probe compiled"
else
  bad "dsp_probe compiled"
  cat "$WORK/probe-build.err" >&2
fi
if "$WORK/dsp_probe" --selftest 2>&1 | tee "$WORK/probe.log" \
   && grep -q '^PASS' "$WORK/probe.log" \
   && ! grep -q '^FAIL' "$WORK/probe.log"; then
  ok "dsp_probe selftest"
else
  bad "dsp_probe selftest"
fi

step "4/10 stable helper strings (App health parser + installer marker check)"
# The first five mirror packaging/check-embedded-helper.sh; the rest are the
# helper-side health/degraded markers bridge_health.dart parses plus the new
# idle-sleep markers. Prefixes must survive even when a line gains a
# diagnostic suffix.
markers=(
  '--parent-pid'
  '--tcp'
  'engine restart succeeded'
  'soundcore Work'
  'io.github.lionelsy.d3200mic.driver'
  'pcm2blackhole ready:'
  '[Bridge] connected to'
  '[Bridge] monitor listening'
  'engine restart failed'
  'monitor start failed'
  'device not found'
  'engine start failed'
  'queue='
  '[Bridge] monitor sleeping'
  '--monitor-idle-sleep'
  'monitor wake failed'
  'monitor wake timed out'
  'monitor pre-roll timeout'
  'monitor pre-roll cap reached'
  'monitor pre-roll dropped'
  'monitor idle self-check'
)
if [ -x "$WORK/pcm2blackhole-test" ]; then
  for marker in "${markers[@]}"; do
    if strings -a "$WORK/pcm2blackhole-test" | grep -F -- "$marker" >/dev/null; then
      ok "marker present: $marker"
    else
      bad "marker missing: $marker"
    fi
  done
else
  bad "marker check needs a compiled helper"
fi

step "5/10 monitor recovery contract (re-announce listening after a failed start)"
# A monitor that stayed running while startMonitor() failed (for example a
# transient zero/NaN input format) must still log `monitor listening on` when
# the format recovers: the App clears its degraded readback state only from
# that line, not from a later successful start attempt.
BRIDGE_CODE=$(code_lines)
RECOVERY_BLOCK=$(grep -A 6 -F 'if !wasRunning || !wasReady {' <<< "$BRIDGE_CODE" || true)
if grep -Fq 'let wasReady = monitorReady' <<< "$BRIDGE_CODE" \
   && grep -Fq 'monitor listening on' <<< "$RECOVERY_BLOCK"; then
  ok "recovery re-announces monitor listening"
else
  bad "recovery re-announces monitor listening"
fi

step "6/10 idle sleep: CLI flag, default-off wiring and watchdog invariants"

# --- CLI: the flag is an early boolean, not a value option -----------------
PARSE=$(slice_def 'func parseArguments(_ cli: [String]) -> BridgeOptions {')
if [ -n "$PARSE" ]; then
  ok "parseArguments definition found"
else
  bad "parseArguments definition not found"
fi
have_in 'argument == "--monitor-idle-sleep"' "$PARSE" \
  "--monitor-idle-sleep has its own boolean branch"
have_in 'options.monitorIdleSleep = true' "$PARSE" \
  "--monitor-idle-sleep sets options.monitorIdleSleep"
order_ok 'argument == "--self-test"' 'argument == "--monitor-idle-sleep"' "$PARSE" \
  "--monitor-idle-sleep is parsed after --self-test"
order_ok 'argument == "--monitor-idle-sleep"' 'guard argument\.hasPrefix\("--"\) else \{' "$PARSE" \
  "--monitor-idle-sleep is parsed before the positional guard"
expect_count_code 'case "--tcp", "--profile", "--profile-file", "--parent-pid":' 1 \
  "value options keep their single validated branch"
expect_count_code '--monitor-always' 0 \
  "no --monitor-always option is accepted"

OPTS=$(slice_def 'struct BridgeOptions {')
have_re 'monitorIdleSleep(: Bool)?[[:space:]]*=[[:space:]]*false' "$OPTS" \
  "BridgeOptions defaults monitorIdleSleep to false"

# --- CLI behaviour of the compiled helper (no audio device is touched) -----
if [ -x "$WORK/pcm2blackhole-test" ]; then
  if "$WORK/pcm2blackhole-test" --self-test --monitor-idle-sleep \
       > "$WORK/cli-idle.log" 2>&1 \
     && grep -q '^SELF-TEST PASS$' "$WORK/cli-idle.log"; then
    ok "--monitor-idle-sleep is accepted together with --self-test"
  else
    bad "--monitor-idle-sleep is accepted together with --self-test ($(head -n 1 "$WORK/cli-idle.log"))"
  fi
  if "$WORK/pcm2blackhole-test" --self-test --tcp 127.0.0.1:0 --monitor-idle-sleep \
       > "$WORK/cli-tcp-idle.log" 2>&1 \
     && grep -q '^SELF-TEST PASS$' "$WORK/cli-tcp-idle.log"; then
    ok "--monitor-idle-sleep coexists with --tcp"
  else
    bad "--monitor-idle-sleep coexists with --tcp ($(head -n 1 "$WORK/cli-tcp-idle.log"))"
  fi
  if "$WORK/pcm2blackhole-test" --self-test --monitor-always \
       > "$WORK/cli-always.log" 2>&1; then
    bad "--monitor-always stays an unknown option"
  elif grep -Fq 'unknown option: --monitor-always' "$WORK/cli-always.log"; then
    ok "--monitor-always stays an unknown option"
  else
    bad "--monitor-always stays an unknown option (no cliError line)"
  fi
else
  bad "CLI checks need a compiled helper"
fi

# --- Default-off wiring: one switch point, everything else gated ----------
expect_count_code 'MonitorSleepState(enabled: options.monitorIdleSleep)' 1 \
  "MonitorSleepState is initialised from options.monitorIdleSleep exactly once"
expect_count_code 'writeLog("[Bridge] monitor sleeping")' 1 \
  "monitor sleeping is logged exactly once per sleep round"
expect_count_code '[Bridge] monitor awake' 0 \
  "waking reuses the monitor listening marker (no awake line)"

SLEEP_STATE=$(slice_def 'struct MonitorSleepState {')
if [ -n "$SLEEP_STATE" ]; then
  ok "MonitorSleepState definition found"
  have_in 'enum Mode' "$SLEEP_STATE" "MonitorSleepState declares its modes"
  have_re 'init\(enabled:' "$SLEEP_STATE" "MonitorSleepState reads the flag through its initialiser"
else
  bad "MonitorSleepState definition not found"
fi

# Entry conditions are checked inside the method body, not the struct or the
# signature: every token below is a guard the contract names, and a body that
# ignores one of them cannot pass.
SHOULD_SLEEP_SLICE=$(slice_block 'mutating func shouldSleep(')
SHOULD_SLEEP=$(slice_body 'mutating func shouldSleep(')
if [ -n "$SHOULD_SLEEP_SLICE" ]; then
  ok "MonitorSleepState.shouldSleep definition found"
  missing=""
  for token in enabled fused monitorHealthy outputEngineRunning \
               inputConnected pendingFrames lastAudioAt idleSeconds '.awake'; do
    grep -Fq -- "$token" <<< "$SHOULD_SLEEP" || missing="$missing $token"
  done
  if [ -z "$missing" ]; then
    ok "shouldSleep gates on every entry condition from the contract"
  else
    bad "shouldSleep body is missing guards:$missing"
  fi
  if grep -Eq 'mode[[:space:]]*=[[:space:]]*\.sleeping' <<< "$SHOULD_SLEEP"; then
    ok "shouldSleep moves the state to .sleeping in the same call"
  else
    bad "shouldSleep does not move the state to .sleeping"
  fi
  if grep -Eq 'pendingFrames[[:space:]]*<=?[[:space:]]*0' <<< "$SHOULD_SLEEP"; then
    ok "shouldSleep requires the playback queue to be drained"
  else
    bad "shouldSleep does not compare pendingFrames with 0"
  fi
else
  bad "MonitorSleepState.shouldSleep definition not found"
fi
FINISH_WAKE=$(slice_body 'mutating func finishWake(')
if [ -n "$FINISH_WAKE" ]; then
  missing=""
  for token in 'fused = true' '.awake'; do
    grep -Fq -- "$token" <<< "$FINISH_WAKE" || missing="$missing $token"
  done
  if [ -z "$missing" ]; then
    ok "a failed wake fuses the state machine back to awake"
  else
    bad "finishWake is missing:$missing"
  fi
else
  bad "MonitorSleepState.finishWake definition not found"
fi
WAKE_TIMEOUT=$(slice_body 'mutating func wakeTimedOut(')
if [ -n "$WAKE_TIMEOUT" ]; then
  missing=""
  for token in now timeout; do
    grep -Fq -- "$token" <<< "$WAKE_TIMEOUT" || missing="$missing $token"
  done
  if [ -z "$missing" ] && grep -Eq '>=|<=|>|<' <<< "$WAKE_TIMEOUT"; then
    ok "wakeTimedOut compares the elapsed time with the bounded timeout"
  else
    bad "wakeTimedOut does not compare now with the timeout"
  fi
else
  bad "MonitorSleepState.wakeTimedOut definition not found"
fi
BEGIN_SELF_CHECK=$(slice_body 'mutating func beginSelfCheck(')
if [ -n "$BEGIN_SELF_CHECK" ]; then
  missing=""
  for token in mode '.sleeping'; do
    grep -Fq -- "$token" <<< "$BEGIN_SELF_CHECK" || missing="$missing $token"
  done
  if [ -z "$missing" ]; then
    ok "self-check only starts from sleeping"
  else
    bad "beginSelfCheck is missing:$missing"
  fi
else
  bad "MonitorSleepState.beginSelfCheck definition not found"
fi
FINISH_SELF_CHECK=$(slice_body 'mutating func finishSelfCheck(')
if [ -n "$FINISH_SELF_CHECK" ]; then
  missing=""
  for token in tapDelivered fused lastAudioAt '.sleeping' '.awake'; do
    grep -Fq -- "$token" <<< "$FINISH_SELF_CHECK" || missing="$missing $token"
  done
  if [ -z "$missing" ]; then
    ok "a self-check ends on tap delivery or fuses the state machine"
  else
    bad "finishSelfCheck is missing:$missing"
  fi
else
  bad "MonitorSleepState.finishSelfCheck definition not found"
fi

# --- Wake path: first PCM block, before the long-pause block and pre-roll --
SCHEDULE=$(slice_def 'func schedule(_ chunk: Data) {')
if [ -n "$SCHEDULE" ]; then
  ok "schedule definition found"
else
  bad "schedule definition not found"
fi
order_ok 'if !engine\.isRunning \{' 'requestMonitorWake\(\)' "$SCHEDULE" \
  "wake is requested after the engine-running early return"
order_ok 'requestMonitorWake\(\)' 'now\.timeIntervalSince\(last\) > 2\.0' "$SCHEDULE" \
  "wake is requested before the long-pause reset block"
order_ok 'requestMonitorWake\(\)' 'prerollGate' "$SCHEDULE" \
  "wake is requested before the pre-roll gate"
order_ok 'lastAudioAt[[:space:]]*=' 'if unavailable \{' "$SCHEDULE" \
  "lastAudioAt is updated before the unavailable early return"
# The arriving chunk is part of the gate wiring: a held chunk must be buffered
# verbatim, and a chunk that trips the release is handed to releasePreroll as
# `current` so the opening of a phrase survives the wake. Pinning only the
# gate call would stay green while the held audio or the triggering chunk is
# dropped.
expect_one_in 'prerollChunks.append(chunk)' "$SCHEDULE" \
  "the hold branch buffers the arriving chunk"
order_ok 'case \.hold:' 'prerollChunks\.append\(chunk\)' "$SCHEDULE" \
  "the hold branch appends the chunk after the gate holds it"
expect_one_in 'releasePreroll(cause, current: chunk)' "$SCHEDULE" \
  "the release branch passes the triggering chunk to releasePreroll"
order_ok 'case \.release\(let cause\):' 'releasePreroll\(cause, current: chunk\)' "$SCHEDULE" \
  "the release branch forwards the triggering chunk as current"
expect_one_in 'processor.process(resampler.process(chunk, step: resampler.step))' \
  "$SCHEDULE" "the single resample+DSP pass is unchanged"
expect_one_in 'processor.reset()' "$SCHEDULE" "processor.reset() stays exactly once"
expect_one_in 'player.scheduleBuffer(' "$SCHEDULE" "one scheduleBuffer call site"

# --- Sleep gate placement and the unchanged no-hear ladder ----------------
CHECK=$(slice_def 'func checkReadback() {')
if [ -n "$CHECK" ]; then
  ok "checkReadback definition found"
else
  bad "checkReadback definition not found"
fi
order_ok 'shouldSleep\(' 'monitor stopped -> restart' "$CHECK" \
  "the sleep gate runs before the monitor-stopped restart"
have_in 'inputSourceInstalled' "$CHECK" \
  "the sleep decision sees whether an input source is installed"
have_in 'pendingAudioFrames' "$CHECK" \
  "the sleep decision sees the pending audio frames"
have_in 'canArmNoHear(' "$CHECK" "the no-hear permission gate is unchanged"
have_in 'watchdog: output silent at device -> restart' "$CHECK" \
  "the no-hear restart line is unchanged"
have_in 'monitor tap has not delivered; rebuilding monitor' "$CHECK" \
  "the tap-stale rebuild path is unchanged"
expect_count_code 'writeLog("[Bridge] monitor stopped -> restart")' 1 \
  "monitor stopped is logged from one place"
expect_number noHearGraceSeconds 1.5 "no-hear grace stays 1.5 s"
expect_number noHearLoudWindowSeconds 0.7 "no-hear loud window stays 0.7 s"
expect_count_code 'installTap(onBus: 0, bufferSize: 4096, format: mf)' 1 \
  "the monitor tap keeps its 4096-frame buffer and format"
expect_count_code 'let queueTargetMs: Double = QueueDecision.targetMs' 1 \
  "the queue target still comes from QueueDecision"
expect_number targetMs 120 "queue target stays 120 ms"
expect_number queueJumpMs 320 "queue jump threshold stays 320 ms"

# --- idle sleep releases the monitor engine (clears input attribution) -----
REGISTER_OBSERVER=$(slice_def 'func registerMonitorConfigObserver() {')
if [ -n "$REGISTER_OBSERVER" ]; then
  ok "registerMonitorConfigObserver definition found"
  have_in 'removeMonitorConfigObserver()' "$REGISTER_OBSERVER" \
    "registering a fresh monitor observer drops the previous one"
  have_in 'addObserver(' "$REGISTER_OBSERVER" \
    "registering a fresh monitor observer installs the new one"
  have_in 'queue: nil' "$REGISTER_OBSERVER" \
    "the monitor observer delivers synchronously so it cannot retain the engine"
  have_in 'DispatchQueue.main.async' "$REGISTER_OBSERVER" \
    "the monitor observer still hops to the main queue"
else
  bad "registerMonitorConfigObserver definition not found"
fi

SLEEP=$(slice_def 'func performMonitorSleep() {')
if [ -n "$SLEEP" ]; then
  ok "performMonitorSleep definition found"
  order_ok 'monitor\.stop\(\)' 'monitor = nil' "$SLEEP" \
    "sleep stops the monitor and then releases its engine"
  have_in 'removeMonitorConfigObserver()' "$SLEEP" \
    "sleep drops the monitor configuration observer"
  have_in 'monitorTapInstalled = false' "$SLEEP" \
    "sleep clears the tap-installed state"
else
  bad "performMonitorSleep definition not found"
fi

START_MONITOR_ENGINE=$(slice_def 'func startMonitor() -> Bool {')
if [ -n "$START_MONITOR_ENGINE" ]; then
  have_in 'monitor = AVAudioEngine()' "$START_MONITOR_ENGINE" \
    "startMonitor recreates a released monitor engine"
  have_in 'registerMonitorConfigObserver()' "$START_MONITOR_ENGINE" \
    "startMonitor installs the configuration observer on a fresh engine"
else
  bad "startMonitor definition not found"
fi

# --- rebindMonitor stays asleep during a sleeping session -----------------
# The contract only adds the awake-only early return here; the arm timestamp is
# stamped by the observer's delayed block and by startMonitor's success path,
# and rebindMonitor reaches the latter through its existing startMonitor() call.
REBIND=$(slice_def 'func rebindMonitor() {')
if [ -n "$REBIND" ]; then
  if grep -Fq '.awake' <<< "$(head -12 <<< "$REBIND")"; then
    ok "rebindMonitor returns unless the state machine is awake"
  else
    bad "rebindMonitor lacks the awake-only guard"
  fi
  have_in 'monitorEverDelivered = false' "$REBIND" \
    "rebindMonitor clears the tap-delivery proof"
  have_in 'startMonitor()' "$REBIND" \
    "rebindMonitor still re-arms through startMonitor()"
else
  bad "rebindMonitor definition not found"
fi

# --- The flag guards every new registration ------------------------------
expect_count_code 'object: monitor' 1 \
  "one monitor configuration observer"
expect_guarded 'object: monitor' \
  "the monitor configuration observer is registered only with the flag"
expect_count_code 'installHardwareEventListeners(' 2 \
  "installHardwareEventListeners has exactly one definition and one call"
expect_guarded 'installHardwareEventListeners(' \
  "the HAL listener install is called only with the flag"

# --- 1 Hz fallback wake and mirroring in the queue controller -------------
ENFORCE=$(slice_def 'func enforceQueueBound() {')
if [ -n "$ENFORCE" ]; then
  ok "enforceQueueBound definition found"
else
  bad "enforceQueueBound definition not found"
fi
have_in 'pendingAudioFrames' "$ENFORCE" \
  "the queue controller mirrors the pending frame count"
have_in 'requestMonitorWake()' "$ENFORCE" \
  "a sleeping monitor with pending audio is woken by the 1 Hz tick"
have_in '.sleeping' "$ENFORCE" "the fallback wake only applies while sleeping"

# --- Tap delivery is generation-tagged -----------------------------------
START_MONITOR=$(slice_def 'func startMonitor() -> Bool {')
if [ -n "$START_MONITOR" ]; then
  if [ "$(grep -F -c 'monitorArmGeneration' <<< "$START_MONITOR" || true)" -ge 2 ]; then
    ok "tap delivery is generation-tagged on every arm"
  else
    bad "startMonitor does not tag tap delivery with monitorArmGeneration"
  fi
  have_in 'lastMonitorArmedAt =' "$START_MONITOR" \
    "startMonitor stamps lastMonitorArmedAt"
else
  bad "startMonitor definition not found"
fi

step "7/10 wake, pre-roll, self-check, profile watch and hot-path contract"

# --- Pre-roll limits: 300 ms or 28 800 B, whichever comes first ----------
expect_number monitorPrerollCapSeconds 0.3 "pre-roll time cap is 300 ms"
expect_number monitorPrerollCapBytes 28800 "pre-roll byte cap is 28 800 B"
expect_number releaseWindowBytes 19200 \
  "the pre-roll release window is 19 200 B (200 ms of 48 kHz mono PCM16)"
expect_number pcmBytesPerMillisecond 96 \
  "the release summary converts bytes at 96 B per millisecond"
expect_number monitorWakeTimeoutSeconds 2.0 "wake has a bounded timeout"
expect_number monitorSelfCheckSeconds 1.0 "idle self-check window is at most 1 s"
expect_number monitorSelfCheckPollSeconds 0.05 "idle self-check polls every 50 ms"
expect_number monitorSelfCheckInterval 5.0 "idle self-check is rate-limited to 5 s"
expect_number monitorConfigRebindDelay 0.5 "monitor rebind is delayed 0.5 s"
expect_number monitorConfigRebindCooldown 1.0 "monitor rebind has a 1 s cooldown"

PREROLL=$(slice_def 'struct PrerollGate {')
if [ -n "$PREROLL" ]; then
  ok "PrerollGate definition found"
  have_in 'enum Release' "$PREROLL" "PrerollGate declares its release causes"
  have_in 'enum Decision' "$PREROLL" "PrerollGate declares pass/hold/release decisions"
else
  bad "PrerollGate definition not found"
fi
# The four outcomes are checked inside admit(), where the contract puts them:
# the enum declarations and the `tapDelivered:` parameter label alone can no
# longer satisfy the check. `mutating func admit(` is not a unique anchor (an
# unrelated log-pressure helper also declares `admit()`), so the anchor is the
# unique closing line of this signature; the extracted body is the same block.
PREROLL_ADMIT=$(slice_body ') -> Decision {')
if [ -n "$PREROLL_ADMIT" ]; then
  missing=""
  for token in tapDelivered startedAt monitorPrerollCapSeconds \
               monitorPrerollCapBytes bufferedBytes '.timeout' '.cap' '.hold' '.pass'; do
    grep -Fq -- "$token" <<< "$PREROLL_ADMIT" || missing="$missing $token"
  done
  if [ -z "$missing" ]; then
    ok "PrerollGate.admit distinguishes pass, hold, tap release, timeout and byte cap"
  else
    bad "PrerollGate.admit is missing:$missing"
  fi
else
  bad "PrerollGate.admit definition not found"
fi
PREROLL_ARM=$(slice_body 'mutating func arm(')
if [ -n "$PREROLL_ARM" ]; then
  missing=""
  for token in startedAt now; do
    grep -Fq -- "$token" <<< "$PREROLL_ARM" || missing="$missing $token"
  done
  if [ -z "$missing" ]; then
    ok "PrerollGate.arm records the arming instant"
  else
    bad "PrerollGate.arm is missing:$missing"
  fi
else
  bad "PrerollGate.arm definition not found"
fi

RELEASE=$(slice_def 'func releasePreroll(')
if [ -n "$RELEASE" ]; then
  ok "releasePreroll definition found"
else
  bad "releasePreroll definition not found"
fi
have_in '[Bridge] monitor pre-roll timeout; releasing buffered audio' "$RELEASE" \
  "pre-roll timeout has its own release line"
have_in '[Bridge] monitor pre-roll cap reached; releasing buffered audio' "$RELEASE" \
  "pre-roll byte cap has its own release line"
order_ok 'disarm\(\)' 'schedule\(' "$RELEASE" \
  "releasePreroll disarms before it replays buffered chunks"
have_in 'prerollDraining' "$RELEASE" "releasePreroll cannot be entered twice"
# The two caps decide when the gate releases, not how much still reaches the
# player: the release keeps only the newest window and reports what it dropped.
# A burst above the closed-loop drop threshold would otherwise be scheduled as
# one block and discarded by the queue controller seconds later.
expect_count_code 'static func releasePlan(' 1 \
  "the release window is computed by one helper"
have_in 'releasePlan(' "$PREROLL" \
  "PrerollGate owns the release plan"
have_in 'releaseWindowBytes' "$PREROLL" \
  "the release plan keeps at most the release window"
have_re 'reversed\(\)' "$PREROLL" \
  "the release plan keeps the newest chunks, not the oldest"
have_in 'PrerollGate.releasePlan(' "$RELEASE" \
  "releasePreroll trims through the release plan"
order_ok 'PrerollGate\.releasePlan\(' 'schedule\(' "$RELEASE" \
  "the release plan runs before anything is scheduled"
have_in '[Bridge] monitor pre-roll dropped' "$RELEASE" \
  "a trimmed release reports how much it dropped"
expect_count_code 'writeLog("[Bridge] monitor pre-roll dropped \(droppedMs)ms")' 1 \
  "the dropped summary is written from one place"
# The 300 ms pre-roll cap passes long before the 2 s wake bound: the release
# must keep the audio-queue watchdog alive while the wake is still in flight,
# or the timeout could never be evaluated.
have_in '.waking' "$RELEASE" \
  "the pre-roll release keeps the wake watchdog while a wake is in flight"

expect_count_code 'func startPrerollPolling()' 1 \
  "startPrerollPolling is defined exactly once"
expect_count_code 'func completeIdleSelfCheck(tapDelivered: Bool)' 1 \
  "completeIdleSelfCheck is defined exactly once"
expect_count_code 'func startIdleSelfCheckTimer()' 1 \
  "startIdleSelfCheckTimer is defined exactly once"

POLL=$(slice_block 'func startPrerollPolling()')
have_in 'wakeTimedOut(' "$POLL" \
  "the wake timeout is decided on the audio queue"
have_in '[Bridge] monitor wake timed out; sleep disabled for this helper' "$POLL" \
  "the wake timeout fuses this session"
have_in 'stopPrerollPolling()' "$POLL" \
  "the wake watchdog stops itself once the wake resolved"

# Every sleep -> wake transition gets the watchdog: the 1 Hz fallback and the
# one-shot input-source trigger wake the monitor without arming the gate.
WAKE_REQUEST=$(slice_block 'func requestMonitorWake() -> Bool {')
have_in 'startPrerollPolling()' "$WAKE_REQUEST" \
  "every sleep -> wake transition starts the wake watchdog"

SELF_CHECK_TIMER=$(slice_block 'func startIdleSelfCheckTimer()')
have_in 'monitorSelfCheckSeconds' "$SELF_CHECK_TIMER" \
  "the self-check timer uses the 1 s window"
have_in 'monitorSelfCheckPollSeconds' "$SELF_CHECK_TIMER" \
  "the self-check timer uses the 50 ms poll"
# A restart (or shutdown) can begin after the entry gate passed; the window
# must then be abandoned without a fuse instead of counting the missing tap.
for token in restartPending engineUnavailable shuttingDown; do
  have_in "$token" "$SELF_CHECK_TIMER" \
    "the self-check window re-checks $token"
done
have_in '!engine.isRunning' "$SELF_CHECK_TIMER" \
  "the self-check window re-checks the output engine"
have_in 'abortSelfCheck()' "$SELF_CHECK_TIMER" \
  "an interrupted self-check window is abandoned instead of fused"
ABORT_SELF_CHECK=$(slice_body 'mutating func abortSelfCheck()')
if [ -n "$ABORT_SELF_CHECK" ] \
   && grep -Fq -- 'mode == .selfChecking' <<< "$ABORT_SELF_CHECK" \
   && grep -Fq -- 'mode = .awake' <<< "$ABORT_SELF_CHECK"; then
  ok "abortSelfCheck leaves an interrupted window awake without fusing"
else
  bad "abortSelfCheck definition not found or does not return to awake"
fi

expect_count_code 'writeLog("[Bridge] monitor wake failed; sleep disabled for this helper")' 1 \
  "a failed wake disables sleep for this session"
expect_count_code 'writeLog("[Bridge] monitor wake timed out; sleep disabled for this helper")' 1 \
  "a timed-out wake disables sleep for this session"
expect_count_code 'writeLog("[Bridge] monitor idle self-check: readback ok")' 1 \
  "a successful idle self-check is reported once"
expect_count_code 'writeLog("[Bridge] monitor idle self-check: no tap callback")' 1 \
  "a self-check without a tap callback is reported once"

# --- Idle self-check on HAL events ---------------------------------------
HAL_INSTALL=$(slice_block 'func installHardwareEventListeners(')
have_in 'AudioObjectAddPropertyListenerBlock' "$HAL_INSTALL" \
  "the HAL listener block API is used"
for selector in kAudioHardwarePropertyDevices \
               kAudioHardwarePropertyDefaultInputDevice \
               kAudioHardwarePropertyDefaultOutputDevice; do
  have_in "$selector" "$HAL_INSTALL" "idle self-check listens for $selector"
done
# A registration that the HAL refuses is reported once, with the status, so a
# silently inert self-check cannot be mistaken for a healthy one.
expect_count_code 'writeLog("[Bridge] idle self-check listener failed: \(status)")' 1 \
  "a failed HAL listener registration is reported from one place"
HAL_EVENT=$(slice_block 'func handleIdleHardwareEvent(')
if [ -n "$HAL_EVENT" ]; then
  missing=""
  for token in 'shouldRunIdleSelfCheck(' 'beginSelfCheck(' 'startMonitor()' \
               'startIdleSelfCheckTimer(' restartPending shuttingDown; do
    grep -Fq -- "$token" <<< "$HAL_EVENT" || missing="$missing $token"
  done
  if [ -z "$missing" ]; then
    ok "idle hardware events run one bounded self-check"
  else
    bad "handleIdleHardwareEvent is missing:$missing"
  fi
  # A fix must gate the arm, not duplicate it: one arm and one delivery window
  # per hardware event (the behavioural half runs in the self-check harness).
  expect_one_in 'startMonitor()' "$HAL_EVENT" \
    "the self-check arms the monitor exactly once"
  expect_one_in 'startIdleSelfCheckTimer()' "$HAL_EVENT" \
    "the self-check opens exactly one delivery window"
  # A tap callback proves only that the capture side is alive: the output
  # engine's running state has to be consulted, and consulted before the
  # monitor is armed (otherwise a stopped engine reads as `readback ok` and a
  # reload-time start failure fuses idle sleep for the process).
  order_ok 'engine\.isRunning' 'startMonitor\(\)' "$HAL_EVENT" \
    "the idle self-check confirms the output engine before arming the monitor"
  have_in 'healthy: engineRunning' "$HAL_EVENT" \
    "the self-check gate receives the output engine's running state"
else
  bad "handleIdleHardwareEvent definition not found"
fi

COMPLETE=$(slice_body 'func completeIdleSelfCheck(tapDelivered: Bool)')
if [ -n "$COMPLETE" ]; then
  missing=""
  for token in tapDelivered; do
    grep -Fq -- "$token" <<< "$COMPLETE" || missing="$missing $token"
  done
  if [ -z "$missing" ]; then
    ok "completeIdleSelfCheck branches on the tap-delivery result"
  else
    bad "completeIdleSelfCheck is missing:$missing"
  fi
else
  bad "completeIdleSelfCheck definition not found"
fi
have_in '[Bridge] monitor idle self-check: readback ok' "$COMPLETE" \
  "the successful self-check line is emitted where the window ends"
have_in '[Bridge] monitor idle self-check: no tap callback' "$COMPLETE" \
  "the failed self-check line is emitted where the window ends"
have_in 'performMonitorSleep(' "$COMPLETE" \
  "a successful self-check returns to sleep"

# --- Monitor configuration change observer -------------------------------
CONFIG_CHANGE=$(slice_block 'func handleMonitorConfigurationChange(')
if [ -n "$CONFIG_CHANGE" ]; then
  missing=""
  for token in 'shouldAcceptMonitorConfigChange(' 'monitorRebindPending' \
               'lastMonitorArmedAt' 'monitorConfigRebindDelay'; do
    grep -Fq -- "$token" <<< "$CONFIG_CHANGE" || missing="$missing $token"
  done
  if [ -z "$missing" ]; then
    ok "configuration changes are merged into one delayed rebind"
  else
    bad "handleMonitorConfigurationChange is missing:$missing"
  fi
else
  bad "handleMonitorConfigurationChange definition not found"
fi
expect_count_code 'func shouldAcceptMonitorConfigChange(' 1 \
  "shouldAcceptMonitorConfigChange is defined exactly once"
expect_count_code 'func shouldRunIdleSelfCheck(' 1 \
  "shouldRunIdleSelfCheck is defined exactly once"

# --- Profile watch: directory events plus a <=15 s fallback poll ---------
expect_count_code 'O_EVTONLY' 1 "the profile directory is opened with O_EVTONLY"
expect_count_code 'makeFileSystemObjectSource(' 1 \
  "a directory event source drives profile reloads"
have_re 'eventMask: \[\.write, \.rename, \.delete' "$(code_lines)" \
  "the directory source watches write, rename and delete"
expect_count_code 'deletingLastPathComponent' 1 \
  "the watch is on the profile file's directory, not the file"
expect_number profileFallbackPollSeconds 15.0 \
  "the profile fallback poll is at most 15 s"
expect_number profileMissingDirectoryRetrySeconds 2.0 \
  "a missing profile directory is retried every 2 s"
expect_count_code 'Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true)' 0 \
  "the old 0.5 s profile timer is gone"
RETRY=$(func_containing 'profileMissingDirectoryRetrySeconds' || true)
retry_ok=0
if [ -n "$RETRY" ] && grep -Fq 'installSource(' <<< "$RETRY" \
   && grep -Fq 'reload(' <<< "$RETRY"; then
  retry_ok=1
fi
# A watcher type may keep the retry tick in a closure instead of a method; in
# that shape the whole type must still hold the constant and the reinstall.
WATCHER=$(slice_def 'ProfileFileWatcher {')
if [ -z "$WATCHER" ]; then
  WATCHER=$(slice_def 'ProfileFileWatcher:')
fi
if [ "$retry_ok" -eq 0 ] && [ -n "$WATCHER" ] \
   && grep -Fq 'profileMissingDirectoryRetrySeconds' <<< "$WATCHER" \
   && grep -Fq 'installSource(' <<< "$WATCHER" \
   && grep -Fq 'reload(' <<< "$WATCHER"; then
  retry_ok=1
fi
if [ "$retry_ok" -eq 1 ]; then
  ok "the fallback tick reinstalls the watch and reloads the profile"
else
  bad "the fallback tick does not reinstall the watch"
fi
expect_count_code ' (live)' 1 "the live profile marker is emitted from one place"

# --- Queue log gate: silence only zero-backlog idle ticks ----------------
expect_count_code 'func shouldLogQueueLine(' 1 \
  "shouldLogQueueLine is defined exactly once"
have_in 'shouldLogQueueLine(' "$ENFORCE" \
  "the queue log line is gated by shouldLogQueueLine"
expect_number idleQueueLogSilenceSeconds 10.0 \
  "zero-backlog idle lines are silenced only after 10 s"
have_in 'timeIntervalSince(lastQueueLogAt) >= 5.0' "$ENFORCE" \
  "the 5 s queue log cadence is unchanged"
have_in '[Bridge] queue=\(Int(queueMs))ms' "$ENFORCE" \
  "the queue log format is unchanged"

# --- Buffer pool and the indexable PCM buffer ---------------------------
expect_count_code 'ReusablePool<AVAudioPCMBuffer>' 1 \
  "the PCM buffer pool is bounded to the player buffer type"
expect_min_count 'audioBufferPool' 2 "the buffer pool is declared and used"
BUFFER_POOL=$(slice_block 'func bufferPoolCapacityFrames(')
if [ -n "$BUFFER_POOL" ]; then
  ok "bufferPoolCapacityFrames is defined"
else
  bad "bufferPoolCapacityFrames definition not found"
fi
have_in 'bufferPoolCapacityFrames(' "$SCHEDULE" \
  "schedule sizes pooled buffers with bufferPoolCapacityFrames"
have_in 'take(where:' "$SCHEDULE" "schedule takes a buffer from the pool"
have_in 'give(buf)' "$SCHEDULE" \
  "the dataPlayedBack callback returns the buffer to the pool"

# --- DSP facade: zero-copy .off path, carry tracked in every mode --------
expect_count_code 'final class BridgeDsp' 1 "BridgeDsp is the single DSP facade"
DSP=$(slice_def 'class BridgeDsp {')
if [ -n "$DSP" ]; then
  missing=""
  for token in 'func process(_ input: Data) -> Data' 'func reset()' \
               'func setProfile(_ profile: AudioProfile)' 'pendingProfile' \
               'return input'; do
    grep -Fq -- "$token" <<< "$DSP" || missing="$missing $token"
  done
  if [ -z "$missing" ]; then
    ok "BridgeDsp keeps the pending-profile and passthrough contract"
  else
    bad "BridgeDsp is missing:$missing"
  fi
else
  bad "BridgeDsp definition not found"
fi
expect_count_code 'BridgeDsp(profile: initialProfile' 1 \
  "the runtime processor is the facade built from the initial profile"

# --- Unchanged-by-design paths (kept as guards, not new behaviour) -------
expect_count_code 'Thread.sleep(forTimeInterval: 2.5)' 1 \
  "the post-drain wait is unchanged"
expect_count_code 'func installInputPollTimer(fd: Int32)' 1 \
  "the input poll timer still exists"
POLL_TIMER=$(slice_def 'func installInputPollTimer(fd: Int32) {')
have_in 'timer.schedule(deadline: .now() + 0.5, repeating: 0.5' "$POLL_TIMER" \
  "the input poll timer keeps its 0.5 s cadence"

step "8/10 wake timeout fuse and pre-roll release window (compiled harness)"
# The 2 s wake bound has to outlive the 300 ms pre-roll cap. The audio-queue
# poll that decides it used to be cancelled the moment the cap released the
# gate, so a wake that never completed stayed `.waking` forever while
# `checkReadback` skips every verdict outside `.awake`. The harness compiles
# the production state machine, the pre-roll gate, the release plan and the
# four wake functions verbatim with stubbed collaborators, then drives two
# wakes: one that never completes (must fuse at 2 s and stop its watchdog) and
# one that completes (must not fuse and must write no timeout line). It then
# drives the production release through the gate with realistic arrival
# patterns: every release must schedule at most the newest 200 ms and at most
# one dropped-summary line. No audio device is touched.
WAKE_DIR="$WORK/wake-timeout"
mkdir -p "$WAKE_DIR"
SLEEP_STRUCT=$(slice_def 'struct MonitorSleepState {')
PREROLL_STRUCT=$(slice_def 'struct PrerollGate {')
ARM_PREROLL=$(slice_def 'func armPrerollGate(now: TimeInterval) {')
PREROLL_POLL=$(slice_def 'func startPrerollPolling() {')
STOP_PREROLL=$(slice_def 'func stopPrerollPolling() {')
RELEASE_PREROLL=$(slice_def 'func releasePreroll(_ cause: PrerollGate.Release?, current: Data?) {')
SCHEDULE_PREROLL=$(slice_nested_block 'if options.monitorIdleSleep, !prerollDraining {' "$SCHEDULE")
WAKE_CONSTS=""
wake_missing=""
for c in monitorIdleSleepSeconds monitorPrerollCapSeconds monitorPrerollCapBytes \
         monitorPrerollPollSeconds monitorWakeTimeoutSeconds; do
  line=$(grep -E "^let $c([[:space:]]*:|[[:space:]]*=)" "$SRC" | head -1 || true)
  if [ -n "$line" ]; then
    WAKE_CONSTS="$WAKE_CONSTS$line"$'\n'
  else
    wake_missing="$wake_missing $c"
  fi
done
for slice_name in SLEEP_STRUCT PREROLL_STRUCT ARM_PREROLL PREROLL_POLL \
                  STOP_PREROLL RELEASE_PREROLL SCHEDULE_PREROLL; do
  [ -n "${!slice_name}" ] || wake_missing="$wake_missing $slice_name"
done
if [ -n "$WAKE_CONSTS" ] && [ -z "$wake_missing" ]; then
  {
    echo 'import Foundation'
    echo
    echo '// --- production declarations (verbatim) ---'
    printf '%s' "$WAKE_CONSTS"
    printf '%s\n\n' "$SLEEP_STRUCT"
    printf '%s\n\n' "$PREROLL_STRUCT"
    cat <<'SWIFT'
// --- stubbed collaborators: no engine, no device, no socket ---
let stateLock = NSLock()
let queue = DispatchQueue(label: "wake-timeout-test.audio")
var monitorSleeper = MonitorSleepState(enabled: true)
var prerollGate = PrerollGate()
var prerollChunks: [Data] = []
var prerollDraining = false
var prerollTimer: DispatchSourceTimer?

final class LogBox {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }
    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}
let logBox = LogBox()
func writeLog(_ line: String) { logBox.append(line) }

final class Delivery {
    private let lock = NSLock()
    private var value = false
    func set(_ next: Bool) {
        lock.lock()
        value = next
        lock.unlock()
    }
    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
let delivery = Delivery()
func monitorTapHasDelivered() -> Bool { delivery.get() }

/// Records what a release hands to the real scheduler.
final class ScheduledAudio {
    private let lock = NSLock()
    private var bytes = 0
    private var calls = 0
    func add(_ data: Data) {
        lock.lock()
        bytes += data.count
        calls += 1
        lock.unlock()
    }
    func snapshot() -> (bytes: Int, calls: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (bytes, calls)
    }
    func reset() {
        lock.lock()
        bytes = 0
        calls = 0
        lock.unlock()
    }
}
let scheduledAudio = ScheduledAudio()
func schedule(_ chunk: Data) { scheduledAudio.add(chunk) }

struct HarnessOptions {
    let monitorIdleSleep = true
}
let options = HarnessOptions()

/// Controls the one sleep -> wake handoff that arms the production pre-roll
/// gate inside schedule(); later chunks see the already requested wake.
final class WakeControl {
    private let lock = NSLock()
    private var requestsLeft = 0
    func setRequests(_ count: Int) {
        lock.lock()
        requestsLeft = count
        lock.unlock()
    }
    func request() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if requestsLeft > 0 {
            requestsLeft -= 1
            return true
        }
        return false
    }
}
let wakeControl = WakeControl()
func requestMonitorWake() -> Bool { wakeControl.request() }
SWIFT
    echo
    echo '// --- production wake functions (verbatim) ---'
    printf '%s\n\n' "$ARM_PREROLL"
    printf '%s\n\n' "$PREROLL_POLL"
    printf '%s\n\n' "$STOP_PREROLL"
    printf '%s\n' "$RELEASE_PREROLL"
    echo
    echo '// --- production schedule(_:) pre-roll gate block (verbatim) ---'
    echo 'func feedScheduleChunk(_ chunk: Data) {'
    echo '    let chunkUptime = ProcessInfo.processInfo.systemUptime'
    printf '%s\n' "$SCHEDULE_PREROLL"
    cat <<'SWIFT'
    // Only the `.pass` path falls through the gate block to the normal
    // pipeline; the scheduler below is the stub that records it.
    schedule(chunk)
}
SWIFT
    cat <<'SWIFT'
// --- driver: one wake that never completes, one that completes ---
var failures = 0
func check(_ name: String, _ condition: Bool, _ detail: String = "") {
    if condition {
        print("PASS  \(name)")
    } else {
        failures += 1
        print("FAIL  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    }
}

func sleeperSnapshot() -> (MonitorSleepState.Mode, Bool) {
    stateLock.lock()
    defer { stateLock.unlock() }
    return (monitorSleeper.mode, monitorSleeper.fused)
}

func armWake(at now: TimeInterval) -> Bool {
    stateLock.lock()
    let slept = monitorSleeper.shouldSleep(
        now: now,
        lastAudioAt: now - 30,
        monitorHealthy: true,
        outputEngineRunning: true,
        pendingFrames: 0,
        inputConnected: true
    )
    let request = monitorSleeper.requestWake(now: now)
    stateLock.unlock()
    guard slept, request == .startMonitor else { return false }
    armPrerollGate(now: now)
    return true
}

// 1. The wake never completes: the 300 ms pre-roll cap releases the gate, and
//    the 2 s bound must still fire from the audio queue.
let t0 = ProcessInfo.processInfo.systemUptime
check("setup: the first sleep -> wake transition is armed", armWake(at: t0))
Thread.sleep(forTimeInterval: 2.5)
let firstLines = logBox.snapshot()
let firstState = sleeperSnapshot()
check(
    "the 300 ms pre-roll cap still releases the buffered audio",
    firstLines.contains { $0.contains("monitor pre-roll timeout") }
)
check(
    "a wake that never completes is fused at the 2 s bound",
    firstState.1 && firstState.0 == .awake,
    "mode=\(firstState.0) fused=\(firstState.1)"
)
check(
    "the timed-out wake writes its own line",
    firstLines.contains { $0.contains("monitor wake timed out") }
)
check("the wake watchdog stops after the wake resolved", prerollTimer == nil)
stateLock.lock()
let fusedStillSleeps = monitorSleeper.shouldSleep(
    now: ProcessInfo.processInfo.systemUptime,
    lastAudioAt: t0,
    monitorHealthy: true,
    outputEngineRunning: true,
    pendingFrames: 0,
    inputConnected: true
)
stateLock.unlock()
check("a fused session never sleeps again", !fusedStillSleeps)

// 2. The wake completes right away: the watchdog must not fuse the session and
//    must write no timeout line, even long after the 2 s bound would have run.
stateLock.lock()
monitorSleeper = MonitorSleepState(enabled: true)
stateLock.unlock()
let mark = logBox.snapshot().count
let t1 = ProcessInfo.processInfo.systemUptime
check("setup: the second sleep -> wake transition is armed", armWake(at: t1))
stateLock.lock()
monitorSleeper.finishWake(succeeded: true)
stateLock.unlock()
delivery.set(true)
Thread.sleep(forTimeInterval: 2.4)
let secondLines = Array(logBox.snapshot().dropFirst(mark))
let secondState = sleeperSnapshot()
check(
    "a completed wake is not fused by the watchdog",
    !secondState.1 && secondState.0 == .awake,
    "mode=\(secondState.0) fused=\(secondState.1)"
)
check(
    "a completed wake writes no timeout line",
    !secondLines.contains { $0.contains("monitor wake timed out") }
)
check("the wake watchdog stops after a completed wake", prerollTimer == nil)

// --- 3. Release window: what a release schedules stays inside 200 ms ------
// The two caps decide *when* the pre-roll gate releases. What it hands to the
// closed-loop queue is the newest 200 ms only; the older buffered audio is
// dropped with one summary line, so a wake cannot inject a burst the queue
// controller would discard at its 320 ms drop threshold.
//
// Every arrival goes through the production schedule(_:) pre-roll block
// sliced verbatim above: the gate arm, the `.hold` buffering of the arriving
// chunk and the `.release` handoff of the triggering chunk as `current` are
// all under test here, not mirrored by the harness.
struct ReleaseRun {
    var bytes = 0
    var calls = 0
    var droppedLines: [String] = []
    var causeLines: [String] = []
}

var releaseLogMark = 0

func resetReleaseHarness() {
    stopPrerollPolling()
    stateLock.lock()
    monitorSleeper = MonitorSleepState(enabled: false)
    stateLock.unlock()
    prerollGate = PrerollGate()
    prerollChunks = []
    prerollDraining = false
    delivery.set(false)
    wakeControl.setRequests(1)
    scheduledAudio.reset()
    releaseLogMark = logBox.snapshot().count
}

func feedSyntheticChunk(_ bytes: Int) {
    feedScheduleChunk(Data(repeating: 0, count: bytes))
}

func collectReleaseRun() -> ReleaseRun {
    let lines = Array(logBox.snapshot().dropFirst(releaseLogMark))
    var run = ReleaseRun()
    let snapshot = scheduledAudio.snapshot()
    run.bytes = snapshot.bytes
    run.calls = snapshot.calls
    run.droppedLines = lines.filter { $0.contains("monitor pre-roll dropped") }
    run.causeLines = lines.filter {
        $0.contains("monitor pre-roll") && !$0.contains("dropped")
    }
    return run
}

func releaseCheck(_ name: String, _ run: ReleaseRun, expectedBytes: Int) {
    check(
        name + ": the released audio stays inside the 200 ms window",
        run.bytes <= PrerollGate.releaseWindowBytes,
        "bytes=\(run.bytes) window=\(PrerollGate.releaseWindowBytes)"
    )
    check(
        name + ": the released size is the newest window",
        run.bytes == expectedBytes,
        "bytes=\(run.bytes) expected=\(expectedBytes)"
    )
    check(
        name + ": at most one dropped summary line per release",
        run.droppedLines.count <= 1,
        "lines=\(run.droppedLines)"
    )
}

// 3a. 300 ms timeout released by the audio-queue poll with no live chunk.
resetReleaseHarness()
for _ in 0..<15 { feedSyntheticChunk(1920) }
Thread.sleep(forTimeInterval: 0.42)
let timeoutRun = collectReleaseRun()
releaseCheck("300 ms timeout release", timeoutRun, expectedBytes: 19_200)
check(
    "300 ms timeout release: the oldest 100 ms are reported as dropped",
    timeoutRun.droppedLines == ["[Bridge] monitor pre-roll dropped 100ms"],
    "lines=\(timeoutRun.droppedLines)"
)
check(
    "300 ms timeout release: the existing timeout line is unchanged",
    timeoutRun.causeLines.contains { $0.contains("monitor pre-roll timeout") },
    "lines=\(timeoutRun.causeLines)"
)

// 3b. 300 ms timeout tripped by an arriving chunk: that chunk is `current`
// and stays in addition to the newest buffered chunks.
resetReleaseHarness()
for _ in 0..<15 { feedSyntheticChunk(1920) }
stopPrerollPolling()
Thread.sleep(forTimeInterval: 0.31)
feedSyntheticChunk(1920)
let timeoutChunkRun = collectReleaseRun()
releaseCheck("timeout on an arriving chunk", timeoutChunkRun, expectedBytes: 19_200)
check(
    "timeout on an arriving chunk: the older 120 ms are reported as dropped",
    timeoutChunkRun.droppedLines == ["[Bridge] monitor pre-roll dropped 120ms"],
    "lines=\(timeoutChunkRun.droppedLines)"
)
check(
    "timeout on an arriving chunk: the timeout line is unchanged",
    timeoutChunkRun.causeLines.contains { $0.contains("monitor pre-roll timeout") },
    "lines=\(timeoutChunkRun.causeLines)"
)

// 3c. 240 ms burst that reaches the byte cap on its second read.
resetReleaseHarness()
feedSyntheticChunk(16_384)
feedSyntheticChunk(16_384)
let coalescedRun = collectReleaseRun()
releaseCheck("coalesced byte-cap release", coalescedRun, expectedBytes: 16_384)
check(
    "coalesced byte-cap release: the older read is reported as dropped",
    coalescedRun.droppedLines == ["[Bridge] monitor pre-roll dropped 170ms"],
    "lines=\(coalescedRun.droppedLines)"
)

// 3d. 16 384 + 6 656 bytes are both held, the next 16 384-byte read trips the
// cap and only that read is scheduled.
resetReleaseHarness()
feedSyntheticChunk(16_384)
feedSyntheticChunk(6_656)
feedSyntheticChunk(16_384)
let heldFullRun = collectReleaseRun()
releaseCheck("full-buffer byte-cap release", heldFullRun, expectedBytes: 16_384)
check(
    "full-buffer byte-cap release: 240 ms of buffered audio is reported as dropped",
    heldFullRun.droppedLines == ["[Bridge] monitor pre-roll dropped 240ms"],
    "lines=\(heldFullRun.droppedLines)"
)

// 3e. 300 ms worst case: 16 384 + 12 416 exactly fill the gate, the next
// read trips the cap.
resetReleaseHarness()
feedSyntheticChunk(16_384)
feedSyntheticChunk(12_416)
feedSyntheticChunk(16_384)
let worstRun = collectReleaseRun()
releaseCheck("full-buffer worst case release", worstRun, expectedBytes: 16_384)
check(
    "full-buffer worst case release: 300 ms of buffered audio is reported as dropped",
    worstRun.droppedLines == ["[Bridge] monitor pre-roll dropped 300ms"],
    "lines=\(worstRun.droppedLines)"
)

// 3f. Tap delivered before the third chunk: buffered chunks and the arriving
// chunk are all replayed as separate schedule calls.
resetReleaseHarness()
feedSyntheticChunk(960)
feedSyntheticChunk(960)
delivery.set(true)
feedSyntheticChunk(960)
let tapRun = collectReleaseRun()
releaseCheck("tap release under the window", tapRun, expectedBytes: 2_880)
check(
    "tap release under the window: nothing is dropped",
    tapRun.droppedLines.isEmpty,
    "lines=\(tapRun.droppedLines)"
)
check(
    "tap release under the window: every held chunk is replayed",
    tapRun.calls == 3,
    "calls=\(tapRun.calls)"
)

// 3g. Tap delivered while the poll owns the release (no live chunk).
resetReleaseHarness()
for _ in 0..<15 { feedSyntheticChunk(1920) }
delivery.set(true)
Thread.sleep(forTimeInterval: 0.2)
let lateTapRun = collectReleaseRun()
releaseCheck("late tap release", lateTapRun, expectedBytes: 19_200)
check(
    "late tap release: a tap that arrives after 300 ms is trimmed too",
    lateTapRun.droppedLines == ["[Bridge] monitor pre-roll dropped 100ms"],
    "lines=\(lateTapRun.droppedLines)"
)

// 3h. With the gate unarmed, the same arriving chunk falls through to the
// normal schedule path exactly once.
resetReleaseHarness()
wakeControl.setRequests(0)
feedSyntheticChunk(1920)
let passRun = collectReleaseRun()
check(
    "ungated chunk reaches the normal scheduler once",
    passRun.bytes == 1920 && passRun.calls == 1,
    "bytes=\(passRun.bytes) calls=\(passRun.calls)"
)
check(
    "ungated chunk writes no pre-roll line",
    passRun.droppedLines.isEmpty && passRun.causeLines.isEmpty,
    "dropped=\(passRun.droppedLines) cause=\(passRun.causeLines)"
)

if failures == 0 {
    print("WAKE AND PRE-ROLL HARNESS PASS")
    exit(0)
}
print("WAKE AND PRE-ROLL HARNESS FAIL (\(failures) failures)")
exit(1)
SWIFT
  } > "$WAKE_DIR/main.swift"
  if swiftc -swift-version 5 -o "$WAKE_DIR/harness" "$WAKE_DIR/main.swift" \
       2> "$WAKE_DIR/build.err"; then
    ok "wake/pre-roll harness compiled"
  else
    bad "wake/pre-roll harness compiled"
    cat "$WAKE_DIR/build.err" >&2
  fi
  if [ -x "$WAKE_DIR/harness" ] \
     && "$WAKE_DIR/harness" 2>&1 | tee "$WAKE_DIR/run.log" \
     && grep -q '^WAKE AND PRE-ROLL HARNESS PASS$' "$WAKE_DIR/run.log"; then
    ok "wake/pre-roll harness ran"
  else
    bad "wake/pre-roll harness ran"
  fi
else
  bad "wake-timeout harness slices missing:$wake_missing"
fi

step "9/10 idle self-check behaviour harness (compiled, stubbed engine)"
# Behaviour half of the idle self-check, which the source-order checks above
# cannot reach: the window may open only while the output engine renders, a
# silent tap from a live capture side proves nothing while the output engine is
# stopped, and a restart that begins inside the window must abandon the window
# instead of fusing the feature for the whole session. The production
# declarations are copied verbatim; only the output engine, the monitor arm and
# the log sink are stubbed. No audio device is instantiated and no socket is
# opened.
SELFCHECK_DIR="$WORK/selfcheck"
mkdir -p "$SELFCHECK_DIR"
SC_CONSTS=""
sc_missing=""
for c in monitorIdleSleepSeconds monitorSelfCheckSeconds \
         monitorSelfCheckPollSeconds monitorSelfCheckInterval \
         monitorWakeTimeoutSeconds; do
  line=$(grep -E "^let $c([[:space:]]*:|[[:space:]]*=)" "$SRC" | head -1 || true)
  if [ -n "$line" ]; then
    SC_CONSTS="$SC_CONSTS$line"$'\n'
  else
    sc_missing="$sc_missing $c"
  fi
done
SC_SLEEP=$(slice_def 'struct MonitorSleepState {')
SC_RUN_CHECK=$(slice_def 'func shouldRunIdleSelfCheck(')
SC_CANCEL=$(slice_def 'func cancelIdleSelfCheck() {')
SC_TIMER=$(slice_def 'func startIdleSelfCheckTimer() {')
SC_COMPLETE=$(slice_def 'func completeIdleSelfCheck(tapDelivered: Bool) {')
SC_EVENT=$(slice_def 'func handleIdleHardwareEvent() {')
for slice_name in SC_SLEEP SC_RUN_CHECK SC_CANCEL SC_TIMER SC_COMPLETE SC_EVENT; do
  [ -n "${!slice_name}" ] || sc_missing="$sc_missing $slice_name"
done
if [ -n "$SC_CONSTS" ] && [ -z "$sc_missing" ]; then
  {
    echo 'import Foundation'
    echo
    echo '// --- production declarations (verbatim) ---'
    printf '%s' "$SC_CONSTS"
    printf '%s\n\n' "$SC_SLEEP"
    printf '%s\n\n' "$SC_RUN_CHECK"
    printf '%s\n\n' "$SC_CANCEL"
    printf '%s\n\n' "$SC_TIMER"
    printf '%s\n\n' "$SC_COMPLETE"
    printf '%s\n' "$SC_EVENT"
    cat <<'SWIFT'
// --- stubbed collaborators: no engine, no device, no socket ---
let stateLock = NSLock()
let queue = DispatchQueue(label: "selfcheck.behaviour.audio")
var engineUnavailable = false
var restartPending = false
var shuttingDown = false
var monitorSleeper = MonitorSleepState(enabled: true)
var idleSelfCheckTimer: DispatchSourceTimer?
var idleSelfCheckPending = false
var lastIdleSelfCheckAt: TimeInterval = -1_000
var lastAudioAt: TimeInterval = 0

/// The only output-engine surface the self-check may consult when it confirms
/// that the engine is rendering.
final class OutputEngineStub {
    var isRunning = false
}
let engine = OutputEngineStub()

var logLines: [String] = []
func writeLog(_ line: String) { logLines.append(line) }

var engineCheckRuns = 0
var startMonitorCalls = 0
var startMonitorResult = false
var monitorDelivers = false
var performMonitorSleepCalls = 0

/// Mirrors the first branch of the real checkRendering(): a stopped output
/// engine requests a restart, which marks a restart pending.
func checkRendering() {
    engineCheckRuns += 1
    if !engine.isRunning {
        restartPending = true
    }
}

@discardableResult
func startMonitor() -> Bool {
    startMonitorCalls += 1
    return startMonitorResult
}

func monitorTapHasDelivered() -> Bool { monitorDelivers }
func performMonitorSleep() { performMonitorSleepCalls += 1 }
SWIFT
    cat <<'SWIFT'

// --- driver: engine gate, restart window, silent tap ---
var failures = 0
func check(_ name: String, _ condition: Bool, _ detail: String = "") {
    if condition {
        print("PASS  \(name)")
    } else {
        failures += 1
        print("FAIL  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    }
}

func selfCheckVerdicts() -> [String] {
    logLines.filter { $0.contains("monitor idle self-check") }
}

func readbackOk() -> Bool {
    logLines.contains { $0.contains("monitor idle self-check: readback ok") }
}

/// Puts the state machine to sleep, then configures the stubs for one case.
func resetSelfCheck(
    delivers: Bool,
    monitorStarts: Bool,
    engineRunning: Bool
) {
    stateLock.lock()
    monitorSleeper = MonitorSleepState(enabled: true)
    let now = ProcessInfo.processInfo.systemUptime
    let slept = monitorSleeper.shouldSleep(
        now: now,
        lastAudioAt: now - 100,
        monitorHealthy: true,
        outputEngineRunning: true,
        pendingFrames: 0,
        inputConnected: true
    )
    precondition(slept, "harness could not reach the sleeping state")
    lastAudioAt = now - 100
    idleSelfCheckTimer?.cancel()
    idleSelfCheckTimer = nil
    idleSelfCheckPending = false
    lastIdleSelfCheckAt = -1_000
    engineUnavailable = false
    restartPending = false
    shuttingDown = false
    monitorDelivers = delivers
    startMonitorResult = monitorStarts
    startMonitorCalls = 0
    performMonitorSleepCalls = 0
    engineCheckRuns = 0
    engine.isRunning = engineRunning
    logLines.removeAll()
    stateLock.unlock()
}

// 1. The output engine is not rendering and the arm would fail: the window
//    must never open (no arm, no verdict, no fuse, not stuck self-checking).
resetSelfCheck(delivers: false, monitorStarts: false, engineRunning: false)
handleIdleHardwareEvent()
RunLoop.main.run(until: Date().addingTimeInterval(0.35))
check(
    "engine not rendering: the monitor is not armed",
    startMonitorCalls == 0,
    "calls=\(startMonitorCalls)"
)
check("engine not rendering: the session is not fused", !monitorSleeper.fused)
check(
    "engine not rendering: the window is not left open",
    monitorSleeper.mode != .selfChecking,
    "mode=\(monitorSleeper.mode)"
)
check(
    "engine not rendering: no self-check verdict is written",
    selfCheckVerdicts().isEmpty,
    "lines=\(selfCheckVerdicts())"
)

// 2. The output engine is stopped while the capture side would deliver: a tap
//    callback proves only that the capture side is alive, so no `readback ok`.
resetSelfCheck(delivers: true, monitorStarts: true, engineRunning: false)
handleIdleHardwareEvent()
Thread.sleep(forTimeInterval: 0.02)
monitorDelivers = true
RunLoop.main.run(until: Date().addingTimeInterval(0.4))
check(
    "stopped output engine: the monitor is not armed",
    startMonitorCalls == 0,
    "calls=\(startMonitorCalls)"
)
check(
    "stopped output engine: a silent tap is not readback ok",
    !readbackOk(),
    "lines=\(selfCheckVerdicts())"
)

// 3. The output engine renders and the fresh tap delivers: the window must
//    arm the monitor, report readback and return to sleep.
resetSelfCheck(delivers: true, monitorStarts: true, engineRunning: true)
handleIdleHardwareEvent()
RunLoop.main.run(until: Date().addingTimeInterval(0.35))
check(
    "engine rendering: the monitor is armed",
    startMonitorCalls > 0,
    "calls=\(startMonitorCalls)"
)
check(
    "engine rendering: readback is reported",
    readbackOk(),
    "lines=\(selfCheckVerdicts())"
)
check(
    "engine rendering: the monitor returns to sleep",
    performMonitorSleepCalls > 0,
    "calls=\(performMonitorSleepCalls)"
)
check("engine rendering: the session is not fused", !monitorSleeper.fused)

// 4. A restart begins 100 ms into the window: the window proves nothing, so it
//    must be abandoned without fusing, and a later idle round may sleep again.
resetSelfCheck(delivers: false, monitorStarts: true, engineRunning: true)
handleIdleHardwareEvent()
DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
    stateLock.lock()
    restartPending = true
    stateLock.unlock()
}
RunLoop.main.run(until: Date().addingTimeInterval(1.25))
check(
    "restart in flight: the window abandons instead of fusing",
    !monitorSleeper.fused,
    "fused=\(monitorSleeper.fused) mode=\(monitorSleeper.mode)"
)
stateLock.lock()
restartPending = false
let canSleepAgain = monitorSleeper.mode == .sleeping || monitorSleeper.shouldSleep(
    now: ProcessInfo.processInfo.systemUptime,
    lastAudioAt: lastAudioAt,
    monitorHealthy: true,
    outputEngineRunning: true,
    pendingFrames: 0,
    inputConnected: true
)
stateLock.unlock()
check(
    "restart in flight: the session can sleep again afterwards",
    canSleepAgain,
    "mode=\(monitorSleeper.mode) fused=\(monitorSleeper.fused)"
)

// 5. The output engine stops after the entry check while the capture tap keeps
//    delivering silence: the window must open first (entry check sees the
//    engine rendering), then the timer poll must abandon it without fusing,
//    and no `readback ok` may be reported for that window.
resetSelfCheck(delivers: false, monitorStarts: true, engineRunning: true)
handleIdleHardwareEvent()
queue.sync { }
check(
    "setup: entry check opens the self-check window while the engine renders",
    startMonitorCalls == 1 && engineCheckRuns == 1
        && monitorSleeper.mode == .selfChecking && !restartPending,
    "calls=\(startMonitorCalls) checks=\(engineCheckRuns) "
        + "mode=\(monitorSleeper.mode) restartPending=\(restartPending)"
)
engine.isRunning = false
Thread.sleep(forTimeInterval: 0.02)
monitorDelivers = true
RunLoop.main.run(until: Date().addingTimeInterval(0.35))
check(
    "stopped engine with a live tap: no readback ok",
    !readbackOk(),
    "lines=\(selfCheckVerdicts())"
)
check(
    "stopped engine with a live tap: no self-check verdict is written",
    selfCheckVerdicts().isEmpty,
    "lines=\(selfCheckVerdicts())"
)
check(
    "stopped engine with a live tap: no sleep is performed",
    performMonitorSleepCalls == 0,
    "calls=\(performMonitorSleepCalls)"
)
check(
    "stopped engine with a live tap: the window abandons without fusing",
    !monitorSleeper.fused && monitorSleeper.mode == .awake,
    "mode=\(monitorSleeper.mode) fused=\(monitorSleeper.fused)"
)

if failures == 0 {
    print("IDLE SELF-CHECK HARNESS PASS")
    exit(0)
}
print("IDLE SELF-CHECK HARNESS FAIL (\(failures) failures)")
exit(1)
SWIFT
  } > "$SELFCHECK_DIR/main.swift"
  if swiftc -swift-version 5 -o "$SELFCHECK_DIR/harness" \
       "$SELFCHECK_DIR/main.swift" 2> "$SELFCHECK_DIR/build.err"; then
    ok "self-check harness compiled"
  else
    bad "self-check harness compiled"
    cat "$SELFCHECK_DIR/build.err" >&2
  fi
  if [ -x "$SELFCHECK_DIR/harness" ] \
     && "$SELFCHECK_DIR/harness" 2>&1 | tee "$SELFCHECK_DIR/run.log" \
     && grep -q '^IDLE SELF-CHECK HARNESS PASS$' "$SELFCHECK_DIR/run.log"; then
    ok "self-check harness ran"
  else
    bad "self-check harness ran"
  fi
else
  bad "self-check harness slices missing:$sc_missing"
fi

step "10/10 adversarial decision harness (state machine, gate, policies, pool, facade)"
# The adversarial suite attacks the same declarations from another angle:
# stale callbacks, boundary instants, notification storms, carried odd bytes
# and the profile reload reader. It builds only inside its own mktemp and only
# ever runs the helper with --self-test, so it is safe to chain here.
if [ -x "$ROOT/bridge/tests/run-adversarial-tests.sh" ] \
   && bash "$ROOT/bridge/tests/run-adversarial-tests.sh" \
        > "$WORK/adversarial.log" 2>&1; then
  ok "adversarial decision harness"
else
  bad "adversarial decision harness"
  tail -40 "$WORK/adversarial.log" >&2 || true
fi

step "result"
report_duplicate_anchors
if [ "$FAIL" -eq 0 ]; then
  echo "RESET-ORDER TESTS: ALL PASS"
  echo "(听感与 30 分钟 soak 不在覆盖范围内，需部署机)"
else
  echo "RESET-ORDER TESTS: FAILURES PRESENT" >&2
  exit 1
fi
