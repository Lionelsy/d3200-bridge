#!/bin/bash
# Single-pass strings extraction tests.
#
#   - build-installer.sh's load_strings_once() runs `strings -a` once per
#     binary/version and reuses the cached output for all marker checks; both
#     require_parent_pid_binding() and require_helper_parent_pid() keep their
#     exact failure messages and reject missing/legacy markers, and the Swift
#     MLX require_pcm2text_helper() marker surface is read through the same
#     single-pass cache.
#   - verify-r4.sh's check_release_app() extracts strings once for the AOT image
#     and once for the helper, keeping its ok/gate messages and hints; the
#     release app must be arm64-only on macOS 14 (prebuilt FlutterMacOS only
#     needs an arm64 slice).
#   - check-embedded-helper.sh, verify-offline.sh, verify-publish-snapshot.sh
#     each have exactly one `strings -a` call site (reused for every marker).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BUILD_INSTALLER="$ROOT/packaging/build-installer.sh"
VERIFY_R4="$ROOT/packaging/verify-r4.sh"
EMBEDDED="$ROOT/packaging/check-embedded-helper.sh"
OFFLINE="$ROOT/packaging/verify-offline.sh"
PUBLISH="$ROOT/packaging/verify-publish-snapshot.sh"
for f in "$BUILD_INSTALLER" "$VERIFY_R4" "$EMBEDDED" "$OFFLINE" "$PUBLISH"; do
  [ -f "$f" ] || { echo "missing required file: $f" >&2; exit 2; }
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/strings-once-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

extract_func() { # <script> <name>
  awk -v fn="$2" '
    $0 ~ "^" fn "\\(\\) \\{" { flag=1 }
    flag { print }
    flag && /^\}$/ { exit }
  ' "$1"
}

mk_funcs() { # <script> <out> <fn>...
  local script="$1" out="$2" fn body
  shift 2
  : > "$out"
  for fn in "$@"; do
    body="$(extract_func "$script" "$fn")"
    [ -n "$body" ] || { echo "cannot extract $fn from $(basename "$script")" >&2; exit 2; }
    printf '%s\n\n' "$body" >> "$out"
  done
}

# ---- stubs -------------------------------------------------------------------
STUBBIN="$WORK/stubbin"
STUBSTATE="$WORK/stubstate"
STRINGS_LOG="$WORK/strings.log"
mkdir -p "$STUBBIN" "$STUBSTATE"

cat > "$STUBBIN/strings" <<'EOF'
#!/bin/bash
path=""
for a in "$@"; do
  case "$a" in
    -a) ;;
    *) path="$a" ;;
  esac
done
printf '%s\n' "$path" >> "$STRINGS_LOG"
cat "$path"
EOF
cat > "$STUBBIN/codesign" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "--verify" ]; then
  exit 0
fi
if [ "${1:-}" = "-d" ]; then
  cat "$STUBSTATE/entitlements"
  exit 0
fi
exit 1
EOF
cat > "$STUBBIN/lipo" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-archs" ]; then
  path="${2:-}"
  base="$(basename "$path")"
  case "$path" in
    *FlutterMacOS.framework*)
      if [ -f "$STUBSTATE/flutter_archs" ]; then
        cat "$STUBSTATE/flutter_archs"
      else
        printf 'x86_64 arm64\n'
      fi
      exit 0
      ;;
  esac
  if [ -f "$STUBSTATE/archs_$base" ]; then
    cat "$STUBSTATE/archs_$base"
  elif [ -f "$STUBSTATE/archs" ]; then
    cat "$STUBSTATE/archs"
  else
    printf 'arm64\n'
  fi
  exit 0
fi
exit 1
EOF
chmod +x "$STUBBIN/strings" "$STUBBIN/codesign" "$STUBBIN/lipo"
export STRINGS_LOG
export STUBSTATE
cat > "$STUBSTATE/entitlements" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
  <key>com.apple.security.device.audio-input</key><true/>
  <key>com.apple.security.network.server</key><true/>
</dict>
</plist>
EOF

clear_log() { : > "$STRINGS_LOG"; }
log_lines() { if [ -f "$STRINGS_LOG" ]; then wc -l < "$STRINGS_LOG" | tr -d ' '; else echo 0; fi; }
log_count_for() { if [ -f "$STRINGS_LOG" ]; then grep -cxF -- "$1" "$STRINGS_LOG" || true; else echo 0; fi; }

