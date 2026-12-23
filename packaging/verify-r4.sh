#!/bin/bash
# Local gate for the final D3200 Bridge product identity: the "soundcore Work"
# HAL driver (D3200Mic.driver / io.github.lionelsy.d3200mic.driver), the
# D3200 Bridge app (io.github.lionelsy.d3200bridge) and the deployment
# hardening checks.
#
#   ./packaging/verify-r4.sh                       static checks only; missing
#                                                  artifacts are reported as SKIP
#   ./packaging/verify-r4.sh --require-artifacts   strict: missing dist/r4
#                                                  artifacts are FAIL
#   ./packaging/verify-r4.sh --check-present       artifacts that exist must be
#                                                  release-clean; missing ones
#                                                  skip; no manifest required
#   ./packaging/verify-r4.sh --require-deployable  install gate: every artifact
#                                                  a deployable dist needs must
#                                                  be present and consistent
#
# Section 0 pins product.env itself (bundle IDs, names, installer/driver pkg
# names, legacy lists), so a half-finished rename fails before anything else.
# A static/strict PASS only means the sources and driver checks are sound.
# Only --require-deployable proves that dist/ is an installable set: it needs
# dist/build-manifest.txt (driver_sha256/driver_source, pcm2text_sha256,
# pcm2text_source=mlx-swift, pcm2text_mlx, app_aot_marker, app_name), an
# arm64-only app with the helper parent-pid binding and no get-task-allow,
# dist/uninstall.sh, an arm64-only ad-hoc signed driver binary for macOS 14.0
# shared by the top-level and one-click packages, an arm64-only ad-hoc signed
# pcm2text helper for macOS 14.0 (with its Cmlx.framework and
# libswiftCompatibilitySpan.dylib sidecars) embedded in the app payload, an
# installer Distribution restricted to arm64 with <os-version min="14.0"/>,
# and a complete dist/SHA256SUMS.
#
# Never installs, never escalates privileges, never touches
# /Library/Audio/Plug-Ins/HAL and never reloads coreaudiod: it only reads
# files and runs pkgutil/plutil/lipo/codesign/strings against build output.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# Every temporary inspection directory lives under this one root, removed by an
# EXIT trap so an early `exit 2` or a failed pkgutil/expand never leaks it.
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/verify-r4.XXXXXX")"
cleanup_tmp() { if [ -n "${TMP_ROOT:-}" ]; then rm -rf "$TMP_ROOT"; fi; }
trap cleanup_tmp EXIT
mk_tmp() { mktemp -d "$TMP_ROOT/t.XXXXXX"; }
PRODUCT_ENV="$ROOT/packaging/product.env"
if [ ! -f "$PRODUCT_ENV" ]; then
  echo "missing required file: $PRODUCT_ENV" >&2
  exit 2
fi
# shellcheck disable=SC1090
. "$PRODUCT_ENV"
DIST="$ROOT/dist"
OUT="$DIST/r4"
DRIVER="$OUT/$DRIVER_NAME"
DRIVER_PKG="$OUT/$DRIVER_PKG_NAME"
ONE_CLICK="$DIST/$INSTALLER_NAME"
TOP_PKG="$DIST/$DRIVER_PKG_NAME"
DIST_APP="$DIST/$APP_NAME"
MANIFEST="$DIST/build-manifest.txt"
SUMS="$DIST/SHA256SUMS"
BUNDLE_ID="$DRIVER_BUNDLE_ID"

MODE=static
DEPLOYABLE=0
PRESENT=0
case "${1:-}" in
  --require-artifacts) MODE=strict ;;
  --check-present) MODE=present; PRESENT=1 ;;
  --require-deployable) MODE=deployable; DEPLOYABLE=1 ;;
  "" ) ;;
  -h|--help)
    sed -n '2,28p' "$0"; exit 0 ;;
  *) echo "unknown argument: $1 (try --require-artifacts, --check-present or --require-deployable)" >&2; exit 2 ;;
esac
if [ "$MODE" != "static" ]; then
  STRICT=1
else
  STRICT=0
fi
# --check-present requires no artifact to exist; it refuses to pass an artifact
# that is present but not release-clean (and does not need a manifest).
if [ "$PRESENT" -eq 1 ]; then
  STRICT=0
fi

PASS=0; FAILS=0; SKIPS=0; WARNS=0
ok()   { PASS=$((PASS+1));  printf '  ok    %s\n' "$*"; }
bad()  { FAILS=$((FAILS+1)); printf '  FAIL  %s\n' "$*"; [ -n "${2:-}" ] && printf '        fix: %s\n' "$2"; return 0; }
skip() { SKIPS=$((SKIPS+1)); printf '  skip  %s\n' "$*"; }
warn() { WARNS=$((WARNS+1)); printf '  warn  %s\n' "$*"; }
section() { printf '\n[%s] %s\n' "$1" "$2"; }

# Artifact checks are FAIL in strict/deployable mode, SKIP otherwise.
artifact_missing() { # <path> <hint>
  if [ "$STRICT" -eq 1 ]; then
    bad "missing artifact: ${1#"$ROOT"/}" "$2"
  else
    skip "missing artifact: ${1#"$ROOT"/} ($2)"
  fi
}

# End-user artifacts (app, one-click pkg, top-level driver pkg, uninstaller,
# manifest) are only mandatory for a deployable dist. A clean checkout or a
# driver-only build must still pass static/strict without them.
optional_artifact() { # <path> <hint>
  if [ "$DEPLOYABLE" -eq 1 ]; then
    bad "missing artifact: ${1#"$ROOT"/}" "$2"
  else
    skip "missing artifact: ${1#"$ROOT"/} ($2)"
  fi
}

# Source files owned by other parts of the change may legitimately not be
# written yet while work is in flight; in strict/deployable mode they must exist.
src_missing() { # <path> <hint>
  if [ "$STRICT" -eq 1 ]; then
    bad "missing file: ${1#"$ROOT"/}" "$2"
  else
    skip "missing file: ${1#"$ROOT"/} ($2)"
  fi
}

# Level 1: bad in strict and deployable. Level 2: bad in deployable and in
# --check-present (when the artifact exists), warn elsewhere. static never fails
# on these; it warns so the output still tells the truth.
gate() { # <level> <message> [hint]
  local level="$1" msg="$2" hint="${3:-}"
  if [ "$level" -le 1 ]; then
    if [ "$MODE" = "static" ]; then
      warn "$msg${hint:+ ($hint)}"
    else
      bad "$msg" "$hint"
    fi
  else
    if [ "$DEPLOYABLE" -eq 1 ] || [ "$PRESENT" -eq 1 ]; then
      bad "$msg" "$hint"
    else
      warn "$msg${hint:+ ($hint)}"
    fi
  fi
}

manifest_field() { # <key>
  [ -f "$MANIFEST" ] || return 0
  sed -n "s/^$1=//p" "$MANIFEST" | head -1
}

parse_pubspec_version() { # <pubspec.yaml> <short-var> <build-var>
  local pubspec="$1" short_var="$2" build_var="$3" raw short build
  [ -f "$pubspec" ] || return 1
  raw="$(sed -n 's/^version:[[:space:]]*\(.*\)$/\1/p' "$pubspec" | head -1 | tr -d '[:space:]')"
  printf '%s\n' "$raw" | grep -Eq '^[0-9][0-9A-Za-z.-]*(\+[0-9]+)?$' || return 1
  case "$raw" in
    *+*)
      short="${raw%%+*}"
      build="${raw#*+}"
      ;;
    *) return 1 ;;
  esac
  [ -n "$short" ] || return 1
  printf '%s\n' "$build" | grep -Eq '^[0-9]+$' || return 1
  printf -v "$short_var" '%s' "$short"
  printf -v "$build_var" '%s' "$build"
  return 0
}

PUB_VERSION_SHORT=""
PUB_BUILD_NUMBER=""
PUBSPEC_FILE="$ROOT/soundcore-manager/pubspec.yaml"
if [ ! -f "$PUBSPEC_FILE" ]; then
  src_missing "$PUBSPEC_FILE" "app version manifest (soundcore-manager/pubspec.yaml)"
elif parse_pubspec_version "$PUBSPEC_FILE" PUB_VERSION_SHORT PUB_BUILD_NUMBER; then
  ok "app version from soundcore-manager/pubspec.yaml: $PUB_VERSION_SHORT+$PUB_BUILD_NUMBER"
else
  if [ "$STRICT" -eq 1 ]; then
    bad "soundcore-manager/pubspec.yaml has no parseable MAJOR.MINOR.PATCH+BUILD version" "fix the version: line in soundcore-manager/pubspec.yaml"
  else
    skip "soundcore-manager/pubspec.yaml has no parseable version (artifact version checks skipped)"
  fi
fi
EXPECTED_VERSION="${VERSION:-$PUB_VERSION_SHORT}"
EXPECTED_BUILD_NUMBER="${BUILD_NUMBER:-$PUB_BUILD_NUMBER}"
if [ -n "${VERSION:-}" ]; then
  case "$EXPECTED_VERSION" in
    *+*)
      bad "VERSION override must be the short version without +build: $EXPECTED_VERSION" "pass VERSION=MAJOR.MINOR.PATCH"
      EXPECTED_VERSION="$PUB_VERSION_SHORT"
      ;;
  esac
fi
if [ -n "${BUILD_NUMBER:-}" ] && ! printf '%s\n' "$EXPECTED_BUILD_NUMBER" | grep -Eq '^[0-9]+$'; then
  bad "BUILD_NUMBER override must be all digits: $EXPECTED_BUILD_NUMBER" "pass a numeric BUILD_NUMBER"
  EXPECTED_BUILD_NUMBER="$PUB_BUILD_NUMBER"
fi

# A driver built from DRIVER_SRC legitimately leaves dist/r4 untouched. Only
# skip the dist/r4 artifact requirements when the manifest says this build did
# not come from dist/r4 and dist/r4 is absent altogether.
r4_optional() {
  [ -f "$MANIFEST" ] || return 1
  local source
  source="$(manifest_field driver_source)"
  [ -n "$source" ] || return 1
  [ "$source" != "dist/r4/$DRIVER_NAME" ] || return 1
  if [ ! -d "$DRIVER" ] && [ ! -f "$DRIVER_PKG" ]; then
    return 0
  fi
  return 1
}

case "$MODE" in
  static) MODE_LABEL="static-only" ;;
  strict) MODE_LABEL="strict (--require-artifacts)" ;;
  present) MODE_LABEL="present-artifacts (--check-present)" ;;
  deployable) MODE_LABEL="deployable (--require-deployable)" ;;
esac
echo "verify-r4: $MODE_LABEL"

# ------------------------------------------------------- 0. identity contract
section 0 "Product identity constants (packaging/product.env)"
# Every path, pkg name and string assertion below is derived from product.env.
# A half-applied rename must fail here first, with one line per wrong value,
# instead of surfacing later as a confusing missing artifact.
expect_var() { # <variable> <expected>
  local got="${!1:-}"
  if [ "$got" = "$2" ]; then
    ok "$1=$2"
  else
    bad "$1 is '$got', expected '$2'" "edit packaging/product.env"
  fi
}
expect_var APP_NAME "D3200 Bridge.app"
expect_var APP_DISPLAY_NAME "D3200 Bridge"
expect_var APP_BUNDLE_ID "io.github.lionelsy.d3200bridge"
expect_var INSTALLER_NAME "D3200Bridge-Installer.pkg"
expect_var DRIVER_NAME "D3200Mic.driver"
expect_var DRIVER_EXECUTABLE "D3200Mic"
expect_var DRIVER_BUNDLE_ID "io.github.lionelsy.d3200mic.driver"
expect_var DRIVER_CFBUNDLE_NAME "D3200 Mic"
expect_var DRIVER_PKG_NAME "D3200Mic-Driver.pkg"
expect_var DEVICE_NAME "soundcore Work"
expect_var DRIVER_DISPLAY_NAME "soundcore Work"
expect_var NOTES_NAME "INSTALL-NOTES.txt"
expect_var LEGACY_DRIVER_NAMES "soundcoreWork.driver AnkerMic.driver"
expect_var LEGACY_DRIVER_IDS "com.soundcore.work.driver com.anker.ankermic.driver"
# The same-name rule: the virtual microphone and the BLE device both use
# DEVICE_NAME, and the historical bundle with that name must stay in the
# legacy list. Never derive "legacy" from the display name.
if [ "$DRIVER_DISPLAY_NAME" = "$DEVICE_NAME" ]; then
  ok "driver display name equals DEVICE_NAME (two objects, one name)"
else
  bad "DRIVER_DISPLAY_NAME != DEVICE_NAME" "both are the virtual microphone display name"
fi
for legacy_id in $LEGACY_DRIVER_IDS; do
  if [ "$legacy_id" = "$DRIVER_BUNDLE_ID" ]; then
    bad "legacy driver id $legacy_id equals the current DRIVER_BUNDLE_ID" "keep the current and legacy IDs distinct"
  fi
done
for legacy_name in $LEGACY_DRIVER_NAMES; do
  if [ "$legacy_name" = "$DRIVER_NAME" ]; then
    bad "legacy driver name $legacy_name equals the current DRIVER_NAME" "keep the current and legacy bundle names distinct"
  fi
done

