#!/bin/bash
# Parallel universal-bridge compile tests for packaging/build-installer.sh.
#
# build_universal_bridge() is lifted verbatim and run with PATH-stubbed
# swiftc/lipo:
#   - both architecture slices are actually launched concurrently (each stub
#     only finishes after observing the other slice has started);
#   - the two invocations use distinct PIDs and the expected -target / flags;
#   - lipo is called once with both slice paths after both succeed;
#   - when one or both swiftc calls fail, both wait calls still run, both logs
#     are printed, the failure status is returned and lipo is not invoked.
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
  /^build_universal_bridge\(\) \{/ { flag=1 }
  flag { print }
  flag && /^\}$/ { exit }
' "$BUILD_INSTALLER")"
[ -n "$FN" ] || { echo "cannot extract build_universal_bridge" >&2; exit 2; }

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
arch="${target%%-*}"
other="arm64"
[ "$arch" = "arm64" ] && other="x86_64"
printf 'start pid=%s target=%s args=%s\n' "$$" "$target" "$args" >> "$BRIDGE_TEST_DIR/swiftc.log"
: > "$BRIDGE_TEST_DIR/started-$arch"
i=0
while [ ! -f "$BRIDGE_TEST_DIR/started-$other" ] && [ "$i" -lt 100 ]; do
  /bin/sleep 0.02
  i=$((i + 1))
done
if [ -f "$BRIDGE_TEST_DIR/started-$other" ]; then
  printf 'overlap pid=%s target=%s\n' "$$" "$target" >> "$BRIDGE_TEST_DIR/swiftc.log"
fi
printf 'compile %s pid=%s\n' "$target" "$$"
if [ -f "$BRIDGE_TEST_DIR/fail-$arch" ]; then
  printf '%s simulated failure\n' "$arch" >&2
  exit "$(cat "$BRIDGE_TEST_DIR/fail-$arch")"
fi
if [ -n "$out" ]; then
  printf 'slice %s\n' "$target" > "$out"
fi
exit 0
EOF
cat > "$STUBBIN/lipo" <<'EOF'
#!/bin/bash
printf 'lipo %s\n' "$*" >> "$BRIDGE_TEST_DIR/lipo.log"
out=""
prev=""
for a in "$@"; do
  if [ "$prev" = "-output" ]; then out="$a"; fi
  prev="$a"
done
if [ -f "$BRIDGE_TEST_DIR/lipo-fail" ]; then
  echo "simulated lipo failure" >&2
  exit 1
fi
[ -n "$out" ] && printf 'universal fixture\n' > "$out"
exit 0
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
    build_universal_bridge
  ) > "$WORK/$name.out" 2>&1
  RC=$?
  set -e
}

# ---- 1. success: concurrent slices and one lipo ------------------------------
reset_case_env
run_build success
CASES=$((CASES + 1))
CW="$WORK/case-success"
if [ "$RC" -eq 0 ] \
   && [ -f "$CW/work/bridge-arm64" ] \
   && [ -f "$CW/work/bridge-x86_64" ] \
   && [ -f "$CW/work/pcm2blackhole" ] \
   && [ "$(grep -c '^start ' "$TESTDIR/swiftc.log")" -eq 2 ] \
   && [ "$(grep -c '^overlap ' "$TESTDIR/swiftc.log")" -eq 2 ] \
   && [ "$(awk '/^start /{print $2}' "$TESTDIR/swiftc.log" | sort -u | wc -l | tr -d ' ')" -eq 2 ] \
   && grep -qF 'target=arm64-apple-macos12.0' "$TESTDIR/swiftc.log" \
   && grep -qF 'target=x86_64-apple-macos12.0' "$TESTDIR/swiftc.log" \
   && [ ! -s "$WORK/success.out" ]; then
  ok "arm64 and x86_64 swiftc slices overlap concurrently with distinct PIDs"
else
  bad "parallel swiftc success case failed (rc=$RC)"
  printf '      --- swiftc.log ---\n'
  sed 's/^/      /' "$TESTDIR/swiftc.log" 2>/dev/null || true
  sed 's/^/      /' "$WORK/success.out" 2>/dev/null || true
fi

CASES=$((CASES + 1))
if [ -f "$TESTDIR/lipo.log" ] \
   && [ "$(wc -l < "$TESTDIR/lipo.log" | tr -d ' ')" -eq 1 ] \
   && grep -qF -- "-create $CW/work/bridge-arm64 $CW/work/bridge-x86_64 -output $CW/work/pcm2blackhole" "$TESTDIR/lipo.log"; then
  ok "lipo is invoked once with both slice paths and the final output path"
else
  bad "lipo invocation mismatch"
  cat "$TESTDIR/lipo.log" 2>/dev/null | sed 's/^/      /' || true
fi

CASES=$((CASES + 1))
if grep -qF 'args=-O -swift-version 5' "$TESTDIR/swiftc.log" \
   && [ "$(grep -cF -- '-framework AVFoundation -framework CoreAudio' "$TESTDIR/swiftc.log")" -eq 2 ]; then
  ok "both swiftc invocations keep the production flags and frameworks"