# ---- build-installer.sh functions --------------------------------------------
BI_FUNCS="$WORK/bi-funcs.sh"
mk_funcs "$BUILD_INSTALLER" "$BI_FUNCS" \
  load_strings_once stale_app_hint aot_image \
  require_parent_pid_binding require_helper_parent_pid

APP="$WORK/D3200 Bridge.app"
AOT="$APP/Contents/Frameworks/App.framework/Versions/A/App"
HELPER="$APP/Contents/Resources/pcm2blackhole"

new_app() { # [aot-content] [helper-content]
  local aot_text="${1-$'helper args parent-pid\n--parent-pid'}"
  local helper_text="${2-$'--parent-pid\n--monitor-idle-sleep\nengine restart succeeded\nio.github.lionelsy.d3200mic.driver\nsoundcore Work'}"
  rm -rf "$APP"
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks/App.framework/Versions/A" \
    "$APP/Contents/Frameworks/FlutterMacOS.framework/Versions/A" "$APP/Contents/Resources"
  cat > "$APP/Contents/Info.plist" <<'EOF'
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
  printf '#!/bin/sh\n' > "$APP/Contents/MacOS/D3200 Bridge"
  printf 'fixture flutter framework\n' > "$APP/Contents/Frameworks/FlutterMacOS.framework/Versions/A/FlutterMacOS"
  printf '%s\n' "$aot_text" > "$AOT"
  printf '%s\n' "$helper_text" > "$HELPER"
}

run_bi() { # <mode> <logfile-var-ignored>; writes stdout/stderr to $WORK/bi.out/.err, returns rc
  local mode="$1"
  set +e
  (
    set -uo pipefail
    . "$BI_FUNCS"
    BUILD_APP=0
    DRIVER_BUNDLE_ID="io.github.lionelsy.d3200mic.driver"
    DEVICE_NAME="soundcore Work"
    LOADED_STRINGS_KEY=""
    LOADED_STRINGS=""
    PATH="$STUBBIN:$PATH"
    export PATH STRINGS_LOG
    case "$mode" in
      both)
        require_parent_pid_binding "$APP" "APP_SRC" || exit 1
        require_parent_pid_binding "$APP" "APP_SRC" || exit 11
        require_helper_parent_pid "$APP" "APP_SRC" || exit 12
        require_helper_parent_pid "$APP" "APP_SRC" || exit 13
        ;;
      aot)
        require_parent_pid_binding "$APP" "APP_SRC" || exit 1
        ;;
      helper)
        require_helper_parent_pid "$APP" "APP_SRC" || exit 1
        ;;
    esac
  ) > "$WORK/bi.out" 2> "$WORK/bi.err"
  BI_RC=$?
  set -e
}

# 1. success with repeated checks: one strings call for AOT, one for helper.
new_app
clear_log
run_bi both
CASES=$((CASES + 1))
if [ "$BI_RC" -eq 0 ] && [ "$(log_lines)" -eq 2 ] \
   && [ "$(log_count_for "$AOT")" -eq 1 ] && [ "$(log_count_for "$HELPER")" -eq 1 ] \
   && [ ! -s "$WORK/bi.err" ]; then
  ok "build-installer checks both binaries with one strings call each across repeated calls"
else
  bad "build-installer strings call count wrong (rc=$BI_RC lines=$(log_lines))"
  sed 's/^/      /' "$STRINGS_LOG" 2>/dev/null || true
  sed 's/^/      /' "$WORK/bi.err" 2>/dev/null || true
fi

expect_bi_fail() { # <desc> <mode> <needle> [extra-needle]
  local desc="$1" mode="$2" needle="$3" extra="${4:-}"
  CASES=$((CASES + 1))
  clear_log
  run_bi "$mode"
  if [ "$BI_RC" -ne 0 ] && grep -qF -- "$needle" "$WORK/bi.err" \
     && { [ -z "$extra" ] || grep -qF -- "$extra" "$WORK/bi.err"; }; then
    ok "$desc"
  else
    bad "$desc (rc=$BI_RC)"
    sed 's/^/      /' "$WORK/bi.err" 2>/dev/null || true
  fi
}

# 2. missing AOT markers keep exact messages and stale-app hint.
new_app $'--parent-pid'
clear_log
expect_bi_fail "missing 'helper args parent-pid' marker is rejected" aot \
  "App.framework has no 'helper args parent-pid' marker (stale Dart AOT)" \
  "rebuild with ./packaging/build-installer.sh --build-app"
