#!/bin/bash
# Relocation-policy tests for the production pkgbuild calls.
#
# Every pkgbuild invocation in build-driver.sh and build-installer.sh must pass
# --component-plist with BundleIsRelocatable=false (the OS default differs
# across macOS 13.5-26), and the template must be a top-level <array> wrapping
# one <dict> (pkgbuild rejects a bare dict). The template is lifted verbatim
# from each script and used to build real driver/app fixture packages, then
# expanded with pkgutil --expand-full to check PackageInfo and the payload
# layout.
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

WORK="$(mktemp -d "${TMPDIR:-/tmp}/pkgbuild-relocation-test.XXXXXX")"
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

pkgbuild_commands() { # <script>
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

template_is_array_dict() { # <plist file>
  awk '
    /<plist/ { in_plist=1 }
    in_plist && /<array>[[:space:]]*$/ { seen_array=1 }
    seen_array && /<dict>[[:space:]]*$/ { seen_dict=1 }
    seen_dict && /<\/dict>[[:space:]]*$/ { seen_dict_close=1 }
    seen_dict_close && /<\/array>[[:space:]]*$/ { seen_array_close=1 }
    /<key>BundleIsRelocatable<\/key>/ { reloc_key=1; next }
    reloc_key && /^[[:space:]]*<false\/>[[:space:]]*$/ { reloc_false=1; reloc_key=0 }
    END { exit !(in_plist && seen_array && seen_dict && seen_dict_close && seen_array_close && reloc_false) }
  ' "$1"
}

# ---- 1. static: every production pkgbuild passes --component-plist -----------
for script in "$BUILD_DRIVER" "$BUILD_INSTALLER"; do
  CASES=$((CASES + 1))
  cmds="$(pkgbuild_commands "$script")"
  total=0
  missing=0
  component_mode=0
  while IFS= read -r cmd; do
    [ -n "$cmd" ] || continue
    total=$((total + 1))
    printf '%s\n' "$cmd" | grep -qF -- '--component-plist' || missing=$((missing + 1))
    if printf '%s\n' "$cmd" | grep -Eq -- '--component([[:space:]]|$)'; then
      component_mode=$((component_mode + 1))
    fi
  done <<< "$cmds"
  if [ "$total" -gt 0 ] && [ "$missing" -eq 0 ] && [ "$component_mode" -eq 0 ]; then
    ok "$(basename "$script"): all $total pkgbuild invocation(s) use --component-plist"
  else
    bad "$(basename "$script"): total=$total missing-plist=$missing component-mode=$component_mode"
  fi
done

CASES=$((CASES + 1))
if ! grep -qE 'pkgbuild[^#]*--component([[:space:]]|$)' "$BUILD_INSTALLER"; then
  ok "build-installer.sh no longer uses pkgbuild --component"
else
  bad "build-installer.sh still calls pkgbuild --component"
fi

CASES=$((CASES + 1))
if [ "$(grep -c 'write_component_plist' "$BUILD_DRIVER")" -ge 2 ] \
   && [ "$(grep -c 'write_component_plist' "$BUILD_INSTALLER")" -ge 3 ] \
   && grep -qF 'component_plist_template_ok' "$VERIFY_R4" \
   && grep -qF -- '--component-plist' "$VERIFY_R4"; then
  ok "build scripts render the component plist and verify-r4 asserts it"
else
  bad "write_component_plist/verify-r4 wiring is incomplete"
fi

# ---- 2. render the lifted template from each script ---------------------------
MV_DRV="$(extract_func "$BUILD_DRIVER" write_component_plist)"
MV_INS="$(extract_func "$BUILD_INSTALLER" write_component_plist)"
CASES=$((CASES + 1))
if [ -n "$MV_DRV" ] && [ -n "$MV_INS" ]; then
  ok "lifted write_component_plist from both build scripts"
else
  bad "cannot extract write_component_plist"
  exit 1
fi

render_template() { # <function-body> <out> <bundle-path>
  (
    set -e
    eval "$1"
    write_component_plist "$2" "$3"
  )
}

render_template "$MV_DRV" "$WORK/tpl-driver.plist" "Library/Audio/Plug-Ins/HAL/$DRIVER_NAME"
render_template "$MV_INS" "$WORK/tpl-installer-driver.plist" "Library/Audio/Plug-Ins/HAL/$DRIVER_NAME"
render_template "$MV_INS" "$WORK/tpl-app.plist" "$APP_NAME"

CASES=$((CASES + 1))
if template_is_array_dict "$WORK/tpl-driver.plist" \
   && template_is_array_dict "$WORK/tpl-installer-driver.plist" \
   && template_is_array_dict "$WORK/tpl-app.plist"; then
  ok "rendered component plists are <array>-wrapped dicts with BundleIsRelocatable=false"
else
  bad "rendered component plist template is not an <array>-wrapped dict with BundleIsRelocatable=false"
  sed 's/^/      /' "$WORK/tpl-driver.plist"
fi

CASES=$((CASES + 1))
if cmp -s "$WORK/tpl-driver.plist" "$WORK/tpl-installer-driver.plist"; then
  ok "build-driver.sh and build-installer.sh render the same driver component plist"
else
  bad "build-driver.sh and build-installer.sh render different driver component plists"
fi

# A bare dict must be rejected by the same validator (pkgbuild itself rejects
# it with "not an array of dictionaries").
cat > "$WORK/bare-dict.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
  <key>BundleIsRelocatable</key>
  <false/>
</dict>
</plist>
EOF
CASES=$((CASES + 1))
if ! template_is_array_dict "$WORK/bare-dict.plist"; then
  ok "bare-dict template is rejected by the structural check"
else
  bad "bare-dict template was accepted"
fi

# ---- 3. real pkgbuild driver fixture, expand-full assertions ------------------
FAKE="$WORK/fixture"
mkdir -p "$FAKE/driver-root/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME/Contents/MacOS"
mkdir -p "$FAKE/driver-root/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME/Contents/Resources"
DRIVER_BUNDLE="$FAKE/driver-root/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME"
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
chmod 755 "$DRIVER_BUNDLE/Contents/MacOS/$DRIVER_EXECUTABLE"
printf 'license\n' > "$DRIVER_BUNDLE/Contents/Resources/LICENSE"
printf 'notice\n' > "$DRIVER_BUNDLE/Contents/Resources/NOTICE"

CASES=$((CASES + 1))
if pkgbuild --root "$FAKE/driver-root" \
    --identifier "$DRIVER_BUNDLE_ID" --version 1.2.0 \
    --component-plist "$WORK/tpl-driver.plist" \
    "$FAKE/driver.pkg" > "$WORK/pkgbuild-driver.out" 2>&1 \
   && pkgutil --expand-full "$FAKE/driver.pkg" "$FAKE/driver-expanded" >/dev/null 2>&1; then
  info="$FAKE/driver-expanded/PackageInfo"
  if grep -qF 'relocatable="false"' "$info" \
     && grep -qF "identifier=\"$DRIVER_BUNDLE_ID\"" "$info" \
     && grep -qF 'version="1.2.0"' "$info" \
     && grep -qF 'CFBundleShortVersionString="1.2.0"' "$info" \
     && grep -qF 'CFBundleVersion="10"' "$info" \
     && grep -qF "path=\"./Library/Audio/Plug-Ins/HAL/$DRIVER_NAME\"" "$info"; then
    ok "driver fixture PackageInfo is non-relocatable with matching identifier/version/bundle attrs"
  else
    bad "driver fixture PackageInfo assertions failed"
    sed 's/^/      /' "$info"
  fi
  CASES=$((CASES + 1))
  if [ -x "$FAKE/driver-expanded/Payload/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME/Contents/MacOS/$DRIVER_EXECUTABLE" ]; then
    ok "driver fixture payload keeps the HAL layout"
  else
    bad "driver fixture payload lost the HAL layout"
  fi
else
  bad "pkgbuild failed for the driver fixture"
  sed 's/^/      /' "$WORK/pkgbuild-driver.out"
fi

# ---- 4. real pkgbuild app fixture via --root (no --component) ------------------
mkdir -p "$FAKE/app-stage/$APP_NAME/Contents/MacOS"
mkdir -p "$FAKE/app-stage/$APP_NAME/Contents/Resources"
cat > "$FAKE/app-stage/$APP_NAME/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$APP_BUNDLE_ID</string>
  <key>CFBundleName</key><string>$APP_DISPLAY_NAME</string>
  <key>CFBundleExecutable</key><string>$APP_DISPLAY_NAME</string>
  <key>CFBundleShortVersionString</key><string>1.2.0</string>
  <key>CFBundleVersion</key><string>10</string>
</dict>
</plist>
EOF
printf 'app fixture\n' > "$FAKE/app-stage/$APP_NAME/Contents/MacOS/$APP_DISPLAY_NAME"
printf 'helper\n' > "$FAKE/app-stage/$APP_NAME/Contents/Resources/pcm2blackhole"

CASES=$((CASES + 1))
if pkgbuild --root "$FAKE/app-stage" \
    --install-location "/Applications" \
    --identifier "$APP_BUNDLE_ID" --version 1.2.0 \
    --component-plist "$WORK/tpl-app.plist" \
    "$FAKE/app.pkg" > "$WORK/pkgbuild-app.out" 2>&1 \
   && pkgutil --expand-full "$FAKE/app.pkg" "$FAKE/app-expanded" >/dev/null 2>&1; then
  info="$FAKE/app-expanded/PackageInfo"
  if grep -qF 'relocatable="false"' "$info" \
     && grep -qF "identifier=\"$APP_BUNDLE_ID\"" "$info" \
     && grep -qF 'version="1.2.0"' "$info" \
     && grep -qF 'CFBundleShortVersionString="1.2.0"' "$info" \
     && grep -qF 'CFBundleVersion="10"' "$info" \
     && grep -qF "path=\"./$APP_NAME\"" "$info" \
     && [ -f "$FAKE/app-expanded/Payload/$APP_NAME/Contents/Info.plist" ]; then
    ok "app fixture pkgbuild --root keeps Payload/$APP_NAME and non-relocatable metadata"
  else
    bad "app fixture assertions failed"
    sed 's/^/      /' "$info"
    find "$FAKE/app-expanded/Payload" -maxdepth 3 2>/dev/null | sed 's/^/      /'
  fi
  CASES=$((CASES + 1))
  if pkgutil --payload-files "$FAKE/app.pkg" 2>/dev/null | grep -F "./$APP_NAME/Contents/Resources/pcm2blackhole" >/dev/null; then
    ok "app fixture payload-files path remains ./$APP_NAME/..."
  else
    bad "app fixture payload-files path changed"
  fi
else
  bad "pkgbuild failed for the app fixture"
  sed 's/^/      /' "$WORK/pkgbuild-app.out"
fi

if [ "$FAIL" -eq 0 ]; then
  echo "PKGBUILD RELOCATION TESTS: ALL PASS ($CASES checks, real pkgbuild/pkgutil, temp fixtures only)"
else
  echo "PKGBUILD RELOCATION TESTS: FAILURES PRESENT" >&2
  exit 1
fi
