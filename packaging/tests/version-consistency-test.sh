#!/bin/bash
# Version-sync tests for build-driver.sh, build-installer.sh and verify-r4.sh.
#
# Covers the pubspec version parser (short version + build number), explicit
# VERSION/BUILD_NUMBER overrides, driver Info.plist injection
# (CFBundleShortVersionString/CFBundleVersion), the staged-app version gate and
# the version assertions in verify-r4.sh against fake roots/fixture packages.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BUILD_DRIVER="$ROOT/packaging/build-driver.sh"
BUILD_INSTALLER="$ROOT/packaging/build-installer.sh"
VERIFY_R4="$ROOT/packaging/verify-r4.sh"
PRODUCT_ENV="$ROOT/packaging/product.env"
for f in "$BUILD_DRIVER" "$BUILD_INSTALLER" "$VERIFY_R4" "$PRODUCT_ENV"; do
  [ -f "$f" ] || { echo "missing required file: $f" >&2; exit 2; }
done
for tool in pkgbuild pkgutil plutil; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing required command: $tool" >&2; exit 2; }
done
# shellcheck disable=SC1090
. "$PRODUCT_ENV"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/version-consistency-test.XXXXXX")"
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

# Load the version helpers from each build script once.
load_funcs() { # <script> <outfile> <fn>...
  local script="$1" out="$2"; shift 2
  : > "$out"
  local fn body
  for fn in "$@"; do
    body="$(extract_func "$script" "$fn")"
    if [ -z "$body" ]; then
      echo "cannot extract $fn from $script" >&2
      exit 2
    fi
    printf '%s\n' "$body" >> "$out"
  done
}
load_funcs "$BUILD_DRIVER" "$WORK/funcs-driver.sh" parse_pubspec_version apply_version_overrides inject_driver_plist_versions
load_funcs "$BUILD_INSTALLER" "$WORK/funcs-installer.sh" parse_pubspec_version apply_version_overrides check_staged_app_version

# ---- 1. parse_pubspec_version on both scripts --------------------------------
make_pubspec() { # <file> <content>
  printf '%s\n' "$2" > "$1"
}
make_pubspec "$WORK/ok.yaml" "name: x
version: 1.2.0+10"
make_pubspec "$WORK/ok-space.yaml" "version:   1.2.0+10   "
make_pubspec "$WORK/no-build.yaml" "version: 1.2.0"
make_pubspec "$WORK/empty.yaml" "version: "
make_pubspec "$WORK/bad-build.yaml" "version: 1.2.0+abc"
make_pubspec "$WORK/missing-field.yaml" "name: x"

run_parse() { # <funcs> <file>
  (
    set -uo pipefail
    . "$1"
    OUT1=""; OUT2=""
    if parse_pubspec_version "$2" OUT1 OUT2; then
      printf 'OK:%s:%s\n' "$OUT1" "$OUT2"
    else
      printf 'FAIL\n'
    fi
  )
}

for label in driver installer; do
  funcs="$WORK/funcs-$label.sh"
  CASES=$((CASES + 1))
  if [ "$(run_parse "$funcs" "$WORK/ok.yaml")" = "OK:1.2.0:10" ] \
     && [ "$(run_parse "$funcs" "$WORK/ok-space.yaml")" = "OK:1.2.0:10" ]; then
    ok "$label parser reads 1.2.0+10 as 1.2.0 / 10"
  else
    bad "$label parser did not read 1.2.0+10 correctly"
  fi
  for neg in no-build empty bad-build missing-field; do
    CASES=$((CASES + 1))
    if [ "$(run_parse "$funcs" "$WORK/$neg.yaml")" = "FAIL" ]; then
      ok "$label parser rejects $neg version"
    else
      bad "$label parser accepted $neg version"
    fi
  done
  CASES=$((CASES + 1))
  if [ "$(run_parse "$funcs" "$WORK/does-not-exist.yaml")" = "FAIL" ]; then
    ok "$label parser rejects a missing pubspec"
  else
    bad "$label parser accepted a missing pubspec"
  fi
done