if [ "$(log_lines)" -eq 1 ] && [ "$(log_count_for "$AOT")" -eq 1 ]; then
  ok "stale AOT marker check runs strings once"
else
  bad "stale AOT marker check ran strings $(log_lines) times"
fi

new_app $'helper args parent-pid'
expect_bi_fail "missing AOT --parent-pid literal is rejected" aot \
  "App.framework does not pass --parent-pid to the helper" \
  "rebuild with ./packaging/build-installer.sh --build-app"

# 3. missing helper markers keep exact messages.
new_app $'helper args parent-pid\n--parent-pid' \
  $'--parent-pid\nio.github.lionelsy.d3200mic.driver\nsoundcore Work'
expect_bi_fail "helper missing 'engine restart succeeded' is rejected" helper \
  "embedded bridge has no 'engine restart succeeded' recovery log (rebuild with --build-app)"

new_app $'helper args parent-pid\n--parent-pid' \
  $'--parent-pid\nengine restart succeeded\nsoundcore Work'
expect_bi_fail "helper missing plug-in identifier is rejected" helper \
  "embedded bridge has no plug-in identifier io.github.lionelsy.d3200mic.driver (rebuild with --build-app)"

new_app $'helper args parent-pid\n--parent-pid' \
  $'--parent-pid\nengine restart succeeded\nio.github.lionelsy.d3200mic.driver'
expect_bi_fail "helper missing device name is rejected" helper \
  'embedded bridge has no device name "soundcore Work" (rebuild with --build-app)'

new_app $'helper args parent-pid\n--parent-pid' \
  $'--parent-pid\nengine restart succeeded\nio.github.lionelsy.d3200mic.driver\nsoundcore Work\nAnker Mic'
expect_bi_fail "helper with legacy Anker Mic string is rejected" helper \
  'embedded bridge still contains the legacy name "Anker Mic" (rebuild with --build-app)'

# A helper with every older marker but without the app's ninth helper argument
# must be refused: an old helper treats --monitor-idle-sleep as an unknown
# option and exits at startup.
new_app $'helper args parent-pid\n--parent-pid' \
  $'--parent-pid\nengine restart succeeded\nio.github.lionelsy.d3200mic.driver\nsoundcore Work'
expect_bi_fail "helper missing --monitor-idle-sleep is rejected" helper \
  "embedded bridge does not accept --monitor-idle-sleep (old helper exits when the app appends the flag; rebuild with --build-app)"

new_app
rm -f "$HELPER"
expect_bi_fail "missing embedded helper is rejected" helper \
  "embedded bridge not found: $HELPER"

rm -rf "$APP"
expect_bi_fail "missing app bundle is rejected" aot \
  "APP_SRC: app bundle not found: $APP"

# 4. load_strings_once cache invalidation on file change.
new_app $'first-line'
clear_log
set +e
(
  set -uo pipefail
  . "$BI_FUNCS"
  LOADED_STRINGS_KEY=""
  LOADED_STRINGS=""
  PATH="$STUBBIN:$PATH"
  export PATH STRINGS_LOG
  load_strings_once "$AOT"
  a="$LOADED_STRINGS"
  load_strings_once "$AOT"
  b="$LOADED_STRINGS"
  [ "$a" = "$b" ] || exit 1
  printf 'second-line\n' >> "$AOT"
  load_strings_once "$AOT"
  c="$LOADED_STRINGS"
  case "$c" in
    *second-line*) exit 0 ;;
    *) exit 1 ;;
  esac
) >/dev/null 2>&1
rc=$?
set -e
CASES=$((CASES + 1))
if [ "$rc" -eq 0 ] && [ "$(log_lines)" -eq 2 ] && [ "$(log_count_for "$AOT")" -eq 2 ]; then
  ok "load_strings_once reuses cached output and re-reads a changed file"
else
  bad "load_strings_once caching behavior failed (rc=$rc lines=$(log_lines))"
fi

# ---- verify-r4.sh check_release_app ------------------------------------------
R4_FUNCS="$WORK/r4-funcs.sh"
mk_funcs "$VERIFY_R4" "$R4_FUNCS" app_aot_image check_universal_app_binary check_release_app

