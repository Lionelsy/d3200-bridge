#!/bin/bash
# arm64-only bridge compile tests for packaging/build-installer.sh.
#
# build_bridge() is lifted verbatim and run with PATH-stubbed swiftc and a lipo
# stub that records (and fails) any invocation. The product targets arm64 on
# macOS 14.0 only, so the contract is:
#   - exactly one swiftc invocation with -O -swift-version 5
#     -target arm64-apple-macos14.0, the five bridge sources and the
#     AVFoundation/CoreAudio frameworks, writing "$WORK/pcm2blackhole";
#   - no x86_64 slice, no macOS 12 target and no lipo step;
#   - a non-zero swiftc status is returned, the compiler log is printed, the
#     partial output is not left in place and lipo is never called.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BUILD_INSTALLER="$ROOT/packaging/build-installer.sh"
[ -f "$BUILD_INSTALLER" ] || { echo "missing build-installer.sh: $BUILD_INSTALLER" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/bridge-parallel-build-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

FN="$(awk '
  /^build_bridge\(\) \{/ { flag=1 }
  flag { print }
  flag && /^\}$/ { exit }
' "$BUILD_INSTALLER")"
[ -n "$FN" ] || { echo "cannot extract build_bridge" >&2; exit 2; }

# ---- stubs -------------------------------------------------------------------
STUBBIN="$WORK/stubbin"
TESTDIR="$WORK/testdir"
mkdir -p "$STUBBIN" "$TESTDIR"
export BRIDGE_TEST_DIR="$TESTDIR"

cat > "$STUBBIN/swiftc" <<'EOF'
#!/bin/bash
out=""
target=""
args="$*"
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -target) target="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf 'start pid=%s target=%s args=%s\n' "$$" "$target" "$args" >> "$BRIDGE_TEST_DIR/swiftc.log"
if [ -f "$BRIDGE_TEST_DIR/fail" ]; then
  rc="$(cat "$BRIDGE_TEST_DIR/fail")"
  printf '%s simulated failure\n' "$target" >&2
  exit "$rc"
fi
if [ -n "$out" ]; then
  printf 'slice %s\n' "$target" > "$out"
fi
printf 'compile %s pid=%s\n' "$target" "$$"
exit 0
EOF
cat > "$STUBBIN/lipo" <<'EOF'
#!/bin/bash
printf 'lipo %s\n' "$*" >> "$BRIDGE_TEST_DIR/lipo.log"
echo "lipo must not be invoked for the arm64-only bridge" >&2
exit 99
EOF
chmod +x "$STUBBIN/swiftc" "$STUBBIN/lipo"

reset_case_env() {
  rm -rf "$TESTDIR"
  mkdir -p "$TESTDIR"
}

run_build() { # <case-name>; sets RC, combined output in $WORK/<case>.out
  local name="$1"
  local cw="$WORK/case-$name"
  rm -rf "$cw"
  mkdir -p "$cw/work"
  set +e
  (
    set -uo pipefail
    eval "$FN"
    WORK="$cw/work"
    BRIDGE_SRC="$cw/main.swift"
    POLICY_SRC="$cw/BridgePolicy.swift"
    SELFTEST_SRC="$cw/BridgeSelfTest.swift"
    DSP_SRC="$cw/AudioProcessor.swift"
    RESAMPLER_SRC="$cw/DriftResampler.swift"
    printf '// src\n' > "$BRIDGE_SRC"
    printf '// policy\n' > "$POLICY_SRC"
    printf '// selftest\n' > "$SELFTEST_SRC"
    printf '// dsp\n' > "$DSP_SRC"
    printf '// resampler\n' > "$RESAMPLER_SRC"
    PATH="$STUBBIN:$PATH"
    export PATH BRIDGE_TEST_DIR
    build_bridge
  ) > "$WORK/$name.out" 2>&1
  RC=$?
  set -e
}

# ---- 1. success: one arm64 macOS 14 swiftc call, no lipo ---------------------
reset_case_env
run_build success
CASES=$((CASES + 1))
CW="$WORK/case-success"
if [ "$RC" -eq 0 ] \
   && [ -f "$CW/work/pcm2blackhole" ] \
   && grep -qxF 'slice arm64-apple-macos14.0' "$CW/work/pcm2blackhole" \
   && [ ! -e "$CW/work/bridge-arm64" ] \
   && [ ! -e "$CW/work/bridge-x86_64" ] \
   && [ "$(grep -c '^start ' "$TESTDIR/swiftc.log")" -eq 1 ] \
   && [ "$(awk '/^start /{print $2}' "$TESTDIR/swiftc.log" | sort -u | wc -l | tr -d ' ')" -eq 1 ] \
   && grep -qF 'target=arm64-apple-macos14.0' "$TESTDIR/swiftc.log" \
   && [ ! -e "$TESTDIR/lipo.log" ] \
   && [ ! -s "$WORK/success.out" ]; then
  ok "single arm64-apple-macos14.0 swiftc call produces pcm2blackhole without lipo"