# ---- 2. explicit VERSION/BUILD_NUMBER overrides ------------------------------
run_override() { # <funcs> <version|-> <build|->
  (
    set -uo pipefail
    . "$1"
    PUB_VERSION_SHORT=1.2.0
    PUB_BUILD_NUMBER=10
    unset VERSION BUILD_NUMBER
    [ "$2" = "-" ] || VERSION="$2"
    [ "$3" = "-" ] || BUILD_NUMBER="$3"
    if apply_version_overrides; then
      printf 'OK:%s:%s\n' "$VERSION" "$BUILD_NUMBER"
    else
      printf 'FAIL\n'
    fi
  )
}

for label in driver installer; do
  funcs="$WORK/funcs-$label.sh"
  CASES=$((CASES + 1))
  if [ "$(run_override "$funcs" - -)" = "OK:1.2.0:10" ] \
     && [ "$(run_override "$funcs" 2.0.0 -)" = "OK:2.0.0:10" ] \
     && [ "$(run_override "$funcs" - 7)" = "OK:1.2.0:7" ] \
     && [ "$(run_override "$funcs" 2.0.0 7)" = "OK:2.0.0:7" ]; then
    ok "$label override logic accepts defaults and explicit VERSION/BUILD_NUMBER"
  else
    bad "$label override logic mishandled defaults/overrides"
  fi
  CASES=$((CASES + 1))
  if [ "$(run_override "$funcs" '1.2.0+10' -)" = "FAIL" ] \
     && [ "$(run_override "$funcs" - 'abc')" = "FAIL" ] \
     && [ "$(run_override "$funcs" - '10x')" = "FAIL" ]; then
    ok "$label override logic rejects VERSION with +build and non-numeric BUILD_NUMBER"
  else
    bad "$label override logic accepted bad values"
  fi
done

# ---- 3. driver Info.plist injection ------------------------------------------
PLIST_SRC="$ROOT/blackhole-src/BlackHole/BlackHole.plist"
PLIST_COPY="$WORK/BlackHole.plist"
cp "$PLIST_SRC" "$PLIST_COPY"
SRC_HASH_BEFORE="$(shasum -a 256 "$PLIST_SRC" | awk '{print $1}')"
VERSION_FILE_BEFORE="$(shasum -a 256 "$ROOT/blackhole-src/VERSION" | awk '{print $1}')"
CHANGELOG_BEFORE="$(shasum -a 256 "$ROOT/blackhole-src/CHANGELOG.md" | awk '{print $1}')"

CASES=$((CASES + 1))
if (
  set -uo pipefail
  . "$WORK/funcs-driver.sh"
  inject_driver_plist_versions "$PLIST_COPY" 1.2.0 10
) >/dev/null 2>&1 \
   && [ "$(plutil -extract CFBundleShortVersionString raw -o - "$PLIST_COPY")" = "1.2.0" ] \
   && [ "$(plutil -extract CFBundleVersion raw -o - "$PLIST_COPY")" = "10" ]; then
  ok "driver plist injection writes and reads back short version 1.2.0 / build 10"
else
  bad "driver plist injection failed on the BlackHole.plist copy"
fi

CASES=$((CASES + 1))
cp "$PLIST_SRC" "$WORK/plist-missing-version.plist"
plutil -remove CFBundleShortVersionString "$WORK/plist-missing-version.plist"
cp "$PLIST_SRC" "$WORK/plist-missing-build.plist"
plutil -remove CFBundleVersion "$WORK/plist-missing-build.plist"
if ! (
  set -uo pipefail
  . "$WORK/funcs-driver.sh"
  inject_driver_plist_versions "$WORK/plist-missing-version.plist" 1.2.0 10
) >/dev/null 2>&1 \
   && ! (
  set -uo pipefail
  . "$WORK/funcs-driver.sh"
  inject_driver_plist_versions "$WORK/plist-missing-build.plist" 1.2.0 10
) >/dev/null 2>&1; then
  ok "driver plist injection fails when CFBundleShortVersionString/CFBundleVersion is missing"
else
  bad "driver plist injection accepted a plist with missing version keys"
fi

CASES=$((CASES + 1))
if [ "$(shasum -a 256 "$PLIST_SRC" | awk '{print $1}')" = "$SRC_HASH_BEFORE" ] \
   && [ "$(shasum -a 256 "$ROOT/blackhole-src/VERSION" | awk '{print $1}')" = "$VERSION_FILE_BEFORE" ] \
   && [ "$(shasum -a 256 "$ROOT/blackhole-src/CHANGELOG.md" | awk '{print $1}')" = "$CHANGELOG_BEFORE" ] \
   && ! grep -v '^[[:space:]]*#' "$BUILD_DRIVER" | grep -qF 'blackhole-src/VERSION' \
   && ! grep -v '^[[:space:]]*#' "$BUILD_DRIVER" | grep -qF 'blackhole-src/CHANGELOG'; then
  ok "upstream BlackHole VERSION/CHANGELOG and source plist are untouched"
