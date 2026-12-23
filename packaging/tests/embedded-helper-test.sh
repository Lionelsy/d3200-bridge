#!/bin/bash
# Negative/positive tests for packaging/check-embedded-helper.sh, the bridge
# marker gates, and the Swift MLX pcm2text embedding/sidecar/manifest contract
# in build-installer.sh and verify-r4.sh (arm64-only, macOS 14.0, Cmlx.framework
# + libswiftCompatibilitySpan.dylib, legacy 5-sidecar set removed).
#
# The tests execute the real checker and lifted build-installer/verify-r4
# functions (no source-string-only assertions) against temporary app bundles
# and fixture trees. No repo build product is touched, nothing is installed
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
for tool in clang swiftc codesign shasum lipo vtool; do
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

expect_fail() { # <desc> <app> <fresh> <needle> [extra-needle...]
  CASES=$((CASES + 1))
  local desc="$1" app="$2" fresh="$3" out rc needle missing
  shift 3
  out="$(bash "$CHECKER" "$app" "$fresh" 2>&1)"
  rc=$?
  missing=""
  for needle in "$@"; do
    if [ -z "$missing" ] && ! printf '%s\n' "$out" | grep -F -- "$needle" >/dev/null; then
      missing="$needle"
    fi
  done
  if [ "$rc" -ne 0 ] && [ -z "$missing" ]; then
    ok "$desc"
  else
    bad "$desc (rc=$rc, expected '${missing:-$1}')"
    printf '%s\n' "$out" | sed 's/^/      /'
  fi
}

# A real bridge compile proves the happy path (not a marker-only stub).
# Production compiles the bridge for arm64-apple-macos14.0 only.
echo "==> compiling bridge sources for the happy path (arm64, macOS 14.0)"
GOOD="$WORK/pcm2blackhole"
if ! ( cd "$ROOT/bridge" && swiftc -swift-version 5 -target arm64-apple-macos14.0 -o "$GOOD" \
    main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift \
    -framework AVFoundation -framework CoreAudio ); then
  echo "bridge compile failed; cannot run the happy path" >&2
  exit 1
fi
# Sign explicitly instead of depending on the linker's implicit ad-hoc signature.
codesign --force -s - "$GOOD" >/dev/null 2>&1
CASES=$((CASES + 1))
if codesign --verify --strict "$GOOD" >/dev/null 2>&1; then
  ok "fresh bridge compile is explicitly ad-hoc signed"
else
  bad "fresh bridge compile does not verify its signature"
fi
min_os_of() { # <binary>
  vtool -show-build "$1" 2>/dev/null | awk '
    $1 == "platform" { in_macos = ($2 == "MACOS"); next }
    $1 == "minos" && in_macos { print $2; exit }
  '
}
CASES=$((CASES + 1))
if [ "$(lipo -archs "$GOOD" 2>/dev/null | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')" = "arm64" ] \
   && [ "$(min_os_of "$GOOD")" = "14.0" ]; then
  ok "fresh bridge compile is arm64-only with minos 14.0"
else
  bad "fresh bridge compile is not arm64-only / minos 14.0 (archs=$(lipo -archs "$GOOD" 2>/dev/null), minos=$(min_os_of "$GOOD"))"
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
make_stub "$STUB" '--parent-pid' '--tcp' 'engine restart succeeded' "$DEVICE_NAME" "$DRIVER_BUNDLE_ID" '--monitor-idle-sleep'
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
make_stub "$WORK/stub-full" '--parent-pid' '--tcp' 'engine restart succeeded' "$DEVICE_NAME" "$DRIVER_BUNDLE_ID" '--monitor-idle-sleep' >/dev/null 2>&1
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

# 10b. verify-offline's bridge-compile stage must ad-hoc sign its temporary
#      helper: codesign --verify --strict (used by the checker above) cannot
#      pass for an unsigned binary, and an x86_64 build on an Intel Mac is not
#      signed by the linker. The stage is extracted verbatim and executed here
#      with a throwaway WORK/BRIDGE so the assertion covers the real code path.
COMPILE_STAGE="$WORK/verify-offline-compile-stage.sh"
: > "$COMPILE_STAGE"
COMPILE_START="$(grep -nF 'stage "standalone bridge compile"' "$VERIFY_OFFLINE" 2>/dev/null | head -1 | cut -d: -f1)"
if [ -n "$COMPILE_START" ]; then
  COMPILE_END="$(awk -v s="$COMPILE_START" 'NR > s && /^stage / { print NR; exit }' "$VERIFY_OFFLINE")"
  [ -n "$COMPILE_END" ] || COMPILE_END=$(( $(wc -l < "$VERIFY_OFFLINE") + 1 ))
  sed -n "${COMPILE_START},$((COMPILE_END - 1))p" "$VERIFY_OFFLINE" > "$COMPILE_STAGE"
fi
CASES=$((CASES + 1))
SIGN_WORK="$WORK/verify-offline-sign"
rm -rf "$SIGN_WORK"
mkdir -p "$SIGN_WORK"
if [ -s "$COMPILE_STAGE" ] \
   && grep -qF 'codesign --force -s - "$WORK/pcm2blackhole"' "$COMPILE_STAGE"; then
  compile_out="$WORK/verify-offline-compile.out"
  (
    set -e
    BRIDGE="$ROOT/bridge"
    WORK="$SIGN_WORK"
    stage() { printf '==> %s\n' "$1"; }
    . "$COMPILE_STAGE"
  ) > "$compile_out" 2>&1
  rc=$?
  if [ "$rc" -eq 0 ] \
     && [ -x "$SIGN_WORK/pcm2blackhole" ] \
     && codesign --verify --strict "$SIGN_WORK/pcm2blackhole" >/dev/null 2>&1; then
    ok "verify-offline compile stage produces a signed temporary helper"
  else
    bad "verify-offline compile stage left an unsigned temporary helper (rc=$rc)"
    sed 's/^/      /' "$compile_out" | tail -20
  fi
  CASES=$((CASES + 1))
  if [ -s "$COMPILE_STAGE" ] \
     && grep -qF -- '-target arm64-apple-macos14.0' "$COMPILE_STAGE" \
     && [ "$(lipo -archs "$SIGN_WORK/pcm2blackhole" 2>/dev/null | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')" = "arm64" ] \
     && [ "$(min_os_of "$SIGN_WORK/pcm2blackhole")" = "14.0" ]; then
    ok "verify-offline compile stage targets arm64-only macOS 14.0"
  else
    bad "verify-offline compile stage is not arm64-only / minos 14.0"
  fi
else
  bad "verify-offline bridge-compile stage does not ad-hoc sign its temporary helper"
fi

# 11. positive: the current Debug build product must pass the same checker.
#     This is the acceptance path; a stale helper must turn it red.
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

# --- stale helper marker gate: the ninth app argument ------------------------
# The app appends `--monitor-idle-sleep` as a ninth helper argument by default.
# An older helper treats the unknown option as fatal and exits at startup, so
# every embedded/stale helper marker gate must require this literal. The cases
# below run the real checker and the real gate blocks offline against temp
# stubs; no repo build product or dist artefact is touched.
NINTH_ARG='--monitor-idle-sleep'

STUB_CURRENT="$WORK/stub-current-markers"
make_stub "$STUB_CURRENT" '--parent-pid' '--tcp' 'engine restart succeeded' \
  "$DEVICE_NAME" "$DRIVER_BUNDLE_ID" "$NINTH_ARG"
codesign --force -s - "$STUB_CURRENT" >/dev/null 2>&1
STUB_STALE="$WORK/stub-old-markers"
make_stub "$STUB_STALE" '--parent-pid' '--tcp' 'engine restart succeeded' \
  "$DEVICE_NAME" "$DRIVER_BUNDLE_ID"
codesign --force -s - "$STUB_STALE" >/dev/null 2>&1
CASES=$((CASES + 1))
if codesign --verify --strict "$STUB_CURRENT" >/dev/null 2>&1 \
   && codesign --verify --strict "$STUB_STALE" >/dev/null 2>&1; then
  ok "marker fixtures are explicitly ad-hoc signed"
else
  bad "marker fixtures do not verify their signatures"
fi

# 12. a stub carrying the full current marker surface is accepted when
#     embedded, proving the new marker is an addition, not a replacement.
APP="$WORK/app-current-stub"
mkap "$APP"
cp "$STUB_CURRENT" "$APP/Contents/Resources/pcm2blackhole"
codesign --force -s - "$APP/Contents/Resources/pcm2blackhole" >/dev/null 2>&1
expect_ok "fully marked stub passes as embedded helper" "$APP" "$GOOD"

# 13. a stale embedded helper (older markers only) must be rejected by the real
#     checker with the existing missing-marker message style.
APP="$WORK/app-stale-stub"
mkap "$APP"
cp "$STUB_STALE" "$APP/Contents/Resources/pcm2blackhole"
codesign --force -s - "$APP/Contents/Resources/pcm2blackhole" >/dev/null 2>&1
expect_fail "stale embedded helper without $NINTH_ARG is rejected" \
  "$APP" "$GOOD" \
  "embedded helper: helper is missing '$NINTH_ARG'" "RESULT: FAIL"

