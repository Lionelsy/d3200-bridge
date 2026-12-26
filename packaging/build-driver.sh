#!/bin/bash
# Builds the "soundcore Work" HAL virtual audio driver (arm64-only, macOS 14,
# Release) and a standalone driver pkg. Build only: this script never installs
# anything.
#
#   dist/r4/D3200Mic.driver                 arm64 BlackHole bundle, renamed
#   dist/r4/D3200Mic-Driver.pkg             standalone productbuild driver pkg (arm64, macOS 14.0+)
#
# Never calls sudo, never writes /Library/Audio/Plug-Ins/HAL, never reloads
# coreaudiod. Deploying is the user's call (see packaging/build-installer.sh).
set -euo pipefail
# The HAL driver is loaded by coreaudiod, which does not run as the building
# user. A restrictive umask (027/077) in the builder's shell must not produce a
# pkg payload that root cannot read, so build with 022 and re-assert the mode
# on the staged pkg root before pkgbuild.
umask 022

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
OUT="$DIST/r4"
DERIV="$ROOT/build-packaging-r4"
PKGROOT="$DERIV/pkgroot"
SCRIPTS="$ROOT/packaging/driver-scripts"

fail() { echo "ERROR: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

# Parse the app manifest version ("1.6.0+17") into its short version and build
# number. A missing, blank or malformed value must never fall back to a
# made-up number: the driver plist and the installer package must agree with
# the app bundle.
parse_pubspec_version() { # <pubspec.yaml> <short-var> <build-var>
  local pubspec="$1" short_var="$2" build_var="$3" raw short build
  if [ ! -f "$pubspec" ]; then
    echo "missing version manifest: $pubspec" >&2
    return 1
  fi
  raw="$(sed -n 's/^version:[[:space:]]*\(.*\)$/\1/p' "$pubspec" | head -1 | tr -d '[:space:]')"
  if ! grep -Eq '^[0-9][0-9A-Za-z.-]*(\+[0-9]+)?$' <<< "$raw"; then
    echo "version manifest has no parseable version (need MAJOR.MINOR.PATCH+BUILD): '${raw}'" >&2
    return 1
  fi
  case "$raw" in
    *+*)
      short="${raw%%+*}"
      build="${raw#*+}"
      ;;
    *)
      echo "version manifest version '$raw' has no +BUILD suffix" >&2
      return 1
      ;;
  esac
  if [ -z "$short" ] || ! grep -Eq '^[0-9]+$' <<< "$build"; then
    echo "version manifest version '$raw' has an empty version or build number" >&2
    return 1
  fi
  printf -v "$short_var" '%s' "$short"
  printf -v "$build_var" '%s' "$build"
  return 0
}

# VERSION and BUILD_NUMBER may still override for a one-off build; VERSION must
# be the short version (no +build) and BUILD_NUMBER must be all digits.
apply_version_overrides() {
  VERSION="${VERSION:-$PUB_VERSION_SHORT}"
  BUILD_NUMBER="${BUILD_NUMBER:-$PUB_BUILD_NUMBER}"
  case "$VERSION" in
    *+*) echo "VERSION must be the short version without +build (got: $VERSION)" >&2; return 1 ;;
    '') echo "VERSION is empty" >&2; return 1 ;;
  esac
  if ! grep -Eq '^[0-9]+$' <<< "$BUILD_NUMBER"; then
    echo "BUILD_NUMBER must be all digits (got: $BUILD_NUMBER)" >&2
    return 1
  fi
  return 0
}

PRODUCT_ENV="$ROOT/packaging/product.env"
[ -f "$PRODUCT_ENV" ] || fail "missing $PRODUCT_ENV"
# shellcheck disable=SC1090
. "$PRODUCT_ENV"
PUB_VERSION_SHORT=""
PUB_BUILD_NUMBER=""
parse_pubspec_version "$ROOT/soundcore-manager/pubspec.yaml" PUB_VERSION_SHORT PUB_BUILD_NUMBER \
  || fail "cannot read the app version from soundcore-manager/pubspec.yaml"
apply_version_overrides || exit 1

# Write a pkgbuild component property list. pkgbuild requires a top-level array
# of dictionaries, and BundleIsRelocatable=false is stated explicitly so the
# result does not depend on the OS default (macOS 13.5-26 differ).
write_component_plist() { # <out> <root-relative-bundle-path>
  local out="$1" bundle_path="$2"
  cat > "$out" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<array>
  <dict>
    <key>BundleHasStrictIdentifier</key>
    <true/>
    <key>BundleIsRelocatable</key>
    <false/>
    <key>BundleIsVersionChecked</key>
    <true/>
    <key>BundleOverwriteAction</key>
    <string>upgrade</string>
    <key>RootRelativeBundlePath</key>
    <string>$bundle_path</string>
  </dict>
</array>
</plist>
EOF
}

