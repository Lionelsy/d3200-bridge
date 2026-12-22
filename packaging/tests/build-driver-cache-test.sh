#!/bin/bash
# Cache-reuse tests for packaging/build-driver.sh.
#
# The cache helpers (list_driver_inputs / driver_inputs_hash / driver_cache_valid)
# are lifted verbatim from build-driver.sh and exercised against a synthetic
# tree with real pkgbuild/pkgutil and PATH-stubbed xcodebuild/lipo/codesign:
#   - the input hash covers every source/script/manifest input, VERSION,
#     BUILD_NUMBER and the Xcode version, and is stable across calls;
#   - any changed input or version invalidates the fingerprint;
#   - a valid fingerprint alone is not enough: bundle/plist/executable/lipo/
#     codesign/resources/AppleDouble and the expanded pkg (identifier, version,
#     relocatable, bundle attrs, payload binary byte-match, NOTICE) are all
#     re-verified, and any mismatch falls back to a full build;
#   - the driver is arm64-only for macOS 14.0: LSMinimumSystemVersion must be
#     14.0 and lipo -archs must be exactly arm64 (universal / x86_64 / arm64e
#     or a pre-14.0 floor invalidate the cache);
#   - static wiring: the full-build branch removes old outputs before xcodebuild
#     and only a successful fresh build writes the fingerprint.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT_REAL="$(cd "$HERE/../.." && pwd)"
BUILD_DRIVER="$ROOT_REAL/packaging/build-driver.sh"
[ -f "$BUILD_DRIVER" ] || { echo "missing build-driver.sh: $BUILD_DRIVER" >&2; exit 2; }
for tool in pkgbuild pkgutil plutil shasum; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing required command: $tool" >&2; exit 2; }
done
# shellcheck disable=SC1090
. "$ROOT_REAL/packaging/product.env"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/build-driver-cache-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

extract_func() { # <name>
  awk -v fn="$1" '
    $0 ~ "^" fn "\\(\\) \\{" { flag=1 }
    flag { print }
    flag && /^\}$/ { exit }
  ' "$BUILD_DRIVER"
}

FUNCS="$WORK/cache-funcs.sh"
: > "$FUNCS"
for fn in list_driver_inputs driver_inputs_hash driver_cache_valid; do
  body="$(extract_func "$fn")"
  [ -n "$body" ] || { echo "cannot extract $fn from build-driver.sh" >&2; exit 2; }
  printf '%s\n\n' "$body" >> "$FUNCS"
done

# ---- stubs: xcodebuild / lipo / codesign -------------------------------------
STUBBIN="$WORK/stubbin"
STUBSTATE="$WORK/stubstate"
mkdir -p "$STUBBIN" "$STUBSTATE"

cat > "$STUBBIN/xcodebuild" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-version" ]; then
  if [ -f "$STUBSTATE/xcode1" ]; then
    cat "$STUBSTATE/xcode1"
  else
    printf 'Xcode 26.0\n'
  fi
  if [ -f "$STUBSTATE/xcode2" ]; then
    cat "$STUBSTATE/xcode2"
  else
    printf 'Build version 17A\n'
  fi
  exit 0
fi
exit 1
EOF
cat > "$STUBBIN/lipo" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-archs" ]; then
  if [ -f "$STUBSTATE/lipo_archs" ]; then
    cat "$STUBSTATE/lipo_archs"
  else
    printf 'arm64\n'
  fi
  exit 0
fi
exit 1
EOF
cat > "$STUBBIN/codesign" <<'EOF'
#!/bin/bash
if [ -f "$STUBSTATE/codesign_fail" ]; then
  echo "simulated codesign failure" >&2
  exit 1
fi
exit 0
EOF
chmod +x "$STUBBIN/xcodebuild" "$STUBBIN/lipo" "$STUBBIN/codesign"

F="$WORK/fake-root"
PKGROOT="$WORK/pkgroot"
COMP_PLIST="$WORK/driver-component.plist"
cat > "$COMP_PLIST" <<EOF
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
    <string>Library/Audio/Plug-Ins/HAL/$DRIVER_NAME</string>
  </dict>
</array>
</plist>
EOF

CACHE_SCHEMA="$(sed -n 's/^DRIVER_CACHE_SCHEMA=//p' "$BUILD_DRIVER" | head -1)"
[ -n "$CACHE_SCHEMA" ] || { echo "cannot read DRIVER_CACHE_SCHEMA from build-driver.sh" >&2; exit 2; }