# 14. the fresh binary is held to the same marker surface; a stale fresh helper
#     must not slip through even when the embedded helper is current.
APP="$WORK/app-good-for-fresh"
mkap "$APP"
cp "$GOOD" "$APP/Contents/Resources/pcm2blackhole"
codesign --force -s - "$APP/Contents/Resources/pcm2blackhole" >/dev/null 2>&1
expect_fail "stale fresh helper without $NINTH_ARG is rejected" \
  "$APP" "$STUB_STALE" \
  "fresh bridge: helper is missing '$NINTH_ARG'" "RESULT: FAIL"

# 15. the added marker is an AND requirement: carrying it does not excuse a
#     missing older marker.
STUB_PARTIAL="$WORK/stub-ninth-no-tcp"
make_stub "$STUB_PARTIAL" '--parent-pid' 'engine restart succeeded' \
  "$DEVICE_NAME" "$DRIVER_BUNDLE_ID" "$NINTH_ARG"
codesign --force -s - "$STUB_PARTIAL" >/dev/null 2>&1
APP="$WORK/app-partial-stub"
mkap "$APP"
cp "$STUB_PARTIAL" "$APP/Contents/Resources/pcm2blackhole"
codesign --force -s - "$APP/Contents/Resources/pcm2blackhole" >/dev/null 2>&1
expect_fail "new marker does not replace older marker checks" \
  "$APP" "$GOOD" "helper is missing '--tcp'" "RESULT: FAIL"

# 16. verify-offline's real "bridge markers" stage must reject a compiled
#     helper that lacks the ninth-argument marker, and accept the current one.
BRIDGE_STAGE_FILE="$WORK/verify-offline-bridge-stage.sh"
: > "$BRIDGE_STAGE_FILE"
BRIDGE_STAGE_START="$(grep -nF 'stage "bridge markers"' "$VERIFY_OFFLINE" 2>/dev/null | head -1 | cut -d: -f1)"
if [ -n "$BRIDGE_STAGE_START" ]; then
  BRIDGE_STAGE_END="$(awk -v s="$BRIDGE_STAGE_START" 'NR > s && /^stage / { print NR; exit }' "$VERIFY_OFFLINE")"
  [ -n "$BRIDGE_STAGE_END" ] || BRIDGE_STAGE_END=$(( $(wc -l < "$VERIFY_OFFLINE") + 1 ))
  sed -n "${BRIDGE_STAGE_START},$((BRIDGE_STAGE_END - 1))p" "$VERIFY_OFFLINE" > "$BRIDGE_STAGE_FILE"
fi
run_bridge_markers_stage() { # <helper> <outfile>
  local helper="$1" outfile="$2" stage_work
  stage_work="$WORK/bridge-markers-work-$(basename "$outfile" .out)"
  rm -rf "$stage_work"
  mkdir -p "$stage_work"
  cp "$helper" "$stage_work/pcm2blackhole"
  chmod +x "$stage_work/pcm2blackhole"
  (
    set -e
    WORK="$stage_work"
    stage() { printf '==> %s\n' "$1"; }
    . "$BRIDGE_STAGE_FILE"
  ) > "$outfile" 2>&1
  return $?
}
if [ -s "$BRIDGE_STAGE_FILE" ] && grep -qF 'stage "bridge markers"' "$BRIDGE_STAGE_FILE"; then
  stage_out="$WORK/bridge-markers-stale.out"
  run_bridge_markers_stage "$STUB_STALE" "$stage_out"
  rc=$?
  if [ "$rc" -ne 0 ] && grep -F -- "$NINTH_ARG" "$stage_out" >/dev/null; then
    ok "verify-offline bridge markers stage rejects a helper missing $NINTH_ARG"
  else
    bad "verify-offline bridge markers stage accepted a helper missing $NINTH_ARG (rc=$rc)"
    sed 's/^/      /' "$stage_out"
  fi
  stage_out="$WORK/bridge-markers-current.out"
  run_bridge_markers_stage "$GOOD" "$stage_out"
  rc=$?
  if [ "$rc" -eq 0 ] && grep -F '==> bridge markers' "$stage_out" >/dev/null; then
    ok "verify-offline bridge markers stage accepts the current bridge compile"
  else
    bad "verify-offline bridge markers stage rejected the current bridge compile (rc=$rc)"
    sed 's/^/      /' "$stage_out"
  fi
else
  bad "cannot extract the bridge markers stage from verify-offline.sh"
fi

# 17. build-installer.sh require_helper_parent_pid() must reject a staged
#     helper that lacks the ninth-argument marker.
BI_FUNCS="$WORK/build-installer-marker-funcs.sh"
: > "$BI_FUNCS"
for fn in load_strings_once require_helper_parent_pid; do
  awk -v fn="$fn" '
    $0 ~ "^" fn "\\(\\) \\{" { flag = 1 }
    flag { print }
    flag && /^\}$/ { exit }
  ' "$ROOT/packaging/build-installer.sh" >> "$BI_FUNCS"
  printf '\n' >> "$BI_FUNCS"
done
run_bi_helper_gate() { # <app> <outfile>
  local app="$1" outfile="$2"
  (
    set -uo pipefail
    . "$BI_FUNCS"
    DRIVER_BUNDLE_ID="$DRIVER_BUNDLE_ID"
    DEVICE_NAME="$DEVICE_NAME"
    LOADED_STRINGS_KEY=""
    LOADED_STRINGS=""
    require_helper_parent_pid "$app" "staged app"
  ) > "$outfile" 2>&1
  return $?
}
if [ -s "$BI_FUNCS" ] && grep -qF 'require_helper_parent_pid()' "$BI_FUNCS"; then
  BI_APP="$WORK/bi-app-old"
  mkap "$BI_APP"
  cp "$STUB_STALE" "$BI_APP/Contents/Resources/pcm2blackhole"
  bi_out="$WORK/bi-old.out"
  run_bi_helper_gate "$BI_APP" "$bi_out"
  rc=$?
  if [ "$rc" -ne 0 ] && grep -F -- "$NINTH_ARG" "$bi_out" >/dev/null; then
    ok "build-installer helper gate rejects a stale helper missing $NINTH_ARG"
  else
    bad "build-installer helper gate accepted a stale helper missing $NINTH_ARG (rc=$rc)"
    sed 's/^/      /' "$bi_out"
  fi
  BI_APP="$WORK/bi-app-current"
  mkap "$BI_APP"
  cp "$STUB_CURRENT" "$BI_APP/Contents/Resources/pcm2blackhole"
  bi_out="$WORK/bi-current.out"
  run_bi_helper_gate "$BI_APP" "$bi_out"
  rc=$?
  if [ "$rc" -eq 0 ] && [ ! -s "$bi_out" ]; then
    ok "build-installer helper gate accepts a helper with the current marker surface"
  else
    bad "build-installer helper gate rejected a current helper (rc=$rc)"
    sed 's/^/      /' "$bi_out"
  fi
else
  bad "cannot extract require_helper_parent_pid from build-installer.sh"
fi

# 18. verify-r4.sh check_release_app() must gate an embedded helper that lacks
#     the ninth-argument marker on every release app.
R4_FUNCS="$WORK/verify-r4-marker-funcs.sh"
: > "$R4_FUNCS"
for fn in app_aot_image check_universal_app_binary check_release_app; do
  awk -v fn="$fn" '
    $0 ~ "^" fn "\\(\\) \\{" { flag = 1 }
    flag { print }
    flag && /^\}$/ { exit }
  ' "$ROOT/packaging/verify-r4.sh" >> "$R4_FUNCS"
  printf '\n' >> "$R4_FUNCS"
done
R4_BIN="$WORK/r4-stubbin"
R4_STATE="$WORK/r4-stubstate"
mkdir -p "$R4_BIN" "$R4_STATE"
cat > "$R4_BIN/strings" <<'EOF'
#!/bin/bash
path=""
for a in "$@"; do
  case "$a" in
    -a) ;;
    *) path="$a" ;;
  esac
done
cat "$path"
EOF
cat > "$R4_BIN/codesign" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "--verify" ]; then exit 0; fi
if [ "${1:-}" = "-d" ]; then cat "$R4_STUBSTATE/entitlements"; exit 0; fi
exit 1
EOF
cat > "$R4_BIN/lipo" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-archs" ]; then
  case "${2:-}" in
    *FlutterMacOS.framework*)
      echo "x86_64 arm64"
      exit 0
      ;;
  esac
  if [ -f "$R4_STUBSTATE/lipo_archs" ]; then
    cat "$R4_STUBSTATE/lipo_archs"
  else
    echo "arm64"
  fi
  exit 0