# ---------------------------------------------------------------- 1. syntax
section 1 "Shell syntax"
SH_FILES=()
for f in packaging/*.sh bridge/*.sh; do
  [ -f "$f" ] && SH_FILES+=("$f")
done
for f in packaging/driver-scripts/preinstall packaging/driver-scripts/postinstall; do
  [ -f "$f" ] && SH_FILES+=("$f")
done
SYNTAX_BAD=0
for f in "${SH_FILES[@]}"; do
  if ! out=$(bash -n "$f" 2>&1); then
    bad "bash -n $f" "$out"
    SYNTAX_BAD=1
  fi
done
[ "$SYNTAX_BAD" -eq 0 ] && ok "bash -n ${#SH_FILES[@]} script(s)"
for f in packaging/driver-scripts/preinstall packaging/driver-scripts/postinstall; do
  [ -f "$f" ] || src_missing "$ROOT/$f" "created together with the installer scripts"
done

# ------------------------------------------------------------- 2. Swift parse
section 2 "Bridge compiles (parse only)"
# All five bridge sources: main.swift, BridgePolicy.swift, BridgeSelfTest.swift,
# the sound-field DSP and the drift resampler. Parsing only main.swift would
# miss syntax errors in the other files.
BRIDGE_SWIFT_FILES=(bridge/main.swift bridge/BridgePolicy.swift bridge/BridgeSelfTest.swift bridge/AudioProcessor.swift bridge/DriftResampler.swift)
MISSING_SWIFT=0
for f in "${BRIDGE_SWIFT_FILES[@]}"; do
  if [ ! -f "$f" ]; then
    src_missing "$ROOT/$f" "bridge sources missing"
    MISSING_SWIFT=1
  fi
done
if [ "$MISSING_SWIFT" -eq 1 ]; then
  :
elif ! command -v swiftc >/dev/null 2>&1; then
  skip "swiftc not available"
elif out=$(swiftc -parse "${BRIDGE_SWIFT_FILES[@]}" 2>&1); then
  ok "swiftc -parse ${BRIDGE_SWIFT_FILES[*]}"
else
  bad "swiftc -parse ${BRIDGE_SWIFT_FILES[*]}" "$out"
fi

# --------------------------------------------------------- 3. driver constants
section 3 "Driver source constants"
C_SRC="blackhole-src/BlackHole/BlackHole.c"
if [ ! -f "$C_SRC" ]; then
  bad "missing $C_SRC" "restore blackhole-src"
else
  grep -qF "kDriver_Name                        \"$DEVICE_NAME\"" "$C_SRC" \
    && ok "kDriver_Name = \"$DEVICE_NAME\"" \
    || bad "kDriver_Name is not \"$DEVICE_NAME\"" "set kDriver_Name in $C_SRC to the product.env DEVICE_NAME"
  grep -qF "kPlugIn_BundleID                    \"$BUNDLE_ID\"" "$C_SRC" \
    && ok "kPlugIn_BundleID = $BUNDLE_ID" \
    || bad "kPlugIn_BundleID is not $BUNDLE_ID" "set kPlugIn_BundleID in $C_SRC to the product.env DRIVER_BUNDLE_ID"
  grep -qF 'kHas_Driver_Name_Format             false' "$C_SRC" \
    && ok "kHas_Driver_Name_Format = false" \
    || bad "kHas_Driver_Name_Format must stay false (the device name is exactly \"$DEVICE_NAME\")" "keep the single-device naming mode"
fi

# ------------------------------------------------------------ 4. project file
section 4 "Xcode project identifiers"
PBX="blackhole-src/BlackHole.xcodeproj/project.pbxproj"
if [ ! -f "$PBX" ]; then
  bad "missing $PBX" "restore blackhole-src"
else
  if grep -qF 'audio.existential.BlackHole' "$PBX"; then
    bad "pbxproj still sets PRODUCT_BUNDLE_IDENTIFIER = audio.existential.BlackHole" "replace all three configs with $BUNDLE_ID"
  else
    ok "pbxproj has no audio.existential.BlackHole"
  fi
  n=$(grep -cF "PRODUCT_BUNDLE_IDENTIFIER = $BUNDLE_ID;" "$PBX")
  [ "$n" -eq 3 ] \
    && ok "pbxproj sets $BUNDLE_ID in all 3 configs" \
    || bad "pbxproj sets $BUNDLE_ID in $n of 3 configs (Debug/Release/Debug-Opt)" "set it in lines ~451/485/519 config blocks"
  grep -qF 'PRODUCT_NAME = "$(TARGET_NAME)"' "$PBX" \
    && ok 'PRODUCT_NAME stays $(TARGET_NAME) (bundle renamed at packaging time)' \
    || bad "PRODUCT_NAME changed; keep \$(TARGET_NAME) and rename to $DRIVER_NAME during packaging"
  n=$(grep -cF 'MACOSX_DEPLOYMENT_TARGET = 14.0;' "$PBX")
  [ "$n" -eq 9 ] \
    && ok "pbxproj sets MACOSX_DEPLOYMENT_TARGET = 14.0 in all 9 configs" \
    || bad "pbxproj sets MACOSX_DEPLOYMENT_TARGET = 14.0 in $n of 9 configs (project/tests/driver)" "replace every pre-14.0 MACOSX_DEPLOYMENT_TARGET in $PBX"
  if grep -Eq 'MACOSX_DEPLOYMENT_TARGET = ([0-9]|1[0-3])(\.|;)' "$PBX"; then
    bad "pbxproj still has a pre-14.0 MACOSX_DEPLOYMENT_TARGET" "set all configs to 14.0"
  else
    ok "pbxproj has no pre-14.0 MACOSX_DEPLOYMENT_TARGET"
  fi
fi

# ------------------------------------------------------------- 5. bridge name
section 5 "Bridge default device name"
if [ ! -f bridge/main.swift ]; then
  src_missing "$ROOT/bridge/main.swift" "bridge sources missing"
else
  grep -qF "static let defaultDeviceName = \"$DEVICE_NAME\"" bridge/main.swift \
    && ok "bridge/main.swift defaultDeviceName = \"$DEVICE_NAME\"" \
    || bad "bridge/main.swift defaultDeviceName is not \"$DEVICE_NAME\"" "set BridgeOptions.defaultDeviceName to the product.env DEVICE_NAME"
  grep -qF "static let defaultPluginBundleID = \"$BUNDLE_ID\"" bridge/main.swift \
    && ok "bridge/main.swift defaultPluginBundleID = $BUNDLE_ID" \
    || bad "bridge/main.swift defaultPluginBundleID is not $BUNDLE_ID" "the bridge must select HAL devices by plug-in ID (same-name devices exist)"
  # Positional override must survive; there is no --device flag in this codebase.
  # Any non-"--" argument is assigned to options.targetName by parseArguments().
  grep -qF 'options.targetName = argument' bridge/main.swift \
    && ok 'bridge/main.swift keeps positional device override' \
    || bad 'bridge/main.swift lost its positional device argument'
fi
if [ ! -f bridge/start-bridge.sh ]; then
  src_missing "$ROOT/bridge/start-bridge.sh" "bridge helper missing"
elif grep -qF "DEVICE=\"\${2:-$DEVICE_NAME}\"" bridge/start-bridge.sh; then
  ok "bridge/start-bridge.sh default device = $DEVICE_NAME"
else
  bad "bridge/start-bridge.sh default device is not $DEVICE_NAME" "DEVICE=\"\${2:-$DEVICE_NAME}\""
fi
if [ ! -f bridge/soak-30m.sh ]; then
  src_missing "$ROOT/bridge/soak-30m.sh" "soak harness missing"
elif grep -qF "DEVICE=\"$DEVICE_NAME\"" bridge/soak-30m.sh; then
  ok "bridge/soak-30m.sh default device = $DEVICE_NAME"
else
  bad "bridge/soak-30m.sh default device is not $DEVICE_NAME" "set DEVICE=\"$DEVICE_NAME\" in the soak harness"
fi

# --------------------------------------------------------- 6. BLE name intact
section 6 "BLE / device name still soundcore Work"
for f in soundcore-manager/lib/ble/advertisement.dart soundcore-manager/macos/Runner/Info.plist; do
  if [ ! -f "$f" ]; then
    bad "missing $f" "BLE naming must not be touched"
  elif grep -qF 'soundcore Work' "$f"; then
    ok "$f still contains soundcore Work"
  else
    bad "$f lost soundcore Work (BLE name must stay unchanged)" "revert BLE/device-name edits"
  fi
done

# ------------------------------------------------------- 7. script exec bits
section 7 "Installer script permissions"
EXEC_BAD=0
for f in packaging/driver-scripts/preinstall packaging/driver-scripts/postinstall; do
  if [ ! -f "$f" ]; then
    src_missing "$ROOT/$f" "created together with the installer scripts"
    EXEC_BAD=1
  elif [ -x "$f" ]; then
    ok "$f is executable"
  else
    bad "$f is not executable (Installer silently skips it)" "chmod +x $f"
    EXEC_BAD=1
  fi
done

# --------------------------------------------------- 8. privilege / danger scan
section 8 "Privilege and danger scan"
# This script itself contains the patterns it searches for; never scan it.
SELF="packaging/verify-r4.sh"
SUDO_RE='^[[:space:]]*sudo([[:space:]]|$)'
hits=$(grep -rnE "$SUDO_RE" --include='*.sh' packaging bridge 2>/dev/null | grep -v "^$SELF:" || true)
if [ -n "$hits" ]; then
  bad "sudo call found in shell scripts" "$(printf '%s' "$hits" | head -5 | tr '\n' ';')"
else
  ok "no sudo in packaging/*.sh or bridge/*.sh"
fi
# The driver scripts have no .sh suffix: a single-level *.sh glob would miss them.
hits2=$(grep -nE "$SUDO_RE" packaging/driver-scripts/preinstall packaging/driver-scripts/postinstall 2>/dev/null || true)
if [ -n "$hits2" ]; then
  bad "sudo call found in driver-scripts" "$(printf '%s' "$hits2" | head -5 | tr '\n' ';')"
else
  ok "no sudo in driver-scripts/{preinstall,postinstall}"
fi

# This script itself contains the patterns it searches for; never scan it.
SELF="packaging/verify-r4.sh"

hits=$(grep -rn 'installer -pkg' --include='*.sh' packaging bridge 2>/dev/null | grep -v "^$SELF:" || true)
if [ -n "$hits" ]; then
  bad "installer -pkg invoked from a shell script" "$(printf '%s' "$hits" | head -5 | tr '\n' ';')"
else
  ok "no installer -pkg in shell scripts"
fi
if [ -f packaging/install-notes.txt ]; then
  others=$(grep -rln 'installer -pkg' packaging 2>/dev/null | grep -v 'packaging/install-notes.txt' | grep -v "^$SELF$" || true)
  if [ -n "$others" ]; then
    bad "installer -pkg outside install-notes.txt" "$others"
  else
    ok "installer -pkg only documented in packaging/install-notes.txt"
  fi
fi

# killall is legitimate in exactly two places: the pkg postinstall (reload
# CoreAudio after install) and uninstall.sh (reload after removal). The vendored
# driver bundle under packaging/driver/ is a copy of upstream docs, not a script.
kill_scan=()
for f in packaging/*.sh packaging/driver-scripts/preinstall packaging/driver-scripts/postinstall bridge/*.sh; do
  [ -f "$f" ] || continue
  [ "$f" = "$SELF" ] && continue
  case "$f" in
    packaging/driver-scripts/postinstall|packaging/uninstall.sh) continue ;;
    # Read-only audit scripts build the forbidden token from split strings to
    # grep for it; they never execute it. The self-audit must not be mistaken
    # for a deployable script that reloads CoreAudio.
    packaging/verify-input-mute.sh) continue ;;
  esac
  kill_scan+=("$f")
done
hits=""
[ "${#kill_scan[@]}" -gt 0 ] && hits=$(grep -n 'killall' "${kill_scan[@]}" 2>/dev/null || true)
if [ -n "$hits" ]; then
  bad "killall outside driver-scripts/postinstall and uninstall.sh" "$(printf '%s' "$hits" | head -5 | tr '\n' ';')"
else
  ok "killall only in driver-scripts/postinstall and uninstall.sh"
fi

# The killall *path* matters: macOS has no /bin/killall, and postinstall's
# failure would be silent (installer still reports success, device never shows).
KILLALL_BAD=0
if grep -Eq '(^|[^[:alnum:]_])/bin/killall([^[:alnum:]_]|$)' packaging/driver-scripts/postinstall packaging/uninstall.sh 2>/dev/null; then
  bad "killall is referenced as /bin/killall, which does not exist on macOS" "use /usr/bin/killall"
  KILLALL_BAD=1
fi
for f in packaging/driver-scripts/postinstall packaging/uninstall.sh; do
  if [ -f "$f" ] && ! grep -qF '/usr/bin/killall coreaudiod' "$f"; then
    bad "$f does not call /usr/bin/killall coreaudiod" "macOS has no /bin/killall; CoreAudio would never reload"
    KILLALL_BAD=1
  fi
done
[ "$KILLALL_BAD" -eq 0 ] && ok "CoreAudio reload uses /usr/bin/killall coreaudiod"

# --------------------------------------------------- 9. build/deploy structure
section 9 "Build vs deploy separation"
if [ ! -f packaging/build-installer.sh ]; then
  src_missing "$ROOT/packaging/build-installer.sh" "installer build script missing"
else
  n=$(grep -c 'flutter build' packaging/build-installer.sh)
  if [ "$n" -ne 1 ]; then
    bad "packaging/build-installer.sh has $n 'flutter build' invocations (expected exactly 1, in the --build-app branch)" "guard it behind --build-app"
  else
    fb_line=$(grep -n 'flutter build' packaging/build-installer.sh | head -1 | cut -d: -f1)
    guard=$(awk -v L="$fb_line" 'NR>=L-40 && NR<L && (/--build-app/ || /BUILD_APP/) {print NR; exit}' packaging/build-installer.sh)
    if [ -n "$guard" ]; then
      ok "flutter build is guarded by --build-app (line $fb_line)"
    else
      bad "flutter build at line $fb_line is not inside a --build-app branch" "only build the app when the user passes --build-app"
    fi
  fi
  grep -qF 'packaging/driver/' packaging/build-installer.sh \
    && bad "build-installer.sh still uses packaging/driver/ (deprecated driver source)" "use dist/r4/$DRIVER_NAME instead" \
    || ok "build-installer.sh does not reference packaging/driver/"
  # R6 H.1/H.2/H.3: the installer must refuse stale apps, re-sign with the
  # explicit release entitlements and assert the helper parent-pid binding.
  for needle in 'helper args parent-pid' '--parent-pid' 'get-task-allow' 'dist/uninstall.sh'; do
    grep -qF -- "$needle" packaging/build-installer.sh \
      && ok "build-installer.sh mentions $needle" \
      || bad "build-installer.sh lost the R6 contract literal: $needle" "restore the release-app checks"
  done
  if grep -qF -- '--preserve-metadata=entitlements' packaging/build-installer.sh; then
    bad "build-installer.sh still preserves entitlements" "sign with --entitlements $ROOT/soundcore-manager/macos/Runner/Release.entitlements"
  else
    ok "build-installer.sh does not preserve entitlements"
  fi
  grep -qF 'target arm64-apple-macos14.0' packaging/build-installer.sh \
    && ok "build-installer.sh compiles the bridge for arm64-apple-macos14.0" \
    || bad "build-installer.sh does not compile the bridge for arm64-apple-macos14.0" "use a single -target arm64-apple-macos14.0 swiftc build"
  if grep -qE 'x86_64-apple-macos|lipo -create' packaging/build-installer.sh; then
    bad "build-installer.sh still builds an x86_64 bridge slice or lipos slices" "compile only arm64-apple-macos14.0 and drop lipo"
  else
    ok "build-installer.sh has no x86_64 bridge compile or lipo -create"
  fi
  grep -qF 'hostArchitectures="arm64"' packaging/build-installer.sh \
    && ok 'build-installer.sh Distribution sets hostArchitectures="arm64"' \
    || bad "build-installer.sh Distribution is not restricted to arm64" 'use hostArchitectures="arm64"'
  grep -qF '<os-version min="14.0"/>' packaging/build-installer.sh \
    && ok 'build-installer.sh Distribution requires macOS 14.0' \
    || bad 'build-installer.sh Distribution does not declare <os-version min="14.0"/>' "set the allowed-os-versions floor to 14.0"
  if grep -qE 'pcm2text_backend_mode|hostArchitectures="arm64,x86_64"|<os-version min="12\.0"' packaging/build-installer.sh; then
    bad "build-installer.sh still contains the pre-MLX backend/arch/OS contract" "remove pcm2text_backend_mode, use arm64 and min 14.0"
  else
    ok "build-installer.sh has no pcm2text_backend_mode or arm64,x86_64/12.0 contract"
  fi
fi
if [ -f packaging/build-driver.sh ]; then
  grep -qF 'ARCHS="arm64"' packaging/build-driver.sh \
    && ok 'build-driver.sh builds ARCHS="arm64"' \
    || bad 'build-driver.sh does not build ARCHS="arm64"' "set ARCHS=\"arm64\" in xcodebuild"
  grep -qF 'MACOSX_DEPLOYMENT_TARGET=14.0' packaging/build-driver.sh \
    && ok "build-driver.sh passes MACOSX_DEPLOYMENT_TARGET=14.0" \
    || bad "build-driver.sh does not pass MACOSX_DEPLOYMENT_TARGET=14.0" "add MACOSX_DEPLOYMENT_TARGET=14.0 to xcodebuild"
  if grep -qF 'ARCHS="arm64 x86_64"' packaging/build-driver.sh; then
    bad "build-driver.sh still builds a universal driver" "build arm64-only"
  else
    ok "build-driver.sh has no universal ARCHS setting"
  fi
fi

fb_total=0
for f in packaging/*.sh bridge/*.sh; do
  [ -f "$f" ] || continue
  [ "$f" = "packaging/verify-r4.sh" ] && continue
  # verify-offline.sh is the developer gate and builds the debug app on purpose;
  # this guard covers the production packaging path, which must only build the
  # release app behind --build-app.
  [ "$f" = "packaging/verify-offline.sh" ] && continue
  # verify-publish-snapshot.sh is the same kind of developer gate: it builds
  # the debug app on purpose, inside a throwaway copy of the tree.
  [ "$f" = "packaging/verify-publish-snapshot.sh" ] && continue
  c=$(grep -c 'flutter build' "$f" 2>/dev/null || true)
  fb_total=$((fb_total + ${c:-0}))
done
[ "$fb_total" -eq 1 ] \
  && ok "exactly one flutter build across packaging/*.sh bridge/*.sh" \
  || bad "$fb_total flutter build invocations across packaging/*.sh bridge/*.sh (expected 1)" "keep the single call inside the --build-app branch"

if [ -f packaging/uninstall.sh ]; then
  hits=$(grep -nE '(^|[^[:alnum:]_])rm[[:space:]]+[^#]*\*' packaging/uninstall.sh || true)
  [ -z "$hits" ] \
    && ok "uninstall.sh has no wildcard rm" \
    || bad "uninstall.sh uses a wildcard rm" "$hits"
else
  src_missing "$ROOT/packaging/uninstall.sh" "new uninstall script"
fi

if [ -f packaging/driver-scripts/preinstall ]; then
  hits=$(grep -nE '(^|[^[:alnum:]_])rm[[:space:]]+[^#]*\*' packaging/driver-scripts/preinstall || true)
  [ -z "$hits" ] \
    && ok "preinstall has no wildcard rm" \
    || bad "preinstall uses a wildcard rm" "$hits"
  if grep -qF 'BlackHole2ch' packaging/driver-scripts/preinstall; then
    bad "preinstall mentions BlackHole2ch (must not touch the upstream 2ch driver)" "remove any glob/name that could match it"
  else
    ok "preinstall does not mention BlackHole2ch"
  fi
  if grep -qE 'rm -R .*LEGACY.*\|\|[[:space:]]*exit 0|rm -R[^;]*\|\|[[:space:]]*true' packaging/driver-scripts/preinstall; then
    bad "preinstall swallows rm failure (must exit 1 so require-scripts aborts the install)" "remove the '|| exit 0' style fallback"
  else
    ok "preinstall does not swallow rm failure"
  fi
fi

# The migration scripts must carry the final identities as literals (they run
# inside the pkg, where product.env is not installed) and must never decide a
# bundle is legacy from its display name.
for f in packaging/driver-scripts/preinstall packaging/uninstall.sh; do
  if [ ! -f "$f" ]; then
    src_missing "$ROOT/$f" "driver install/uninstall script"
    continue
  fi
  missing=0
  for needle in "$DRIVER_NAME" "$DRIVER_BUNDLE_ID" $LEGACY_DRIVER_NAMES $LEGACY_DRIVER_IDS '/usr/bin/plutil'; do
    grep -qF -- "$needle" "$f" || missing=$((missing + 1))
  done
  if [ "$missing" -eq 0 ]; then
    ok "$f pins the new identity, both legacy bundles and /usr/bin/plutil"
  else
    bad "$f is missing $missing identity literal(s) (new driver name/ID, both legacy names/IDs, /usr/bin/plutil)" \
      "the pkg scripts cannot read product.env; keep the final literals in the script"
  fi
  if grep -qF -- 'CFBundleName' "$f"; then
    bad "$f reads CFBundleName (a display name can never identify a legacy bundle)" "use file name + CFBundleIdentifier only"
  else
    ok "$f does not mention CFBundleName"
  fi
done

if [ -f packaging/driver/DEPRECATED.md ]; then
  ok "packaging/driver/DEPRECATED.md exists"
else
  src_missing "$ROOT/packaging/driver/DEPRECATED.md" "mark the old driver directory deprecated"
fi

if [ -f packaging/install-notes.txt ]; then
  grep -qF "$DRIVER_NAME" packaging/install-notes.txt \
    && ok "install-notes.txt mentions $DRIVER_NAME" \
    || bad "install-notes.txt does not mention $DRIVER_NAME" "update the copy in packaging/install-notes.txt"
  grep -qF 'dist/uninstall.sh' packaging/install-notes.txt \
    && ok "install-notes.txt points at dist/uninstall.sh" \
    || bad "install-notes.txt does not point at dist/uninstall.sh" "update the copy in packaging/install-notes.txt"
  legacy_rm=0
  for legacy in $LEGACY_DRIVER_NAMES; do
    if grep -qF "rm -R /Library/Audio/Plug-Ins/HAL/$legacy" packaging/install-notes.txt; then
      legacy_rm=1
    fi
  done
  if [ "$legacy_rm" -eq 1 ]; then
    bad "install-notes.txt still tells users to rm a legacy driver by hand" "point at dist/uninstall.sh --legacy"
  else
    ok "install-notes.txt has no hand-written legacy rm"
  fi
else
  src_missing "$ROOT/packaging/install-notes.txt" "install notes source"
fi

# Every production pkgbuild must state the component relocation policy
# explicitly: BundleIsRelocatable=false in a component plist, passed with
# --component-plist. The macOS default differs across 13.5-26.
pkgbuild_commands() { # <script>; prints one logical line per pkgbuild command
  awk '
    /^[[:space:]]*pkgbuild([[:space:]]|$)/ {
      cmd = $0
      while (cmd ~ /\\[[:space:]]*$/) {
        sub(/\\[[:space:]]*$/, "", cmd)
        if (getline nextline > 0) cmd = cmd " " nextline
      }
      print cmd
    }
  ' "$1"
}

component_plist_template_ok() { # <script>
  local tpl
  tpl="$(awk '/^write_component_plist\(\) \{/{flag=1} flag{print} flag && /^\}$/{exit}' "$1")"
  [ -n "$tpl" ] || return 1
  printf '%s\n' "$tpl" | awk '
    /<plist/ { in_plist=1 }
    in_plist && /<array>[[:space:]]*$/ { seen_array=1 }
    seen_array && /<dict>[[:space:]]*$/ { seen_dict=1 }
    seen_dict && /<\/dict>[[:space:]]*$/ { seen_dict_close=1 }
    seen_dict_close && /<\/array>[[:space:]]*$/ { seen_array_close=1 }
    /<key>BundleIsRelocatable<\/key>/ { reloc_key=1; next }
    reloc_key && /^[[:space:]]*<false\/>[[:space:]]*$/ { reloc_false=1; reloc_key=0 }
    END { exit !(in_plist && seen_array && seen_dict && seen_dict_close && seen_array_close && reloc_false) }
  '
}

for pb_script in packaging/build-driver.sh packaging/build-installer.sh; do
  if [ ! -f "$pb_script" ]; then
    src_missing "$ROOT/$pb_script" "packaging build script"
    continue
  fi
  pb_cmds="$(pkgbuild_commands "$pb_script")"
  if [ -z "$pb_cmds" ]; then
    bad "$pb_script has no pkgbuild invocation" "keep the pkgbuild calls with --component-plist"
  else
    pb_total=0
    pb_missing_plist=0
    pb_component_mode=0
    while IFS= read -r pb_cmd; do
      [ -n "$pb_cmd" ] || continue
      pb_total=$((pb_total + 1))
      printf '%s\n' "$pb_cmd" | grep -F -- '--component-plist' >/dev/null || pb_missing_plist=$((pb_missing_plist + 1))
      if printf '%s\n' "$pb_cmd" | grep -Eq -- '--component([[:space:]]|$)'; then
        pb_component_mode=$((pb_component_mode + 1))
      fi
    done <<< "$pb_cmds"
    if [ "$pb_missing_plist" -eq 0 ] && [ "$pb_component_mode" -eq 0 ]; then
      ok "$pb_script: all $pb_total pkgbuild command(s) pass --component-plist (no --component mode)"
    else
      bad "$pb_script: pkgbuild relocation flags missing ($pb_missing_plist without --component-plist, $pb_component_mode using --component)" "pass --component-plist with BundleIsRelocatable=false"
    fi
  fi
  if component_plist_template_ok "$pb_script"; then
    ok "$pb_script: component plist template is <array><dict> with BundleIsRelocatable=false"
  else
    bad "$pb_script: component plist template is not an <array>-wrapped dict with BundleIsRelocatable=false" "pkgbuild rejects a bare dict; wrap it in <array>"
  fi
done
if [ -f packaging/build-installer.sh ] && grep -qE 'pkgbuild[^#]*--component([[:space:]]|$)' packaging/build-installer.sh; then
  bad "build-installer.sh still uses pkgbuild --component" "use --root + --install-location /Applications + --component-plist"
else
  ok "build-installer.sh has no pkgbuild --component invocation"
fi

# -------------------------------------------------------- 10. stale artifacts
section 10 "No stale artifacts in dist/"
if [ -f "$DIST/SoundcoreWork-Driver.pkg" ]; then
  bad "dist/SoundcoreWork-Driver.pkg still exists (it installs the old driver)" \
    "mkdir -p dist/archive/$(date +%Y%m%d-%H%M%S) && mv dist/SoundcoreWork-Driver.pkg dist/archive/$(date +%Y%m%d-%H%M%S)/"
else
  ok "dist/SoundcoreWork-Driver.pkg is gone"
fi

# Driver bundles/pkgs from a previous name are never allowed next to the
# current outputs: build-driver.sh archives them before building.
STALE_DRIVER_FILES=0
for stale in \
  "$DIST/${LEGACY_DRIVER_NAME_B%.driver}-Driver.pkg" \
  "$DIST/$LEGACY_DRIVER_NAME_B" \
  "$DIST/r4/$LEGACY_DRIVER_NAME_B" \
  "$DIST/r4/${LEGACY_DRIVER_NAME_B%.driver}-Driver.pkg" \
  "$DIST/r4/$LEGACY_DRIVER_NAME_A"; do
  [ -e "$stale" ] || continue
  bad "stale driver artifact in dist/: ${stale#"$ROOT"/}" "rerun ./packaging/build-driver.sh (it archives old-named artifacts)"
  STALE_DRIVER_FILES=1
done
[ "$STALE_DRIVER_FILES" -eq 0 ] && ok "dist/ and dist/r4/ hold no legacy-named driver bundle or driver pkg"

# A previous product name may leave an app bundle and/or one-click installer
# next to the current outputs. They embed the old identity (and old driver), so
# they are never allowed in a release dist.
FOREIGN_OUTPUTS=0
for path in "$DIST"/*.app; do
  [ -d "$path" ] || continue
  base="$(basename "$path")"
  [ "$base" = "$APP_NAME" ] && continue
  bad "unexpected app bundle in dist/: $base" "move it to dist/archive/ or rerun ./packaging/build-driver.sh"
  FOREIGN_OUTPUTS=1
done
for path in "$DIST"/*-Installer.pkg; do
  [ -f "$path" ] || continue
  base="$(basename "$path")"
  [ "$base" = "$INSTALLER_NAME" ] && continue
  bad "unexpected one-click installer in dist/: $base" "move it to dist/archive/ or rerun ./packaging/build-driver.sh"
  FOREIGN_OUTPUTS=1
done
[ "$FOREIGN_OUTPUTS" -eq 0 ] \
  && ok "dist/ contains no app bundle or one-click installer from a previous name"

# ------------------------------------------------------- 11. one-click pkg
section 11 "One-click installer payload"
PRODUCT_TMP=""
PRODUCT_EXPAND=""
if [ ! -f "$ONE_CLICK" ]; then
  optional_artifact "$ONE_CLICK" "deployment stage: ./packaging/build-installer.sh --build-app"
else
  # `pkgutil --payload-files` on a product archive lists only its first embedded
  # component, so expand the product (with payloads) and read every component.
  PRODUCT_TMP=$(mk_tmp)
  PRODUCT_EXPAND="$PRODUCT_TMP/x"
  if ! pkgutil --expand-full "$ONE_CLICK" "$PRODUCT_EXPAND" 2>/dev/null; then
    bad "cannot expand dist/$INSTALLER_NAME" "rebuild it with packaging/build-installer.sh"
    PRODUCT_EXPAND=""
  else
    payload=$(pkgutil --payload-files "$ONE_CLICK" 2>/dev/null || true)
    printf '%s\n' "$payload" | grep -qF "HAL/$DRIVER_NAME" \
      && ok "installer's first component installs HAL/$DRIVER_NAME" \
      || bad "installer's first component has no HAL/$DRIVER_NAME" "rebuild: ./packaging/build-installer.sh --build-app"
    legacy_payload=0
    for legacy in $LEGACY_DRIVER_NAMES; do
      if printf '%s\n' "$payload" | grep -qF "$legacy"; then
        legacy_payload=1
      fi
    done
    if [ "$legacy_payload" -eq 1 ]; then
      bad "installer still installs a legacy driver bundle" \
        "mkdir -p dist/archive/$(date +%Y%m%d-%H%M%S) && mv \"$ONE_CLICK\" dist/archive/$(date +%Y%m%d-%H%M%S)/"
    else
      ok "installer's first component has no legacy driver bundle"
    fi
    printf '%s\n' "$payload" | grep -qF 'BlackHole2ch' \
      && bad "installer installs BlackHole2ch" "rebuild without the upstream driver" \
      || ok "installer's first component has no BlackHole2ch"
    for id in "$BUNDLE_ID" "$APP_BUNDLE_ID"; do
      grep -qF "pkg-ref id=\"$id\"" "$PRODUCT_EXPAND/Distribution" \
        && ok "installer Distribution references $id" \
        || bad "installer Distribution does not reference $id" "rebuild it with packaging/build-installer.sh"
    done
    if grep -qF 'hostArchitectures="arm64"' "$PRODUCT_EXPAND/Distribution" \
       && ! grep -qF 'x86_64' "$PRODUCT_EXPAND/Distribution"; then
      ok 'installer Distribution restricts hostArchitectures to arm64 (no x86_64)'
    else
      gate 2 "installer Distribution does not declare hostArchitectures=arm64 only" "rebuild with ./packaging/build-installer.sh --build-app"
    fi
    if grep -qF '<os-version min="14.0"/>' "$PRODUCT_EXPAND/Distribution"; then
      ok 'installer Distribution requires macOS 14.0 (<os-version min="14.0"/>)'
    else
      gate 2 'installer Distribution does not require macOS 14.0 (<os-version min="14.0"/>)' "rebuild with ./packaging/build-installer.sh --build-app"
    fi
    app_bom=$(lsbom -f "$PRODUCT_EXPAND/app.pkg/Bom" 2>/dev/null || true)
    printf '%s\n' "$app_bom" | grep -qF "$APP_NAME/Contents/Resources/pcm2blackhole" \
      && ok "installer app component installs the embedded bridge" \
      || bad "installer app component does not install Contents/Resources/pcm2blackhole" "rebuild it with packaging/build-installer.sh"
    if printf '%s\n' "$app_bom" | grep -qF "$APP_NAME/Contents/Resources/pcm2text"; then
      ok "installer app component installs the embedded transcription helper"
    else
      gate 2 "installer app component does not install Contents/Resources/pcm2text" "rebuild it with packaging/build-installer.sh"
    fi
    for sidecar in Cmlx.framework libswiftCompatibilitySpan.dylib; do
      if printf '%s\n' "$app_bom" | grep -qF "$APP_NAME/Contents/Resources/pcm2text-libs/$sidecar"; then
        ok "installer app component installs $sidecar"
      else
        gate 2 "installer app component does not install pcm2text-libs/$sidecar" "rebuild it with packaging/build-installer.sh --build-app"
      fi
    done
    drv_bom=$(lsbom -f "$PRODUCT_EXPAND/driver.pkg/Bom" 2>/dev/null || true)
    printf '%s\n' "$drv_bom" | grep -qF "HAL/$DRIVER_NAME" \
      && ok "installer driver component installs HAL/$DRIVER_NAME" \
      || bad "installer driver component has no HAL/$DRIVER_NAME" "rebuild it with packaging/build-installer.sh"
    legacy_id=0
    for legacy in $LEGACY_DRIVER_IDS; do
      if grep -qF "identifier=\"$legacy\"" "$PRODUCT_EXPAND/driver.pkg/PackageInfo" 2>/dev/null; then
        legacy_id=1
      fi
    done
    if [ "$legacy_id" -eq 1 ]; then
      bad "installer driver component carries a legacy driver identifier" "rebuild it with packaging/build-installer.sh"
    else
      ok "installer driver component has no legacy identifier"
    fi
    for comp in driver app; do
      comp_info="$PRODUCT_EXPAND/$comp.pkg/PackageInfo"
      if grep -qF 'relocatable="false"' "$comp_info" 2>/dev/null; then
        ok "installer $comp.pkg PackageInfo declares relocatable=false"
      else
        gate 2 "installer $comp.pkg is missing relocatable=false in PackageInfo" "rebuild with --component-plist BundleIsRelocatable=false"
      fi
      if [ -n "$EXPECTED_VERSION" ] && [ -n "$EXPECTED_BUILD_NUMBER" ]; then
        if grep -qF "version=\"$EXPECTED_VERSION\"" "$comp_info" 2>/dev/null \
           && grep -qF "CFBundleShortVersionString=\"$EXPECTED_VERSION\"" "$comp_info" 2>/dev/null \
           && grep -qF "CFBundleVersion=\"$EXPECTED_BUILD_NUMBER\"" "$comp_info" 2>/dev/null; then
          ok "installer $comp.pkg version/build matches $EXPECTED_VERSION+$EXPECTED_BUILD_NUMBER"
        else
          gate 2 "installer $comp.pkg version/build does not match $EXPECTED_VERSION+$EXPECTED_BUILD_NUMBER" "rebuild with ./packaging/build-installer.sh --build-app"
        fi
      else
        skip "installer $comp.pkg version check skipped (expected version unknown)"
      fi
    done
    if [ -n "$EXPECTED_VERSION" ]; then
      for id in "$BUNDLE_ID" "$APP_BUNDLE_ID"; do
        if grep -qF "pkg-ref id=\"$id\" version=\"$EXPECTED_VERSION\"" "$PRODUCT_EXPAND/Distribution" 2>/dev/null; then
          ok "installer Distribution pkg-ref $id carries version $EXPECTED_VERSION"
        else
          gate 2 "installer Distribution pkg-ref $id does not carry version $EXPECTED_VERSION" "rebuild with ./packaging/build-installer.sh --build-app"
        fi
      done
    fi
  fi
fi

# ------------------------------------------------------- 12. driver artifact
section 12 "dist/r4/$DRIVER_NAME"
if [ ! -d "$DRIVER" ]; then
  if r4_optional; then
    skip "dist/r4/$DRIVER_NAME absent; manifest driver_source=$(manifest_field driver_source) (not this build)"
  else
    artifact_missing "$DRIVER" "run ./packaging/build-driver.sh"
  fi
else
  PLIST="$DRIVER/Contents/Info.plist"
  if [ ! -f "$PLIST" ]; then
    bad "$DRIVER_NAME has no Contents/Info.plist" "rerun ./packaging/build-driver.sh"
  else
    [ "$(plutil -extract CFBundleIdentifier raw -o - "$PLIST" 2>/dev/null)" = "$BUNDLE_ID" ] \
      && ok "CFBundleIdentifier = $BUNDLE_ID" \
      || bad "CFBundleIdentifier != $BUNDLE_ID" "rerun ./packaging/build-driver.sh"
    [ "$(plutil -extract CFBundleName raw -o - "$PLIST" 2>/dev/null)" = "$DRIVER_CFBUNDLE_NAME" ] \
      && ok "CFBundleName = $DRIVER_CFBUNDLE_NAME" \
      || bad "CFBundleName != $DRIVER_CFBUNDLE_NAME" "rerun ./packaging/build-driver.sh"
    # plutil may print an extraction error to STDOUT (macOS 14/15) and exit
    # non-zero; only a zero exit yields a value.
    EXEC_NAME="$(plutil -extract CFBundleExecutable raw -o - "$PLIST" 2>/dev/null)" || EXEC_NAME=""
    [ "$EXEC_NAME" = "$DRIVER_EXECUTABLE" ] \
      && ok "CFBundleExecutable = $DRIVER_EXECUTABLE" \
      || bad "CFBundleExecutable != $DRIVER_EXECUTABLE" "rerun ./packaging/build-driver.sh"
    if [ -n "$EXPECTED_VERSION" ] && [ -n "$EXPECTED_BUILD_NUMBER" ]; then
      [ "$(plutil -extract CFBundleShortVersionString raw -o - "$PLIST" 2>/dev/null)" = "$EXPECTED_VERSION" ] \
        && ok "CFBundleShortVersionString = $EXPECTED_VERSION" \
        || bad "CFBundleShortVersionString != $EXPECTED_VERSION" "rerun ./packaging/build-driver.sh (version follows soundcore-manager/pubspec.yaml)"
      [ "$(plutil -extract CFBundleVersion raw -o - "$PLIST" 2>/dev/null)" = "$EXPECTED_BUILD_NUMBER" ] \
        && ok "CFBundleVersion = $EXPECTED_BUILD_NUMBER" \
        || bad "CFBundleVersion != $EXPECTED_BUILD_NUMBER" "rerun ./packaging/build-driver.sh (version follows soundcore-manager/pubspec.yaml)"
    else
      skip "driver version check skipped (expected version unknown)"
    fi
    MACOS="$DRIVER/Contents/MacOS"
    macos_files=$(find "$MACOS" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')
    only=$(find "$MACOS" -mindepth 1 -maxdepth 1 -exec basename {} \; 2>/dev/null)
    [ "$macos_files" = "1" ] && [ "$only" = "$EXEC_NAME" ] \
      && ok "Contents/MacOS has exactly one file matching CFBundleExecutable" \
      || bad "Contents/MacOS holds $macos_files file(s) ($only); expected only $EXEC_NAME" "rerun ./packaging/build-driver.sh"
    EXEC="$MACOS/$EXEC_NAME"
    [ -x "$EXEC" ] \
      && ok "$EXEC_NAME is executable" \
      || bad "$EXEC_NAME is missing or not executable" "rerun ./packaging/build-driver.sh"
    archs=$(lipo -archs "$EXEC" 2>/dev/null)
    archs_norm="$(printf '%s' "$archs" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')"
    if [ "$archs_norm" = "arm64" ]; then
      ok "lipo -archs: $archs (arm64-only)"
    elif printf '%s' "$archs_norm" | grep -q 'x86_64'; then
      bad "driver is not arm64-only (lipo -archs: ${archs_norm:-empty})" "build with ARCHS=\"arm64\" ONLY_ACTIVE_ARCH=NO"
    else
      bad "arm64 slice missing (lipo -archs: ${archs_norm:-empty})" "build with ARCHS=\"arm64\" ONLY_ACTIVE_ARCH=NO"
    fi
    driver_minos="$(vtool -show-build "$EXEC" 2>/dev/null | awk '
      $1 == "platform" { in_macos = ($2 == "MACOS"); next }
      $1 == "minos" && in_macos { print $2; exit }
    ')"
    if [ "$driver_minos" = "14.0" ]; then
      ok "driver minos == 14.0"
    else
      bad "driver minos is '${driver_minos:-unknown}', expected 14.0" "build with MACOSX_DEPLOYMENT_TARGET=14.0"
    fi
    driver_min_sys="$(plutil -extract LSMinimumSystemVersion raw -o - "$PLIST" 2>/dev/null)" || driver_min_sys=""
    if [ "$driver_min_sys" = "14.0" ]; then
      ok "driver LSMinimumSystemVersion = 14.0"
    else
      bad "driver LSMinimumSystemVersion is not 14.0" "rebuild with MACOSX_DEPLOYMENT_TARGET=14.0"
    fi
    if out=$(codesign --verify --deep --strict "$DRIVER" 2>&1); then
      ok "codesign --verify --deep --strict"
    else
      bad "codesign --verify failed" "$out"
    fi
    RESOURCES="$DRIVER/Contents/Resources"
    [ -f "$RESOURCES/LICENSE" ] \
      && ok "Contents/Resources/LICENSE present (GPL-3.0-only)" \
      || bad "Contents/Resources/LICENSE missing" "rerun ./packaging/build-driver.sh"
    [ -f "$RESOURCES/NOTICE" ] \
      && ok "Contents/Resources/NOTICE present (GPL modification notice)" \
      || bad "Contents/Resources/NOTICE missing" "rerun ./packaging/build-driver.sh"
    s=$(strings -a "$EXEC" 2>/dev/null)
    printf '%s' "$s" | grep -F "$DEVICE_NAME" >/dev/null \
      && ok "binary contains \"$DEVICE_NAME\"" \
      || bad "binary does not contain \"$DEVICE_NAME\"" "rebuild; check kDriver_Name in BlackHole.c"
    printf '%s' "$s" | grep -F "$BUNDLE_ID" >/dev/null \
      && ok "binary contains $BUNDLE_ID" \
      || bad "binary does not contain the plug-in identifier $BUNDLE_ID" "rebuild; check kPlugIn_BundleID in BlackHole.c"
    if printf '%s' "$s" | grep -F 'Anker Mic' >/dev/null; then
      bad 'binary still contains the legacy name "Anker Mic"' "rebuild after fixing kDriver_Name"
    else
      ok 'binary has no legacy "Anker Mic" string'
    fi
    if find "$DRIVER" -name '._*' | grep -q .; then
      bad "AppleDouble (._*) files inside $DRIVER_NAME" "rerun ./packaging/build-driver.sh (strips detritus before signing)"
    else
      ok "no AppleDouble files in $DRIVER_NAME"
    fi
  fi
fi

# AppleDouble entries come from the OS provenance xattr pkgbuild encodes; a
# paired entry whose target carries only com.apple.provenance is expected and
# not a problem. Orphans, missing targets, unreadable xattrs or any extra
# attribute are defects.
check_pkg_appledouble() { # <pkg> <label>
  local pkg="$1" label="$2" payload ads ad rel base target attrs exp bad_entries=0
  payload="$(pkgutil --payload-files "$pkg" 2>/dev/null || true)"
  ads="$(printf '%s\n' "$payload" | grep -E '(^|/)\._' || true)"
  if [ -z "$ads" ]; then
    ok "$label has no AppleDouble entries"
    return 0
  fi
  exp="$(mk_tmp)"
  if ! pkgutil --expand-full "$pkg" "$exp/x" >/dev/null 2>&1; then
    bad "cannot expand $label to inspect AppleDouble entries" "rerun ./packaging/build-driver.sh"
    rm -rf "$exp"
    return 0
  fi
  while IFS= read -r ad; do
    [ -n "$ad" ] || continue
    rel="$ad"
    case "$rel" in ./*) rel="${rel#./}" ;; esac
    base="$(dirname "./$rel")/$(basename "$rel" | cut -c3-)"
    base="${base#./}"
    if ! printf '%s\n' "$payload" | sed 's|^\./||' | grep -xF -- "$base" >/dev/null; then
      echo "      orphan AppleDouble entry: $ad" >&2
      bad_entries=$((bad_entries + 1))
      continue
    fi
    target="$exp/x/Payload/$base"
    if [ ! -e "$target" ]; then
      echo "      paired file missing after expand: $base" >&2
      bad_entries=$((bad_entries + 1))
      continue
    fi
    if ! attrs="$(xattr "$target" 2>/dev/null)"; then
      echo "      cannot read xattrs of $base" >&2
      bad_entries=$((bad_entries + 1))
      continue
    fi
    attrs="$(printf '%s\n' "$attrs" | grep -v '^$' | LC_ALL=C sort | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
    if [ "$attrs" != "com.apple.provenance" ]; then
      echo "      unexpected xattrs on $base: '${attrs}'" >&2
      bad_entries=$((bad_entries + 1))
    fi
  done <<< "$ads"
  if [ "$bad_entries" -eq 0 ]; then
    ok "$label AppleDouble entries are paired and carry only the system com.apple.provenance xattr"
  else
    bad "$label has $bad_entries AppleDouble problem(s)" "rerun ./packaging/build-driver.sh"
  fi
  rm -rf "$exp"
  return 0
}

# ---------------------------------------------------- pcm2text helper checks
# The local transcription helper (engine/ -> packaging/build-engine.sh) ships
# as Contents/Resources/pcm2text: an arm64-only Mach-O executable, ad-hoc
# signed, built for macOS 14.0 (minos == 14.0), linking only system libraries
# plus @rpath/Cmlx.framework/Versions/A/Cmlx and
# @rpath/libswiftCompatibilitySpan.dylib through the single
# @executable_path/pcm2text-libs rpath. Its sidecars ship in
# Contents/Resources/pcm2text-libs/{Cmlx.framework,libswiftCompatibilitySpan.dylib}.
# It must carry the stable lifecycle/auth markers and must never carry the
# offline test stub markers or XKCP/Keccak/Kangaroo/FIPS202 symbols.
PCM2TEXT_MARKERS=(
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
PCM2TEXT_FORBIDDEN_MARKERS=(
  'PCM2TEXT_STUB_'
  'stub['
  'transcribe.cpp'
  'transcribe_abi'
  'libtranscribe.dylib'
  'libggml'
  'silero_vad'
  'prebuilt-dlopen'
)
PCM2TEXT_SIDECAR_ALL=(Cmlx.framework libswiftCompatibilitySpan.dylib)
PCM2TEXT_CMLX_FRAMEWORK=Cmlx.framework
PCM2TEXT_SPAN_DYLIB=libswiftCompatibilitySpan.dylib
PCM2TEXT_CMLX_INSTALL_NAME='@rpath/Cmlx.framework/Versions/A/Cmlx'
PCM2TEXT_HELPER_RPATH='@executable_path/pcm2text-libs'
PCM2TEXT_SYMBOL_PATTERN='XKCP|Keccak|Kangaroo|FIPS202'

pcm2text_minos_pairs() { # <binary>; prints "<arch> <minos>" per macOS slice ("default" for single-arch)
  vtool -show-build "$1" 2>/dev/null | awk '
    /\(architecture [^)]+\):/ {
      line = $0
      sub(/.*\(architecture /, "", line)
      sub(/\):.*/, "", line)
      arch = line
      next
    }
    /platform[[:space:]]+MACOS/ && /minos[[:space:]]+/ {
      line = $0
      sub(/.*minos[[:space:]]+/, "", line)
      sub(/[;[:space:]].*/, "", line)
      if (line != "") {
        print (arch == "" ? "default" : arch), line
        arch = ""
      }
      in_macos = 0
      next
    }
    $1 == "platform" {
      in_macos = ($2 == "MACOS")
      next
    }
    $1 == "minos" && in_macos {
      print (arch == "" ? "default" : arch), $2
      in_macos = 0
    }
  '
}