run_cache_fn() { # <hash|list|valid> [version] [build]
  local action="$1" ver="${2:-1.2.0}" bld="${3:-10}"
  (
    set -uo pipefail
    . "$FUNCS"
    ROOT="$F"
    DIST="$F/dist"
    OUT="$F/dist/r4"
    DERIV="$F/build-packaging-r4"
    VERSION="$ver"
    BUILD_NUMBER="$bld"
    DRIVER_CACHE_SCHEMA="$CACHE_SCHEMA"
    DRIVER_CACHE_FINGERPRINT="$DERIV/driver-inputs.sha256"
    PATH="$STUBBIN:$PATH"
    STUBSTATE="$STUBSTATE"
    export PATH STUBSTATE
    case "$action" in
      hash) driver_inputs_hash ;;
      list) list_driver_inputs ;;
      valid) driver_cache_valid ;;
      *) exit 2 ;;
    esac
  )
}

hash_of() { run_cache_fn hash "$@" 2>/dev/null; }

build_pkg_from() { # <root> <version> <out>
  rm -f "$3"
  pkgbuild --root "$1" --identifier "$DRIVER_BUNDLE_ID" --version "$2" \
    --component-plist "$COMP_PLIST" --scripts "$F/packaging/driver-scripts" "$3" >/dev/null
}

make_pkgroot() { # <root> [binary-text]
  local root="$1" bintext="${2:-driver-binary-v1}"
  local bundle="$root/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME"
  rm -rf "$root"
  mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
  cat > "$bundle/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$DRIVER_BUNDLE_ID</string>
  <key>CFBundleName</key><string>$DRIVER_CFBUNDLE_NAME</string>
  <key>CFBundleExecutable</key><string>$DRIVER_EXECUTABLE</string>
  <key>CFBundleShortVersionString</key><string>1.2.0</string>
  <key>CFBundleVersion</key><string>10</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
</dict>
</plist>
EOF
  printf '%s\n' "$bintext" > "$bundle/Contents/MacOS/$DRIVER_EXECUTABLE"
  chmod 755 "$bundle/Contents/MacOS/$DRIVER_EXECUTABLE"
  printf 'license text\n' > "$bundle/Contents/Resources/LICENSE"
  printf 'notice text\n' > "$bundle/Contents/Resources/NOTICE"
  printf 'icns fixture\n' > "$bundle/Contents/Resources/D3200Mic.icns"
}

make_fixture() { # resets $F to a valid cached state; prints baseline hash
  rm -rf "$F" "$PKGROOT" "$STUBSTATE"
  mkdir -p "$F/blackhole-src/BlackHole" "$F/blackhole-src/BlackHole.xcodeproj" \
    "$F/packaging/driver-scripts" "$F/soundcore-manager" \
    "$F/dist/r4" "$F/build-packaging-r4" "$STUBSTATE"
  printf '// C source\n' > "$F/blackhole-src/BlackHole/BlackHole.c"
  printf '// plist source\n' > "$F/blackhole-src/BlackHole/BlackHole.plist"
  printf '// notice\n' > "$F/blackhole-src/NOTICE"
  printf '// license\n' > "$F/blackhole-src/LICENSE"
  printf '// pbxproj\n' > "$F/blackhole-src/BlackHole.xcodeproj/project.pbxproj"
  printf '#!/bin/bash\nexit 0\n' > "$F/packaging/driver-scripts/preinstall"
  printf '#!/bin/bash\nexit 0\n' > "$F/packaging/driver-scripts/postinstall"
  cp "$ROOT_REAL/packaging/product.env" "$F/packaging/product.env"
  cp "$BUILD_DRIVER" "$F/packaging/build-driver.sh"
  printf 'version: 1.2.0+10\n' > "$F/soundcore-manager/pubspec.yaml"

  make_pkgroot "$PKGROOT"
  cp -R "$PKGROOT/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME" "$F/dist/r4/$DRIVER_NAME"
  build_pkg_from "$PKGROOT" 1.2.0 "$F/dist/r4/$DRIVER_PKG_NAME"

  local h
  h="$(hash_of)"
  [ -n "$h" ] || { echo "fixture hash failed" >&2; exit 2; }
  printf '%s\n' "$h" > "$F/build-packaging-r4/driver-inputs.sha256"
  printf '%s\n' "$h"
}