else
  bad "swiftc flags/frameworks changed"
  sed 's/^/      /' "$TESTDIR/swiftc.log" 2>/dev/null || true
fi

CASES=$((CASES + 1))
if [ "$(grep -cF -- 'BridgePolicy.swift' "$TESTDIR/swiftc.log")" -eq 2 ] \
   && [ "$(grep -cF -- 'BridgeSelfTest.swift' "$TESTDIR/swiftc.log")" -eq 2 ]; then
  ok "both swiftc invocations compile BridgePolicy.swift and BridgeSelfTest.swift"
else
  bad "swiftc source list is missing BridgePolicy.swift or BridgeSelfTest.swift"
  sed 's/^/      /' "$TESTDIR/swiftc.log" 2>/dev/null || true
fi

# ---- 2. arm64 failure: report both logs, no lipo ------------------------------
reset_case_env
printf '3\n' > "$TESTDIR/fail-arm64"
run_build armfail
CASES=$((CASES + 1))
if [ "$RC" -ne 0 ] \
   && grep -qF 'swiftc failed (arm64 rc=3, x86_64 rc=0)' "$WORK/armfail.out" \
   && grep -qF "swiftc-arm64.log" "$WORK/armfail.out" \
   && grep -qF "swiftc-x86_64.log" "$WORK/armfail.out" \
   && grep -qF 'arm64 simulated failure' "$WORK/armfail.out" \
   && grep -qF 'x86_64-apple-macos12.0' "$WORK/armfail.out" \
   && [ ! -e "$TESTDIR/lipo.log" ] \
   && [ "$(grep -c '^start ' "$TESTDIR/swiftc.log")" -eq 2 ]; then
  ok "arm64 swiftc failure waits for x86_64, prints both logs and skips lipo"
else
  bad "arm64 failure handling failed (rc=$RC)"
  sed 's/^/      /' "$WORK/armfail.out" 2>/dev/null || true
fi

# ---- 3. x86_64 failure: report both logs, no lipo -----------------------------
reset_case_env
printf '4\n' > "$TESTDIR/fail-x86_64"
run_build x86fail
CASES=$((CASES + 1))
if [ "$RC" -ne 0 ] \
   && grep -qF 'swiftc failed (arm64 rc=0, x86_64 rc=4)' "$WORK/x86fail.out" \
   && grep -qF "swiftc-arm64.log" "$WORK/x86fail.out" \
   && grep -qF "swiftc-x86_64.log" "$WORK/x86fail.out" \
   && grep -qF 'x86_64 simulated failure' "$WORK/x86fail.out" \
   && grep -qF 'arm64-apple-macos12.0' "$WORK/x86fail.out" \
   && [ ! -e "$TESTDIR/lipo.log" ] \
   && [ "$(grep -c '^start ' "$TESTDIR/swiftc.log")" -eq 2 ]; then
  ok "x86_64 swiftc failure waits for arm64, prints both logs and skips lipo"
else
  bad "x86_64 failure handling failed (rc=$RC)"
  sed 's/^/      /' "$WORK/x86fail.out" 2>/dev/null || true
fi

# ---- 4. both fail: both return codes reported, no lipo ------------------------
reset_case_env
printf '5\n' > "$TESTDIR/fail-arm64"
printf '6\n' > "$TESTDIR/fail-x86_64"
run_build bothfail
CASES=$((CASES + 1))
if [ "$RC" -ne 0 ] \
   && grep -qF 'swiftc failed (arm64 rc=5, x86_64 rc=6)' "$WORK/bothfail.out" \
   && grep -qF 'arm64 simulated failure' "$WORK/bothfail.out" \
   && grep -qF 'x86_64 simulated failure' "$WORK/bothfail.out" \
   && [ ! -e "$TESTDIR/lipo.log" ]; then
  ok "both swiftc failures report both return codes and skip lipo"
else
  bad "both-fail handling failed (rc=$RC)"
  sed 's/^/      /' "$WORK/bothfail.out" 2>/dev/null || true
fi

# ---- 5. lipo failure propagates non-zero --------------------------------------
reset_case_env
touch "$TESTDIR/lipo-fail"
run_build lipofail
CASES=$((CASES + 1))
if [ "$RC" -ne 0 ] && [ -f "$TESTDIR/lipo.log" ] \
   && grep -qF 'simulated lipo failure' "$WORK/lipofail.out"; then
  ok "lipo failure propagates a non-zero status"
else
  bad "lipo failure handling failed (rc=$RC)"
  sed 's/^/      /' "$WORK/lipofail.out" 2>/dev/null || true
fi

if [ "$FAIL" -eq 0 ]; then
  echo "BRIDGE PARALLEL BUILD TESTS: ALL PASS ($CASES checks, lifted function, stub swiftc/lipo)"
else
  echo "BRIDGE PARALLEL BUILD TESTS: FAILURES PRESENT" >&2
  exit 1
fi