R4_OUT="$WORK/r4.out"
run_r4() { # <app> <label>
  local app="$1" label="$2"
  : > "$R4_OUT"
  set +e
  (
    set -uo pipefail
    . "$R4_FUNCS"
    ok()   { printf 'ok %s\n' "$*" >> "$R4_OUT"; }
    gate() { printf 'gate%s %s | %s\n' "$1" "$2" "${3:-}" >> "$R4_OUT"; }
    skip() { printf 'skip %s\n' "$*" >> "$R4_OUT"; }
    EXPECTED_VERSION=1.2.0
    EXPECTED_BUILD_NUMBER=10
    BUNDLE_ID="io.github.lionelsy.d3200mic.driver"
    DEVICE_NAME="soundcore Work"
    PATH="$STUBBIN:$PATH"
    export PATH STRINGS_LOG STUBSTATE
    check_release_app "$app" "$label"
  ) > "$WORK/r4_sub.out" 2> "$WORK/r4_sub.err"
  R4_RC=$?
  set -e
}

new_app
clear_log
run_r4 "$APP" "dist/D3200 Bridge.app"
CASES=$((CASES + 1))
if [ "$R4_RC" -eq 0 ] \
   && [ "$(log_lines)" -eq 2 ] \
   && [ "$(log_count_for "$AOT")" -eq 1 ] && [ "$(log_count_for "$HELPER")" -eq 1 ] \
   && ! grep -q '^gate' "$R4_OUT" \
   && grep -qF 'ok dist/D3200 Bridge.app codesign --verify --deep --strict' "$R4_OUT" \
   && grep -qF 'ok dist/D3200 Bridge.app main executable is arm64-only (arm64)' "$R4_OUT" \
   && grep -qF 'ok dist/D3200 Bridge.app FlutterMacOS framework carries an arm64 slice (x86_64 arm64)' "$R4_OUT" \
   && grep -qF 'ok dist/D3200 Bridge.app CFBundleShortVersionString = 1.2.0' "$R4_OUT" \
   && grep -qF 'ok dist/D3200 Bridge.app CFBundleVersion = 10' "$R4_OUT" \
   && grep -qF "ok dist/D3200 Bridge.app App.framework contains 'helper args parent-pid'" "$R4_OUT" \
   && grep -qF 'ok dist/D3200 Bridge.app App.framework passes --parent-pid' "$R4_OUT" \
   && grep -qF 'ok dist/D3200 Bridge.app App.framework AOT is arm64-only (arm64)' "$R4_OUT" \
   && grep -qF 'ok dist/D3200 Bridge.app embedded helper contains --parent-pid' "$R4_OUT" \
   && grep -qF 'ok dist/D3200 Bridge.app embedded helper contains the plug-in ID io.github.lionelsy.d3200mic.driver' "$R4_OUT" \
   && grep -qF 'ok dist/D3200 Bridge.app embedded helper contains the device name "soundcore Work"' "$R4_OUT" \
   && grep -qF 'ok dist/D3200 Bridge.app embedded helper has no legacy "Anker Mic" string' "$R4_OUT" \
   && grep -qF 'ok dist/D3200 Bridge.app embedded helper accepts --monitor-idle-sleep' "$R4_OUT" \
   && grep -qF 'ok dist/D3200 Bridge.app embedded helper is arm64-only (arm64)' "$R4_OUT" \
   && grep -qF 'ok dist/D3200 Bridge.app entitlements have no get-task-allow' "$R4_OUT" \
   && grep -qF 'ok dist/D3200 Bridge.app entitlements keep com.apple.security.device.audio-input' "$R4_OUT" \
   && grep -qF 'ok dist/D3200 Bridge.app entitlements keep com.apple.security.network.server' "$R4_OUT"; then
  ok "check_release_app extracts AOT and helper strings once and preserves all ok lines"
else
  bad "check_release_app success case failed (rc=$R4_RC lines=$(log_lines))"
  sed 's/^/      /' "$R4_OUT"
  sed 's/^/      /' "$WORK/r4_sub.err" 2>/dev/null || true
fi

