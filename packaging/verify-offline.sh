#!/usr/bin/env bash
# Offline acceptance gate for the no-hardware period.
#
# Runs the checks that can decide code correctness without the D3200, a real
# audio device, or any GUI: generated localization freshness, Dart
# analyze/tests, a debug macOS build, native RunnerTests, a standalone bridge
# compile + marker check, and an assertion that the debug app embeds that same
# helper surface (the Flutter build step does not re-embed
# Contents/Resources/pcm2blackhole).
#
# It never installs anything, never uses sudo, never touches
# /Library/Audio/Plug-Ins/HAL, and never starts the helper or ffmpeg.
#
# Usage:
#   ./packaging/verify-offline.sh
#
# Exit 0 only when every stage passed.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/soundcore-manager"
BRIDGE="$ROOT/bridge"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/soundcore-offline-verify.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

stage() {
  printf '\n==> %s\n' "$1"
}

need() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "missing required command: $1" >&2
    exit 1
  }
}

need flutter
need xcodebuild
need swiftc
need strings
need file
need lipo
need codesign

stage "license and notice files"
bash "$ROOT/packaging/verify-license.sh"

stage "pcm2text engine offline tests"
bash "$ROOT/engine/tests/run.sh"

stage "flutter gen-l10n freshness"
# The ARB files are the single source of truth; lib/l10n/generated is checked
# in and must match what gen-l10n produces. flutter test does not regenerate
# it, so stale generated code would otherwise pass analyze and the test suite.
# Compare sorted SHA-256 lists before and after generation so this also works
# before the generated files are tracked (git diff stays 0 for untracked paths).
GEN_DIR="soundcore-manager/lib/l10n/generated"
hash_generated() {
  (cd "$ROOT" && find "$GEN_DIR" -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256)
}
gen_before="$(hash_generated)"
(cd "$APP" && flutter gen-l10n)
gen_after="$(hash_generated)"
if [ "$gen_before" != "$gen_after" ]; then
  echo "generated localization files are out of sync with lib/l10n/*.arb" >&2
  echo "run 'cd soundcore-manager && flutter gen-l10n' and commit the result" >&2
  diff -u <(printf '%s\n' "$gen_before") <(printf '%s\n' "$gen_after") >&2 || true
  exit 1
fi

stage "flutter analyze"
(cd "$APP" && flutter analyze)

stage "full flutter test"
# D13 gate: a fresh TMPDIR makes any shared systemTemp/AnkerRecorder write
# visible. Default concurrency on purpose: lowering it would hide the very
# cross-file races this gate exists to catch. Every test file must isolate
# itself (test/flutter_test_config.dart + explicit test roots).
D13_TMP="$WORK/d13-tmp"
mkdir -p "$D13_TMP"
d13_test_status=0
(cd "$APP" && TMPDIR="$D13_TMP" flutter test) || d13_test_status=$?
if [[ -e "$D13_TMP/AnkerRecorder" ]]; then
  echo "D13 gate failed: flutter test wrote to the shared temp root" >&2
  find "$D13_TMP/AnkerRecorder" -maxdepth 3 >&2 || true
  exit 1
fi
if [[ "$d13_test_status" -ne 0 ]]; then
  exit "$d13_test_status"
fi

stage "P3 profile-write HOME isolation"
# BridgeService resolves its profile file from `$HOME`, which TMPDIR cannot
# redirect. Run the two P3 files under a throwaway HOME and assert the real
# layout was never created there. The override is installed by
# test/flutter_test_config.dart; this is the end-to-end proof, not the seam's
# unit test. PUB_CACHE must be resolved before HOME is replaced.
D13_HOME="$WORK/d13-home"
mkdir -p "$D13_HOME"
REAL_PUB_CACHE="${PUB_CACHE:-$HOME/.pub-cache}"
(
  cd "$APP"
  HOME="$D13_HOME" PUB_CACHE="$REAL_PUB_CACHE" \
    flutter test \
      test/platform/bridge_service_profile_path_test.dart \
      test/platform/startup_timeline_wiring_test.dart
)
if [[ -e "$D13_HOME/Library/Application Support/AnkerRecorder/audio_profile.json" ]]; then
  echo "P3 gate failed: profile write reached the throwaway HOME" >&2
  find "$D13_HOME" -maxdepth 6 >&2 || true
  exit 1
fi