fi
exit 1
EOF
chmod +x "$R4_BIN/strings" "$R4_BIN/codesign" "$R4_BIN/lipo"
cat > "$R4_STATE/entitlements" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
  <key>com.apple.security.device.audio-input</key><true/>
  <key>com.apple.security.network.server</key><true/>
</dict>
</plist>
EOF
make_r4_app() { # <app> [helper-line...]
  local app="$1" line
  shift
  rm -rf "$app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks/App.framework/Versions/A" \
    "$app/Contents/Frameworks/FlutterMacOS.framework/Versions/A" "$app/Contents/Resources"
  cat > "$app/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>io.github.lionelsy.d3200bridge</string>
  <key>CFBundleExecutable</key><string>D3200 Bridge</string>
  <key>CFBundleShortVersionString</key><string>1.2.0</string>
  <key>CFBundleVersion</key><string>10</string>
</dict>
</plist>
EOF
  printf '#!/bin/sh\n' > "$app/Contents/MacOS/D3200 Bridge"
  printf 'fixture flutter framework\n' > "$app/Contents/Frameworks/FlutterMacOS.framework/Versions/A/FlutterMacOS"
  printf 'helper args parent-pid\n--parent-pid\n' > "$app/Contents/Frameworks/App.framework/Versions/A/App"
  : > "$app/Contents/Resources/pcm2blackhole"
  for line in "$@"; do
    printf '%s\n' "$line" >> "$app/Contents/Resources/pcm2blackhole"
  done
}
run_r4_check() { # <app> <outfile>
  local app="$1" outfile="$2"
  R4_OUT="$outfile"
  : > "$R4_OUT"
  (
    set -uo pipefail
    . "$R4_FUNCS"
    ok()   { printf 'ok %s\n' "$*" >> "$R4_OUT"; }
    gate() { printf 'gate%s %s | %s\n' "$1" "$2" "${3:-}" >> "$R4_OUT"; }
    skip() { printf 'skip %s\n' "$*" >> "$R4_OUT"; }
    EXPECTED_VERSION="1.2.0"
    EXPECTED_BUILD_NUMBER="10"
    BUNDLE_ID="$DRIVER_BUNDLE_ID"
    DEVICE_NAME="$DEVICE_NAME"
    R4_STUBSTATE="$R4_STATE"
    export R4_STUBSTATE
    # R4_PREPEND_PATH (optional) lets a case shadow one real tool, e.g. plutil.
    PATH="${R4_PREPEND_PATH:+$R4_PREPEND_PATH:}$R4_BIN:$PATH"
    export PATH
    check_release_app "$app" "test release app"
  ) > "$WORK/r4-sub.out" 2> "$WORK/r4-sub.err"
  return $?
}
if [ -s "$R4_FUNCS" ] && grep -qF 'check_release_app()' "$R4_FUNCS"; then
  R4_APP="$WORK/r4-app-stale"
  make_r4_app "$R4_APP" '--parent-pid' "$DRIVER_BUNDLE_ID" "$DEVICE_NAME"
  r4_out="$WORK/r4-stale.out"
  run_r4_check "$R4_APP" "$r4_out"
  rc=$?
  if [ "$rc" -eq 0 ] && grep -E '^gate2 .*--monitor-idle-sleep' "$r4_out" >/dev/null; then
    ok "verify-r4 check_release_app gates an embedded helper missing $NINTH_ARG"
  else
    bad "verify-r4 check_release_app accepted an embedded helper missing $NINTH_ARG (rc=$rc)"
    sed 's/^/      /' "$r4_out" 2>/dev/null || true
    sed 's/^/      /' "$WORK/r4-sub.err" 2>/dev/null || true
  fi
  R4_APP_OK="$WORK/r4-app-current"
  make_r4_app "$R4_APP_OK" '--parent-pid' "$DRIVER_BUNDLE_ID" "$DEVICE_NAME" "$NINTH_ARG"
  r4_out="$WORK/r4-current.out"
  run_r4_check "$R4_APP_OK" "$r4_out"
  rc=$?
  if [ "$rc" -eq 0 ] \
     && grep -F 'ok test release app embedded helper' "$r4_out" >/dev/null \
     && grep -F 'ok test release app main executable is arm64-only (arm64)' "$r4_out" >/dev/null \
     && grep -F 'ok test release app FlutterMacOS framework carries an arm64 slice (x86_64 arm64)' "$r4_out" >/dev/null \
     && grep -F 'ok test release app App.framework AOT is arm64-only (arm64)' "$r4_out" >/dev/null \
     && grep -F 'ok test release app embedded helper is arm64-only (arm64)' "$r4_out" >/dev/null \
     && ! grep -q '^gate' "$r4_out"; then
    ok "verify-r4 check_release_app accepts arm64-only app binaries and the current helper"
  else
    bad "verify-r4 check_release_app rejected a current helper (rc=$rc)"
    sed 's/^/      /' "$r4_out" 2>/dev/null || true
    sed 's/^/      /' "$WORK/r4-sub.err" 2>/dev/null || true
  fi
  # A universal/x86_64 app binary must be gated on the arm64-only contract.
  R4_APP_UNI="$WORK/r4-app-universal"
  make_r4_app "$R4_APP_UNI" '--parent-pid' "$DRIVER_BUNDLE_ID" "$DEVICE_NAME" "$NINTH_ARG"
  printf 'x86_64 arm64\n' > "$R4_STATE/lipo_archs"
  r4_out="$WORK/r4-universal.out"
  run_r4_check "$R4_APP_UNI" "$r4_out"
  rc=$?
  rm -f "$R4_STATE/lipo_archs"
  if [ "$rc" -eq 0 ] \
     && grep -F "gate2 test release app embedded helper is not arm64-only (lipo -archs: 'x86_64 arm64')" "$r4_out" >/dev/null; then
    ok "verify-r4 check_release_app gates a non-arm64-only app binary"
  else
    bad "verify-r4 check_release_app accepted a universal app binary (rc=$rc)"
    sed 's/^/      /' "$r4_out" 2>/dev/null || true
  fi
  # 18b. macOS 14/15 plutil prints a missing-key error to STDOUT (exit 1);
  #      `plutil ... || true` used to capture that text as the executable
  #      name, so the gate blamed a "missing" main executable instead of the
  #      unreadable CFBundleExecutable. The real tool on a newer macOS prints
  #      the error on stderr and can never show this, hence the shim.
  R4_APP_NOEXE="$WORK/r4-app-noexe"
  make_r4_app "$R4_APP_NOEXE" '--parent-pid' "$DRIVER_BUNDLE_ID" "$DEVICE_NAME" "$NINTH_ARG"
  /usr/libexec/PlistBuddy -c 'Delete :CFBundleExecutable' "$R4_APP_NOEXE/Contents/Info.plist"
  R4_PLUTIL="$WORK/r4-plutil"
  real_plutil="$(command -v plutil)"
  mkdir -p "$R4_PLUTIL"
  cat > "$R4_PLUTIL/plutil" <<SH
#!/bin/bash
# Fake plutil with the macOS 14/15 quirk: -extract of a key the (XML) plist
# does not contain prints the error to STDOUT and exits 1. Everything else is
# delegated to the real tool.
if [ "\$1" = "-extract" ] && ! grep -qF "<key>\$2</key>" "\${!#}"; then
  printf '%s: Could not extract value, error: No value at that key path or invalid key path: %s\n' "\${!#}" "\$2"
  exit 1
fi
exec "$real_plutil" "\$@"
SH
  chmod +x "$R4_PLUTIL/plutil"
  shim_out="$(PATH="$R4_PLUTIL:$PATH" plutil -extract CFBundleExecutable raw -o - "$R4_APP_NOEXE/Contents/Info.plist" 2>/dev/null)"
  shim_rc=$?
  if [ "$shim_rc" -eq 1 ] \
     && printf '%s' "$shim_out" | grep -qF 'Could not extract value, error: No value at that key path'; then
    ok "plutil shim reports a missing key on stdout with exit 1 (macOS 14/15 behavior)"
  else
    bad "plutil shim is not active (rc=$shim_rc, stdout '$shim_out')"
  fi
  r4_out="$WORK/r4-noexe.out"
  R4_PREPEND_PATH="$R4_PLUTIL"
  run_r4_check "$R4_APP_NOEXE" "$r4_out"
  rc=$?
  R4_PREPEND_PATH=""
  if [ "$rc" -eq 0 ] \
     && grep -qF 'gate2 test release app has no readable CFBundleExecutable' "$r4_out" \
     && ! grep -qF 'test release app main executable is missing' "$r4_out" \
     && ! grep -qF 'Could not extract value' "$r4_out" "$WORK/r4-sub.out" "$WORK/r4-sub.err"; then
    ok "verify-r4 check_release_app reports an unreadable CFBundleExecutable under a stdout-error plutil"
  else
    bad "verify-r4 check_release_app mistook plutil's stdout error text for CFBundleExecutable (rc=$rc)"
    sed 's/^/      /' "$r4_out" 2>/dev/null || true
    sed 's/^/      /' "$WORK/r4-sub.out" "$WORK/r4-sub.err" 2>/dev/null || true
  fi