inject_driver_plist_versions() { # <plist> <short-version> <build-number>
  local plist="$1" short="$2" build="$3" readback
  [ -f "$plist" ] || { echo "Info.plist missing at $plist" >&2; return 1; }
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $short" "$plist" || return 1
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $build" "$plist" || return 1
  # plutil exits non-zero for a missing key but macOS 14/15 also print the
  # error to STDOUT; `|| true` would capture that text instead of a value.
  readback="$(plutil -extract CFBundleShortVersionString raw -o - "$plist" 2>/dev/null)" || readback=""
  [ "$readback" = "$short" ] || return 1
  readback="$(plutil -extract CFBundleVersion raw -o - "$plist" 2>/dev/null)" || readback=""
  [ "$readback" = "$build" ] || return 1
  return 0
}

# The driver bundle and pkg are reused only when every build input, the version
# pair, the Xcode toolchain and every output invariant match. Any mismatch
# falls back to a full build after removing the old outputs.
DRIVER_CACHE_SCHEMA=3
DRIVER_CACHE_FINGERPRINT="$DERIV/driver-inputs.sha256"

list_driver_inputs() {
  local f
  {
    find "$ROOT/blackhole-src/BlackHole" -type f 2>/dev/null || true
    # The Xcode target copies blackhole-src/LICENSE into the bundle's Resources
    # build phase, so a license edit must invalidate the cached driver.
    find "$ROOT/blackhole-src" -maxdepth 1 -type f -name LICENSE 2>/dev/null || true
    # pkgbuild --scripts packs every file under driver-scripts, not only the
    # two required install scripts, so track the whole directory membership.
    find "$ROOT/packaging/driver-scripts" -type f 2>/dev/null || true
    for f in \
      "$ROOT/blackhole-src/NOTICE" \
      "$ROOT/blackhole-src/BlackHole.xcodeproj/project.pbxproj" \
      "$ROOT/packaging/driver-scripts/preinstall" \
      "$ROOT/packaging/driver-scripts/postinstall" \
      "$ROOT/packaging/product.env" \
      "$ROOT/soundcore-manager/pubspec.yaml" \
      "$ROOT/packaging/build-driver.sh"; do
      printf '%s\n' "$f"
    done
  } | while IFS= read -r f; do
        printf '%s\n' "${f#"$ROOT"/}"
      done | LC_ALL=C sort -u
}

driver_inputs_hash() {
  local rel file hash_line manifest=""
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    file="$ROOT/$rel"
    [ -f "$file" ] || { echo "missing driver input: $rel" >&2; return 1; }
    hash_line="$(shasum -a 256 "$file" | awk '{print $1}')"
    manifest="${manifest}${hash_line}  ${rel}"$'\n'
  done < <(list_driver_inputs)
  manifest="${manifest}schema=${DRIVER_CACHE_SCHEMA}"$'\n'
  manifest="${manifest}version=${VERSION}"$'\n'
  manifest="${manifest}build_number=${BUILD_NUMBER}"$'\n'
  manifest="${manifest}xcodebuild=$(xcodebuild -version 2>/dev/null | tr '\n' ';')"$'\n'
  printf '%s' "$manifest" | shasum -a 256 | awk '{print $1}'
}