else
  bad "upstream BlackHole VERSION/CHANGELOG or source plist changed"
fi

# ---- 4. staged-app version gate in build-installer.sh ------------------------
mk_app_plist() { # <file> <short> <build>
  cat > "$1" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$APP_BUNDLE_ID</string>
  <key>CFBundleName</key><string>$APP_DISPLAY_NAME</string>
  <key>CFBundleShortVersionString</key><string>$2</string>
  <key>CFBundleVersion</key><string>$3</string>
</dict>
</plist>
EOF
}
run_staged_check() { # <plist>
  (
    set -uo pipefail
    . "$WORK/funcs-installer.sh"
    VERSION=1.2.0
    BUILD_NUMBER=10
    stale_app_hint() { echo "STALE_HINT"; }
    check_staged_app_version "$1"
  ) > "$WORK/staged.out" 2>&1
}

mk_app_plist "$WORK/app-ok.plist" 1.2.0 10
CASES=$((CASES + 1))
if run_staged_check "$WORK/app-ok.plist"; then
  ok "staged-app version check accepts matching 1.2.0 / 10"
else
  bad "staged-app version check rejected matching plist"
  sed 's/^/      /' "$WORK/staged.out"
fi

mk_app_plist "$WORK/app-short-bad.plist" 1.1.0 10
CASES=$((CASES + 1))
if ! run_staged_check "$WORK/app-short-bad.plist" \
   && grep -qF "CFBundleShortVersionString is '1.1.0', expected '1.2.0'" "$WORK/staged.out" \
   && grep -qF 'STALE_HINT' "$WORK/staged.out"; then
  ok "staged-app version check rejects a short-version mismatch with a rebuild hint"
else
  bad "staged-app short-version mismatch was not rejected with stale hint"
  sed 's/^/      /' "$WORK/staged.out"
fi

mk_app_plist "$WORK/app-build-bad.plist" 1.2.0 9
CASES=$((CASES + 1))
if ! run_staged_check "$WORK/app-build-bad.plist" \
   && grep -qF "CFBundleVersion is '9', expected '10'" "$WORK/staged.out" \
   && grep -qF 'STALE_HINT' "$WORK/staged.out"; then
  ok "staged-app version check rejects a build-number mismatch with a rebuild hint"
else
  bad "staged-app build-number mismatch was not rejected with stale hint"
  sed 's/^/      /' "$WORK/staged.out"
fi

# ---- 5. verify-r4 fake root: matching vs mismatching artifacts ---------------
R="$WORK/r4root"
mkdir -p "$R/packaging/driver-scripts" "$R/packaging/driver" "$R/dist/r4" "$R/soundcore-manager"
cp "$VERIFY_R4" "$R/packaging/verify-r4.sh"
cp "$ROOT/packaging/product.env" "$R/packaging/product.env"
cp "$BUILD_DRIVER" "$R/packaging/build-driver.sh"
cp "$BUILD_INSTALLER" "$R/packaging/build-installer.sh"
cp "$ROOT/packaging/checksums.sh" "$R/packaging/checksums.sh"
cp "$ROOT/packaging/install-notes.txt" "$R/packaging/install-notes.txt"
cp "$ROOT/packaging/driver-scripts/preinstall" "$R/packaging/driver-scripts/preinstall"
cp "$ROOT/packaging/driver-scripts/postinstall" "$R/packaging/driver-scripts/postinstall"
chmod +x "$R/packaging/driver-scripts/preinstall" "$R/packaging/driver-scripts/postinstall"
cp "$ROOT/packaging/driver/DEPRECATED.md" "$R/packaging/driver/DEPRECATED.md"
printf 'version: 1.2.0+10\n' > "$R/soundcore-manager/pubspec.yaml"