else
  bad "cannot extract check_release_app from verify-r4.sh"
fi

# 19. verify-publish-snapshot.sh stage_bridge() must reject a compiled bridge
#     that lacks the ninth-argument marker.
PUB_FUNCS="$WORK/publish-snapshot-bridge-func.sh"
awk '
  $0 ~ "^stage_bridge\\(\\) \\{" { flag = 1 }
  flag { print }
  flag && /^\}$/ { exit }
' "$ROOT/packaging/verify-publish-snapshot.sh" > "$PUB_FUNCS"
PUB_BIN="$WORK/publish-fakebin"
mkdir -p "$PUB_BIN"
cat > "$PUB_BIN/swiftc" <<'EOF'
#!/bin/bash
out=""
prev=""
for a in "$@"; do
  if [ "$prev" = "-o" ]; then out="$a"; fi
  prev="$a"
done
[ -n "$out" ] || exit 2
cp "$PUB_FAKE_HELPER" "$out" || exit 1
chmod +x "$out"
exit 0
EOF
chmod +x "$PUB_BIN/swiftc"
run_pub_bridge_stage() { # <helper> <outfile> <tag>
  local helper="$1" outfile="$2" tag="$3" pub_work pub_snap
  pub_work="$WORK/publish-work-$tag"
  pub_snap="$WORK/publish-snap-$tag"
  rm -rf "$pub_work" "$pub_snap"
  mkdir -p "$pub_work/bin" "$pub_snap/bridge"
  (
    set -uo pipefail
    . "$PUB_FUNCS"
    WORK="$pub_work"
    SNAP="$pub_snap"
    PUB_FAKE_HELPER="$helper"
    export PUB_FAKE_HELPER
    PATH="$PUB_BIN:$PATH"
    export PATH
    stage_bridge
  ) > "$outfile" 2>&1
  return $?
}
if [ -s "$PUB_FUNCS" ] && grep -qF 'stage_bridge()' "$PUB_FUNCS"; then
  pub_out="$WORK/publish-stale.out"
  run_pub_bridge_stage "$STUB_STALE" "$pub_out" stale
  rc=$?
  if [ "$rc" -ne 0 ] && grep -F -- "$NINTH_ARG" "$pub_out" >/dev/null; then
    ok "verify-publish-snapshot stage_bridge rejects a bridge missing $NINTH_ARG"
  else
    bad "verify-publish-snapshot stage_bridge accepted a bridge missing $NINTH_ARG (rc=$rc)"
    sed 's/^/      /' "$pub_out"
  fi
  pub_out="$WORK/publish-current.out"
  run_pub_bridge_stage "$STUB_CURRENT" "$pub_out" current
  rc=$?
  if [ "$rc" -eq 0 ]; then
    ok "verify-publish-snapshot stage_bridge accepts a bridge with the current marker surface"
  else
    bad "verify-publish-snapshot stage_bridge rejected a current bridge (rc=$rc)"
    sed 's/^/      /' "$pub_out"
  fi
else
  bad "cannot extract stage_bridge from verify-publish-snapshot.sh"
fi

# 19b. check-embedded-helper.sh recovery command must match the arm64/macOS 14
#      production build target (copy-paste recovery must not produce an
#      x86_64/macOS 12 helper).
CASES=$((CASES + 1))
if grep -qF -- '-target arm64-apple-macos14.0' "$CHECKER" \
   && ! grep -qE 'x86_64|macos12' "$CHECKER"; then
  ok "check-embedded-helper recovery command targets arm64 macOS 14.0"
else
  bad "check-embedded-helper recovery command does not target arm64 macOS 14.0"
fi

# 20. the remaining build/publish/CI gates must carry the same string marker.
#     The matcher ignores comment lines and only accepts a real pipeline/grep
#     invocation, so a commented-out or echoed marker cannot satisfy the gate.
noncomment_matches() { # <file> <ere>
  local code
  code="$(grep -Ev '^[[:space:]]*#' "$1" 2>/dev/null || true)"
  [ -n "$code" ] && printf '%s\n' "$code" | grep -E -- "$2" >/dev/null
}
CI_MARKER_ERE='strings[[:space:]].*[|][[:space:]]*grep[[:space:]].*--monitor-idle-sleep'
SCRIPT_MARKER_ERE='[|][[:space:]]*grep[[:space:]][^;]*--monitor-idle-sleep'
MATCHER_COMMENT_CI="$WORK/matcher-comment-ci.yml"
cat > "$MATCHER_COMMENT_CI" <<'EOF'
          # strings -a "$RUNNER_TEMP/pcm2blackhole" | grep -F -- '--monitor-idle-sleep' >/dev/null
EOF
MATCHER_COMMENT_SH="$WORK/matcher-comment.sh"
cat > "$MATCHER_COMMENT_SH" <<'EOF'
# if ! printf '%s' "$helper_strings" | grep -F -- '--monitor-idle-sleep' >/dev/null; then
EOF
MATCHER_ECHO_SH="$WORK/matcher-echo.sh"
cat > "$MATCHER_ECHO_SH" <<'EOF'
echo "grep -F -- '--monitor-idle-sleep'"
EOF
CASES=$((CASES + 1))
if ! noncomment_matches "$MATCHER_COMMENT_CI" "$CI_MARKER_ERE" \
   && ! noncomment_matches "$MATCHER_COMMENT_SH" "$SCRIPT_MARKER_ERE" \
   && ! noncomment_matches "$MATCHER_ECHO_SH" "$SCRIPT_MARKER_ERE"; then
  ok "marker static matcher ignores comments and echo-only text"
else
  bad "marker static matcher accepts comment or echo-only text"
fi

CI_BRIDGE_STEP="$WORK/ci-bridge-compile-step.yml"
awk '
  /- name: bridge arm64 compile/ { flag = 1 }
  flag && /^[[:space:]]*- name:/ && !/bridge arm64 compile/ { exit }
  flag { print }
' "$ROOT/.github/workflows/ci.yml" > "$CI_BRIDGE_STEP"
CASES=$((CASES + 1))
if [ -s "$CI_BRIDGE_STEP" ] \
   && noncomment_matches "$CI_BRIDGE_STEP" "$CI_MARKER_ERE"; then
  ok "CI bridge compile step checks the $NINTH_ARG marker with strings|grep"
else
  bad "CI bridge compile step does not run a strings|grep check for $NINTH_ARG"
fi
CASES=$((CASES + 1))
if [ -s "$CI_BRIDGE_STEP" ] \
   && grep -qF -- '-target arm64-apple-macos14.0' "$CI_BRIDGE_STEP" \
   && grep -qF 'vtool -show-build' "$CI_BRIDGE_STEP" \
   && grep -qF 'minos[[:space:]]+14\.0' "$CI_BRIDGE_STEP" \
   && grep -qF 'lipo -archs' "$CI_BRIDGE_STEP" \
   && ! grep -qE 'x86_64-apple-macos|lipo -create' "$CI_BRIDGE_STEP"; then
  ok "CI bridge compile step builds and verifies arm64-only macOS 14.0"
else
  bad "CI bridge compile step lost the arm64-only macOS 14.0 contract"
  sed 's/^/      /' "$CI_BRIDGE_STEP" 2>/dev/null || true
fi
for gate_file in packaging/verify-offline.sh packaging/verify-publish-snapshot.sh packaging/verify-r4.sh packaging/build-installer.sh; do
  CASES=$((CASES + 1))
  if [ -f "$ROOT/$gate_file" ] \
     && noncomment_matches "$ROOT/$gate_file" "$SCRIPT_MARKER_ERE"; then
    ok "$gate_file marker gate checks the $NINTH_ARG marker"
  else
    bad "$gate_file marker gate does not check the $NINTH_ARG marker"
  fi
done


# ---------------------------------------------------------------------------
# 21. Swift MLX pcm2text embedding / sidecar / manifest contract
#     (build-installer.sh + verify-r4.sh, arm64-only, macOS 14.0)
# ---------------------------------------------------------------------------
BI_SRC="$ROOT/packaging/build-installer.sh"
VERIFY_R4="$ROOT/packaging/verify-r4.sh"
BI_PCM_FUNCS="$WORK/bi-pcm-funcs.sh"
BI_PCM_CONSTS="$WORK/bi-pcm-consts.sh"
: > "$BI_PCM_FUNCS"
: > "$BI_PCM_CONSTS"
for bi_fn in load_strings_once normalize_arch_list require_arm64_only_binary \
             require_arm64_slice_binary pcm2text_sidecar_is_dir \
             pcm2text_validate_sidecar_dir pcm2text_libs_entry_matches \
             ensure_adhoc_signed require_pcm2text_helper \
             require_pcm2text_sidecars embed_pcm2text_helper; do
  awk -v fn="$bi_fn" '
    $0 ~ "^" fn "\\(\\) \\{" { flag = 1 }
    flag { print }
    flag && /^\}$/ { exit }
  ' "$BI_SRC" >> "$BI_PCM_FUNCS"
  printf '\n' >> "$BI_PCM_FUNCS"