driver_cache_valid() {
  local stored actual bundle exec_path plist archs tmp pkg_info payload_root payload_bin res_file dist_xml ok=0
  local plist_value
  [ -f "$DRIVER_CACHE_FINGERPRINT" ] || return 1
  stored="$(cat "$DRIVER_CACHE_FINGERPRINT" 2>/dev/null | tr -d '[:space:]')"
  actual="$(driver_inputs_hash 2>/dev/null || true)"
  [ -n "$stored" ] || return 1
  [ "$stored" = "$actual" ] || return 1
  bundle="$OUT/$DRIVER_NAME"
  exec_path="$bundle/Contents/MacOS/$DRIVER_EXECUTABLE"
  plist="$bundle/Contents/Info.plist"
  [ -d "$bundle" ] || return 1
  [ -f "$plist" ] || return 1
  [ -f "$OUT/$DRIVER_PKG_NAME" ] || return 1
  # Every plist field must be readable and match. plutil exits non-zero for a
  # missing key, but macOS 14/15 also print the error to STDOUT, so `|| true`
  # would compare error text; only a zero exit yields a value.
  plist_value="$(plutil -extract CFBundleIdentifier raw -o - "$plist" 2>/dev/null)" || plist_value=""
  [ "$plist_value" = "$DRIVER_BUNDLE_ID" ] || return 1
  plist_value="$(plutil -extract CFBundleName raw -o - "$plist" 2>/dev/null)" || plist_value=""
  [ "$plist_value" = "$DRIVER_CFBUNDLE_NAME" ] || return 1
  plist_value="$(plutil -extract CFBundleExecutable raw -o - "$plist" 2>/dev/null)" || plist_value=""
  [ "$plist_value" = "$DRIVER_EXECUTABLE" ] || return 1
  plist_value="$(plutil -extract CFBundleShortVersionString raw -o - "$plist" 2>/dev/null)" || plist_value=""
  [ "$plist_value" = "$VERSION" ] || return 1
  plist_value="$(plutil -extract CFBundleVersion raw -o - "$plist" 2>/dev/null)" || plist_value=""
  [ "$plist_value" = "$BUILD_NUMBER" ] || return 1
  plist_value="$(plutil -extract LSMinimumSystemVersion raw -o - "$plist" 2>/dev/null)" || plist_value=""
  [ "$plist_value" = "14.0" ] || return 1
  [ -f "$exec_path" ] && [ -x "$exec_path" ] || return 1
  archs="$(lipo -archs "$exec_path" 2>/dev/null || true)"
  archs="$(printf '%s' "$archs" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')"
  [ "$archs" = "arm64" ] || return 1
  codesign --verify --deep --strict "$bundle" >/dev/null 2>&1 || return 1
  for res_file in LICENSE NOTICE D3200Mic.icns; do
    [ -f "$bundle/Contents/Resources/$res_file" ] || return 1
  done
  if [ -n "$(find "$bundle" -name '._*' -print -quit)" ]; then
    return 1
  fi
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/build-driver-cache.XXXXXX")" || return 1
  if ! pkgutil --expand-full "$OUT/$DRIVER_PKG_NAME" "$tmp/expanded" >/dev/null 2>&1; then
    rm -rf "$tmp"
    return 1
  fi
  pkg_info=""
  payload_root=""
  if [ -f "$tmp/expanded/Distribution" ]; then
    dist_xml="$tmp/expanded/Distribution"
    if grep -qF 'hostArchitectures="arm64"' "$dist_xml" \
       && ! grep -qF 'x86_64' "$dist_xml" \
       && grep -qF '<os-version min="14.0"/>' "$dist_xml" \
       && grep -qF "pkg-ref id=\"$DRIVER_BUNDLE_ID\"" "$dist_xml"; then
      pkg_info="$tmp/expanded/driver.pkg/PackageInfo"
      payload_root="$tmp/expanded/driver.pkg/Payload"
    fi
  elif [ "${DRIVER_CACHE_SCHEMA:-0}" -le 2 ]; then
    pkg_info="$tmp/expanded/PackageInfo"
    payload_root="$tmp/expanded/Payload"
  fi
  payload_bin="$payload_root/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME/Contents/MacOS/$DRIVER_EXECUTABLE"
  if [ -n "$pkg_info" ] \
     && [ -f "$pkg_info" ] \
     && grep -qF "identifier=\"$DRIVER_BUNDLE_ID\"" "$pkg_info" \
     && grep -qF "version=\"$VERSION\"" "$pkg_info" \
     && grep -qF 'relocatable="false"' "$pkg_info" \
     && grep -qF "CFBundleShortVersionString=\"$VERSION\"" "$pkg_info" \
     && grep -qF "CFBundleVersion=\"$BUILD_NUMBER\"" "$pkg_info" \
     && [ -f "$payload_bin" ] \
     && cmp -s "$payload_bin" "$exec_path" \
     && [ -f "$payload_root/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME/Contents/Resources/NOTICE" ]; then
    ok=1
  fi
  rm -rf "$tmp"
  [ "$ok" -eq 1 ]
}

# ---------------------------------------------------------------- 0. quarantine
# Old-named artifacts must not keep sitting in dist/ next to the new ones:
# verify.sh --deployable asserts dist/ holds no soundcoreWork driver, and a stale
# one-click pkg is the exact thing that would install the old driver again.
# This happens here (before the build) so a fresh verify run is green.
step "0/9 Quarantining stale artifacts in dist/"
ARCH=""
mv_to_archive() { # <path>
  local rel dest
  if [ -z "$ARCH" ]; then
    # Only create the timestamp directory when something is really moved, so a
    # clean tree does not accumulate empty dist/archive/<ts>/ folders.
    ARCH="$DIST/archive/$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$ARCH"
  fi
  # Keep the path relative to dist/ so dist/X and dist/r4/X never collide in
  # the archive directory (mv would fail with "Directory not empty").
  rel="${1#"$DIST"/}"
  dest="$ARCH/$rel"
  mkdir -p "$(dirname "$dest")"
  echo "    archived: $rel -> ${ARCH#"$ROOT"/}/"
  mv "$1" "$dest"
}

