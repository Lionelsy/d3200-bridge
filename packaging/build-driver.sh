#!/bin/bash
# Builds the "soundcore Work" HAL virtual audio driver (universal, Release) and
# a standalone driver pkg. Build only: this script never installs anything.
#
#   dist/r4/D3200Mic.driver                 universal BlackHole bundle, renamed
#   dist/r4/D3200Mic-Driver.pkg             pkgbuild output (payload under HAL)
#
# Never calls sudo, never writes /Library/Audio/Plug-Ins/HAL, never reloads
# coreaudiod. Deploying is the user's call (see packaging/build-installer.sh).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
OUT="$DIST/r4"
DERIV="$ROOT/build-packaging-r4"
PKGROOT="$DERIV/pkgroot"
SCRIPTS="$ROOT/packaging/driver-scripts"

fail() { echo "ERROR: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

PRODUCT_ENV="$ROOT/packaging/product.env"
[ -f "$PRODUCT_ENV" ] || fail "missing $PRODUCT_ENV"
# shellcheck disable=SC1090
. "$PRODUCT_ENV"
# Version comes from the app manifest; VERSION still overrides for a one-off
# build. A missing/blank version must never fall back to a made-up number.
VERSION="${VERSION:-$(sed -n 's/^version:[[:space:]]*\([0-9][0-9A-Za-z.-]*\).*/\1/p' "$ROOT/soundcore-manager/pubspec.yaml" | head -1)}"
[ -n "$VERSION" ] || fail "VERSION is unset and soundcore-manager/pubspec.yaml has no parseable version"

# ---------------------------------------------------------------- 0. quarantine
# Old-named artifacts must not keep sitting in dist/ next to the new ones:
# verify-r4.sh asserts dist/ holds no soundcoreWork driver, and a stale
# one-click pkg is the exact thing that would install the old driver again.
# This happens here (before the build) so a fresh verify run is green.
step "0/9 Quarantining stale artifacts in dist/"
ARCH=""
QUARANTINED=0
mv_to_archive() { # <path>
  if [ -z "$ARCH" ]; then
    # Only create the timestamp directory when something is really moved, so a
    # clean tree does not accumulate empty dist/archive/<ts>/ folders.
    ARCH="$DIST/archive/$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$ARCH"
  fi
  echo "    archived: $(basename "$1") -> ${ARCH#"$ROOT"/}/"
  mv "$1" "$ARCH/"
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
  QUARANTINED=1
done

ONE_CLICK="$DIST/$INSTALLER_NAME"
# Any other top-level one-click installer belongs to a previous product name.
# It must not sit next to the current one: it still embeds the old app and the
# old driver identity, and double-clicking it would reinstall them.
for pkg in "$DIST"/*-Installer.pkg; do
  [ -f "$pkg" ] || continue
  [ "$(basename "$pkg")" = "$INSTALLER_NAME" ] && continue
  mv_to_archive "$pkg"
  QUARANTINED=1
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
        if lsbom -f "$c/Bom" 2>/dev/null | grep -qF "$entry"; then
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
    QUARANTINED=1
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
  QUARANTINED=1
done

if [ -d "$DIST/$APP_NAME" ]; then
  # Do not guess from timestamps: the embedded bridge carries the default
  # device name and the plug-in bundle ID, so the binary itself says whether
  # the app predates the current identity.
  APP_BRIDGE="$DIST/$APP_NAME/Contents/Resources/pcm2blackhole"
  if [ ! -f "$APP_BRIDGE" ] \
     || ! strings -a "$APP_BRIDGE" | grep -qF "$DEVICE_NAME" \
     || ! strings -a "$APP_BRIDGE" | grep -qF "$DRIVER_BUNDLE_ID"; then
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
step "2/9 Building BlackHole (Release, arm64 + x86_64)"
rm -rf "$DERIV" "$OUT/$DRIVER_NAME"
mkdir -p "$OUT"
xcodebuild \
  -project "$ROOT/blackhole-src/BlackHole.xcodeproj" \
  -target BlackHole \
  -configuration Release \
  SYMROOT="$DERIV" \
  OBJROOT="$DERIV/obj" \
  CONFIGURATION_BUILD_DIR="$DERIV/Release" \
  ARCHS="arm64 x86_64" \
  ONLY_ACTIVE_ARCH=NO \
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
BUILT_EXEC_NAME="$(plutil -extract CFBundleExecutable raw -o - "$OUT/$DRIVER_NAME/Contents/Info.plist" 2>/dev/null || true)"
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
if find "$OUT/$DRIVER_NAME" -name '._*' | grep -q .; then
  fail "AppleDouble files still present in $OUT/$DRIVER_NAME"
fi

# ----------------------------------------------------------------- 5. plist
step "5/9 Fixing Info.plist"
PLIST="$OUT/$DRIVER_NAME/Contents/Info.plist"
[ -f "$PLIST" ] || fail "Info.plist missing at $PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $DRIVER_BUNDLE_ID" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleName $DRIVER_CFBUNDLE_NAME" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable $DRIVER_EXECUTABLE" "$PLIST"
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
step "7/9 Verifying architectures and device name"
ARCHS_OUT="$(lipo -archs "$EXEC")"
echo "    lipo -archs: $ARCHS_OUT"
case "$ARCHS_OUT" in
  *arm64*) ;;
  *) fail "arm64 slice missing" ;;
esac
case "$ARCHS_OUT" in
  *x86_64*) ;;
  *) fail "x86_64 slice missing" ;;
esac
STRINGS="$(strings -a "$EXEC")"
if ! printf '%s' "$STRINGS" | grep -qF "$DEVICE_NAME"; then
  fail "binary does not contain \"$DEVICE_NAME\""
fi
if ! printf '%s' "$STRINGS" | grep -qF "$DRIVER_BUNDLE_ID"; then
  fail "binary does not contain \"$DRIVER_BUNDLE_ID\""
fi
if printf '%s' "$STRINGS" | grep -qF 'Anker Mic'; then
  fail "binary still contains the legacy name \"Anker Mic\""
fi
echo "    strings: \"$DEVICE_NAME\" and $DRIVER_BUNDLE_ID present, \"Anker Mic\" absent"

# ------------------------------------------------------------------- 8. pkg
step "8/9 Building $OUT/$DRIVER_PKG_NAME"
rm -rf "$PKGROOT"
mkdir -p "$PKGROOT/Library/Audio/Plug-Ins/HAL"
ditto "$OUT/$DRIVER_NAME" "$PKGROOT/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME"
find "$PKGROOT" \( -name '._*' -o -name '.DS_Store' \) -delete
pkgbuild \
  --root "$PKGROOT" \
  --identifier "$DRIVER_BUNDLE_ID" \
  --version "$VERSION" \
  --scripts "$SCRIPTS" \
  --install-location "/" \
  "$OUT/$DRIVER_PKG_NAME"

# ------------------------------------------------------------------ 9. verify
step "9/9 Verifying pkg payload"
PAYLOAD="$(pkgutil --payload-files "$OUT/$DRIVER_PKG_NAME")"
printf '%s\n' "$PAYLOAD" | grep -qF "HAL/$DRIVER_NAME" \
  || fail "pkg payload has no HAL/$DRIVER_NAME"
printf '%s\n' "$PAYLOAD" | grep -qF "HAL/$DRIVER_NAME/Contents/Resources/NOTICE" \
  || fail "pkg payload has no Contents/Resources/NOTICE (GPL modification notice)"
for legacy in $LEGACY_DRIVER_NAMES; do
  if printf '%s\n' "$PAYLOAD" | grep -qF "$legacy"; then
    fail "pkg payload still contains $legacy"
  fi
done
if printf '%s\n' "$PAYLOAD" | grep -qF 'BlackHole2ch'; then
  fail "pkg payload contains BlackHole2ch"
fi
if printf '%s\n' "$PAYLOAD" | grep -q '\._'; then
  # AppleDouble entries are unavoidable on this OS: macOS stamps
  # com.apple.provenance on every created file and refuses to remove it
  # (xattr -d exits 0 but the attribute stays), so pkgbuild encodes it as ._X.
  # The currently shipped pkg has the same entries and installs fine
  # (Installer folds them back into xattrs). What must never happen is an
  # orphan ._X without a real X.
  ORPHANS=0
  while IFS= read -r ad; do
    base="${ad%/*}/$(basename "$ad" | cut -c3-)"
    if ! printf '%s\n' "$PAYLOAD" | grep -qxF "$base"; then
      echo "    orphan AppleDouble: $ad" >&2
      ORPHANS=$((ORPHANS + 1))
    fi
  done < <(printf '%s\n' "$PAYLOAD" | grep -E '(^|/)\._')
  [ "$ORPHANS" -eq 0 ] || fail "pkg payload has $ORPHANS orphan AppleDouble entry/entries"
  echo "    note: AppleDouble entries present but all paired with real files (OS provenance xattr)"
fi

echo
echo "Done (nothing was installed):"
ls -lh "$OUT"
echo
echo "Verify locally:  ./packaging/verify-r4.sh --require-artifacts"