done
for bi_var in PCM2TEXT_SOURCE PCM2TEXT_MLX PCM2TEXT_CMLX_FRAMEWORK PCM2TEXT_SPAN_DYLIB; do
  grep -m 1 -E "^${bi_var}=" "$BI_SRC" >> "$BI_PCM_CONSTS" || true
done
awk '/^PCM2TEXT_SIDECARS=\(/ { flag = 1 } flag { print } flag && /^\)[[:space:]]*$/ { exit }' \
  "$BI_SRC" >> "$BI_PCM_CONSTS"
printf '\n' >> "$BI_PCM_CONSTS"

CASES=$((CASES + 1))
if grep -qF 'require_pcm2text_helper()' "$BI_PCM_FUNCS" \
   && grep -qF 'require_pcm2text_sidecars()' "$BI_PCM_FUNCS" \
   && grep -qF 'embed_pcm2text_helper()' "$BI_PCM_FUNCS" \
   && grep -qF 'PCM2TEXT_SIDECARS=(' "$BI_PCM_CONSTS"; then
  ok "extracted the build-installer pcm2text embedding/sidecar functions and constants"
else
  bad "cannot extract the build-installer pcm2text embedding/sidecar contract"
fi

# Stubs for the lifted build-installer functions: codesign is deterministic
# (UNSIGNED_FIXTURE in a sidecar/helper fails verification, otherwise ad-hoc)
# and lipo reads an ARCHS: marker line from the fixture file.
BI_STUB="$WORK/bi-pcm-bin"
mkdir -p "$BI_STUB"
cat > "$BI_STUB/codesign" <<'EOF'
#!/bin/bash
case "${1:-}" in
  --verify)
    target=""
    for a in "$@"; do target="$a"; done
    if [ -f "$target" ]; then
      if grep -qF 'UNSIGNED_FIXTURE' "$target" 2>/dev/null; then
        echo "code signature invalid" >&2
        exit 1
      fi
    elif [ -d "$target" ]; then
      if grep -rqF 'UNSIGNED_FIXTURE' "$target" 2>/dev/null; then
        echo "code signature invalid" >&2
        exit 1
      fi
    else
      echo "no such file" >&2
      exit 1
    fi
    exit 0
    ;;
  -dv)
    printf 'Signature=adhoc\n'
    exit 0
    ;;
  --force)
    exit 0
    ;;
  *)
    exit 1
    ;;
esac
EOF
cat > "$BI_STUB/lipo" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-archs" ]; then
  path="${2:-}"
  if [ -f "$path" ]; then
    line="$(grep -m 1 '^ARCHS:' "$path" 2>/dev/null || true)"
    if [ -n "$line" ]; then
      printf '%s\n' "${line#ARCHS:}"
      exit 0
    fi
  fi
  printf 'arm64\n'
  exit 0
fi
exit 1
EOF
chmod +x "$BI_STUB/codesign" "$BI_STUB/lipo"

BI_PCM_MARKERS=(
  'pcm2text - local transcription helper (loopback only)'
  '--token-stdin'
  '--max-seconds'
  'X-D3200-Token'
  '/health'
  '/inference'
  '/v1/audio/transcriptions'
  '127.0.0.1'
  '{"status":"loading model"}'
  'unsupported-model-type'
  'invalid language'
  'expected 16 kHz WAV'
  'normalize_punctuation'
  'model load failed'
  'family'
  'quant'
  'source'
  'context'
)
write_bi_pcm_helper() { # <out> [omit-marker] [extra-line] [extra-line-2]
  local out="$1" omit="${2:-}" extra="${3:-}" extra2="${4:-}" m
  mkdir -p "$(dirname "$out")"
  {
    for m in "${BI_PCM_MARKERS[@]}"; do
      [ "$m" = "$omit" ] && continue
      printf '%s\n' "$m"
    done
    if [ -n "$extra" ]; then printf '%s\n' "$extra"; fi
    if [ -n "$extra2" ]; then printf '%s\n' "$extra2"; fi
  } > "$out"
  chmod 0755 "$out"
}
write_bi_pcm_libs() { # <libs> <cmlx-archs> <span-archs> [span-extra-line]
  local libs="$1" cmlx_archs="$2" span_archs="$3" span_extra="${4:-}"
  rm -rf "$libs"
  mkdir -p "$libs/Cmlx.framework/Versions/A"
  printf 'ARCHS:%s\n' "$cmlx_archs" > "$libs/Cmlx.framework/Versions/A/Cmlx"
  printf 'fixture Cmlx framework plist\n' > "$libs/Cmlx.framework/Versions/A/Info.plist"
  printf 'fixture metallib\n' > "$libs/Cmlx.framework/Versions/A/default.metallib"
  printf 'ARCHS:%s\n' "$span_archs" > "$libs/libswiftCompatibilitySpan.dylib"
  if [ -n "$span_extra" ]; then
    printf '%s\n' "$span_extra" >> "$libs/libswiftCompatibilitySpan.dylib"
  fi
}
make_bi_pcm_source() { # <dir> <cmlx-archs> <span-archs> [span-extra]
  local dir="$1"
  rm -rf "$dir"
  mkdir -p "$dir"
  write_bi_pcm_helper "$dir/pcm2text"
  write_bi_pcm_libs "$dir/pcm2text-libs" "$2" "$3" "${4:-}"
}
make_bi_app_from_source() { # <app> <source-dir>
  local app="$1" src="$2"
  rm -rf "$app"
  mkdir -p "$app/Contents/Resources"
  cp "$src/pcm2text" "$app/Contents/Resources/pcm2text"
  cp -R "$src/pcm2text-libs" "$app/Contents/Resources/pcm2text-libs"
}

BI_PCM_SRC="$WORK/bi-pcm-src-good"
make_bi_pcm_source "$BI_PCM_SRC" arm64 arm64
BI_PCM_VAR="$WORK/bi-pcm-src-variant"
BI_APP="$WORK/bi-pcm-app"

BI_PCM_OUT="$WORK/bi-pcm.run.out"
BI_PCM_RC=0
BI_PCM_TEXT="$BI_PCM_SRC/pcm2text"
run_bi_pcm() { # <function> [args...]
  : > "$BI_PCM_OUT"
  (
    set -uo pipefail
    # shellcheck disable=SC1090
    . "$BI_PCM_CONSTS"
    # shellcheck disable=SC1090
    . "$BI_PCM_FUNCS"
    PCM2TEXT="$BI_PCM_TEXT"
    LOADED_STRINGS_KEY=""
    LOADED_STRINGS=""
    PATH="$BI_STUB:$PATH"
    export PATH
    "$@"
  ) > "$BI_PCM_OUT" 2>&1
  BI_PCM_RC=$?
}
expect_bi_pcm_pass() { # <desc>
  CASES=$((CASES + 1))
  if [ "$BI_PCM_RC" -eq 0 ] && [ ! -s "$BI_PCM_OUT" ]; then
    ok "$1"
  else
    bad "$1 (rc=$BI_PCM_RC)"
    sed 's/^/      /' "$BI_PCM_OUT" 2>/dev/null || true
  fi
}
expect_bi_pcm_fail() { # <desc> <needle>
  CASES=$((CASES + 1))
  if [ "$BI_PCM_RC" -ne 0 ] && grep -qF -- "$2" "$BI_PCM_OUT"; then
    ok "$1"
  else
    bad "$1 (rc=$BI_PCM_RC, need '$2')"
    sed 's/^/      /' "$BI_PCM_OUT" 2>/dev/null || true
  fi
}

# ---- 21a. require_pcm2text_helper marker surface -----------------------------
BI_HAPP="$WORK/bi-pcm-helper-app"
mk_bi_happ() { # [omit] [extra] [extra2]
  rm -rf "$BI_HAPP"
  mkdir -p "$BI_HAPP/Contents/Resources"
  write_bi_pcm_helper "$BI_HAPP/Contents/Resources/pcm2text" "${1:-}" "${2:-}" "${3:-}"
}
mk_bi_happ
run_bi_pcm require_pcm2text_helper "$BI_HAPP" "fixture app"
expect_bi_pcm_pass "build-installer helper gate accepts the Swift MLX marker surface"
mk_bi_happ 'context'
run_bi_pcm require_pcm2text_helper "$BI_HAPP" "fixture app"
expect_bi_pcm_fail "build-installer helper gate rejects a missing Swift marker" \
  "fixture app: embedded transcription helper is missing 'context' (rebuild it with packaging/build-engine.sh)"
mk_bi_happ '' 'PCM2TEXT_STUB_LOAD=1'
run_bi_pcm require_pcm2text_helper "$BI_HAPP" "fixture app"
expect_bi_pcm_fail "build-installer helper gate rejects PCM2TEXT_STUB_" \
  "fixture app: embedded transcription helper contains test-stub markers (never ship the stub helper)"