# Driver artifacts from a previous product name must not keep sitting next to
# the current driver: they still carry the old bundle identity and could be
# installed by mistake. Match by bundle file name (and the pkg name derived
# from it), never by display name.
for stale in \
  "$DIST/$LEGACY_DRIVER_NAME_A" \
  "$DIST/$LEGACY_DRIVER_NAME_B" \
  "$DIST/r4/$LEGACY_DRIVER_NAME_A" \
  "$DIST/r4/$LEGACY_DRIVER_NAME_B" \
  "$DIST/${LEGACY_DRIVER_NAME_B%.driver}-Driver.pkg" \
  "$DIST/r4/${LEGACY_DRIVER_NAME_B%.driver}-Driver.pkg" \
  "$DIST/SoundcoreWork-Driver.pkg" \
  "$DIST/r4/SoundcoreWork-Driver.pkg"; do
  [ -e "$stale" ] || continue
  mv_to_archive "$stale"
done

ONE_CLICK="$DIST/$INSTALLER_NAME"
# Any other top-level one-click installer belongs to a previous product name.
# It must not sit next to the current one: it still embeds the old app and the
# old driver identity, and double-clicking it would reinstall them.
for pkg in "$DIST"/*-Installer.pkg; do
  [ -f "$pkg" ] || continue
  [ "$(basename "$pkg")" = "$INSTALLER_NAME" ] && continue
  mv_to_archive "$pkg"
done

# `pkgutil --payload-files` on a product archive only lists its first embedded
# component, so it cannot prove that a one-click pkg is free of the legacy
# driver. Expand the product and read every component's BOM and identifier.
one_click_is_stale() { # <installer.pkg>; 0 = stale/unreadable, 1 = looks current
  local tmp c stale=1
  local stale_ids="$LEGACY_DRIVER_IDS com.anker.ankerRecorder"
  local stale_bom="$LEGACY_DRIVER_NAMES 安克录音豆.app"
  tmp="$(mktemp -d)"
  if ! pkgutil --expand "$1" "$tmp/x" 2>/dev/null; then
    rm -rf "$tmp"
    return 0
  fi
  # Any old identity in the Distribution means the pkg still installs the old
  # product. The current Distribution must not contain these literals either
  # (its choice title is "虚拟麦克风 soundcore Work" and its driver pkg name is
  # D3200Mic-Driver.pkg, so none of them match).
  if grep -qE 'soundcoreWork|AnkerMic' "$tmp/x/Distribution" 2>/dev/null; then
    stale=0
  fi
  for c in "$tmp"/x/*.pkg; do
    [ -d "$c" ] || continue
    for id in $stale_ids; do
      if grep -qF "identifier=\"$id\"" "$c/PackageInfo" 2>/dev/null; then
        stale=0
      fi
    done
    # A component that is neither the current driver nor the current app can
    # only come from an older build (this also covers product identities that
    # are no longer spelled out anywhere in the tree).
    c_id=$(grep -o 'identifier="[^"]*"' "$c/PackageInfo" 2>/dev/null | head -1 | cut -d'"' -f2)
    if [ -n "$c_id" ] && [ "$c_id" != "$DRIVER_BUNDLE_ID" ] && [ "$c_id" != "$APP_BUNDLE_ID" ]; then
      stale=0
    fi
    if [ -f "$c/Bom" ]; then
      for entry in $stale_bom; do
        # Drain grep's input (no -q) so lsbom never dies of SIGPIPE under
        # pipefail before a long BOM listing is fully written.
        if lsbom -f "$c/Bom" 2>/dev/null | grep -F "$entry" >/dev/null; then
          stale=0
        fi
      done
    fi
  done
  rm -rf "$tmp"
  return "$stale"
}
if [ -f "$ONE_CLICK" ]; then
  if one_click_is_stale "$ONE_CLICK"; then
    mv_to_archive "$ONE_CLICK"
  fi
fi

NOTES="$DIST/$NOTES_NAME"
# Current notes legitimately mention the legacy bundles (preinstall/uninstall
# remove them). Only notes that predate the current driver name lack it.
if [ -f "$NOTES" ] && ! grep -qF "$DRIVER_NAME" "$NOTES"; then
  mv_to_archive "$NOTES"
fi

# Same rule for app bundles: only the current product name may stay in dist/.
for app in "$DIST"/*.app; do
  [ -d "$app" ] || continue
  [ "$(basename "$app")" = "$APP_NAME" ] && continue
  mv_to_archive "$app"
done

if [ -d "$DIST/$APP_NAME" ]; then
  # Do not guess from timestamps: the embedded bridge carries the default
  # device name and the plug-in bundle ID, so the binary itself says whether
  # the app predates the current identity. Run strings once and reuse it.
  APP_BRIDGE="$DIST/$APP_NAME/Contents/Resources/pcm2blackhole"
  APP_STRINGS=""
  if [ -f "$APP_BRIDGE" ]; then
    APP_STRINGS="$(strings -a "$APP_BRIDGE")"
  fi
  if [ -z "$APP_STRINGS" ] \
     || ! printf '%s' "$APP_STRINGS" | grep -F -- "$DEVICE_NAME" >/dev/null \
     || ! printf '%s' "$APP_STRINGS" | grep -F -- "$DRIVER_BUNDLE_ID" >/dev/null; then
    echo "    WARN: dist/$APP_NAME embeds a bridge without the current device name / plug-in ID." >&2
    echo "          Rebuild it with packaging/build-installer.sh (embedding happens in step 3)." >&2
  fi
fi

# ------------------------------------------------------------- 1. prerequisites
step "1/9 Checking sources and install scripts"
[ -f "$ROOT/blackhole-src/BlackHole/BlackHole.c" ] || fail "blackhole-src/BlackHole/BlackHole.c not found"
[ -d "$ROOT/blackhole-src/BlackHole.xcodeproj" ] || fail "blackhole-src/BlackHole.xcodeproj not found"
# The modified driver must not ship BlackHole branding; its own icon is a
# required resource. Fail here instead of letting xcodebuild die in the copy
# phase with no actionable message.
[ -f "$ROOT/blackhole-src/BlackHole/D3200Mic.icns" ] \
  || fail "missing blackhole-src/BlackHole/D3200Mic.icns (required driver icon; supplied by the icon work package)"
for s in preinstall postinstall; do
  [ -f "$SCRIPTS/$s" ] || fail "missing $SCRIPTS/$s (the driver pkg needs it; a pkg without preinstall would leave the legacy driver behind)"
done
# The repo is not under git, so file modes are not tracked: fix them here.
# Installer silently skips non-executable scripts.
chmod +x "$SCRIPTS/preinstall" "$SCRIPTS/postinstall"

# -------------------------------------------------------------------- 2. build
if driver_cache_valid; then
  DRIVER_REUSED=1
  step "2/9 Reusing driver bundle and pkg (inputs unchanged; sha256=$(cat "$DRIVER_CACHE_FINGERPRINT"))"
  # Keep the bundle binary and pkg newer than their sources so
  # build-installer.sh's stale-driver check stays satisfied; contents and
  # signature are unchanged.
  touch "$OUT/$DRIVER_NAME/Contents/MacOS/$DRIVER_EXECUTABLE"
  touch "$OUT/$DRIVER_PKG_NAME"
else
  DRIVER_REUSED=0
  step "2/9 Building BlackHole (Release, arm64-only, macOS 14.0)"
  rm -rf "$DERIV" "${OUT:?}/$DRIVER_NAME" "${OUT:?}/$DRIVER_PKG_NAME"
  mkdir -p "$OUT"
  xcodebuild \
    -project "$ROOT/blackhole-src/BlackHole.xcodeproj" \
    -target BlackHole \
    -configuration Release \
    SYMROOT="$DERIV" \
    OBJROOT="$DERIV/obj" \
    CONFIGURATION_BUILD_DIR="$DERIV/Release" \
    ARCHS="arm64" \
    ONLY_ACTIVE_ARCH=NO \
    MACOSX_DEPLOYMENT_TARGET=14.0 \
    PRODUCT_BUNDLE_IDENTIFIER="$DRIVER_BUNDLE_ID" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    DEVELOPMENT_TEAM="" \
    build

# ------------------------------------------------------------------- 3. rename
step "3/9 Copying bundle to dist/r4/$DRIVER_NAME"
FOUND=()
while IFS= read -r line; do
  [ -n "$line" ] && FOUND+=("$line")
done < <(find "$DERIV" -name 'BlackHole.driver' -type d -prune -print)
[ "${#FOUND[@]}" -eq 1 ] || fail "expected exactly one BlackHole.driver under $DERIV, found ${#FOUND[@]}"
SRC_DRIVER="${FOUND[0]}"
echo "    source: ${SRC_DRIVER#"$ROOT"/}"
ditto "$SRC_DRIVER" "$OUT/$DRIVER_NAME"

# The Xcode target is still called BlackHole, so the built bundle carries a
# Mach-O named BlackHole. Rename it here (before signing) so the shipped driver
# never exposes the upstream binary name. The plist is fixed in step 5.
# Only a zero plutil exit yields a value: macOS 14/15 print a missing-key
# error to STDOUT, which `|| true` would capture as the executable name.
BUILT_EXEC_NAME="$(plutil -extract CFBundleExecutable raw -o - "$OUT/$DRIVER_NAME/Contents/Info.plist" 2>/dev/null)" \
  || BUILT_EXEC_NAME=""
[ -n "$BUILT_EXEC_NAME" ] || fail "driver Info.plist has no CFBundleExecutable: $OUT/$DRIVER_NAME"
BUILT_EXEC="$OUT/$DRIVER_NAME/Contents/MacOS/$BUILT_EXEC_NAME"
[ -f "$BUILT_EXEC" ] || fail "built driver executable not found: $BUILT_EXEC"
if [ "$BUILT_EXEC_NAME" != "$DRIVER_EXECUTABLE" ]; then
  mv "$BUILT_EXEC" "$OUT/$DRIVER_NAME/Contents/MacOS/$DRIVER_EXECUTABLE"
fi

# --------------------------------------------------------------- 4. crude bits
step "4/9 Stripping AppleDouble detritus (must happen before signing)"
# Parentheses matter: without them -delete binds only to the second predicate
# and ._* survives, which then breaks the signature seal and pkg payload.
find "$OUT/$DRIVER_NAME" \( -name '._*' -o -name '.DS_Store' \) -delete
if [ -n "$(find "$OUT/$DRIVER_NAME" -name '._*' -print -quit)" ]; then
  fail "AppleDouble files still present in $OUT/$DRIVER_NAME"
fi

# ----------------------------------------------------------------- 5. plist
step "5/9 Fixing Info.plist"
PLIST="$OUT/$DRIVER_NAME/Contents/Info.plist"
[ -f "$PLIST" ] || fail "Info.plist missing at $PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $DRIVER_BUNDLE_ID" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleName $DRIVER_CFBUNDLE_NAME" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable $DRIVER_EXECUTABLE" "$PLIST"
# The driver version follows soundcore-manager/pubspec.yaml (short version +
# build number). Upstream blackhole-src/VERSION and CHANGELOG.md stay untouched.
inject_driver_plist_versions "$PLIST" "$VERSION" "$BUILD_NUMBER" \
  || fail "failed to set/read back CFBundleShortVersionString=$VERSION CFBundleVersion=$BUILD_NUMBER in $PLIST"
[ "$(plutil -extract CFBundleIdentifier raw -o - "$PLIST")" = "$DRIVER_BUNDLE_ID" ] \
  || fail "CFBundleIdentifier != $DRIVER_BUNDLE_ID"
[ "$(plutil -extract CFBundleName raw -o - "$PLIST")" = "$DRIVER_CFBUNDLE_NAME" ] \
  || fail "CFBundleName != $DRIVER_CFBUNDLE_NAME"
[ "$(plutil -extract CFBundleExecutable raw -o - "$PLIST")" = "$DRIVER_EXECUTABLE" ] \
  || fail "CFBundleExecutable != $DRIVER_EXECUTABLE"
EXEC_NAME="$(plutil -extract CFBundleExecutable raw -o - "$PLIST")"
EXEC="$OUT/$DRIVER_NAME/Contents/MacOS/$EXEC_NAME"
[ -x "$EXEC" ] || fail "executable not found or not executable: $EXEC"
[ "$(find "$OUT/$DRIVER_NAME/Contents/MacOS" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" = "1" ] \
  || fail "Contents/MacOS must contain exactly one file"
[ "$(find "$OUT/$DRIVER_NAME/Contents/MacOS" -mindepth 1 -maxdepth 1 -exec basename {} \;)" = "$DRIVER_EXECUTABLE" ] \
  || fail "Contents/MacOS must contain exactly $DRIVER_EXECUTABLE"
# The upstream branding assets must not ship inside the modified driver; the
# GPL LICENSE and the modification NOTICE stay because the bundle is a
# BlackHole derivative. A binary that ships without the NOTICE would be a GPL
# distribution with no modification statement, so copy and assert it here,
# before signing.
RESOURCES="$OUT/$DRIVER_NAME/Contents/Resources"
[ -f "$RESOURCES/LICENSE" ] || fail "driver bundle is missing Contents/Resources/LICENSE (GPL-3.0-only)"
[ -f "$ROOT/blackhole-src/NOTICE" ] || fail "missing blackhole-src/NOTICE (required in the driver bundle)"
install -m 0644 "$ROOT/blackhole-src/NOTICE" "$RESOURCES/NOTICE"
[ -f "$RESOURCES/NOTICE" ] || fail "driver bundle is missing Contents/Resources/NOTICE (GPL notice)"
for stale in BlackHole.icns README.md CHANGELOG.md VERSION; do
  [ ! -e "$RESOURCES/$stale" ] || fail "driver bundle still ships Contents/Resources/$stale (upstream branding/docs)"
done
[ -f "$RESOURCES/D3200Mic.icns" ] || fail "driver bundle is missing Contents/Resources/D3200Mic.icns"

# ----------------------------------------------------------------- 6. signing
step "6/9 Ad-hoc signing"
codesign --force --deep -s - "$OUT/$DRIVER_NAME"
codesign --verify --deep --strict --verbose=2 "$OUT/$DRIVER_NAME"

# ------------------------------------------------------------- 7. arch / name
step "7/9 Verifying architecture, minimum macOS and device name"
command -v vtool >/dev/null 2>&1 || fail "required tool not found: vtool"
ARCHS_OUT="$(lipo -archs "$EXEC")"
echo "    lipo -archs: $ARCHS_OUT"
NORM_ARCHS="$(printf '%s' "$ARCHS_OUT" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')"
if grep -q 'x86_64' <<< "$NORM_ARCHS"; then
  fail "driver must be arm64-only (lipo -archs: $ARCHS_OUT)"
fi
[ "$NORM_ARCHS" = "arm64" ] || fail "arm64 slice missing (lipo -archs: ${ARCHS_OUT:-empty})"
MINOS_OUT="$(vtool -show-build "$EXEC" 2>/dev/null | awk '
  $1 == "platform" { in_macos = ($2 == "MACOS"); next }
  $1 == "minos" && in_macos { print $2; exit }
')"
if [ "$MINOS_OUT" != "14.0" ]; then
  fail "driver minos is '${MINOS_OUT:-unknown}', expected 14.0 (MACOSX_DEPLOYMENT_TARGET=14.0)"
fi
echo "    architecture: arm64-only, minos: $MINOS_OUT"
STRINGS="$(strings -a "$EXEC")"
if ! printf '%s' "$STRINGS" | grep -F -- "$DEVICE_NAME" >/dev/null; then
  fail "binary does not contain \"$DEVICE_NAME\""
fi
if ! printf '%s' "$STRINGS" | grep -F -- "$DRIVER_BUNDLE_ID" >/dev/null; then
  fail "binary does not contain \"$DRIVER_BUNDLE_ID\""
fi
if printf '%s' "$STRINGS" | grep -F -- 'Anker Mic' >/dev/null; then
  fail "binary still contains the legacy name \"Anker Mic\""
fi
echo "    strings: \"$DEVICE_NAME\" and $DRIVER_BUNDLE_ID present, \"Anker Mic\" absent"

# ------------------------------------------------------------------- 8. pkg
step "8/9 Building $OUT/$DRIVER_PKG_NAME"
rm -rf "$PKGROOT"
mkdir -p "$PKGROOT/Library/Audio/Plug-Ins/HAL"
ditto "$OUT/$DRIVER_NAME" "$PKGROOT/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME"
find "$PKGROOT" \( -name '._*' -o -name '.DS_Store' \) -delete
# coreaudiod loads the HAL driver as root; keep every staged file readable no
# matter which umask produced it.
chmod -R a+rX "$PKGROOT/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME"
write_component_plist "$DERIV/driver-component.plist" \
  "Library/Audio/Plug-Ins/HAL/$DRIVER_NAME"
rm -f "$DERIV/driver.pkg" "$OUT/$DRIVER_PKG_NAME"
pkgbuild \
  --root "$PKGROOT" \
  --identifier "$DRIVER_BUNDLE_ID" \
  --version "$VERSION" \
  --component-plist "$DERIV/driver-component.plist" \
  --scripts "$SCRIPTS" \
  --install-location "/" \
  "$DERIV/driver.pkg"

cat > "$DERIV/driver-distribution.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
  <title>虚拟麦克风 $DEVICE_NAME</title>
  <organization>$DRIVER_BUNDLE_ID</organization>
  <options customize="never" require-scripts="true" hostArchitectures="arm64"/>
  <allowed-os-versions>
    <os-version min="14.0"/>
  </allowed-os-versions>
  <choices-outline>
    <line choice="driver"/>
  </choices-outline>
  <choice id="driver" title="虚拟麦克风 $DEVICE_NAME" description="安装 $DRIVER_NAME 并重载 CoreAudio">
    <pkg-ref id="$DRIVER_BUNDLE_ID"/>
  </choice>
  <pkg-ref id="$DRIVER_BUNDLE_ID" version="$VERSION">driver.pkg</pkg-ref>
</installer-gui-script>
XML

productbuild \
  --distribution "$DERIV/driver-distribution.xml" \
  --package-path "$DERIV" \
  "$OUT/$DRIVER_PKG_NAME"
fi

# ------------------------------------------------------------------ 9. verify
step "9/9 Verifying pkg Distribution and payload"
VERIFY_TMP="$(mktemp -d "${TMPDIR:-/tmp}/build-driver-verify.XXXXXX")"
trap 'rm -rf "$VERIFY_TMP"' EXIT
pkgutil --expand-full "$OUT/$DRIVER_PKG_NAME" "$VERIFY_TMP/x" \
  || fail "cannot expand $OUT/$DRIVER_PKG_NAME"
DIST_XML="$VERIFY_TMP/x/Distribution"
[ -f "$DIST_XML" ] || fail "$DRIVER_PKG_NAME is missing Distribution XML (must be a productbuild archive)"
grep -qF "pkg-ref id=\"$DRIVER_BUNDLE_ID\"" "$DIST_XML" \
  || fail "$DRIVER_PKG_NAME Distribution does not reference $DRIVER_BUNDLE_ID"
if grep -qF 'hostArchitectures="arm64"' "$DIST_XML" \
   && ! grep -qF 'x86_64' "$DIST_XML"; then
  :
else
  fail "$DRIVER_PKG_NAME Distribution does not declare hostArchitectures=arm64 only"
fi
grep -qF '<os-version min="14.0"/>' "$DIST_XML" \
  || fail "$DRIVER_PKG_NAME Distribution does not require macOS 14.0"
[ -d "$VERIFY_TMP/x/driver.pkg" ] \
  || fail "$DRIVER_PKG_NAME does not embed driver.pkg"
PAYLOAD="$(lsbom -s "$VERIFY_TMP/x/driver.pkg/Bom")"
printf '%s\n' "$PAYLOAD" | grep -F "HAL/$DRIVER_NAME" >/dev/null \
  || fail "pkg payload has no HAL/$DRIVER_NAME"
printf '%s\n' "$PAYLOAD" | grep -F "HAL/$DRIVER_NAME/Contents/Resources/NOTICE" >/dev/null \
  || fail "pkg payload has no Contents/Resources/NOTICE (GPL modification notice)"
for legacy in $LEGACY_DRIVER_NAMES; do
  if printf '%s\n' "$PAYLOAD" | grep -F "$legacy" >/dev/null; then
    fail "pkg payload still contains $legacy"
  fi
done
if printf '%s\n' "$PAYLOAD" | grep -F 'BlackHole2ch' >/dev/null; then
  fail "pkg payload contains BlackHole2ch"
fi
if printf '%s\n' "$PAYLOAD" | grep '\._' >/dev/null; then
  # AppleDouble entries are unavoidable on this OS: macOS stamps
  # com.apple.provenance on every created file and refuses to remove it
  # (xattr -d exits 0 but the attribute stays), so pkgbuild encodes it as ._X.
  # The currently shipped pkg has the same entries and installs fine
  # (Installer folds them back into xattrs). What must never happen is an
  # orphan ._X without a real X.
  ORPHANS=0
  while IFS= read -r ad; do
    base="${ad%/*}/$(basename "$ad" | cut -c3-)"
    if ! printf '%s\n' "$PAYLOAD" | grep -xF "$base" >/dev/null; then
      echo "    orphan AppleDouble: $ad" >&2
      ORPHANS=$((ORPHANS + 1))
    fi
  done < <(printf '%s\n' "$PAYLOAD" | grep -E '(^|/)\._')
  [ "$ORPHANS" -eq 0 ] || fail "pkg payload has $ORPHANS orphan AppleDouble entry/entries"
  echo "    note: AppleDouble entries present but all paired with real files (OS provenance xattr)"
fi
rm -rf "$VERIFY_TMP"
trap - EXIT

# Only a verified build writes the cache fingerprint, and only after the pkg
# passed the checks above. A failed build has already removed the old outputs.
if [ "${DRIVER_REUSED:-0}" -ne 1 ]; then
  FRESH_FINGERPRINT="$(driver_inputs_hash)" || fail "cannot compute the driver inputs hash"
  [ -n "$FRESH_FINGERPRINT" ] || fail "driver inputs hash is empty"
  mkdir -p "$DERIV"
  FP_TMP="$DERIV/.driver-inputs.sha256.$$"
  printf '%s\n' "$FRESH_FINGERPRINT" > "$FP_TMP"
  mv -f "$FP_TMP" "$DRIVER_CACHE_FINGERPRINT"
fi

echo
echo "Done (nothing was installed):"
ls -lh "$OUT"
echo
echo "Verify locally:  ./packaging/verify.sh --deployable"