expect_r4_gate() { # <desc> <needle> <hint-needle>
  local desc="$1" needle="$2" hint="${3:-}"
  CASES=$((CASES + 1))
  if [ "$R4_RC" -eq 0 ] && grep -qF 'gate2 ' "$R4_OUT" \
     && grep -qF -- "$needle" "$R4_OUT" \
     && { [ -z "$hint" ] || grep -qF -- "$hint" "$R4_OUT"; }; then
    ok "$desc"
  else
    bad "$desc (rc=$R4_RC)"
    sed 's/^/      /' "$R4_OUT"
    sed 's/^/      /' "$WORK/r4_sub.err" 2>/dev/null || true
  fi
}

new_app $'--parent-pid'
clear_log
run_r4 "$APP" "dist/D3200 Bridge.app"
expect_r4_gate "check_release_app gates a stale AOT image" \
  "dist/D3200 Bridge.app App.framework lacks 'helper args parent-pid' (stale app)" \
  "rebuild with ./packaging/build-installer.sh --build-app"
if [ "$(log_lines)" -eq 2 ] && [ "$(log_count_for "$AOT")" -eq 1 ]; then
  ok "check_release_app still uses one strings call for the stale AOT image"
else
  bad "stale AOT case made $(log_lines) strings calls"
fi

new_app $'helper args parent-pid\n--parent-pid' \
  $'--parent-pid\nengine restart succeeded\nio.github.lionelsy.d3200mic.driver\nsoundcore Work\nAnker Mic'
clear_log
run_r4 "$APP" "dist/D3200 Bridge.app"
expect_r4_gate "check_release_app gates a helper with legacy Anker Mic" \
  'dist/D3200 Bridge.app embedded helper still contains the legacy name "Anker Mic"' \
  "rebuild the bridge and re-embed"

# A helper without the app's ninth helper argument must be gated even when
# every older marker is present.
new_app $'helper args parent-pid\n--parent-pid' \
  $'--parent-pid\nengine restart succeeded\nio.github.lionelsy.d3200mic.driver\nsoundcore Work'
clear_log
run_r4 "$APP" "dist/D3200 Bridge.app"
expect_r4_gate "check_release_app gates a helper missing --monitor-idle-sleep" \
  "dist/D3200 Bridge.app embedded helper lacks --monitor-idle-sleep (old helper exits at startup)" \
  "rebuild the bridge from bridge/main.swift and re-embed"

new_app
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString 1.1.0" "$APP/Contents/Info.plist" >/dev/null
clear_log
run_r4 "$APP" "dist/D3200 Bridge.app"
expect_r4_gate "check_release_app gates a version-drifted app bundle" \
  "dist/D3200 Bridge.app CFBundleShortVersionString is '1.1.0', expected '1.2.0'" \
  "rebuild with ./packaging/build-installer.sh --build-app"

new_app
rm -f "$HELPER"
clear_log
run_r4 "$APP" "dist/D3200 Bridge.app"
expect_r4_gate "check_release_app gates a missing embedded helper" \
  "dist/D3200 Bridge.app has no embedded Contents/Resources/pcm2blackhole"
if [ "$(log_lines)" -eq 1 ] && [ "$(log_count_for "$AOT")" -eq 1 ]; then
  ok "missing helper skips helper strings call (AOT only)"
else
  bad "missing helper case made $(log_lines) strings calls"
fi

new_app
rm -f "$AOT" "$APP/Contents/Frameworks/App.framework/App"
clear_log
run_r4 "$APP" "dist/D3200 Bridge.app"
expect_r4_gate "check_release_app gates a missing AOT image" \
  "dist/D3200 Bridge.app has no App.framework/AOT image"
if [ "$(log_lines)" -eq 1 ] && [ "$(log_count_for "$HELPER")" -eq 1 ]; then
  ok "missing AOT skips AOT strings call (helper only)"
else
  bad "missing AOT case made $(log_lines) strings calls"
fi

# ---- arm64-only app-binary gates ---------------------------------------------
rm -f "$STUBSTATE/archs_"* "$STUBSTATE/archs" "$STUBSTATE/flutter_archs" 2>/dev/null || true

new_app
printf 'x86_64 arm64\n' > "$STUBSTATE/archs_D3200 Bridge"
clear_log
run_r4 "$APP" "dist/D3200 Bridge.app"
expect_r4_gate "check_release_app gates a universal app main executable" \
  "dist/D3200 Bridge.app main executable is not arm64-only (lipo -archs: 'x86_64 arm64')" \
  "build the Release app with ARCHS=arm64 (no x86_64 slice)"
rm -f "$STUBSTATE/archs_D3200 Bridge"