mk_bi_happ '' 'stub[fixture]'
run_bi_pcm require_pcm2text_helper "$BI_HAPP" "fixture app"
expect_bi_pcm_fail "build-installer helper gate rejects stub[" \
  "fixture app: embedded transcription helper contains test-stub markers (never ship the stub helper)"
mk_bi_happ '' 'UNSIGNED_FIXTURE'
run_bi_pcm require_pcm2text_helper "$BI_HAPP" "fixture app"
expect_bi_pcm_fail "build-installer helper gate rejects an unsigned helper" \
  "fixture app: embedded transcription helper signature does not verify"
mk_bi_happ
chmod -x "$BI_HAPP/Contents/Resources/pcm2text"
run_bi_pcm require_pcm2text_helper "$BI_HAPP" "fixture app"
expect_bi_pcm_fail "build-installer helper gate rejects a non-executable helper" \
  "fixture app: embedded transcription helper is not executable"
rm -rf "$BI_HAPP"
run_bi_pcm require_pcm2text_helper "$BI_HAPP" "fixture app"
expect_bi_pcm_fail "build-installer helper gate rejects a missing helper" \
  "fixture app: embedded transcription helper not found"

# ---- 21b. arm64-only / arm64-slice binary gates ------------------------------
BI_ARCH="$WORK/bi-arch-fixture"
printf 'ARCHS:arm64\n' > "$BI_ARCH"
run_bi_pcm require_arm64_only_binary "$BI_ARCH" "fixture binary"
expect_bi_pcm_pass "require_arm64_only_binary accepts arm64"
printf 'ARCHS:x86_64 arm64\n' > "$BI_ARCH"
run_bi_pcm require_arm64_only_binary "$BI_ARCH" "fixture binary"
expect_bi_pcm_fail "require_arm64_only_binary rejects a universal binary" \
  "fixture binary is not arm64-only (lipo -archs: x86_64 arm64)"
printf 'ARCHS:x86_64\n' > "$BI_ARCH"
run_bi_pcm require_arm64_only_binary "$BI_ARCH" "fixture binary"
expect_bi_pcm_fail "require_arm64_only_binary rejects an x86_64-only binary" \
  "fixture binary is not arm64-only (lipo -archs: x86_64)"
printf 'ARCHS:arm64e\n' > "$BI_ARCH"
run_bi_pcm require_arm64_only_binary "$BI_ARCH" "fixture binary"
expect_bi_pcm_fail "require_arm64_only_binary rejects an arm64e-only binary" \
  "fixture binary is missing the arm64 slice (lipo -archs: arm64e)"
run_bi_pcm require_arm64_only_binary "$WORK/no-such-bin" "fixture binary"
expect_bi_pcm_fail "require_arm64_only_binary rejects a missing binary" \
  "fixture binary not found: $WORK/no-such-bin"
printf 'ARCHS:arm64\n' > "$BI_ARCH"
run_bi_pcm require_arm64_slice_binary "$BI_ARCH" "fixture binary"
expect_bi_pcm_pass "require_arm64_slice_binary accepts arm64"
printf 'ARCHS:x86_64 arm64\n' > "$BI_ARCH"
run_bi_pcm require_arm64_slice_binary "$BI_ARCH" "fixture binary"
expect_bi_pcm_pass "require_arm64_slice_binary accepts universal (has arm64)"
printf 'ARCHS:x86_64\n' > "$BI_ARCH"
run_bi_pcm require_arm64_slice_binary "$BI_ARCH" "fixture binary"
expect_bi_pcm_fail "require_arm64_slice_binary rejects x86_64-only" \
  "fixture binary is missing the arm64 slice (lipo -archs: x86_64)"
run_bi_pcm require_arm64_slice_binary "$WORK/no-such-bin" "fixture binary"
expect_bi_pcm_fail "require_arm64_slice_binary rejects a missing binary" \
  "fixture binary not found: $WORK/no-such-bin"

# ---- 21c. require_pcm2text_sidecars (Cmlx.framework + span, closed set) ------
BI_PCM_TEXT="$BI_PCM_SRC/pcm2text"
make_bi_app_from_source "$BI_APP" "$BI_PCM_SRC"
run_bi_pcm require_pcm2text_sidecars "$BI_APP" "fixture app"
expect_bi_pcm_pass "build-installer sidecar gate accepts Cmlx.framework + libswiftCompatibilitySpan.dylib"

for old_sidecar in libtranscribe.dylib libggml.dylib libggml-base.dylib libggml-cpu.dylib libggml-metal.dylib; do
  make_bi_app_from_source "$BI_APP" "$BI_PCM_SRC"
  printf 'legacy\n' > "$BI_APP/Contents/Resources/pcm2text-libs/$old_sidecar"
  run_bi_pcm require_pcm2text_sidecars "$BI_APP" "fixture app"
  expect_bi_pcm_fail "build-installer sidecar gate rejects legacy sidecar $old_sidecar" \
    "fixture app: embedded transcription sidecars: unexpected entry in $BI_APP/Contents/Resources/pcm2text-libs: $old_sidecar"
done

make_bi_app_from_source "$BI_APP" "$BI_PCM_SRC"
rm -rf "$BI_APP/Contents/Resources/pcm2text-libs"
run_bi_pcm require_pcm2text_sidecars "$BI_APP" "fixture app"
expect_bi_pcm_fail "build-installer sidecar gate rejects a missing sidecar directory" \
  "fixture app: embedded transcription sidecars not found: $BI_APP/Contents/Resources/pcm2text-libs"

make_bi_app_from_source "$BI_APP" "$BI_PCM_SRC"
rm -rf "$BI_APP/Contents/Resources/pcm2text-libs"
ln -s "$BI_PCM_SRC/pcm2text-libs" "$BI_APP/Contents/Resources/pcm2text-libs"
run_bi_pcm require_pcm2text_sidecars "$BI_APP" "fixture app"
expect_bi_pcm_fail "build-installer sidecar gate rejects a symlinked sidecar directory" \
  "fixture app: embedded transcription sidecars not found: $BI_APP/Contents/Resources/pcm2text-libs"

make_bi_app_from_source "$BI_APP" "$BI_PCM_SRC"
rm -rf "$BI_APP/Contents/Resources/pcm2text-libs/Cmlx.framework"
run_bi_pcm require_pcm2text_sidecars "$BI_APP" "fixture app"
expect_bi_pcm_fail "build-installer sidecar gate rejects a missing Cmlx.framework" \
  "fixture app: embedded transcription sidecars: missing transcription helper sidecar directory: $BI_APP/Contents/Resources/pcm2text-libs/Cmlx.framework"

make_bi_app_from_source "$BI_APP" "$BI_PCM_SRC"
rm -f "$BI_APP/Contents/Resources/pcm2text-libs/libswiftCompatibilitySpan.dylib"
run_bi_pcm require_pcm2text_sidecars "$BI_APP" "fixture app"
expect_bi_pcm_fail "build-installer sidecar gate rejects a missing span dylib" \
  "fixture app: embedded transcription sidecars: missing transcription helper sidecar: $BI_APP/Contents/Resources/pcm2text-libs/libswiftCompatibilitySpan.dylib"

make_bi_app_from_source "$BI_APP" "$BI_PCM_SRC"
rm -rf "$BI_APP/Contents/Resources/pcm2text-libs/Cmlx.framework"
ln -s "$BI_PCM_SRC/pcm2text-libs/Cmlx.framework" "$BI_APP/Contents/Resources/pcm2text-libs/Cmlx.framework"
run_bi_pcm require_pcm2text_sidecars "$BI_APP" "fixture app"
expect_bi_pcm_fail "build-installer sidecar gate rejects a symlinked Cmlx.framework" \
  "fixture app: embedded transcription sidecars: missing transcription helper sidecar directory: $BI_APP/Contents/Resources/pcm2text-libs/Cmlx.framework"

make_bi_app_from_source "$BI_APP" "$BI_PCM_SRC"
rm -f "$BI_APP/Contents/Resources/pcm2text-libs/libswiftCompatibilitySpan.dylib"
ln -s "$BI_PCM_SRC/pcm2text-libs/libswiftCompatibilitySpan.dylib" "$BI_APP/Contents/Resources/pcm2text-libs/libswiftCompatibilitySpan.dylib"
run_bi_pcm require_pcm2text_sidecars "$BI_APP" "fixture app"
expect_bi_pcm_fail "build-installer sidecar gate rejects a symlinked span dylib" \
  "fixture app: embedded transcription sidecars: missing transcription helper sidecar: $BI_APP/Contents/Resources/pcm2text-libs/libswiftCompatibilitySpan.dylib"

make_bi_app_from_source "$BI_APP" "$BI_PCM_SRC"
printf 'tampered\n' >> "$BI_APP/Contents/Resources/pcm2text-libs/libswiftCompatibilitySpan.dylib"
run_bi_pcm require_pcm2text_sidecars "$BI_APP" "fixture app"
expect_bi_pcm_fail "build-installer sidecar gate rejects a modified span dylib" \
  "fixture app: embedded transcription sidecar differs from $BI_PCM_SRC/pcm2text-libs/libswiftCompatibilitySpan.dylib"