pcm2text_arch_minos() { # <binary> <arch>
  local bin="$1" arch="$2" pairs value
  pairs="$(pcm2text_minos_pairs "$bin")"
  value="$(printf '%s\n' "$pairs" | awk -v a="$arch" '$1 == a { print $2; exit }')"
  if [ -z "$value" ]; then
    value="$(printf '%s\n' "$pairs" | awk '$1 == "default" { print $2; exit }')"
  fi
  [ -n "$value" ] || return 1
  printf '%s\n' "$value"
  return 0
}

pcm2text_version_le() { # <version> <max-version>
  awk -v a="$1" -v b="$2" 'BEGIN {
    if (a == "" || b == "") exit 1
    n = split(a, x, ".")
    m = split(b, y, ".")
    for (i = 1; i <= 3; i++) {
      xv = (i <= n) ? x[i] + 0 : 0
      yv = (i <= m) ? y[i] + 0 : 0
      if (xv < yv) exit 0
      if (xv > yv) exit 1
    }
    exit 0
  }'
}

pcm2text_check_minos() { # <binary> <arch>...; every listed slice must be minos 14.0
  local bin="$1" arch pairs version missing="" wrong=""
  shift
  pairs="$(pcm2text_minos_pairs "$bin")"
  if [ -z "$pairs" ]; then
    printf 'vtool -show-build reported no minos\n'
    return 1
  fi
  for arch in "$@"; do
    version="$(printf '%s\n' "$pairs" | awk -v a="$arch" '$1 == a { print $2; exit }')"
    if [ -z "$version" ]; then
      version="$(printf '%s\n' "$pairs" | awk '$1 == "default" { print $2; exit }')"
    fi
    if [ -z "$version" ]; then
      missing="$missing $arch"
      continue
    fi
    if [ "$version" != "14.0" ]; then
      wrong="$wrong $arch=$version"
    fi
  done
  if [ -n "$missing" ]; then
    printf 'missing minos for slice(s):%s\n' "$missing"
    return 1
  fi
  if [ -n "$wrong" ]; then
    printf 'minos is not 14.0:%s\n' "$wrong"
    return 1
  fi
  return 0
}