new_app
printf 'x86_64\n' > "$STUBSTATE/archs_D3200 Bridge"
clear_log
run_r4 "$APP" "dist/D3200 Bridge.app"
expect_r4_gate "check_release_app gates an x86_64-only app main executable" \
  "dist/D3200 Bridge.app main executable is not arm64-only (lipo -archs: 'x86_64')"
rm -f "$STUBSTATE/archs_D3200 Bridge"

new_app
printf 'arm64e\n' > "$STUBSTATE/archs_D3200 Bridge"
clear_log
run_r4 "$APP" "dist/D3200 Bridge.app"
expect_r4_gate "check_release_app gates a main executable without an arm64 slice" \
  "dist/D3200 Bridge.app main executable is missing the arm64 slice (lipo -archs: 'arm64e')"
rm -f "$STUBSTATE/archs_D3200 Bridge"

new_app
printf 'x86_64\n' > "$STUBSTATE/archs_App"
clear_log
run_r4 "$APP" "dist/D3200 Bridge.app"
expect_r4_gate "check_release_app gates an x86_64-only App.framework AOT image" \
  "dist/D3200 Bridge.app App.framework AOT is not arm64-only (lipo -archs: 'x86_64')"
rm -f "$STUBSTATE/archs_App"

new_app
printf 'x86_64 arm64\n' > "$STUBSTATE/archs_pcm2blackhole"
clear_log
run_r4 "$APP" "dist/D3200 Bridge.app"
expect_r4_gate "check_release_app gates a universal embedded bridge helper" \
  "dist/D3200 Bridge.app embedded helper is not arm64-only (lipo -archs: 'x86_64 arm64')"
rm -f "$STUBSTATE/archs_pcm2blackhole"

new_app
printf 'x86_64\n' > "$STUBSTATE/archs_pcm2blackhole"
clear_log
run_r4 "$APP" "dist/D3200 Bridge.app"
expect_r4_gate "check_release_app gates an x86_64-only embedded bridge helper" \
  "dist/D3200 Bridge.app embedded helper is not arm64-only (lipo -archs: 'x86_64')"
rm -f "$STUBSTATE/archs_pcm2blackhole"

new_app
printf 'x86_64\n' > "$STUBSTATE/flutter_archs"
clear_log
run_r4 "$APP" "dist/D3200 Bridge.app"
expect_r4_gate "check_release_app gates a FlutterMacOS framework without an arm64 slice" \
  "dist/D3200 Bridge.app FlutterMacOS framework is missing the arm64 slice (lipo -archs: 'x86_64')"
rm -f "$STUBSTATE/flutter_archs"

