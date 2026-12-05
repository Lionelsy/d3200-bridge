#!/bin/bash
# Negative/positive tests for packaging/check-embedded-helper.sh.
#
# The tests execute the real checker (no source-string assertions) against
# temporary app bundles. No repo build product is touched, nothing is installed
# and no privileges are needed.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
CHECKER="$ROOT/packaging/check-embedded-helper.sh"
PRODUCT_ENV="$ROOT/packaging/product.env"
[ -f "$CHECKER" ] || { echo "checker not found: $CHECKER" >&2; exit 2; }
[ -f "$PRODUCT_ENV" ] || { echo "missing product env: $PRODUCT_ENV" >&2; exit 2; }
# shellcheck disable=SC1090
. "$PRODUCT_ENV"

WORK="$(mktemp -d /tmp/embedded-helper-test.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

need() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "missing required command: $1" >&2
    exit 2
  }
}
for tool in clang swiftc codesign shasum; do
  need "$tool"
done

mkap() { # <app>
  mkdir -p "$1/Contents/Resources"
}

make_stub() { # <out> <marker>...
  local out="$1"; shift
  {
    echo '#include <stdio.h>'
    echo 'int main(void) {'
    for marker in "$@"; do
      printf '  puts("%s");\n' "$marker"
    done
    echo '  return 0;'
    echo '}'
  } > "$WORK/stub.c"
  clang -x c -o "$out" "$WORK/stub.c"
}