else
  bad "arm64 build success case failed (rc=$RC)"
  printf '      --- swiftc.log ---\n'
  sed 's/^/      /' "$TESTDIR/swiftc.log" 2>/dev/null || true
  sed 's/^/      /' "$WORK/success.out" 2>/dev/null || true
fi

CASES=$((CASES + 1))
if grep -qF 'args=-O -swift-version 5' "$TESTDIR/swiftc.log" \
   && [ "$(grep -cF -- '-framework AVFoundation -framework CoreAudio' "$TESTDIR/swiftc.log")" -eq 1 ]; then
  ok "swiftc invocation keeps the production flags and frameworks"
else
  bad "swiftc flags/frameworks changed"
  sed 's/^/      /' "$TESTDIR/swiftc.log" 2>/dev/null || true
fi

CASES=$((CASES + 1))
missing_src=""
for src in main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift; do
  if [ "$(grep -cF -- "$src" "$TESTDIR/swiftc.log")" -ne 1 ]; then
    missing_src="$missing_src $src"
  fi
done
if [ -z "$missing_src" ]; then
  ok "swiftc invocation compiles all five bridge sources once"
else
  bad "swiftc source list is missing or repeats:$missing_src"
  sed 's/^/      /' "$TESTDIR/swiftc.log" 2>/dev/null || true
fi

CASES=$((CASES + 1))
if ! grep -qE 'x86_64|macos12' "$TESTDIR/swiftc.log" \
   && ! printf '%s\n' "$FN" | grep -qE 'x86_64|lipo|macos12'; then
  ok "build_bridge has no x86_64 slice, lipo step or macOS 12 target"
else
  bad "build_bridge still references x86_64, lipo or macOS 12"
fi

# ---- 2. failure: non-zero status, log tail printed, no output, no lipo -------
reset_case_env
printf '3\n' > "$TESTDIR/fail"
run_build fail
CASES=$((CASES + 1))
if [ "$RC" -ne 0 ] \
   && grep -qF 'swiftc failed (arm64 rc=3)' "$WORK/fail.out" \
   && grep -qF "swiftc-arm64.log" "$WORK/fail.out" \
   && grep -qF 'arm64-apple-macos14.0 simulated failure' "$WORK/fail.out" \
   && [ ! -e "$WORK/case-fail/work/pcm2blackhole" ] \
   && [ ! -e "$TESTDIR/lipo.log" ] \
   && [ "$(grep -c '^start ' "$TESTDIR/swiftc.log")" -eq 1 ]; then
  ok "swiftc failure propagates status, prints the compiler log and skips lipo"
else
  bad "failure handling failed (rc=$RC)"
  sed 's/^/      /' "$WORK/fail.out" 2>/dev/null || true
fi

# ---- 3. static wiring in build-installer.sh ----------------------------------
CASES=$((CASES + 1))
if grep -qF 'build_bridge()' "$BUILD_INSTALLER" \
   && grep -qF 'if ! build_bridge; then' "$BUILD_INSTALLER" \
   && grep -qF 'swiftc -O -swift-version 5 -target arm64-apple-macos14.0' "$BUILD_INSTALLER" \
   && grep -qF 'echo "==> 2/5 Building arm64 bridge"' "$BUILD_INSTALLER"; then
  ok "build-installer.sh wires the arm64 macOS 14 build_bridge step"
else
  bad "build-installer.sh does not call the arm64 macOS 14 build_bridge step"
fi

CASES=$((CASES + 1))
if grep -qF 'build_universal_bridge' "$BUILD_INSTALLER" \
   || grep -qE 'x86_64-apple-macos|lipo -create' "$BUILD_INSTALLER"; then
  bad "build-installer.sh still builds a universal bridge or lipos slices"
else
  ok "build-installer.sh has no universal bridge compile or lipo -create"
fi

if [ "$FAIL" -eq 0 ]; then
  echo "BRIDGE PARALLEL BUILD TESTS: ALL PASS ($CASES checks, lifted build_bridge, stub swiftc/lipo)"
else
  echo "BRIDGE PARALLEL BUILD TESTS: FAILURES PRESENT" >&2
  exit 1
fi