# ---- 1. input hash stability and coverage ------------------------------------
BASE_HASH="$(make_fixture)"
CASES=$((CASES + 1))
h2="$(hash_of)"
if printf '%s' "$BASE_HASH" | grep -Eq '^[0-9a-f]{64}$' && [ "$BASE_HASH" = "$h2" ]; then
  ok "driver input hash is a stable 64-hex digest across calls"
else
  bad "driver input hash unstable or malformed ($BASE_HASH vs $h2)"
fi

CASES=$((CASES + 1))
if run_cache_fn valid >/dev/null 2>&1; then
  ok "matching fingerprint with valid bundle/pkg passes driver_cache_valid"
else
  bad "baseline fixture was rejected by driver_cache_valid"
fi

CASES=$((CASES + 1))
if [ "$CACHE_SCHEMA" = "2" ]; then
  ok "driver cache schema is bumped to 2 (arm64/macOS 14 output contract)"
else
  bad "DRIVER_CACHE_SCHEMA is '$CACHE_SCHEMA', expected 2"
fi

# Every listed input changes the hash. Modify a copy of the whole input tree's
# relevant files one at a time.
INPUT_TEST="$(make_fixture)"
for rel in \
  blackhole-src/BlackHole/BlackHole.c \
  blackhole-src/BlackHole/BlackHole.plist \
  blackhole-src/NOTICE \
  blackhole-src/LICENSE \
  blackhole-src/BlackHole.xcodeproj/project.pbxproj \
  packaging/driver-scripts/preinstall \
  packaging/driver-scripts/postinstall \
  packaging/product.env \
  soundcore-manager/pubspec.yaml \
  packaging/build-driver.sh; do
  save="$WORK/saved-input"
  cp "$F/$rel" "$save"
  printf '\n# mutated\n' >> "$F/$rel"
  CASES=$((CASES + 1))
  new_hash="$(hash_of)"
  if [ -n "$new_hash" ] && [ "$new_hash" != "$BASE_HASH" ] \
     && ! run_cache_fn valid >/dev/null 2>&1; then
    ok "input change invalidates hash and cache: $rel"
  else
    bad "input change was not detected: $rel (old=$BASE_HASH new=$new_hash)"
  fi
  cp "$save" "$F/$rel"
done

# Adding a new file under blackhole-src/BlackHole is an input change too.
CASES=$((CASES + 1))
printf '// extra\n' > "$F/blackhole-src/BlackHole/NewFile.c"
extra_hash="$(hash_of)"
if [ -n "$extra_hash" ] && [ "$extra_hash" != "$BASE_HASH" ] \
   && ! run_cache_fn valid >/dev/null 2>&1; then
  ok "new file under blackhole-src/BlackHole invalidates the cache"
else
  bad "new file under BlackHole source dir was not detected"
fi
rm -f "$F/blackhole-src/BlackHole/NewFile.c"

# Adding a file under packaging/driver-scripts is an input change too:
# pkgbuild --scripts packs every file in that directory.
CASES=$((CASES + 1))
printf '#!/bin/bash\necho extra\n' > "$F/packaging/driver-scripts/extra-helper.sh"
extra_script_hash="$(hash_of)"
if [ -n "$extra_script_hash" ] && [ "$extra_script_hash" != "$BASE_HASH" ] \
   && ! run_cache_fn valid >/dev/null 2>&1; then
  ok "new file under packaging/driver-scripts invalidates the cache"
else
  bad "new file under packaging/driver-scripts was not detected"
fi
rm -f "$F/packaging/driver-scripts/extra-helper.sh"

# Removing an extra file from packaging/driver-scripts must reject a cache
# whose pkg was built while that file was still packed.
CASES=$((CASES + 1))
printf '#!/bin/bash\necho extra\n' > "$F/packaging/driver-scripts/extra-helper.sh"
build_pkg_from "$PKGROOT" 1.2.0 "$F/dist/r4/$DRIVER_PKG_NAME"
with_extra_hash="$(hash_of)"
printf '%s\n' "$with_extra_hash" > "$F/build-packaging-r4/driver-inputs.sha256"
if [ -n "$with_extra_hash" ] && run_cache_fn valid >/dev/null 2>&1; then
  rm -f "$F/packaging/driver-scripts/extra-helper.sh"
  removed_hash="$(hash_of)"
  if [ -n "$removed_hash" ] && [ "$removed_hash" != "$with_extra_hash" ] \
     && ! run_cache_fn valid >/dev/null 2>&1; then
    ok "removing a file from packaging/driver-scripts invalidates the cache"
  else
    bad "removal of an extra driver-scripts file was not detected"
  fi