stage "flutter build macos --debug"
# Deliberately before native RunnerTests: macos/Pods is gitignored, and
# Flutter's macOS build is what runs `pod install`. A fresh checkout (or a
# cleaned Pods directory) has no Pods/Manifest.lock, and xcodebuild test then
# aborts in the "[CP] Check Pods Manifest.lock" phase with "The sandbox is not
# in sync with the Podfile.lock" before a single test runs.
(cd "$APP" && flutter build macos --debug)

stage "native RunnerTests"
RESULT_BUNDLE="$WORK/RunnerTests.xcresult"
# The app-hosted test bundle launches the real D3200 Bridge.app. Point its HOME
# (and CoreFoundation's fixed home) at a throwaway directory so no test can
# read or write the developer's real container journal/settings; the native
# MainFlutterWindow XCTest guard additionally injects a no-op Wi-Fi backend.
RUNNER_HOME="$WORK/runner-home"
mkdir -p "$RUNNER_HOME"
(cd "$APP" && env HOME="$RUNNER_HOME" CFFIXED_USER_HOME="$RUNNER_HOME" \
  xcodebuild test -quiet \
  -workspace macos/Runner.xcworkspace \
  -scheme Runner \
  -configuration Debug \
  -destination 'platform=macOS' \
  -only-testing:RunnerTests \
  -resultBundlePath "$RESULT_BUNDLE")
RESULT_SUMMARY="$WORK/runnertests-summary.json"
xcrun xcresulttool get test-results summary \
  --path "$RESULT_BUNDLE" --compact > "$RESULT_SUMMARY"
total_tests="$(plutil -extract totalTestCount raw -o - "$RESULT_SUMMARY")"
passed_tests="$(plutil -extract passedTests raw -o - "$RESULT_SUMMARY")"
failed_tests="$(plutil -extract failedTests raw -o - "$RESULT_SUMMARY")"
skipped_tests="$(plutil -extract skippedTests raw -o - "$RESULT_SUMMARY")"
echo "Executed $total_tests tests (passed=$passed_tests failed=$failed_tests skipped=$skipped_tests)"
if [ "$total_tests" -lt 400 ] || [ "$passed_tests" -lt 400 ] ||
   [ "$failed_tests" -ne 0 ] || [ "$skipped_tests" -ne 0 ]; then
  echo "RunnerTests count check failed: expected >= 400 executed and passing tests, 0 failed/skipped" >&2
  exit 1
fi

stage "standalone bridge compile"
(
  cd "$BRIDGE"
  swiftc -swift-version 5 -o "$WORK/pcm2blackhole" \
    main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift \
    -framework AVFoundation -framework CoreAudio
  # The checker below asserts `codesign --verify --strict` on this helper. The
  # linker ad-hoc signs arm64 output, but an x86_64 build made on an Intel Mac
  # is not signed by default, so sign it explicitly instead of depending on
  # the host architecture.
  codesign --force -s - "$WORK/pcm2blackhole"
)

stage "bridge markers"
helper_strings="$(strings -a "$WORK/pcm2blackhole")"
if ! printf '%s' "$helper_strings" | grep -F -- '--parent-pid' >/dev/null; then
  echo "bridge binary is missing the --parent-pid marker" >&2
  exit 1
fi
if ! printf '%s' "$helper_strings" | grep -F -- 'engine restart succeeded' >/dev/null; then
  echo "bridge binary is missing the 'engine restart succeeded' recovery log" >&2
  exit 1
fi
if ! printf '%s' "$helper_strings" | grep -F -- '--monitor-idle-sleep' >/dev/null; then
  echo "bridge binary is missing the --monitor-idle-sleep flag" >&2
  exit 1
fi

stage "embedded debug helper"
DEBUG_APP="$APP/build/macos/Build/Products/Debug/D3200 Bridge.app"
bash "$ROOT/packaging/check-embedded-helper.sh" "$DEBUG_APP" "$WORK/pcm2blackhole"

stage "temporary benchmark leftovers"
if (cd "$ROOT" && git status --short) | grep -E 'perf_probe|r16bench' >/dev/null; then
  echo "temporary benchmark files are still present:" >&2
  (cd "$ROOT" && git status --short) | grep -E 'perf_probe|r16bench' >&2
  exit 1
fi

printf '\nRESULT: OFFLINE VERIFY PASSED\n'