pcm2text_check_span_minos() { # <binary>; arm64 slice must not require macOS > 14.0
  local bin="$1" version
  version="$(pcm2text_arch_minos "$bin" arm64)" || {
    printf 'missing minos for slice: arm64\n'
    return 1
  }
  if ! pcm2text_version_le "$version" 14.0; then
    printf 'minos exceeds 14.0: arm64=%s\n' "$version"
    return 1
  fi
  return 0
}

pcm2text_normalize_archs() {
  printf '%s' "$1" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'
}

pcm2text_check_arm64_only() { # <binary>
  local bin="$1" raw norm
  if ! raw="$(lipo -archs "$bin" 2>&1)"; then
    printf 'lipo -archs failed: %s\n' "$raw"
    return 1
  fi
  norm="$(pcm2text_normalize_archs "$raw")"
  case " $norm " in
    *" x86_64 "*) printf 'x86_64 slice present (must be arm64-only): %s\n' "${norm:-<empty>}"; return 1 ;;
  esac
  if [ "$norm" != "arm64" ]; then
    printf 'expected only arm64 slice (lipo -archs: %s)\n' "${norm:-<empty>}"
    return 1
  fi
  return 0
}

pcm2text_check_has_arm64() { # <binary>
  local bin="$1" raw norm
  if ! raw="$(lipo -archs "$bin" 2>&1)"; then
    printf 'lipo -archs failed: %s\n' "$raw"
    return 1
  fi
  norm="$(pcm2text_normalize_archs "$raw")"
  case " $norm " in
    *" arm64 "*) return 0 ;;
  esac
  printf 'arm64 slice missing (lipo -archs: %s)\n' "${norm:-<empty>}"
  return 1
}