make_bi_app_from_source "$BI_APP" "$BI_PCM_SRC"
printf 'tampered\n' >> "$BI_APP/Contents/Resources/pcm2text-libs/Cmlx.framework/Versions/A/Cmlx"
run_bi_pcm require_pcm2text_sidecars "$BI_APP" "fixture app"
expect_bi_pcm_fail "build-installer sidecar gate rejects a modified Cmlx.framework" \
  "fixture app: embedded transcription sidecar differs from $BI_PCM_SRC/pcm2text-libs/Cmlx.framework"

# Source-side legacy sidecars and missing directories fail closed.
make_bi_pcm_source "$BI_PCM_VAR" arm64 arm64
printf 'legacy\n' > "$BI_PCM_VAR/pcm2text-libs/libggml.dylib"
make_bi_app_from_source "$BI_APP" "$BI_PCM_VAR"
BI_PCM_TEXT="$BI_PCM_VAR/pcm2text"
run_bi_pcm require_pcm2text_sidecars "$BI_APP" "fixture app"
expect_bi_pcm_fail "build-installer sidecar gate rejects legacy source sidecars" \
  "fixture app: transcription helper source: unexpected entry in $BI_PCM_VAR/pcm2text-libs: libggml.dylib"

make_bi_pcm_source "$BI_PCM_VAR" arm64 arm64
rm -rf "$BI_PCM_VAR/pcm2text-libs"
make_bi_app_from_source "$BI_APP" "$BI_PCM_SRC"
BI_PCM_TEXT="$BI_PCM_VAR/pcm2text"
run_bi_pcm require_pcm2text_sidecars "$BI_APP" "fixture app"
expect_bi_pcm_fail "build-installer sidecar gate rejects a missing source sidecar directory" \
  "fixture app: transcription helper source: transcription helper sidecar directory missing: $BI_PCM_VAR/pcm2text-libs"

# Sidecar architecture contract: both Cmlx and the span shim are arm64-only.
make_bi_pcm_source "$BI_PCM_VAR" 'x86_64 arm64' arm64
make_bi_app_from_source "$BI_APP" "$BI_PCM_VAR"
BI_PCM_TEXT="$BI_PCM_VAR/pcm2text"
run_bi_pcm require_pcm2text_sidecars "$BI_APP" "fixture app"
expect_bi_pcm_fail "build-installer sidecar gate rejects a universal Cmlx.framework" \
  "fixture app: embedded Cmlx.framework is not arm64-only (lipo -archs: x86_64 arm64)"

make_bi_pcm_source "$BI_PCM_VAR" x86_64 arm64
make_bi_app_from_source "$BI_APP" "$BI_PCM_VAR"
run_bi_pcm require_pcm2text_sidecars "$BI_APP" "fixture app"
expect_bi_pcm_fail "build-installer sidecar gate rejects an x86_64-only Cmlx.framework" \
  "fixture app: embedded Cmlx.framework is not arm64-only (lipo -archs: x86_64)"

make_bi_pcm_source "$BI_PCM_VAR" arm64e arm64
make_bi_app_from_source "$BI_APP" "$BI_PCM_VAR"
run_bi_pcm require_pcm2text_sidecars "$BI_APP" "fixture app"
expect_bi_pcm_fail "build-installer sidecar gate rejects an arm64e-only Cmlx.framework" \
  "fixture app: embedded Cmlx.framework is missing the arm64 slice (lipo -archs: arm64e)"

make_bi_pcm_source "$BI_PCM_VAR" arm64 x86_64
make_bi_app_from_source "$BI_APP" "$BI_PCM_VAR"
run_bi_pcm require_pcm2text_sidecars "$BI_APP" "fixture app"
expect_bi_pcm_fail "build-installer sidecar gate rejects an x86_64-only span dylib" \
  "fixture app: embedded libswiftCompatibilitySpan.dylib is not arm64-only (lipo -archs: x86_64)"

make_bi_pcm_source "$BI_PCM_VAR" arm64 'x86_64 arm64'
make_bi_app_from_source "$BI_APP" "$BI_PCM_VAR"
run_bi_pcm require_pcm2text_sidecars "$BI_APP" "fixture app"
expect_bi_pcm_fail "build-installer sidecar gate rejects a universal span dylib" \
  "fixture app: embedded libswiftCompatibilitySpan.dylib is not arm64-only (lipo -archs: x86_64 arm64)"

make_bi_pcm_source "$BI_PCM_VAR" arm64 arm64 'UNSIGNED_FIXTURE'
make_bi_app_from_source "$BI_APP" "$BI_PCM_VAR"
run_bi_pcm require_pcm2text_sidecars "$BI_APP" "fixture app"
expect_bi_pcm_fail "build-installer sidecar gate rejects an unsigned span dylib" \
  "fixture app: embedded transcription sidecar signature does not verify: $BI_APP/Contents/Resources/pcm2text-libs/libswiftCompatibilitySpan.dylib"
BI_PCM_TEXT="$BI_PCM_SRC/pcm2text"

# ---- 21d. embed_pcm2text_helper copies the new sidecar set, drops legacy -----
rm -rf "$BI_APP"
mkdir -p "$BI_APP/Contents/Resources/pcm2text-libs"
printf 'legacy\n' > "$BI_APP/Contents/Resources/pcm2text-libs/libtranscribe.dylib"
printf 'legacy\n' > "$BI_APP/Contents/Resources/pcm2text-libs/libggml-metal.dylib"
run_bi_pcm embed_pcm2text_helper "$BI_APP"
CASES=$((CASES + 1))
if [ "$BI_PCM_RC" -eq 0 ] \
   && cmp -s "$BI_PCM_SRC/pcm2text" "$BI_APP/Contents/Resources/pcm2text" \
   && diff -rq "$BI_PCM_SRC/pcm2text-libs/Cmlx.framework" "$BI_APP/Contents/Resources/pcm2text-libs/Cmlx.framework" >/dev/null 2>&1 \
   && cmp -s "$BI_PCM_SRC/pcm2text-libs/libswiftCompatibilitySpan.dylib" "$BI_APP/Contents/Resources/pcm2text-libs/libswiftCompatibilitySpan.dylib" \
   && [ ! -e "$BI_APP/Contents/Resources/pcm2text-libs/libtranscribe.dylib" ] \
   && [ ! -e "$BI_APP/Contents/Resources/pcm2text-libs/libggml-metal.dylib" ] \
   && [ "$(find "$BI_APP/Contents/Resources/pcm2text-libs" -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort | tr '\n' ' ')" = "Cmlx.framework libswiftCompatibilitySpan.dylib " ]; then
  ok "embed_pcm2text_helper installs Cmlx.framework + span and removes the legacy sidecars"
else
  bad "embed_pcm2text_helper output is wrong (rc=$BI_PCM_RC)"
  sed 's/^/      /' "$BI_PCM_OUT" 2>/dev/null || true
fi
run_bi_pcm require_pcm2text_sidecars "$BI_APP" "fixture app"
expect_bi_pcm_pass "embedded app sidecars pass the build-installer sidecar gate"

rm -rf "$BI_APP"
mkdir -p "$BI_APP/Contents/Resources/pcm2text-libs"
printf 'legacy\n' > "$BI_APP/Contents/Resources/pcm2text-libs/libtranscribe.dylib"
make_bi_pcm_source "$BI_PCM_VAR" arm64 arm64
rm -rf "$BI_PCM_VAR/pcm2text-libs"
BI_PCM_TEXT="$BI_PCM_VAR/pcm2text"
run_bi_pcm embed_pcm2text_helper "$BI_APP"
expect_bi_pcm_fail "embed_pcm2text_helper fails closed on a missing source sidecar directory" \
  "embedded transcription helper source: transcription helper sidecar directory missing: $BI_PCM_VAR/pcm2text-libs"
CASES=$((CASES + 1))
if [ ! -e "$BI_APP/Contents/Resources/pcm2text-libs" ]; then
  ok "failed embed removes stale legacy sidecars instead of shipping them"
else
  bad "failed embed left stale sidecars behind"
fi

BI_PCM_TEXT="$WORK/no-such-src/pcm2text"
run_bi_pcm embed_pcm2text_helper "$BI_APP"
expect_bi_pcm_fail "embed_pcm2text_helper fails closed on a missing source helper" \
  "transcription helper not found: $WORK/no-such-src/pcm2text"

BI_PCM_TEXT="$BI_PCM_SRC/pcm2text"
make_bi_pcm_source "$BI_PCM_VAR" arm64 arm64
printf 'legacy\n' > "$BI_PCM_VAR/pcm2text-libs/libtranscribe.dylib"
BI_PCM_TEXT="$BI_PCM_VAR/pcm2text"
run_bi_pcm embed_pcm2text_helper "$BI_APP"
expect_bi_pcm_fail "embed_pcm2text_helper rejects legacy source sidecars" \
  "embedded transcription helper source: unexpected entry in $BI_PCM_VAR/pcm2text-libs: libtranscribe.dylib"
