#!/bin/bash
# Offline test entry for the R13 A 项 long-pause reset ordering
# (bridge/main.swift schedule(_:)).
#
# Runs four checks, all read-only for the repo and the system:
#   1. reset_state_harness  — pure-function Swift harness proving the resets'
#      semantics (after reset, the resample→DSP chain output is bit-exact
#      equal to a brand-new chain; without reset, stale lookahead leaks).
#   2. full bridge compile + --self-test — main.swift regression.
#   3. dsp_probe selftest (D1–D5) — existing DSP probe regression, built with
#      -D DSP_PROBE_WITH_RESAMPLER so the DriftResampler checks run too.
# The source-ORDER half of the proof (长停顿判断与 reset 位于 process 之前)
# lives in soundcore-manager/test/bridge_schedule_order_test.dart and runs
# with `flutter test`.
#
# Constraints honoured: builds happen only inside a mktemp directory; nothing
# is installed, dist/ is not touched, /Library/Audio/Plug-Ins/HAL is not
# touched, no sudo. Audible behaviour and the 30 min soak still need a
# deployed machine and are NOT claimed here.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/reset-order-tests.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0

step() { printf '\n==> %s\n' "$*"; }
ok()   { printf 'OK    %s\n' "$*"; }
bad()  { printf 'BAD   %s\n' "$*"; FAIL=1; }

command -v swiftc >/dev/null 2>&1 || { echo "swiftc not found" >&2; exit 2; }

step "1/3 reset-state pure-function harness (AudioProcessor + DriftResampler)"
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

step "2/3 full bridge compile + --self-test (main.swift regression)"
if swiftc -swift-version 5 -o "$WORK/pcm2blackhole-test" \
     "$ROOT/bridge/main.swift" \
     "$ROOT/bridge/AudioProcessor.swift" \
     "$ROOT/bridge/DriftResampler.swift" \
     -framework AVFoundation -framework CoreAudio 2> "$WORK/bridge-build.err"; then
  ok "bridge compiled"
else
  bad "bridge compiled"
  cat "$WORK/bridge-build.err" >&2
fi
# --self-test never touches CoreAudio (main.swift:340); safe on a machine
# without the virtual device.
if "$WORK/pcm2blackhole-test" --self-test 2>&1 | tee "$WORK/selftest.log" \
   && grep -q '^SELF-TEST PASS$' "$WORK/selftest.log"; then
  ok "bridge --self-test"
else
  bad "bridge --self-test"
fi

step "3/3 dsp_probe selftest (D1–D5, with resampler)"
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

step "result"
if [ "$FAIL" -eq 0 ]; then
  echo "RESET-ORDER TESTS: ALL PASS"
  echo "(听感与 30 分钟 soak 不在覆盖范围内，需部署机)"
else
  echo "RESET-ORDER TESTS: FAILURES PRESENT" >&2
  exit 1
fi