DRIVER_BUNDLE="$R/dist/r4/$DRIVER_NAME"
mkdir -p "$DRIVER_BUNDLE/Contents/MacOS" "$DRIVER_BUNDLE/Contents/Resources" "$DRIVER_BUNDLE/Contents/Frameworks"
cat > "$DRIVER_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$DRIVER_BUNDLE_ID</string>
  <key>CFBundleName</key><string>$DRIVER_CFBUNDLE_NAME</string>
  <key>CFBundleExecutable</key><string>$DRIVER_EXECUTABLE</string>
  <key>CFBundleShortVersionString</key><string>1.2.0</string>
  <key>CFBundleVersion</key><string>10</string>
</dict>
</plist>
EOF
printf 'driver fixture\n' > "$DRIVER_BUNDLE/Contents/MacOS/$DRIVER_EXECUTABLE"
chmod +x "$DRIVER_BUNDLE/Contents/MacOS/$DRIVER_EXECUTABLE"
printf 'license\n' > "$DRIVER_BUNDLE/Contents/Resources/LICENSE"
printf 'notice\n' > "$DRIVER_BUNDLE/Contents/Resources/NOTICE"
printf 'icns\n' > "$DRIVER_BUNDLE/Contents/Resources/D3200Mic.icns"

# Component plist (array-wrapped as pkgbuild requires).
cat > "$WORK/component.plist" <<EOF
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

make_driver_pkg() { # <out> <pkg-version> <bundle-source>
  local out="$1" ver="$2" src="$3" root="$WORK/pkgroot-$$-$RANDOM"
  rm -rf "$root"
  mkdir -p "$root/Library/Audio/Plug-Ins/HAL"
  ditto "$src" "$root/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME"
  pkgbuild --root "$root" --identifier "$DRIVER_BUNDLE_ID" --version "$ver" \
    --component-plist "$WORK/component.plist" "$out" >/dev/null
  rm -rf "$root"
}
make_driver_pkg "$R/dist/r4/$DRIVER_PKG_NAME" "1.2.0" "$DRIVER_BUNDLE"

APP_BUNDLE="$R/dist/$APP_NAME"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mk_app_plist "$APP_BUNDLE/Contents/Info.plist" 1.2.0 10

run_r4() { # <root> <args...>
  local root="$1"; shift
  ( cd "$root" && bash "$root/packaging/verify-r4.sh" "$@" ) 2>&1 || true
}

OUT1="$(run_r4 "$R" --check-present)"
CASES=$((CASES + 1))
if printf '%s\n' "$OUT1" | grep -qF 'ok    CFBundleShortVersionString = 1.2.0' \
   && printf '%s\n' "$OUT1" | grep -qF 'ok    CFBundleVersion = 10' \
   && printf '%s\n' "$OUT1" | grep -qF "ok    dist/$APP_NAME CFBundleShortVersionString = 1.2.0" \
   && printf '%s\n' "$OUT1" | grep -qF "ok    dist/$APP_NAME CFBundleVersion = 10"; then
  ok "verify-r4 accepts matching driver plist and dist app versions"
else
  bad "verify-r4 did not report matching versions as ok"
  printf '%s\n' "$OUT1" | grep -E 'CFBundleShortVersionString|CFBundleVersion' | sed 's/^/      /'
fi

CASES=$((CASES + 1))
if printf '%s\n' "$OUT1" | grep -qF 'ok    pkg PackageInfo version/build matches 1.2.0+10'; then
  ok "verify-r4 accepts a matching driver pkg PackageInfo"
else
  bad "verify-r4 did not accept a matching driver pkg PackageInfo"
  printf '%s\n' "$OUT1" | grep -E 'pkg PackageInfo|PackageInfo' | sed 's/^/      /'
fi

# Mismatch: driver plist version.
plutil -replace CFBundleShortVersionString -string 0.7.1 "$DRIVER_BUNDLE/Contents/Info.plist"
plutil -replace CFBundleVersion -string 596 "$DRIVER_BUNDLE/Contents/Info.plist"
OUT2="$(run_r4 "$R" --check-present)"
CASES=$((CASES + 1))
if printf '%s\n' "$OUT2" | grep -qF 'FAIL  CFBundleShortVersionString != 1.2.0' \
   && printf '%s\n' "$OUT2" | grep -qF 'FAIL  CFBundleVersion != 10'; then
  ok "verify-r4 rejects a mismatching driver Info.plist version/build"
else
  bad "verify-r4 did not reject a mismatching driver plist version"
  printf '%s\n' "$OUT2" | grep -E 'CFBundleShortVersionString|CFBundleVersion' | sed 's/^/      /'