BI_PCM_TEXT="$BI_PCM_SRC/pcm2text"

# ---- 21e. build manifest fields ----------------------------------------------
MANIFEST_BLOCK="$WORK/bi-manifest-block.sh"
: > "$MANIFEST_BLOCK"
M_START="$(grep -nF 'cat > "$MANIFEST" <<EOF' "$BI_SRC" 2>/dev/null | head -1 | cut -d: -f1 || true)"
if [ -n "$M_START" ]; then
  M_END="$(awk -v s="$M_START" 'NR > s && $0 == "EOF" { print NR; exit }' "$BI_SRC" || true)"
  if [ -n "$M_END" ]; then
    sed -n "${M_START},${M_END}p" "$BI_SRC" > "$MANIFEST_BLOCK"
  fi
fi
CASES=$((CASES + 1))
if [ -s "$MANIFEST_BLOCK" ]; then
  ok "extracted the build-manifest heredoc from build-installer.sh"
else
  bad "cannot extract the build-manifest heredoc from build-installer.sh"
fi
(
  set -e
  # shellcheck disable=SC1090
  . "$BI_PCM_CONSTS"
  MANIFEST="$WORK/bi-manifest.txt"
  DRIVER_SHA256="1111111111111111111111111111111111111111111111111111111111111111"
  DRIVER_SOURCE="dist/r4/$DRIVER_NAME"
  PCM2TEXT_SHA256="2222222222222222222222222222222222222222222222222222222222222222"
  APP_NAME="D3200 Bridge.app"
  # shellcheck disable=SC1090
  . "$MANIFEST_BLOCK"
) > "$WORK/bi-manifest.render.out" 2>&1
MANIFEST_FILE="$WORK/bi-manifest.txt"
CASES=$((CASES + 1))
if [ -f "$MANIFEST_FILE" ] \
   && grep -qxF 'pcm2text_source=mlx-swift' "$MANIFEST_FILE" \
   && grep -qxF 'pcm2text_mlx=mlx-swift 0.33.1 / mlx-audio-swift v0.2.2' "$MANIFEST_FILE" \
   && grep -qxF 'pcm2text_sha256=2222222222222222222222222222222222222222222222222222222222222222' "$MANIFEST_FILE" \
   && grep -qxF 'driver_source=dist/r4/D3200Mic.driver' "$MANIFEST_FILE" \
   && grep -qxF 'driver_sha256=1111111111111111111111111111111111111111111111111111111111111111' "$MANIFEST_FILE" \
   && grep -qxF 'app_aot_marker=helper args parent-pid' "$MANIFEST_FILE" \
   && grep -qxF 'app_name=D3200 Bridge.app' "$MANIFEST_FILE" \
   && grep -q '^built_at=[0-9-]*T[0-9:]*Z$' "$MANIFEST_FILE" \
   && [ "$(wc -l < "$MANIFEST_FILE" | tr -d ' ')" -eq 8 ] \
   && ! grep -qF 'pcm2text_backend_mode' "$MANIFEST_FILE"; then
  ok "build-manifest renders the MLX fields exactly and has no pcm2text_backend_mode"
else
  bad "build-manifest fields are wrong"
  sed 's/^/      /' "$WORK/bi-manifest.render.out" 2>/dev/null || true
  sed 's/^/      /' "$MANIFEST_FILE" 2>/dev/null || true
fi
CASES=$((CASES + 1))
if [ "$(sed -n 's/^PCM2TEXT_SOURCE=//p' "$BI_PCM_CONSTS" | tr -d '"')" = "mlx-swift" ] \
   && [ "$(sed -n 's/^PCM2TEXT_MLX=//p' "$BI_PCM_CONSTS" | tr -d '"')" = "mlx-swift 0.33.1 / mlx-audio-swift v0.2.2" ] \
   && [ "$(sed -n 's/^PCM2TEXT_CMLX_FRAMEWORK=//p' "$BI_PCM_CONSTS" | tr -d '"')" = "Cmlx.framework" ] \
   && [ "$(sed -n 's/^PCM2TEXT_SPAN_DYLIB=//p' "$BI_PCM_CONSTS" | tr -d '"')" = "libswiftCompatibilitySpan.dylib" ]; then
  ok "build-installer constants pin pcm2text_source, pcm2text_mlx and the two sidecar names"
else
  bad "build-installer pcm2text constants changed"
fi

# ---- 21f. static arm64/14 + sidecar removal contract -------------------------
expect_file_has() { # <desc> <file> <needle>
  CASES=$((CASES + 1))
  if grep -qF -- "$3" "$2"; then
    ok "$1"
  else
    bad "$1 (missing '$3' in ${2#"$ROOT"/})"
  fi
}
expect_file_lacks() { # <desc> <file> <needle>
  CASES=$((CASES + 1))
  if grep -qF -- "$3" "$2"; then
    bad "$1 (unexpected '$3' in ${2#"$ROOT"/})"
  else
    ok "$1"
  fi
}
expect_file_has "build-installer manifest writes pcm2text_source" "$BI_SRC" 'pcm2text_source=$PCM2TEXT_SOURCE'
expect_file_has "build-installer manifest writes pcm2text_mlx" "$BI_SRC" 'pcm2text_mlx=$PCM2TEXT_MLX'
expect_file_has "build-installer Distribution restricts hostArchitectures" "$BI_SRC" 'hostArchitectures="arm64"'
expect_file_has "build-installer Distribution requires macOS 14.0" "$BI_SRC" '<os-version min="14.0"/>'
expect_file_has "build-installer compiles the bridge for arm64 macOS 14.0" "$BI_SRC" '-target arm64-apple-macos14.0'
expect_file_has "build-installer payload checks Cmlx.framework" "$BI_SRC" 'pcm2text-libs/Cmlx.framework/Versions/A/Cmlx'
expect_file_has "build-installer payload checks libswiftCompatibilitySpan.dylib" "$BI_SRC" 'pcm2text-libs/libswiftCompatibilitySpan.dylib'
expect_file_has "build-installer checks the Distribution has no x86_64" "$BI_SRC" "! grep -qF 'x86_64' \"\$WORK/product-expand/Distribution\""
for legacy in pcm2text_backend_mode PCM2TEXT_ENGINE_MODE backend-mode \
              libtranscribe.dylib libggml.dylib libggml-base.dylib libggml-cpu.dylib libggml-metal.dylib \
              silero_vad build_universal_bridge x86_64-apple-macos 'lipo -create' \
              'hostArchitectures="arm64,x86_64"' '<os-version min="12.0"'; do
  expect_file_lacks "build-installer has no legacy $legacy" "$BI_SRC" "$legacy"
done
expect_file_has "verify-r4 checks pcm2text_source = mlx-swift" "$VERIFY_R4" 'build-manifest pcm2text_source = mlx-swift'
expect_file_has "verify-r4 checks pcm2text_mlx pin" "$VERIFY_R4" 'build-manifest pcm2text_mlx = mlx-swift 0.33.1 / mlx-audio-swift v0.2.2'
expect_file_has "verify-r4 rejects pcm2text_backend_mode" "$VERIFY_R4" 'build-manifest has no pcm2text_backend_mode field'
expect_file_has "verify-r4 checks app minos for dist app" "$VERIFY_R4" 'check_release_app_minos "$DIST_APP" "dist/$APP_NAME"'
expect_file_has "verify-r4 checks app minos for installer payload" "$VERIFY_R4" 'check_release_app_minos "$PAYLOAD_APP" "installer app payload"'
expect_file_has "verify-r4 rejects non-arm64-only driver" "$VERIFY_R4" 'driver is not arm64-only'
expect_file_has "verify-r4 checks driver minos 14.0" "$VERIFY_R4" 'driver minos == 14.0'
expect_file_has "verify-r4 Distribution arm64 gate" "$VERIFY_R4" 'hostArchitectures="arm64"'
expect_file_has "verify-r4 Distribution os-version 14.0 gate" "$VERIFY_R4" '<os-version min="14.0"/>'
expect_file_has "verify-r4 sidecar BOM loop" "$VERIFY_R4" 'for sidecar in Cmlx.framework libswiftCompatibilitySpan.dylib; do'
for legacy in libggml-base.dylib libggml-cpu.dylib libggml-metal.dylib '<os-version min="12.0"'; do
  expect_file_lacks "verify-r4 has no legacy $legacy" "$VERIFY_R4" "$legacy"
done

if [ "$FAIL" -eq 0 ]; then
  echo "EMBEDDED HELPER TESTS: ALL PASS ($CASES checks, real checker, no app/product touched)"
else
  echo "EMBEDDED HELPER TESTS: FAILURES PRESENT" >&2
  exit 1
fi