# ---- build-installer.sh require_pcm2text_helper (Swift MLX marker surface) ---
PCM_FUNCS="$WORK/bi-pcm2text-funcs.sh"
mk_funcs "$BUILD_INSTALLER" "$PCM_FUNCS" load_strings_once require_pcm2text_helper
PCM_APP="$WORK/pcm2text-app"
PCM_HELPER="$PCM_APP/Contents/Resources/pcm2text"
PCM_MARKERS=(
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
write_pcm_helper() { # <omit-marker-or-empty> [extra-lines...]
  local omit="${1:-}" extra m
  shift || true
  rm -rf "$PCM_APP"
  mkdir -p "$PCM_APP/Contents/Resources"
  {
    for m in "${PCM_MARKERS[@]}"; do
      [ "$m" = "$omit" ] && continue
      printf '%s\n' "$m"
    done
    for extra in "$@"; do
      printf '%s\n' "$extra"
    done
  } > "$PCM_HELPER"
  chmod +x "$PCM_HELPER"
}
run_bi_pcm() { # runs require_pcm2text_helper twice (cache must serve both)
  set +e
  (
    set -uo pipefail
    # shellcheck disable=SC1090
    . "$PCM_FUNCS"
    LOADED_STRINGS_KEY=""
    LOADED_STRINGS=""
    PATH="$STUBBIN:$PATH"
    export PATH STRINGS_LOG
    require_pcm2text_helper "$PCM_APP" "APP_SRC" || exit 1
    require_pcm2text_helper "$PCM_APP" "APP_SRC" || exit 11
  ) > "$WORK/bi-pcm.out" 2> "$WORK/bi-pcm.err"
  PCM_RC=$?
  set -e
}

write_pcm_helper ""
clear_log
run_bi_pcm
CASES=$((CASES + 1))
if [ "$PCM_RC" -eq 0 ] && [ "$(log_lines)" -eq 1 ] \
   && [ "$(log_count_for "$PCM_HELPER")" -eq 1 ] \
   && [ ! -s "$WORK/bi-pcm.err" ]; then
  ok "require_pcm2text_helper checks all markers with one strings call across repeated calls"
else
  bad "require_pcm2text_helper strings call count wrong (rc=$PCM_RC lines=$(log_lines))"
  sed 's/^/      /' "$WORK/bi-pcm.err" 2>/dev/null || true
fi

expect_bi_pcm_fail() { # <desc> <omit-or-empty> <needle> [extra-line]
  local desc="$1" omit="$2" needle="$3" extra="${4:-}"
  CASES=$((CASES + 1))
  if [ -n "$extra" ]; then
    write_pcm_helper "$omit" "$extra"
  else
    write_pcm_helper "$omit"
  fi
  clear_log
  run_bi_pcm
  if [ "$PCM_RC" -ne 0 ] && grep -qF -- "$needle" "$WORK/bi-pcm.err"; then
    ok "$desc"
  else
    bad "$desc (rc=$PCM_RC)"
    sed 's/^/      /' "$WORK/bi-pcm.err" 2>/dev/null || true
  fi
}

expect_bi_pcm_fail "require_pcm2text_helper rejects a helper missing a Swift marker" \
  'context' "embedded transcription helper is missing 'context' (rebuild it with packaging/build-engine.sh)"
expect_bi_pcm_fail "require_pcm2text_helper rejects the PCM2TEXT_STUB_ marker" \
  '' "embedded transcription helper contains test-stub markers (never ship the stub helper)" \
  'PCM2TEXT_STUB_LOAD=1'
expect_bi_pcm_fail "require_pcm2text_helper rejects the stub[ marker" \
  '' "embedded transcription helper contains test-stub markers (never ship the stub helper)" \
  'stub[fixture]'

# ---- static single-call-site checks ------------------------------------------
CASES=$((CASES + 1))
if [ "$(grep -cF 'strings -a' "$EMBEDDED")" -eq 1 ] \
   && [ "$(grep -cF 'strings -a' "$OFFLINE")" -eq 1 ] \
   && [ "$(grep -cF 'strings -a' "$PUBLISH")" -eq 1 ]; then
  ok "check-embedded-helper/verify-offline/verify-publish-snapshot each call strings once per binary"
else
  bad "strings -a call count changed in embedded/offline/publish scripts"
fi

CASES=$((CASES + 1))
load_body="$(extract_func "$BUILD_INSTALLER" load_strings_once)"
pp_body="$(extract_func "$BUILD_INSTALLER" require_parent_pid_binding)"
hp_body="$(extract_func "$BUILD_INSTALLER" require_helper_parent_pid)"
if [ "$(printf '%s\n' "$load_body" | grep -cF 'strings -a')" -eq 1 ] \
   && [ "$(printf '%s\n' "$pp_body" | grep -cF 'strings -a')" -eq 0 ] \
   && [ "$(printf '%s\n' "$hp_body" | grep -cF 'strings -a')" -eq 0 ] \
   && printf '%s\n' "$pp_body" | grep -qF 'load_strings_once "$aot"' \
   && printf '%s\n' "$hp_body" | grep -qF 'load_strings_once "$helper"'; then
  ok "build-installer marker checks all read through load_strings_once"
else
  bad "build-installer require_* functions bypass load_strings_once"
fi

CASES=$((CASES + 1))
r4_body="$(extract_func "$VERIFY_R4" check_release_app)"
if [ "$(printf '%s\n' "$r4_body" | grep -cF 'strings -a')" -eq 2 ] \
   && printf '%s\n' "$r4_body" | grep -qF 'aot_strings="$(strings -a "$aot"' \
   && printf '%s\n' "$r4_body" | grep -qF 'helper_strings="$(strings -a "$helper"'; then
  ok "check_release_app has exactly one strings extraction for AOT and one for helper"
else
  bad "check_release_app strings call structure changed"
fi

if [ "$FAIL" -eq 0 ]; then
  echo "STRINGS-ONCE TESTS: ALL PASS ($CASES checks, lifted functions, stub strings/codesign)"
else
  echo "STRINGS-ONCE TESTS: FAILURES PRESENT" >&2
  exit 1
fi