expect_ok() { # <desc> <app> <fresh>
  CASES=$((CASES + 1))
  local desc="$1" app="$2" fresh="$3" out rc
  out="$(bash "$CHECKER" "$app" "$fresh" 2>&1)"
  rc=$?
  if [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -qxF 'RESULT: OK'; then
    ok "$desc"
  else
    bad "$desc (rc=$rc)"
    printf '%s\n' "$out" | sed 's/^/      /'
  fi
}

expect_fail() { # <desc> <app> <fresh> <needle>
  CASES=$((CASES + 1))
  local desc="$1" app="$2" fresh="$3" needle="$4" out rc
  out="$(bash "$CHECKER" "$app" "$fresh" 2>&1)"
  rc=$?
  if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -F -- "$needle" >/dev/null; then
    ok "$desc"
  else
    bad "$desc (rc=$rc, expected '$needle')"
    printf '%s\n' "$out" | sed 's/^/      /'
  fi
}

# A real bridge compile proves the happy path (not a marker-only stub).
echo "==> compiling bridge sources for the happy path"
GOOD="$WORK/pcm2blackhole"
if ! ( cd "$ROOT/bridge" && swiftc -swift-version 5 -o "$GOOD" \
    main.swift AudioProcessor.swift DriftResampler.swift \
    -framework AVFoundation -framework CoreAudio ); then
  echo "bridge compile failed; cannot run the happy path" >&2
  exit 1
fi
HOST_ARCH="$(uname -m)"

# 1. happy path, and the checker must not modify the app.
APP="$WORK/app-good"
mkap "$APP"
cp "$GOOD" "$APP/Contents/Resources/pcm2blackhole"
codesign --force -s - "$APP/Contents/Resources/pcm2blackhole" >/dev/null 2>&1
before="$(shasum -a 256 "$APP/Contents/Resources/pcm2blackhole" | awk '{print $1}')"
expect_ok "good helper passes" "$APP" "$GOOD"
after="$(shasum -a 256 "$APP/Contents/Resources/pcm2blackhole" | awk '{print $1}')"
CASES=$((CASES + 1))
if [ "$before" = "$after" ]; then
  ok "checker is assert-only (embedded helper bytes unchanged)"
else
  bad "checker modified the embedded helper"
fi

# 2. missing helper file.
APP="$WORK/app-missing"
mkap "$APP"
expect_fail "missing embedded helper fails" "$APP" "$GOOD" "helper not found"

# 3. non-executable helper.
APP="$WORK/app-noexec"
mkap "$APP"
cp "$GOOD" "$APP/Contents/Resources/pcm2blackhole"
chmod -x "$APP/Contents/Resources/pcm2blackhole"
expect_fail "non-executable helper fails" "$APP" "$GOOD" "not executable"

# 4. executable text file is not Mach-O.
APP="$WORK/app-text"
mkap "$APP"
printf '#!/bin/sh\nexit 0\n' > "$APP/Contents/Resources/pcm2blackhole"
chmod +x "$APP/Contents/Resources/pcm2blackhole"
expect_fail "non-Mach-O helper fails" "$APP" "$GOOD" "not a Mach-O executable"

# 5. Mach-O without any marker.
STUB="$WORK/stub-empty"
make_stub "$STUB"
APP="$WORK/app-stub-empty"
mkap "$APP"
cp "$STUB" "$APP/Contents/Resources/pcm2blackhole"
expect_fail "Mach-O without markers fails" "$APP" "$STUB" "--parent-pid"

# 6. only --parent-pid: --tcp is still required.
STUB="$WORK/stub-parent"
make_stub "$STUB" '--parent-pid'
APP="$WORK/app-stub-parent"
mkap "$APP"
cp "$STUB" "$APP/Contents/Resources/pcm2blackhole"
expect_fail "stub with only --parent-pid fails" "$APP" "$STUB" "--tcp"

# 7. --parent-pid + --tcp: the recovery marker is still required.
STUB="$WORK/stub-no-restart"
make_stub "$STUB" '--parent-pid' '--tcp'
APP="$WORK/app-stub-no-restart"
mkap "$APP"
cp "$STUB" "$APP/Contents/Resources/pcm2blackhole"
expect_fail "stub without 'engine restart succeeded' fails" "$APP" "$STUB" "engine restart succeeded"

# 8. unsigned helper fails the signature check (skip only if the tool refuses).
STUB="$WORK/stub-unsigned"
make_stub "$STUB" '--parent-pid' '--tcp' 'engine restart succeeded' "$DEVICE_NAME" "$DRIVER_BUNDLE_ID"
if codesign --remove-signature "$STUB" >/dev/null 2>&1; then
  APP="$WORK/app-unsigned"
  mkap "$APP"
  cp "$STUB" "$APP/Contents/Resources/pcm2blackhole"
  expect_fail "unsigned helper fails" "$APP" "$STUB" "code signature does not verify"
else
  echo "SKIP  unsigned-helper case (codesign --remove-signature refused)"
fi

# 9. wrong architecture fails (best-effort; the other slice must compile here).
if [ "$HOST_ARCH" = "arm64" ]; then OTHER_ARCH=x86_64; else OTHER_ARCH=arm64; fi
make_stub "$WORK/stub-full" '--parent-pid' '--tcp' 'engine restart succeeded' "$DEVICE_NAME" "$DRIVER_BUNDLE_ID" >/dev/null 2>&1
if clang -arch "$OTHER_ARCH" -x c -o "$WORK/stub-other-arch" "$WORK/stub.c" >/dev/null 2>&1; then
  APP="$WORK/app-other-arch"
  mkap "$APP"
  cp "$WORK/stub-other-arch" "$APP/Contents/Resources/pcm2blackhole"
  expect_fail "wrong architecture fails" "$APP" "$WORK/stub-other-arch" "host architecture $HOST_ARCH missing"
else
  echo "SKIP  wrong-architecture case (cannot compile $OTHER_ARCH here)"
fi

# 10. verify-offline wiring: its real stage block must delegate to this checker,
#     and that stage must fail on a fake app whose helper lacks a marker.
#     The stage is extracted verbatim from verify-offline.sh and run in a fake
#     root; the heavy Flutter stages are never executed.
VERIFY_OFFLINE="$ROOT/packaging/verify-offline.sh"
CASES=$((CASES + 1))
if [ -f "$VERIFY_OFFLINE" ] \
   && grep -qF 'stage "embedded debug helper"' "$VERIFY_OFFLINE" \
   && grep -qF 'check-embedded-helper.sh' "$VERIFY_OFFLINE" \
   && grep -qF 'Build/Products/Debug/D3200 Bridge.app' "$VERIFY_OFFLINE"; then
  ok "verify-offline wires the embedded helper stage to the Debug app"
else
  bad "verify-offline does not wire the embedded helper stage"
fi

STAGE_FILE="$WORK/verify-offline-stage.sh"
: > "$STAGE_FILE"
STAGE_START="$(grep -nF 'stage "embedded debug helper"' "$VERIFY_OFFLINE" 2>/dev/null | head -1 | cut -d: -f1)"
if [ -n "$STAGE_START" ]; then
  STAGE_END="$(awk -v s="$STAGE_START" 'NR > s && /^stage / { print NR; exit }' "$VERIFY_OFFLINE")"
  [ -n "$STAGE_END" ] || STAGE_END=$(( $(wc -l < "$VERIFY_OFFLINE") + 1 ))
  sed -n "${STAGE_START},$((STAGE_END - 1))p" "$VERIFY_OFFLINE" > "$STAGE_FILE"
fi
CASES=$((CASES + 1))
if [ -s "$STAGE_FILE" ] && grep -qF 'check-embedded-helper.sh' "$STAGE_FILE"; then
  FAKE_ROOT="$WORK/verify-offline-fake-root"
  FAKE_APP="$FAKE_ROOT/soundcore-manager/build/macos/Build/Products/Debug/D3200 Bridge.app"
  mkdir -p "$FAKE_ROOT/packaging" "$FAKE_APP/Contents/Resources"
  cp "$CHECKER" "$FAKE_ROOT/packaging/check-embedded-helper.sh"
  cp "$PRODUCT_ENV" "$FAKE_ROOT/packaging/product.env"
  cp "$WORK/stub-no-restart" "$FAKE_APP/Contents/Resources/pcm2blackhole"
  STAGE_WORK="$WORK/verify-offline-work"
  mkdir -p "$STAGE_WORK"
  cp "$GOOD" "$STAGE_WORK/pcm2blackhole"
  stage_out="$WORK/verify-offline-stage.out"
  (
    set -e
    ROOT="$FAKE_ROOT"
    APP="$FAKE_ROOT/soundcore-manager"
    WORK="$STAGE_WORK"
    stage() { printf '==> %s\n' "$1"; }
    . "$STAGE_FILE"
  ) > "$stage_out" 2>&1
  rc=$?
  if [ "$rc" -ne 0 ] \
     && grep -F "helper is missing 'engine restart succeeded'" "$stage_out" >/dev/null \
     && grep -F 'RESULT: FAIL' "$stage_out" >/dev/null; then
    ok "verify-offline helper stage fails on a fake app with a missing marker"
  else
    bad "verify-offline helper stage did not fail on the fake app (rc=$rc)"
    sed 's/^/      /' "$stage_out"
  fi
else
  bad "cannot extract the embedded helper stage from verify-offline.sh"
fi

# 11. positive: the current Debug build product must pass the same checker.
#     This is the E5 acceptance path; a stale helper must turn it red.
DEBUG_APP="$ROOT/soundcore-manager/build/macos/Build/Products/Debug/D3200 Bridge.app"
if [ -d "$DEBUG_APP" ]; then
  CASES=$((CASES + 1))
  out="$(bash "$CHECKER" "$DEBUG_APP" "$GOOD" 2>&1)"
  rc=$?
  if [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -qxF 'RESULT: OK'; then
    ok "current Debug app embeds a helper matching the bridge sources"
  else
    bad "current Debug app embedded helper is stale or missing (rc=$rc)"
    printf '%s\n' "$out" | sed 's/^/      /'
  fi
else
  echo "SKIP  current Debug app is not built ($DEBUG_APP)"
fi

if [ "$FAIL" -eq 0 ]; then
  echo "EMBEDDED HELPER TESTS: ALL PASS ($CASES checks, real checker, no app/product touched)"
else
  echo "EMBEDDED HELPER TESTS: FAILURES PRESENT" >&2
  exit 1
fi