pcm2text_rpaths() { # <binary>; prints one LC_RPATH path per line
  otool -l "$1" 2>/dev/null | awk '/LC_RPATH/{f=1;next} f&&/ path /{print $2;f=0}'
}

pcm2text_check_rpaths() { # <binary> <main|sidecar>
  local bin="$1" mode="$2" rpaths p bad="" count=0
  rpaths="$(pcm2text_rpaths "$bin")"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    count=$((count + 1))
    if [ "$mode" = "main" ]; then
      if [ "$p" != "$PCM2TEXT_HELPER_RPATH" ]; then
        bad="$bad $p"
      fi
    else
      case "$p" in
        /*) bad="$bad $p" ;;
      esac
    fi
  done <<< "$rpaths"
  if [ "$mode" = "main" ]; then
    if [ "$count" -eq 0 ]; then
      printf 'missing rpath %s\n' "$PCM2TEXT_HELPER_RPATH"
      return 1
    fi
    if [ -n "$bad" ]; then
      printf 'unexpected rpath(s):%s\n' "$bad"
      return 1
    fi
    if [ "$count" -ne 1 ]; then
      printf 'duplicate rpath %s\n' "$PCM2TEXT_HELPER_RPATH"
      return 1
    fi
  elif [ -n "$bad" ]; then
    printf 'build-machine rpath(s):%s\n' "$bad"
    return 1
  fi
  return 0
}

pcm2text_otool_deps() { # <binary>; prints one dependency path per line
  otool -L "$1" 2>/dev/null | awk '
    /^[[:space:]]+/ {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      sub(/ \(compatibility version .*$/, "", line)
      sub(/ \(current version .*$/, "", line)
      if (line != "") print line
    }
  '
}

pcm2text_check_otool() { # <binary> <main|cmlx|dylib>
  local bin="$1" mode="$2" deps dep bad="" count=0 seen_cmlx=0 seen_span=0 missing=""
  deps="$(pcm2text_otool_deps "$bin")"
  if [ -z "$deps" ]; then
    printf 'otool -L listed no dependencies\n'
    return 1
  fi
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    count=$((count + 1))
    case "$dep" in
      /usr/lib/*|/System/Library/Frameworks/*|/System/Library/PrivateFrameworks/*) continue ;;
    esac
    if [ "$mode" = "main" ]; then
      case "$dep" in
        @rpath/Cmlx.framework/Versions/A/Cmlx|@executable_path/pcm2text-libs/Cmlx.framework/Versions/A/Cmlx)
          seen_cmlx=1
          continue
          ;;
        @rpath/libswiftCompatibilitySpan.dylib|@executable_path/pcm2text-libs/libswiftCompatibilitySpan.dylib)
          seen_span=1
          continue
          ;;
      esac
    else
      case "$mode:$dep" in
        "cmlx:$PCM2TEXT_CMLX_INSTALL_NAME"|"dylib:@rpath/$PCM2TEXT_SPAN_DYLIB") continue ;;
      esac
    fi
    bad="$bad $dep"
  done <<< "$deps"
  if [ "$count" -eq 0 ]; then
    printf 'otool -L listed no dependencies\n'
    return 1
  fi
  if [ -n "$bad" ]; then
    printf 'non-system dependencies:%s\n' "$bad"
    return 1
  fi
  if [ "$mode" = "main" ]; then
    [ "$seen_cmlx" -eq 1 ] || missing="$missing Cmlx.framework/Versions/A/Cmlx"
    [ "$seen_span" -eq 1 ] || missing="$missing libswiftCompatibilitySpan.dylib"
    if [ -n "$missing" ]; then
      printf 'missing required dependency:%s\n' "$missing"
      return 1
    fi
  fi
  return 0
}

pcm2text_check_install_name() { # <binary> <expected>
  local id
  id="$(otool -D "$1" 2>/dev/null | sed -n '2p')"
  if [ "$id" != "$2" ]; then
    printf 'install name %s != %s\n' "${id:-<empty>}" "$2"
    return 1
  fi
  return 0
}

pcm2text_check_symbols() { # <binary>
  local bin="$1" all hits
  if ! all="$(nm -a "$bin" 2>&1)"; then
    printf 'nm failed: %s\n' "$(printf '%s' "$all" | head -n 1)"
    return 1
  fi
  if [ -z "$all" ] || printf '%s\n' "$all" | grep -q 'no symbols'; then
    printf 'nm reported no symbols\n'
    return 1
  fi
  hits="$(printf '%s\n' "$all" | grep -Ei "$PCM2TEXT_SYMBOL_PATTERN" | head -n 3 || true)"
  if [ -n "$hits" ]; then
    printf 'forbidden XKCP/Keccak/Kangaroo/FIPS202 symbol(s): %s\n' "$(printf '%s' "$hits" | tr '\n' ' ')"
    return 1
  fi
  return 0
}

pcm2text_check_build_paths() { # <binary>
  local bin="$1" all hits
  if ! all="$(nm -a "$bin" 2>&1)"; then
    printf 'nm failed: %s\n' "$(printf '%s' "$all" | head -n 1)"
    return 1
  fi
  hits="$(printf '%s\n' "$all" | awk -v home="${HOME:-}" -v pwd="${PWD:-}" '
    (home != "" && index($0, home "/") > 0) ||
    (pwd != "" && index($0, pwd "/") > 0) ||
    $0 ~ / (SO|OSO) \// { print }
  ' | head -n 3)"
  if [ -n "$hits" ]; then
    printf 'build-host absolute path(s) in symbols: %s\n' "$(printf '%s' "$hits" | tr '\n' ' ')"
    return 1
  fi
  return 0
}

pcm2text_check_strings() { # <binary>
  local bin="$1" all marker
  all="$(strings -a "$bin" 2>/dev/null || true)"
  for marker in "${PCM2TEXT_MARKERS[@]}"; do
    if ! printf '%s' "$all" | grep -F -- "$marker" >/dev/null; then
      printf "missing marker '%s'\n" "$marker"
      return 1
    fi
  done
  for marker in "${PCM2TEXT_FORBIDDEN_MARKERS[@]}"; do
    if printf '%s' "$all" | grep -F -- "$marker" >/dev/null; then
      printf "contains forbidden marker '%s'\n" "$marker"
      return 1
    fi
  done
  return 0
}

pcm2text_framework_binary() { # <framework-dir>
  local fw="$1"
  if [ -f "$fw/Versions/A/Cmlx" ]; then
    printf '%s\n' "$fw/Versions/A/Cmlx"
    return 0
  fi
  if [ -f "$fw/Cmlx" ]; then
    printf '%s\n' "$fw/Cmlx"
    return 0
  fi
  return 1
}

pcm2text_framework_metallib() { # <framework-dir>
  local fw="$1"
  if [ -s "$fw/Versions/A/Resources/default.metallib" ]; then
    printf '%s\n' "$fw/Versions/A/Resources/default.metallib"
    return 0
  fi
  if [ -s "$fw/Resources/default.metallib" ]; then
    printf '%s\n' "$fw/Resources/default.metallib"
    return 0
  fi
  return 1
}

pcm2text_check_framework_layout() { # <framework-dir>
  local fw="$1" p problems=""
  [ -d "$fw" ] || { printf 'framework directory missing\n'; return 1; }
  if [ ! -f "$fw/Info.plist" ] && [ ! -f "$fw/Versions/A/Resources/Info.plist" ]; then
    problems="$problems missing:Info.plist"
  fi
  if ! pcm2text_framework_metallib "$fw" >/dev/null; then
    problems="$problems missing:Resources/default.metallib"
  fi
  for p in Headers Modules PrivateHeaders; do
    if [ -e "$fw/$p" ] || [ -e "$fw/Versions/A/$p" ]; then
      problems="$problems present:$p"
    fi
  done
  if [ -n "$problems" ]; then
    printf 'framework layout problems:%s\n' "$problems"
    return 1
  fi
  return 0
}

pcm2text_libs_entry_matches() { # <path-a> <path-b>
  local a="$1" b="$2"
  if [ -f "$a" ] && [ -f "$b" ] && [ ! -d "$a" ] && [ ! -d "$b" ]; then
    cmp -s "$a" "$b"
    return $?
  fi
  if [ -d "$a" ] && [ -d "$b" ]; then
    diff -rq "$a" "$b" >/dev/null 2>&1
    return $?
  fi
  return 1
}

pcm2text_report_failure() { # <label> <severity> <message> <hint>
  local label="$1" severity="$2" msg="$3" hint="$4"
  if [ "$severity" = "payload" ]; then
    gate 2 "$label $msg" "$hint"
  else
    bad "$label $msg" "$hint"
  fi
}

check_pcm2text_binary() { # <path> <label> [dist|payload]
  local bin="$1" label="$2" severity="${3:-dist}" hint out problem
  if [ "$severity" = "payload" ]; then
    hint="rebuild with ./packaging/build-installer.sh --build-app"
  else
    hint="run ./packaging/build-engine.sh"
  fi
  if [ ! -f "$bin" ]; then
    pcm2text_report_failure "$label" "$severity" "is missing" "$hint"
    return 0
  fi
  if [ -x "$bin" ]; then
    ok "$label is executable"
  else
    pcm2text_report_failure "$label" "$severity" "is not executable" "$hint"
  fi
  if problem="$(pcm2text_check_arm64_only "$bin")"; then
    ok "$label is arm64-only"
  else
    pcm2text_report_failure "$label" "$severity" "failed the arm64-only architecture check ($problem)" "$hint"
  fi
  if out="$(codesign --verify --strict "$bin" 2>&1)"; then
    ok "$label codesign --verify --strict"
  else
    pcm2text_report_failure "$label" "$severity" "fails codesign --verify --strict" "$out"
  fi
  out="$(codesign -dv --verbose=2 "$bin" 2>&1 || true)"
  if printf '%s' "$out" | grep -qF 'Signature=adhoc'; then
    ok "$label is ad-hoc signed"
  else
    pcm2text_report_failure "$label" "$severity" "is not ad-hoc signed" "$hint"
  fi
  if problem="$(pcm2text_check_minos "$bin" arm64)"; then
    ok "$label minos == 14.0 (arm64)"
  else
    pcm2text_report_failure "$label" "$severity" "failed the minos == 14.0 check ($problem)" "$hint"
  fi
  if problem="$(pcm2text_check_rpaths "$bin" main)"; then
    ok "$label has only rpath $PCM2TEXT_HELPER_RPATH"
  else
    pcm2text_report_failure "$label" "$severity" "failed the rpath check ($problem)" "$hint"
  fi
  if problem="$(pcm2text_check_otool "$bin" main)"; then
    ok "$label links only system libraries and @rpath sidecars (otool -L)"
  else
    pcm2text_report_failure "$label" "$severity" "failed the otool -L check ($problem)" "$hint"
  fi
  if problem="$(pcm2text_check_symbols "$bin")"; then
    ok "$label has no XKCP/Keccak/Kangaroo/FIPS202 symbols (nm)"
  else
    pcm2text_report_failure "$label" "$severity" "failed the symbol check ($problem)" "$hint"
  fi
  if problem="$(pcm2text_check_build_paths "$bin")"; then
    ok "$label has no build-host absolute symbol paths (nm -a)"
  else
    pcm2text_report_failure "$label" "$severity" "failed the build-path check ($problem)" "$hint"
  fi
  if problem="$(pcm2text_check_strings "$bin")"; then
    ok "$label carries the required pcm2text markers (no stub markers)"
  else
    pcm2text_report_failure "$label" "$severity" "failed the marker check ($problem)" "$hint"
  fi
  return 0
}

check_pcm2text_framework() { # <framework-dir> <label> [dist|payload]
  local fw="$1" label="$2" severity="${3:-dist}" hint bin out problem
  if [ "$severity" = "payload" ]; then
    hint="rebuild with ./packaging/build-installer.sh --build-app"
  else
    hint="run ./packaging/build-engine.sh"
  fi
  if [ ! -d "$fw" ] || [ -L "$fw" ]; then
    pcm2text_report_failure "$label" "$severity" "is missing" "$hint"
    return 0
  fi
  if problem="$(pcm2text_check_framework_layout "$fw")"; then
    ok "$label keeps Info.plist and Resources/default.metallib; Headers/Modules removed"
  else
    pcm2text_report_failure "$label" "$severity" "failed the framework layout check ($problem)" "$hint"
  fi
  bin="$(pcm2text_framework_binary "$fw")" || {
    pcm2text_report_failure "$label" "$severity" "has no Cmlx binary" "$hint"
    return 0
  }
  if out="$(codesign --verify --strict "$fw" 2>&1)"; then
    ok "$label codesign --verify --strict"
  else
    pcm2text_report_failure "$label" "$severity" "fails codesign --verify --strict" "$out"
  fi
  out="$(codesign -dv --verbose=2 "$fw" 2>&1 || true)"
  if printf '%s' "$out" | grep -qF 'Signature=adhoc'; then
    ok "$label is ad-hoc signed"
  else
    pcm2text_report_failure "$label" "$severity" "is not ad-hoc signed" "$hint"
  fi
  if problem="$(pcm2text_check_arm64_only "$bin")"; then
    ok "$label binary is arm64-only"
  else
    pcm2text_report_failure "$label" "$severity" "failed the arm64-only architecture check ($problem)" "$hint"
  fi
  if problem="$(pcm2text_check_minos "$bin" arm64)"; then
    ok "$label minos == 14.0 (arm64)"
  else
    pcm2text_report_failure "$label" "$severity" "failed the minos == 14.0 check ($problem)" "$hint"
  fi
  if problem="$(pcm2text_check_install_name "$bin" "$PCM2TEXT_CMLX_INSTALL_NAME")"; then
    ok "$label install name is $PCM2TEXT_CMLX_INSTALL_NAME"
  else
    pcm2text_report_failure "$label" "$severity" "failed the install name check ($problem)" "$hint"
  fi
  if problem="$(pcm2text_check_rpaths "$bin" sidecar)"; then
    ok "$label has no build-machine absolute rpath"
  else
    pcm2text_report_failure "$label" "$severity" "failed the rpath check ($problem)" "$hint"
  fi
  if problem="$(pcm2text_check_otool "$bin" cmlx)"; then
    ok "$label links only system libraries (otool -L)"
  else
    pcm2text_report_failure "$label" "$severity" "failed the otool -L check ($problem)" "$hint"
  fi
  if problem="$(pcm2text_check_symbols "$bin")"; then
    ok "$label has no XKCP/Keccak/Kangaroo/FIPS202 symbols (nm)"
  else
    pcm2text_report_failure "$label" "$severity" "failed the symbol check ($problem)" "$hint"
  fi
  return 0
}

check_pcm2text_span_dylib() { # <dylib> <label> [dist|payload]
  local dylib="$1" label="$2" severity="${3:-dist}" hint out problem
  if [ "$severity" = "payload" ]; then
    hint="rebuild with ./packaging/build-installer.sh --build-app"
  else
    hint="run ./packaging/build-engine.sh"
  fi
  if [ ! -f "$dylib" ] || [ -L "$dylib" ]; then
    pcm2text_report_failure "$label" "$severity" "is missing" "$hint"
    return 0
  fi
  if out="$(codesign --verify --strict "$dylib" 2>&1)"; then
    ok "$label codesign --verify --strict"
  else
    pcm2text_report_failure "$label" "$severity" "fails codesign --verify --strict" "$out"
  fi
  out="$(codesign -dv --verbose=2 "$dylib" 2>&1 || true)"
  if printf '%s' "$out" | grep -qF 'Signature=adhoc'; then
    ok "$label is ad-hoc signed"
  else
    pcm2text_report_failure "$label" "$severity" "is not ad-hoc signed" "$hint"
  fi
  if problem="$(pcm2text_check_arm64_only "$dylib")"; then
    ok "$label is arm64-only"
  else
    pcm2text_report_failure "$label" "$severity" "failed the arm64-only architecture check ($problem)" "$hint"
  fi
  if problem="$(pcm2text_check_span_minos "$dylib")"; then
    ok "$label minos <= 14.0 (arm64)"
  else
    pcm2text_report_failure "$label" "$severity" "failed the minos <= 14.0 check ($problem)" "$hint"
  fi
  if problem="$(pcm2text_check_rpaths "$dylib" sidecar)"; then
    ok "$label has no build-machine absolute rpath"
  else
    pcm2text_report_failure "$label" "$severity" "failed the rpath check ($problem)" "$hint"
  fi
  if problem="$(pcm2text_check_otool "$dylib" dylib)"; then
    ok "$label links only system libraries (otool -L)"
  else
    pcm2text_report_failure "$label" "$severity" "failed the otool -L check ($problem)" "$hint"
  fi
  if problem="$(pcm2text_check_symbols "$dylib")"; then
    ok "$label has no XKCP/Keccak/Kangaroo/FIPS202 symbols (nm)"
  else
    pcm2text_report_failure "$label" "$severity" "failed the symbol check ($problem)" "$hint"
  fi
  return 0
}

check_pcm2text_libs() { # <directory> <label> [dist|payload]
  local dir="$1" label="$2" severity="${3:-dist}" hint entry base problems=""
  if [ "$severity" = "payload" ]; then
    hint="rebuild with ./packaging/build-installer.sh --build-app"
  else
    hint="run ./packaging/build-engine.sh"
  fi
  if [ ! -d "$dir" ] || [ -L "$dir" ]; then
    pcm2text_report_failure "$label" "$severity" "directory is missing" "$hint"
    return 0
  fi
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    base="$(basename "$entry")"
    case " ${PCM2TEXT_SIDECAR_ALL[*]} " in
      *" $base "*) ;;
      *) problems="$problems unexpected-entry:$base" ;;
    esac
  done < <(find "$dir" -mindepth 1 -maxdepth 1 -print 2>/dev/null)
  if [ -n "$problems" ]; then
    pcm2text_report_failure "$label" "$severity" "has unexpected entries:$problems" "$hint"
  else
    ok "$label sidecar set is Cmlx.framework + libswiftCompatibilitySpan.dylib"
  fi
  check_pcm2text_framework "$dir/$PCM2TEXT_CMLX_FRAMEWORK" "$label Cmlx.framework" "$severity"
  check_pcm2text_span_dylib "$dir/$PCM2TEXT_SPAN_DYLIB" "$label libswiftCompatibilitySpan.dylib" "$severity"
  return 0
}

check_pcm2text_in_app() { # <app> <label> [dist|payload]
  local app="$1" label="$2" severity="${3:-payload}"
  check_pcm2text_binary "$app/Contents/Resources/pcm2text" "$label transcription helper" "$severity"
  check_pcm2text_libs "$app/Contents/Resources/pcm2text-libs" "$label transcription sidecars" "$severity"
  return 0
}

# --------------------------------------------------- 12b. pcm2text artifact
section "12b" "dist/r4/pcm2text"
PCM2TEXT_BIN="$OUT/pcm2text"
if [ ! -f "$PCM2TEXT_BIN" ]; then
  artifact_missing "$PCM2TEXT_BIN" "run ./packaging/build-engine.sh"
else
  check_pcm2text_binary "$PCM2TEXT_BIN" "pcm2text" dist
fi
if [ -d "$OUT/pcm2text-libs" ]; then
  check_pcm2text_libs "$OUT/pcm2text-libs" "dist/r4/pcm2text-libs" dist
elif [ -f "$PCM2TEXT_BIN" ]; then
  bad "dist/r4/pcm2text-libs is missing (helper requires Cmlx.framework and libswiftCompatibilitySpan.dylib)" "run ./packaging/build-engine.sh"
else
  artifact_missing "$OUT/pcm2text-libs" "run ./packaging/build-engine.sh"
fi
if [ -e "$OUT/backend-mode" ] || [ -L "$OUT/backend-mode" ]; then
  bad "dist/r4/backend-mode is a stale marker from the previous engine" "run ./packaging/build-engine.sh"
fi

# ----------------------------------------------------------- 13. driver pkg
section 13 "dist/r4/$DRIVER_PKG_NAME"
if [ ! -f "$DRIVER_PKG" ]; then
  if r4_optional; then
    skip "dist/r4/$DRIVER_PKG_NAME absent; manifest driver_source=$(manifest_field driver_source) (not this build)"
  else
    artifact_missing "$DRIVER_PKG" "run ./packaging/build-driver.sh"
  fi
else
  payload=$(pkgutil --payload-files "$DRIVER_PKG" 2>/dev/null || true)
  printf '%s\n' "$payload" | grep -qF "HAL/$DRIVER_NAME" \
    && ok "pkg payload contains HAL/$DRIVER_NAME" \
    || bad "pkg payload has no HAL/$DRIVER_NAME" "rerun ./packaging/build-driver.sh"
  printf '%s\n' "$payload" | grep -qF "HAL/$DRIVER_NAME/Contents/Resources/NOTICE" \
    && ok "pkg payload contains Contents/Resources/NOTICE" \
    || bad "pkg payload has no Contents/Resources/NOTICE" "rerun ./packaging/build-driver.sh"
  legacy_payload=0
  for legacy in $LEGACY_DRIVER_NAMES; do
    if printf '%s\n' "$payload" | grep -qF "$legacy"; then
      legacy_payload=1
    fi
  done
  if [ "$legacy_payload" -eq 1 ]; then
    bad "pkg payload contains a legacy driver bundle" "rerun ./packaging/build-driver.sh"
  else
    ok "pkg payload has no legacy driver bundle"
  fi
  printf '%s\n' "$payload" | grep -qF 'BlackHole2ch' \
    && bad "pkg payload contains BlackHole2ch" "rerun ./packaging/build-driver.sh" \
    || ok "pkg payload has no BlackHole2ch"
  check_pkg_appledouble "$DRIVER_PKG" "pkg"
  # pkgutil --pkg-info reads installed receipts, so expand the flat package
  # (a read-only unpack into a temp dir) to read its PackageInfo.
  tmp=$(mk_tmp)
  if pkgutil --expand "$DRIVER_PKG" "$tmp/x" 2>/dev/null; then
    pkg_info="$tmp/x/PackageInfo"
    pkg_id=$(grep -o 'identifier="[^"]*"' "$pkg_info" 2>/dev/null | head -1 | cut -d'"' -f2)
    [ "$pkg_id" = "$BUNDLE_ID" ] \
      && ok "pkg identifier = $BUNDLE_ID" \
      || bad "pkg identifier is '$pkg_id', expected $BUNDLE_ID" "rerun ./packaging/build-driver.sh"
    if grep -qF 'relocatable="false"' "$pkg_info" 2>/dev/null; then
      ok "pkg PackageInfo declares relocatable=false"
    else
      bad "pkg PackageInfo does not declare relocatable=false" "rerun ./packaging/build-driver.sh (pass --component-plist)"
    fi
    if [ -n "$EXPECTED_VERSION" ] && [ -n "$EXPECTED_BUILD_NUMBER" ]; then
      if grep -qF "version=\"$EXPECTED_VERSION\"" "$pkg_info" 2>/dev/null \
         && grep -qF "CFBundleShortVersionString=\"$EXPECTED_VERSION\"" "$pkg_info" 2>/dev/null \
         && grep -qF "CFBundleVersion=\"$EXPECTED_BUILD_NUMBER\"" "$pkg_info" 2>/dev/null; then
        ok "pkg PackageInfo version/build matches $EXPECTED_VERSION+$EXPECTED_BUILD_NUMBER"
      else
        bad "pkg PackageInfo version/build does not match $EXPECTED_VERSION+$EXPECTED_BUILD_NUMBER" "rerun ./packaging/build-driver.sh"
      fi
    else
      skip "pkg version check skipped (expected version unknown)"
    fi
  else
    bad "cannot expand $DRIVER_PKG to read its identifier" "rerun ./packaging/build-driver.sh"
  fi
  rm -rf "$tmp"
fi

# ------------------------------------------------ shared release-app checks
app_aot_image() { # <app>
  local app="$1" f
  f="$app/Contents/Frameworks/App.framework/Versions/A/App"
  if [ ! -f "$f" ]; then
    f="$app/Contents/Frameworks/App.framework/App"
  fi
  [ -f "$f" ] && printf '%s\n' "$f"
  return 0
}

# Historical function name kept for the existing test extraction anchors; the
# contract is arm64-only for binaries we build (app main executable,
# App.framework AOT, embedded bridge) and "carries an arm64 slice" for the
# prebuilt universal FlutterMacOS.framework (mode has-arm64).
check_universal_app_binary() { # <path> <label> [arm64-only|has-arm64]
  local bin="$1" label="$2" mode="${3:-arm64-only}" archs norm
  if [ ! -f "$bin" ]; then
    gate 2 "$label is missing" "build the Release app with ./packaging/build-installer.sh --build-app"
    return 0
  fi
  archs="$(lipo -archs "$bin" 2>/dev/null || true)"
  norm="$(printf '%s' "$archs" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')"
  if [ "$mode" = "has-arm64" ]; then
    case " $norm " in
      *" arm64 "*) ok "$label carries an arm64 slice ($archs)" ;;
      *) gate 2 "$label is missing the arm64 slice (lipo -archs: '$archs')" "build the Release app with ARCHS=arm64" ;;
    esac
    return 0
  fi
  if [ "$norm" = "arm64" ]; then
    ok "$label is arm64-only ($archs)"
  elif printf '%s' "$norm" | grep -q 'x86_64'; then
    gate 2 "$label is not arm64-only (lipo -archs: '$archs')" "build the Release app with ARCHS=arm64 (no x86_64 slice)"
  else
    gate 2 "$label is missing the arm64 slice (lipo -archs: '$archs')" "build the Release app with ARCHS=arm64"
  fi
  return 0
}

check_app_binary_minos_14() { # <path> <label>
  local bin="$1" label="$2" minos
  if [ ! -f "$bin" ]; then
    gate 2 "$label is missing" "build the Release app with ./packaging/build-installer.sh --build-app"
    return 0
  fi
  minos="$(vtool -show-build "$bin" 2>/dev/null | awk '
    $1 == "platform" { in_macos = ($2 == "MACOS"); next }
    $1 == "minos" && in_macos { print $2; exit }
  ')"
  if [ "$minos" = "14.0" ]; then
    ok "$label minos == 14.0"
  else
    gate 2 "$label minos is '${minos:-unknown}', expected 14.0" "build with MACOSX_DEPLOYMENT_TARGET=14.0"
  fi
  return 0
}

# The app main executable and embedded bridge are compiled with deployment
# target 14.0. App.framework AOT keeps the Flutter toolchain minimum (12.0 in
# Flutter 3.50), so only its arm64-only architecture is enforced.
#
# Lifted verbatim by packaging/tests/engine-helper-test.sh (extract_func), so
# it must stay self-contained: no helper function from this script.
check_release_app_minos() { # <app> <label>
  local app="$1" label="$2" exe helper
  # plutil reports a missing or unreadable key with a non-zero exit, but macOS
  # 14/15 also print "Could not extract value, error: No value at that key
  # path" to STDOUT. `|| true` would capture that text as the executable name
  # (newer plutil print it to stderr, which hides the bug locally); only a zero
  # exit proves a value was read.
  exe="$(plutil -extract CFBundleExecutable raw -o - "$app/Contents/Info.plist" 2>/dev/null)" || exe=""
  if [ -n "$exe" ]; then
    check_app_binary_minos_14 "$app/Contents/MacOS/$exe" "$label main executable"
  else
    gate 2 "$label has no readable CFBundleExecutable" "rebuild with ./packaging/build-installer.sh --build-app"
  fi
  helper="$app/Contents/Resources/pcm2blackhole"
  if [ -f "$helper" ]; then
    check_app_binary_minos_14 "$helper" "$label embedded bridge"
  fi
  return 0
}

check_release_app() { # <app> <label>; assumes the bundle exists
  local app="$1" label="$2" aot helper ents key aot_strings helper_strings app_plist app_short app_build
  local app_exe_name flutter_fw
  app_plist="$app/Contents/Info.plist"
  if out=$(codesign --verify --deep --strict "$app" 2>&1); then
    ok "$label codesign --verify --deep --strict"
  else
    gate 2 "$label fails codesign --verify --deep --strict" "rebuild with ./packaging/build-installer.sh --build-app"
  fi
  # Same plutil contract as check_release_app_minos: only a zero exit yields a value.
  app_exe_name="$(plutil -extract CFBundleExecutable raw -o - "$app_plist" 2>/dev/null)" || app_exe_name=""
  if [ -n "$app_exe_name" ]; then
    check_universal_app_binary "$app/Contents/MacOS/$app_exe_name" "$label main executable"
  else
    gate 2 "$label has no readable CFBundleExecutable" "rebuild with ./packaging/build-installer.sh --build-app"
  fi
  flutter_fw="$app/Contents/Frameworks/FlutterMacOS.framework/Versions/A/FlutterMacOS"
  if [ ! -f "$flutter_fw" ]; then
    flutter_fw="$app/Contents/Frameworks/FlutterMacOS.framework/FlutterMacOS"
  fi
  check_universal_app_binary "$flutter_fw" "$label FlutterMacOS framework" has-arm64
  if [ -n "$EXPECTED_VERSION" ] && [ -n "$EXPECTED_BUILD_NUMBER" ]; then
    app_short="$(plutil -extract CFBundleShortVersionString raw -o - "$app_plist" 2>/dev/null)" || app_short=""
    if [ "$app_short" = "$EXPECTED_VERSION" ]; then
      ok "$label CFBundleShortVersionString = $EXPECTED_VERSION"
    else
      gate 2 "$label CFBundleShortVersionString is '$app_short', expected '$EXPECTED_VERSION'" "rebuild with ./packaging/build-installer.sh --build-app"
    fi
    app_build="$(plutil -extract CFBundleVersion raw -o - "$app_plist" 2>/dev/null)" || app_build=""
    if [ "$app_build" = "$EXPECTED_BUILD_NUMBER" ]; then
      ok "$label CFBundleVersion = $EXPECTED_BUILD_NUMBER"
    else
      gate 2 "$label CFBundleVersion is '$app_build', expected '$EXPECTED_BUILD_NUMBER'" "rebuild with ./packaging/build-installer.sh --build-app"
    fi
  else
    skip "$label version check skipped (expected version unknown)"
  fi
  aot="$(app_aot_image "$app")"
  if [ -z "$aot" ]; then
    gate 2 "$label has no App.framework/AOT image" "rebuild the Release app; embedding cannot fix a missing AOT"
  else
    aot_strings="$(strings -a "$aot" 2>/dev/null || true)"
    if printf '%s' "$aot_strings" | grep -F -- 'helper args parent-pid' >/dev/null; then
      ok "$label App.framework contains 'helper args parent-pid'"
    else
      gate 2 "$label App.framework lacks 'helper args parent-pid' (stale app)" "rebuild with ./packaging/build-installer.sh --build-app"
    fi
    if printf '%s' "$aot_strings" | grep -F -- '--parent-pid' >/dev/null; then
      ok "$label App.framework passes --parent-pid"
    else
      gate 2 "$label App.framework lacks the --parent-pid argv literal" "check lib/platform/bridge_service.dart and rebuild"
    fi
    check_universal_app_binary "$aot" "$label App.framework AOT"
  fi
  helper="$app/Contents/Resources/pcm2blackhole"
  if [ ! -f "$helper" ]; then
    gate 2 "$label has no embedded Contents/Resources/pcm2blackhole" "rebuild with ./packaging/build-installer.sh"
  else
    helper_strings="$(strings -a "$helper" 2>/dev/null || true)"
    if printf '%s' "$helper_strings" | grep -F -- '--parent-pid' >/dev/null; then
      ok "$label embedded helper contains --parent-pid"
    else
      gate 2 "$label embedded helper lacks --parent-pid" "rebuild the bridge from bridge/main.swift"
    fi
    if printf '%s' "$helper_strings" | grep -F -- "$BUNDLE_ID" >/dev/null; then
      ok "$label embedded helper contains the plug-in ID $BUNDLE_ID"
    else
      gate 2 "$label embedded helper lacks the plug-in ID $BUNDLE_ID" "rebuild the bridge from bridge/main.swift and re-embed"
    fi
    if printf '%s' "$helper_strings" | grep -F -- "$DEVICE_NAME" >/dev/null; then
      ok "$label embedded helper contains the device name \"$DEVICE_NAME\""
    else
      gate 2 "$label embedded helper lacks the device name \"$DEVICE_NAME\"" "rebuild the bridge from bridge/main.swift and re-embed"
    fi
    if printf '%s' "$helper_strings" | grep -F -- 'Anker Mic' >/dev/null; then
      gate 2 "$label embedded helper still contains the legacy name \"Anker Mic\"" "rebuild the bridge and re-embed"
    else
      ok "$label embedded helper has no legacy \"Anker Mic\" string"
    fi
    if printf '%s' "$helper_strings" | grep -F -- '--monitor-idle-sleep' >/dev/null; then
      ok "$label embedded helper accepts --monitor-idle-sleep"
    else
      gate 2 "$label embedded helper lacks --monitor-idle-sleep (old helper exits at startup)" "rebuild the bridge from bridge/main.swift and re-embed"
    fi
    check_universal_app_binary "$helper" "$label embedded helper"
  fi
  ents="$(codesign -d --entitlements - --xml "$app" 2>/dev/null || true)"
  if [ -z "$ents" ]; then
    gate 2 "$label has no readable entitlements" "re-sign with packaging/build-installer.sh"
  else
    if printf '%s' "$ents" | grep -qF 'com.apple.security.get-task-allow'; then
      gate 2 "$label entitlements contain get-task-allow" "debug entitlement must never ship; rebuild with build-installer.sh"
    else
      ok "$label entitlements have no get-task-allow"
    fi
    for key in com.apple.security.device.audio-input com.apple.security.network.server; do
      if printf '%s' "$ents" | grep -qF "$key"; then
        ok "$label entitlements keep $key"
      else
        gate 2 "$label entitlements lack $key" "re-sign with macos/Runner/Release.entitlements"
      fi
    done
  fi
}

# ------------------------------------------------------- 14. dist app (H.1-3)
section 14 "dist/$APP_NAME"
if [ ! -d "$DIST_APP" ]; then
  optional_artifact "$DIST_APP" "build it with ./packaging/build-installer.sh --build-app"
else
  check_release_app "$DIST_APP" "dist/$APP_NAME"
  check_release_app_minos "$DIST_APP" "dist/$APP_NAME"
  check_pcm2text_in_app "$DIST_APP" "dist/$APP_NAME" payload
fi

# ------------------------------------------------------- 15. uninstaller (H.4)
section 15 "dist/uninstall.sh"
if [ ! -f "$DIST/uninstall.sh" ]; then
  if [ "$PRESENT" -eq 1 ] && { [ -d "$DIST_APP" ] || [ -f "$ONE_CLICK" ]; }; then
    # A dist that ships an app/installer must ship its uninstaller too.
    bad "missing artifact: dist/uninstall.sh" "run ./packaging/build-installer.sh (copies packaging/uninstall.sh)"
  else
    optional_artifact "$DIST/uninstall.sh" "run ./packaging/build-installer.sh (copies packaging/uninstall.sh)"
  fi
else
  if [ -x "$DIST/uninstall.sh" ]; then
    ok "dist/uninstall.sh is executable"
  else
    gate 1 "dist/uninstall.sh is not executable" "chmod +x dist/uninstall.sh (or rebuild with build-installer.sh)"
  fi
  if out=$(bash -n "$DIST/uninstall.sh" 2>&1); then
    ok "bash -n dist/uninstall.sh"
  else
    gate 1 "dist/uninstall.sh fails bash -n" "$out"
  fi
  if [ -f packaging/uninstall.sh ] && cmp -s packaging/uninstall.sh "$DIST/uninstall.sh"; then
    ok "dist/uninstall.sh matches packaging/uninstall.sh"
  elif [ -f packaging/uninstall.sh ]; then
    gate 1 "dist/uninstall.sh differs from packaging/uninstall.sh" "run ./packaging/build-installer.sh (it copies the source)"
  fi
fi

# ------------------------------------------------ 16. driver consistency (H.6)
section 16 "Driver package consistency"
payload_driver_bin() { # <expanded component pkg root>
  printf '%s\n' "$1/Payload/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME/Contents/MacOS/$DRIVER_EXECUTABLE"
}
file_sha256() { # <file>
  [ -f "$1" ] && shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'
  return 0
}

R4_BIN="$DRIVER/Contents/MacOS/$DRIVER_EXECUTABLE"
R4_BIN_SHA="$(file_sha256 "$R4_BIN")"
TOP_PKG_SHA=""
TOP_DRIVER_BIN=""
ONE_PKG_SHA=""
ONE_CLICK_DRIVER_BIN=""
TMP16=""

if [ ! -f "$TOP_PKG" ]; then
  if [ "$PRESENT" -eq 1 ] && [ -f "$ONE_CLICK" ]; then
    bad "missing artifact: dist/$DRIVER_PKG_NAME (the one-click installer ships one)" "run ./packaging/build-installer.sh (it copies driver.pkg)"
  else
    optional_artifact "$TOP_PKG" "run ./packaging/build-installer.sh (it copies driver.pkg)"
  fi
fi

# (a) dist/r4 package payload must be the dist/r4 bundle binary.
if r4_optional; then
  skip "dist/r4 driver pkg/bundle consistency skipped (driver_source=$(manifest_field driver_source))"
elif [ ! -f "$DRIVER_PKG" ] || [ ! -d "$DRIVER" ]; then
  skip "dist/r4 driver pkg/bundle consistency needs both artifacts (missing ones counted above)"
else
  TMP16_R4=$(mk_tmp)
  if pkgutil --expand-full "$DRIVER_PKG" "$TMP16_R4/r4" 2>/dev/null; then
    r4_payload_bin="$(payload_driver_bin "$TMP16_R4/r4")"
    if [ -f "$r4_payload_bin" ] && cmp -s "$r4_payload_bin" "$R4_BIN"; then
      ok "dist/r4 pkg payload binary matches dist/r4/$DRIVER_NAME"
    else
      gate 1 "dist/r4/$DRIVER_PKG_NAME payload differs from dist/r4/$DRIVER_NAME" "rerun ./packaging/build-driver.sh"
    fi
  else
    gate 1 "cannot expand dist/r4/$DRIVER_PKG_NAME" "rerun ./packaging/build-driver.sh"
  fi
  rm -rf "$TMP16_R4"
fi

# Read the top-level standalone pkg payload once (used by (b) and (c)).
if [ -f "$TOP_PKG" ]; then
  TMP16=$(mk_tmp)
  if pkgutil --expand-full "$TOP_PKG" "$TMP16/top" 2>/dev/null; then
    TOP_DRIVER_BIN="$(payload_driver_bin "$TMP16/top")"
    TOP_PKG_SHA="$(file_sha256 "$TOP_DRIVER_BIN")"
    TOP_PKG_INFO="$TMP16/top/PackageInfo"
    if grep -qF 'relocatable="false"' "$TOP_PKG_INFO" 2>/dev/null; then
      ok "top-level $DRIVER_PKG_NAME PackageInfo declares relocatable=false"
    else
      gate 2 "top-level $DRIVER_PKG_NAME does not declare relocatable=false" "rebuild with ./packaging/build-installer.sh --component-plist"
    fi
    if [ -n "$EXPECTED_VERSION" ] && [ -n "$EXPECTED_BUILD_NUMBER" ]; then
      if grep -qF "version=\"$EXPECTED_VERSION\"" "$TOP_PKG_INFO" 2>/dev/null \
         && grep -qF "CFBundleShortVersionString=\"$EXPECTED_VERSION\"" "$TOP_PKG_INFO" 2>/dev/null \
         && grep -qF "CFBundleVersion=\"$EXPECTED_BUILD_NUMBER\"" "$TOP_PKG_INFO" 2>/dev/null; then
        ok "top-level $DRIVER_PKG_NAME version/build matches $EXPECTED_VERSION+$EXPECTED_BUILD_NUMBER"
      else
        gate 2 "top-level $DRIVER_PKG_NAME version/build does not match $EXPECTED_VERSION+$EXPECTED_BUILD_NUMBER" "rebuild with ./packaging/build-installer.sh --build-app"
      fi
    else
      skip "top-level driver pkg version check skipped (expected version unknown)"
    fi
  else
    gate 1 "cannot expand dist/$DRIVER_PKG_NAME" "rebuild with ./packaging/build-installer.sh"
    TMP16=""
  fi
fi

# Read the one-click driver payload once (already expanded in section 11).
if [ -n "$PRODUCT_EXPAND" ]; then
  ONE_CLICK_DRIVER_BIN="$(payload_driver_bin "$PRODUCT_EXPAND/driver.pkg")"
  ONE_PKG_SHA="$(file_sha256 "$ONE_CLICK_DRIVER_BIN")"
fi

# (b) top-level standalone pkg and the one-click installer must embed the same
# driver binary (spec H.6).
if [ -f "$TOP_PKG" ] && [ -n "$TMP16" ] && [ -z "$TOP_PKG_SHA" ]; then
  gate 1 "cannot read the driver executable from dist/$DRIVER_PKG_NAME" "rebuild with ./packaging/build-installer.sh"
fi
if [ -n "$PRODUCT_EXPAND" ] && [ -z "$ONE_PKG_SHA" ]; then
  gate 1 "cannot read the driver executable from the one-click installer" "rebuild with ./packaging/build-installer.sh"
fi
if [ -n "$TOP_PKG_SHA" ] && [ -n "$ONE_PKG_SHA" ]; then
  if [ "$TOP_PKG_SHA" = "$ONE_PKG_SHA" ]; then
    ok "top-level $DRIVER_PKG_NAME and the one-click installer embed the same driver binary"
  else
    gate 1 "top-level $DRIVER_PKG_NAME and the one-click installer use different driver binaries" "rebuild both with ./packaging/build-installer.sh"
  fi
else
  skip "top-level/one-click driver comparison needs both packages (missing ones counted above)"
fi

# (c) manifest-authoritative consistency (spec H.6 + R6 M2/M3).
MANIFEST_SHA="$(manifest_field driver_sha256)"
PCM2TEXT_MANIFEST_SHA="$(manifest_field pcm2text_sha256)"
PCM2TEXT_SOURCE_MANIFEST="$(manifest_field pcm2text_source)"
PCM2TEXT_MLX_MANIFEST="$(manifest_field pcm2text_mlx)"
PCM2TEXT_BACKEND_MANIFEST="$(manifest_field pcm2text_backend_mode)"
if [ ! -f "$MANIFEST" ]; then
  if [ "$DEPLOYABLE" -eq 1 ]; then
    bad "dist/build-manifest.txt is missing; this dist is not a verified deployable set" "run ./packaging/build-installer.sh --build-app"
  elif [ "$PRESENT" -eq 1 ]; then
    # --check-present enforces artifact cleanliness, not deployability.
    skip "dist/build-manifest.txt missing (not required for --check-present)"
  else
    gate 2 "dist/build-manifest.txt is missing; this dist is not a verified deployable set" "run ./packaging/build-installer.sh --build-app"
  fi
  if [ -n "$TOP_PKG_SHA" ] && [ -n "$R4_BIN_SHA" ]; then
    if [ "$TOP_PKG_SHA" = "$R4_BIN_SHA" ]; then
      ok "top-level $DRIVER_PKG_NAME matches the current dist/r4 driver"
    else
      gate 2 "top-level $DRIVER_PKG_NAME is not the current dist/r4 driver (NOT deployable)" "rebuild with ./packaging/build-installer.sh --build-app"
    fi
  fi
else
  if [ -z "$MANIFEST_SHA" ]; then
    gate 1 "dist/build-manifest.txt has no driver_sha256" "delete it and rebuild with ./packaging/build-installer.sh --build-app"
  else
    if [ -n "$TOP_PKG_SHA" ]; then
      if [ "$TOP_PKG_SHA" = "$MANIFEST_SHA" ]; then
        ok "top-level driver pkg payload matches build-manifest driver_sha256"
      else
        gate 1 "top-level driver pkg payload does not match build-manifest driver_sha256" "the dist mixes builds; rebuild everything"
      fi
    fi
    if [ -n "$ONE_PKG_SHA" ]; then
      if [ "$ONE_PKG_SHA" = "$MANIFEST_SHA" ]; then
        ok "one-click driver payload matches build-manifest driver_sha256"
      else
        gate 1 "one-click driver payload does not match build-manifest driver_sha256" "the dist mixes builds; rebuild everything"
      fi
    fi
    if [ "$(manifest_field driver_source)" = "dist/r4/$DRIVER_NAME" ]; then
      if [ -n "$R4_BIN_SHA" ]; then
        if [ "$R4_BIN_SHA" = "$MANIFEST_SHA" ]; then
          ok "build-manifest driver_sha256 equals the current dist/r4 binary"
        else
          gate 1 "build-manifest driver_sha256 differs from the current dist/r4 binary" "rebuild both with build-driver.sh and build-installer.sh"
        fi
      fi
    fi
  fi
  if [ -z "$PCM2TEXT_MANIFEST_SHA" ]; then
    gate 1 "dist/build-manifest.txt has no pcm2text_sha256" "delete it and rebuild with ./packaging/build-installer.sh --build-app"
  elif [ -f "$DIST_APP/Contents/Resources/pcm2text" ]; then
    if [ "$(file_sha256 "$DIST_APP/Contents/Resources/pcm2text")" = "$PCM2TEXT_MANIFEST_SHA" ]; then
      ok "dist/$APP_NAME transcription helper matches build-manifest pcm2text_sha256"
    else
      gate 1 "dist/$APP_NAME transcription helper does not match build-manifest pcm2text_sha256" "the dist mixes builds; rebuild everything"
    fi
  fi
  if [ -n "$PCM2TEXT_BACKEND_MANIFEST" ] || grep -qE '^pcm2text_backend_mode=' "$MANIFEST"; then
    gate 1 "dist/build-manifest.txt still contains the removed pcm2text_backend_mode field" "delete it and rebuild with ./packaging/build-installer.sh --build-app"
  else
    ok "build-manifest has no pcm2text_backend_mode field"
  fi
  if [ "$PCM2TEXT_SOURCE_MANIFEST" = "mlx-swift" ]; then
    ok "build-manifest pcm2text_source = mlx-swift"
  else
    gate 1 "dist/build-manifest.txt pcm2text_source is '${PCM2TEXT_SOURCE_MANIFEST:-<missing>}', expected 'mlx-swift'" "delete it and rebuild with ./packaging/build-installer.sh --build-app"
  fi
  if [ "$PCM2TEXT_MLX_MANIFEST" = "mlx-swift 0.33.1 / mlx-audio-swift v0.2.2" ]; then
    ok "build-manifest pcm2text_mlx = mlx-swift 0.33.1 / mlx-audio-swift v0.2.2"
  else
    gate 1 "dist/build-manifest.txt pcm2text_mlx is '${PCM2TEXT_MLX_MANIFEST:-<missing>}', expected 'mlx-swift 0.33.1 / mlx-audio-swift v0.2.2'" "delete it and rebuild with ./packaging/build-installer.sh --build-app"
  fi
fi

# (d) manifests must declare the source they were built from.
if [ -f "$MANIFEST" ]; then
  if [ -n "$(manifest_field driver_source)" ]; then
    ok "build-manifest driver_source = $(manifest_field driver_source)"
  else
    gate 1 "dist/build-manifest.txt has no driver_source" "delete it and rebuild with ./packaging/build-installer.sh --build-app"
  fi
fi

# ------------------------------------------- 17. shipped app payload (finding)
section 17 "One-click installer app payload"
if [ -z "$PRODUCT_EXPAND" ]; then
  skip "one-click installer not expanded; shipped app payload checks skipped"
else
  PAYLOAD_APP="$PRODUCT_EXPAND/app.pkg/Payload/$APP_NAME"
  if [ ! -d "$PAYLOAD_APP" ]; then
    gate 2 "one-click app payload is missing $APP_NAME" "rebuild with ./packaging/build-installer.sh --build-app"
  else
    check_release_app "$PAYLOAD_APP" "installer app payload"
    check_release_app_minos "$PAYLOAD_APP" "installer app payload"
    check_pcm2text_in_app "$PAYLOAD_APP" "installer app payload" payload
    PAYLOAD_PCM2TEXT="$PAYLOAD_APP/Contents/Resources/pcm2text"
    if [ -n "$PCM2TEXT_MANIFEST_SHA" ] && [ -f "$PAYLOAD_PCM2TEXT" ]; then
      if [ "$(file_sha256 "$PAYLOAD_PCM2TEXT")" = "$PCM2TEXT_MANIFEST_SHA" ]; then
        ok "installer transcription helper matches build-manifest pcm2text_sha256"
      else
        gate 1 "installer transcription helper does not match build-manifest pcm2text_sha256" "the dist mixes builds; rebuild everything"
      fi
    fi
    if [ -d "$DIST_APP" ]; then
      DIST_AOT="$(app_aot_image "$DIST_APP")"
      PKG_AOT="$(app_aot_image "$PAYLOAD_APP")"
      if [ -n "$DIST_AOT" ] && [ -n "$PKG_AOT" ] && cmp -s "$DIST_AOT" "$PKG_AOT"; then
        ok "installer app AOT matches dist/$APP_NAME"
      else
        gate 2 "installer app AOT differs from dist/$APP_NAME" "rebuild with ./packaging/build-installer.sh --build-app"
      fi
      DIST_HELPER="$DIST_APP/Contents/Resources/pcm2blackhole"
      PKG_HELPER="$PAYLOAD_APP/Contents/Resources/pcm2blackhole"
      if [ -f "$DIST_HELPER" ] && [ -f "$PKG_HELPER" ] && cmp -s "$DIST_HELPER" "$PKG_HELPER"; then
        ok "installer embedded helper matches dist/$APP_NAME"
      else
        gate 2 "installer embedded helper differs from dist/$APP_NAME" "rebuild with ./packaging/build-installer.sh --build-app"
      fi
      DIST_PCM2TEXT="$DIST_APP/Contents/Resources/pcm2text"
      if [ -f "$DIST_PCM2TEXT" ] && [ -f "$PAYLOAD_PCM2TEXT" ] && cmp -s "$DIST_PCM2TEXT" "$PAYLOAD_PCM2TEXT"; then
        ok "installer transcription helper matches dist/$APP_NAME"
      else
        gate 2 "installer transcription helper differs from dist/$APP_NAME" "rebuild with ./packaging/build-installer.sh --build-app"
      fi
      DIST_PCM_LIBS="$DIST_APP/Contents/Resources/pcm2text-libs"
      PKG_PCM_LIBS="$PAYLOAD_APP/Contents/Resources/pcm2text-libs"
      if [ -d "$DIST_PCM_LIBS" ] || [ -d "$PKG_PCM_LIBS" ]; then
        for lib in "${PCM2TEXT_SIDECAR_ALL[@]}"; do
          if pcm2text_libs_entry_matches "$DIST_PCM_LIBS/$lib" "$PKG_PCM_LIBS/$lib"; then
            ok "installer transcription sidecar $lib matches dist/$APP_NAME"
          else
            gate 2 "installer transcription sidecar $lib differs from dist/$APP_NAME" "rebuild with ./packaging/build-installer.sh --build-app"
          fi
        done
      fi
    fi
  fi
fi

# ------------------------------------------------------ 18. dist/SHA256SUMS
section 18 "dist/SHA256SUMS"
if [ ! -f "$SUMS" ]; then
  optional_artifact "$SUMS" "run ./packaging/build-installer.sh (it writes SHA256SUMS after the manifest)"
elif [ ! -f "$ROOT/packaging/checksums.sh" ]; then
  bad "packaging/checksums.sh is missing" "restore the shared checksum helper"
elif SUMS_OUT="$(bash "$ROOT/packaging/checksums.sh" verify "$DIST" 2>&1)"; then
  ok "dist/SHA256SUMS covers the deployable set and shasum -c passes"
else
  gate 2 "dist/SHA256SUMS is incomplete or stale (NOT deployable)" "rebuild with ./packaging/build-installer.sh --build-app"
  printf '%s\n' "$SUMS_OUT" | sed -n 's/^fail: /        /p'
fi

# ------------------------------------------------------ 19. deployability note
section 19 "Deployability note"
if [ "$DEPLOYABLE" -eq 0 ]; then
  NEEDS_NOTE=0
  if [ ! -f "$MANIFEST" ]; then
    NEEDS_NOTE=1
  elif [ "$(manifest_field driver_source)" = "dist/r4/$DRIVER_NAME" ] \
    && [ -n "$TOP_PKG_SHA" ] && [ -n "$R4_BIN_SHA" ] && [ "$TOP_PKG_SHA" != "$R4_BIN_SHA" ]; then
    NEEDS_NOTE=1
  fi
  if [ "$NEEDS_NOTE" -eq 1 ] && { [ -d "$DIST_APP" ] || [ -f "$ONE_CLICK" ] || [ -f "$TOP_PKG" ]; }; then
    echo "NOTE: static/strict green only means the source and driver checks passed."
    echo "      This dist has no valid build-manifest.txt or mixes driver builds, so it is NOT deployable."
  fi
  echo "NOTE: install only after ./packaging/verify-r4.sh --require-deployable passes."
fi

# TMP_ROOT (and every directory under it) is removed by the EXIT trap.

# ------------------------------------------------------------------ summary
echo
echo "verify-r4: $PASS ok, $FAILS failed, $SKIPS skipped, $WARNS warned"
if [ "$FAILS" -gt 0 ]; then
  echo "RESULT: FAIL"
  exit 1
fi
echo "RESULT: PASS"