else
  bad "baseline with an extra driver-scripts file was rejected"
fi

# Missing input fails the hash calculation.
CASES=$((CASES + 1))
rm -f "$F/soundcore-manager/pubspec.yaml"
if hash_of >/dev/null 2>&1; then
  bad "missing input did not fail driver_inputs_hash"
else
  ok "missing input fails driver_inputs_hash (fail-closed)"
fi
printf 'version: 1.2.0+10\n' > "$F/soundcore-manager/pubspec.yaml"

# VERSION / BUILD_NUMBER / xcodebuild version are part of the hash.
CASES=$((CASES + 1))
ver_hash="$(hash_of 1.2.1 10)"
bld_hash="$(hash_of 1.2.0 11)"
if [ -n "$ver_hash" ] && [ "$ver_hash" != "$BASE_HASH" ] \
   && [ -n "$bld_hash" ] && [ "$bld_hash" != "$BASE_HASH" ] \
   && [ "$ver_hash" != "$bld_hash" ]; then
  ok "VERSION and BUILD_NUMBER overrides change the input hash"
else
  bad "VERSION/BUILD_NUMBER are not part of the input hash"
fi

CASES=$((CASES + 1))
printf 'Xcode 27.0\n' > "$STUBSTATE/xcode1"
printf 'Build version 99Z\n' > "$STUBSTATE/xcode2"
xcode_hash="$(hash_of)"
if [ -n "$xcode_hash" ] && [ "$xcode_hash" != "$BASE_HASH" ]; then
  ok "xcodebuild -version output is part of the input hash"
else
  bad "xcodebuild version change did not change the hash"
fi
rm -f "$STUBSTATE/xcode1" "$STUBSTATE/xcode2"

# ---- 2. output invariants ----------------------------------------------------
expect_invalid() { # <desc> <set up mutation from valid baseline>
  local desc="$1"
  make_fixture >/dev/null
  eval "$2"
  CASES=$((CASES + 1))
  if ! run_cache_fn valid >/dev/null 2>&1; then
    ok "$desc"
  else
    bad "$desc (cache was accepted)"
  fi
}

BUNDLE_REL="dist/r4/$DRIVER_NAME"
PLIST_REL="$BUNDLE_REL/Contents/Info.plist"
EXEC_REL="$BUNDLE_REL/Contents/MacOS/$DRIVER_EXECUTABLE"
PKG_REL="dist/r4/$DRIVER_PKG_NAME"

expect_invalid "missing fingerprint file invalidates cache" \
  'rm -f "$F/build-packaging-r4/driver-inputs.sha256"'
expect_invalid "mismatched fingerprint invalidates cache" \
  'printf "0000000000000000000000000000000000000000000000000000000000000000\n" > "$F/build-packaging-r4/driver-inputs.sha256"'
expect_invalid "missing bundle invalidates cache" \
  'rm -rf "$F/$BUNDLE_REL"'
expect_invalid "missing bundle Info.plist invalidates cache" \
  'rm -f "$F/$PLIST_REL"'
expect_invalid "wrong CFBundleIdentifier invalidates cache" \
  '/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier wrong.id" "$F/$PLIST_REL" >/dev/null'
expect_invalid "wrong CFBundleName invalidates cache" \
  '/usr/libexec/PlistBuddy -c "Set :CFBundleName Wrong Name" "$F/$PLIST_REL" >/dev/null'
expect_invalid "wrong CFBundleExecutable invalidates cache" \
  '/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable WrongExec" "$F/$PLIST_REL" >/dev/null'
expect_invalid "wrong CFBundleShortVersionString invalidates cache" \
  '/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString 9.9.9" "$F/$PLIST_REL" >/dev/null'
expect_invalid "wrong CFBundleVersion invalidates cache" \
  '/usr/libexec/PlistBuddy -c "Set :CFBundleVersion 99" "$F/$PLIST_REL" >/dev/null'