fi
plutil -replace CFBundleShortVersionString -string 1.2.0 "$DRIVER_BUNDLE/Contents/Info.plist"
plutil -replace CFBundleVersion -string 10 "$DRIVER_BUNDLE/Contents/Info.plist"

# Mismatch: driver pkg PackageInfo version.
make_driver_pkg "$R/dist/r4/$DRIVER_PKG_NAME" "9.9.9" "$DRIVER_BUNDLE"
OUT3="$(run_r4 "$R" --check-present)"
CASES=$((CASES + 1))
if printf '%s\n' "$OUT3" | grep -qF 'FAIL  pkg PackageInfo version/build does not match 1.2.0+10'; then
  ok "verify-r4 rejects a mismatching driver pkg PackageInfo"
else
  bad "verify-r4 did not reject a mismatching driver pkg PackageInfo"
  printf '%s\n' "$OUT3" | grep -E 'PackageInfo|version/build' | sed 's/^/      /'
fi
make_driver_pkg "$R/dist/r4/$DRIVER_PKG_NAME" "1.2.0" "$DRIVER_BUNDLE"

# Mismatch: dist app build number.
mk_app_plist "$APP_BUNDLE/Contents/Info.plist" 1.2.0 9
OUT4="$(run_r4 "$R" --check-present)"
CASES=$((CASES + 1))
if printf '%s\n' "$OUT4" | grep -qF "FAIL  dist/$APP_NAME CFBundleVersion is '9', expected '10'"; then
  ok "verify-r4 rejects a mismatching dist app build number"
else
  bad "verify-r4 did not reject a mismatching dist app build number"
  printf '%s\n' "$OUT4" | grep -E 'CFBundleVersion|CFBundleShortVersionString' | sed 's/^/      /'
fi
mk_app_plist "$APP_BUNDLE/Contents/Info.plist" 1.2.0 10

# Missing pubspec: static verify-r4 must not crash and must still run section 18.
M="$WORK/r4-missing-pubspec"
mkdir -p "$M/packaging"
cp "$VERIFY_R4" "$M/packaging/verify-r4.sh"
cp "$ROOT/packaging/product.env" "$M/packaging/product.env"
set +e
OUT5="$( cd "$M" && bash "$M/packaging/verify-r4.sh" )"
rc5=$?
set -e
CASES=$((CASES + 1))
if [ "$rc5" -le 1 ] \
   && printf '%s\n' "$OUT5" | grep -qF 'skip  missing file: soundcore-manager/pubspec.yaml' \
   && printf '%s\n' "$OUT5" | grep -qF '[18] dist/SHA256SUMS' \
   && ! printf '%s\n' "$OUT5" | grep -Eq 'unbound variable|command not found|syntax error'; then
  ok "verify-r4 survives a missing pubspec and still reaches section 18"
else
  bad "verify-r4 crashed or stopped early when pubspec.yaml is missing (rc=$rc5)"
  printf '%s\n' "$OUT5" | tail -20 | sed 's/^/      /'
fi

# Malformed pubspec in a minimal root: skip/bad without crashing.
mkdir -p "$M/soundcore-manager"
printf 'version: 1.2.0\n' > "$M/soundcore-manager/pubspec.yaml"
set +e
OUT6="$( cd "$M" && bash "$M/packaging/verify-r4.sh" )"
rc6=$?
set -e
CASES=$((CASES + 1))
if [ "$rc6" -le 1 ] \
   && printf '%s\n' "$OUT6" | grep -qF 'soundcore-manager/pubspec.yaml has no parseable version' \
   && printf '%s\n' "$OUT6" | grep -qF '[18] dist/SHA256SUMS' \
   && ! printf '%s\n' "$OUT6" | grep -Eq 'unbound variable|command not found|syntax error'; then
  ok "verify-r4 survives a malformed pubspec and skips version checks"
else
  bad "verify-r4 crashed on a malformed pubspec (rc=$rc6)"
  printf '%s\n' "$OUT6" | tail -20 | sed 's/^/      /'
fi

if [ "$FAIL" -eq 0 ]; then
  echo "VERSION CONSISTENCY TESTS: ALL PASS ($CASES checks, real scripts and fake roots, temp files only)"
else
  echo "VERSION CONSISTENCY TESTS: FAILURES PRESENT" >&2
  exit 1
fi