expect_invalid "missing LSMinimumSystemVersion invalidates cache" \
  '/usr/libexec/PlistBuddy -c "Delete :LSMinimumSystemVersion" "$F/$PLIST_REL" >/dev/null'
expect_invalid "LSMinimumSystemVersion 13.0 invalidates cache" \
  '/usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion 13.0" "$F/$PLIST_REL" >/dev/null'
expect_invalid "LSMinimumSystemVersion 14.1 invalidates cache" \
  '/usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion 14.1" "$F/$PLIST_REL" >/dev/null'
expect_invalid "non-executable driver binary invalidates cache" \
  'chmod 644 "$F/$EXEC_REL"'
expect_invalid "missing Resources/NOTICE invalidates cache" \
  'rm -f "$F/$BUNDLE_REL/Contents/Resources/NOTICE"'
expect_invalid "missing Resources/LICENSE invalidates cache" \
  'rm -f "$F/$BUNDLE_REL/Contents/Resources/LICENSE"'
expect_invalid "missing Resources/D3200Mic.icns invalidates cache" \
  'rm -f "$F/$BUNDLE_REL/Contents/Resources/D3200Mic.icns"'
expect_invalid "AppleDouble file in bundle invalidates cache" \
  'printf "stale\n" > "$F/$BUNDLE_REL/Contents/._junk"'
expect_invalid "missing driver pkg invalidates cache" \
  'rm -f "$F/$PKG_REL"'
expect_invalid "unexpandable driver pkg invalidates cache" \
  'printf "not a pkg\n" > "$F/$PKG_REL"'

CASES=$((CASES + 1))
make_fixture >/dev/null
printf 'arm64\n' > "$STUBSTATE/lipo_archs"
if run_cache_fn valid >/dev/null 2>&1; then
  ok "arm64-only driver binary passes the cache check"
else
  bad "arm64-only driver binary was rejected"
fi
for bad_archs in 'x86_64 arm64' 'x86_64' 'arm64e'; do
  CASES=$((CASES + 1))
  printf '%s\n' "$bad_archs" > "$STUBSTATE/lipo_archs"
  if ! run_cache_fn valid >/dev/null 2>&1; then
    ok "lipo -archs '$bad_archs' invalidates cache"
  else
    bad "lipo -archs '$bad_archs' was accepted (driver must be arm64-only)"
  fi
done
rm -f "$STUBSTATE/lipo_archs"

expect_invalid "codesign verification failure invalidates cache" \
  'touch "$STUBSTATE/codesign_fail"'

expect_invalid "pkg PackageInfo version mismatch invalidates cache" \
  'build_pkg_from "$PKGROOT" 9.9.9 "$F/$PKG_REL"'

CASES=$((CASES + 1))
make_fixture >/dev/null
GOOD_PKG="$WORK/good-driver.pkg"
cp "$F/$PKG_REL" "$GOOD_PKG"
EXP="$WORK/reloc-expand"
rm -rf "$EXP"
pkgutil --expand "$GOOD_PKG" "$EXP" >/dev/null 2>&1
sed -i '' 's/relocatable="false"/relocatable="true"/' "$EXP/PackageInfo"
pkgutil --flatten "$EXP" "$F/$PKG_REL" >/dev/null 2>&1 || true
if grep -qF 'relocatable="true"' "$EXP/PackageInfo" \
   && ! run_cache_fn valid >/dev/null 2>&1; then
  ok "relocatable pkg PackageInfo invalidates cache"
else
  bad "relocatable pkg PackageInfo was accepted"
fi

expect_invalid "payload binary differing from bundle binary invalidates cache" \
  'make_pkgroot "$WORK/altroot" "driver-binary-v2"; build_pkg_from "$WORK/altroot" 1.2.0 "$F/$PKG_REL"'

expect_invalid "payload missing Resources/NOTICE invalidates cache" \
  'make_pkgroot "$WORK/altroot"; rm -f "$WORK/altroot/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME/Contents/Resources/NOTICE"; build_pkg_from "$WORK/altroot" 1.2.0 "$F/$PKG_REL"'

# ---- 3. static wiring of the full-build fallback -----------------------------
CASES=$((CASES + 1))
if grep -qF 'if driver_cache_valid; then' "$BUILD_DRIVER" \
   && grep -qF 'DRIVER_REUSED=1' "$BUILD_DRIVER" \
   && grep -qF 'DRIVER_REUSED=0' "$BUILD_DRIVER" \
   && grep -qF 'rm -rf "$DERIV" "$OUT/$DRIVER_NAME" "$OUT/$DRIVER_PKG_NAME"' "$BUILD_DRIVER"; then
  ok "build-driver.sh checks the cache and removes old outputs in the full-build branch"
else
  bad "full-build fallback wiring is missing"
fi

CASES=$((CASES + 1))
if grep -qF 'ARCHS="arm64"' "$BUILD_DRIVER" \
   && ! grep -qF 'ARCHS="arm64 x86_64"' "$BUILD_DRIVER" \
   && grep -qF 'MACOSX_DEPLOYMENT_TARGET=14.0' "$BUILD_DRIVER" \
   && grep -qF 'vtool -show-build' "$BUILD_DRIVER" \
   && grep -qF 'driver must be arm64-only' "$BUILD_DRIVER" \
   && grep -qF "driver minos is '\${MINOS_OUT:-unknown}', expected 14.0" "$BUILD_DRIVER"; then
  ok "build-driver.sh builds arm64-only for macOS 14.0 and verifies the output contract"
else
  bad "build-driver.sh is missing the arm64-only/macOS 14.0 build or verification contract"
fi

# Order check: DRIVER_REUSED=0 -> rm -rf old outputs -> xcodebuild.
order_check="$(awk '
  /DRIVER_REUSED=0/ { print "reused0", NR }
  /rm -rf "\$DERIV" "\$OUT\/\$DRIVER_NAME" "\$OUT\/\$DRIVER_PKG_NAME"/ { print "rm", NR }
  /^[[:space:]]*xcodebuild/ { print "xcodebuild", NR }
' "$BUILD_DRIVER")"
CASES=$((CASES + 1))
r0_line="$(printf '%s\n' "$order_check" | awk '$1=="reused0"{print $2; exit}')"
rm_line="$(printf '%s\n' "$order_check" | awk '$1=="rm"{print $2; exit}')"
xb_line="$(printf '%s\n' "$order_check" | awk '$1=="xcodebuild"{print $2; exit}')"
if [ -n "$r0_line" ] && [ -n "$rm_line" ] && [ -n "$xb_line" ] \
   && [ "$r0_line" -lt "$rm_line" ] && [ "$rm_line" -lt "$xb_line" ]; then
  ok "full-build branch removes stale outputs after cache miss and before xcodebuild"
else
  bad "full-build order is wrong (DRIVER_REUSED=0=$r0_line rm=$rm_line xcodebuild=$xb_line)"
fi

# Fingerprint is written only after the fresh build succeeds (guarded by
# DRIVER_REUSED != 1) and after Step 9.
fp_block="$(awk '
  /if \[ "\$\{DRIVER_REUSED:-0\}" -ne 1 \]; then/ { flag=1 }
  flag { print }
  flag && /^fi$/ { exit }
' "$BUILD_DRIVER")"
CASES=$((CASES + 1))
step9_line="$(grep -n 'step "9/9' "$BUILD_DRIVER" | head -1 | cut -d: -f1)"
fp_line="$(grep -n 'FRESH_FINGERPRINT="\$(driver_inputs_hash)"' "$BUILD_DRIVER" | head -1 | cut -d: -f1)"
if [ -n "$step9_line" ] && [ -n "$fp_line" ] && [ "$step9_line" -lt "$fp_line" ] \
   && printf '%s\n' "$fp_block" | grep -qF 'FRESH_FINGERPRINT="$(driver_inputs_hash)"' \
   && printf '%s\n' "$fp_block" | grep -qF 'FP_TMP="$DERIV/.driver-inputs.sha256.$$"' \
   && printf '%s\n' "$fp_block" | grep -qF 'mv -f "$FP_TMP" "$DRIVER_CACHE_FINGERPRINT"'; then
  ok "fingerprint is written only after the fresh build passes Step 9"
else
  bad "fingerprint write is not guarded by DRIVER_REUSED / Step 9 success"
  printf '%s\n' "$fp_block" | head -20 | sed 's/^/      /'
fi

if [ "$FAIL" -eq 0 ]; then
  echo "BUILD-DRIVER CACHE TESTS: ALL PASS ($CASES checks, lifted cache functions, temp fixtures)"
else
  echo "BUILD-DRIVER CACHE TESTS: FAILURES PRESENT" >&2
  exit 1
fi
