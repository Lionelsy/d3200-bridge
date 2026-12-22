#!/bin/bash
# Installation-distribution tests for build-installer.sh.
#
# The Distribution XML is lifted verbatim from build-installer.sh (the heredoc
# between `cat > "$WORK/distribution.xml" <<XML` and the closing XML line) and
# rendered with the real product.env values, so this test fails if the block
# moves, is renamed or loses the minimum-OS / architecture declaration. The
# product is arm64-only on macOS 14.0+: hostArchitectures must be "arm64" with
# no x86_64 anywhere and <os-version min="14.0"/> must gate the install.
# Rendering alone does not prove the XML is legal: productbuild is then run
# against two throwaway component packages (one driver, one app) and the
# resulting product archive is expanded to confirm the installer keeps the
# OS-version and architecture gates.
#
# Nothing is installed, no system path is touched and no privileges are needed.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SCRIPT="$ROOT/packaging/build-installer.sh"
PRODUCT_ENV="$ROOT/packaging/product.env"
[ -f "$SCRIPT" ] || { echo "build-installer.sh not found: $SCRIPT" >&2; exit 2; }
[ -f "$PRODUCT_ENV" ] || { echo "missing product env: $PRODUCT_ENV" >&2; exit 2; }
# shellcheck disable=SC1090
. "$PRODUCT_ENV"

for tool in productbuild pkgbuild pkgutil; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing required command: $tool" >&2; exit 2; }
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/installer-distribution-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

# ---- 1. lift the real heredoc out of the build script ------------------------
BLOCK="$WORK/distribution-block.sh"
: > "$BLOCK"
START="$(grep -nF 'cat > "$WORK/distribution.xml" <<XML' "$SCRIPT" 2>/dev/null | head -1 | cut -d: -f1 || true)"
if [ -n "$START" ]; then
  END="$(awk -v s="$START" 'NR > s && $0 == "XML" { print NR; exit }' "$SCRIPT" || true)"
  if [ -n "$END" ]; then
    sed -n "${START},${END}p" "$SCRIPT" > "$BLOCK"
  fi
fi
CASES=$((CASES + 1))
if [ -s "$BLOCK" ]; then
  ok "extracted the Distribution heredoc from build-installer.sh"
else
  bad "cannot extract the Distribution heredoc from build-installer.sh"
  echo "INSTALLER DISTRIBUTION TESTS: FAILURES PRESENT" >&2
  exit 1
fi

# ---- 2. render it with the real product values -------------------------------
mkdir -p "$WORK/render"
if (
  set -e
  . "$PRODUCT_ENV"
  DRIVER_ID="$DRIVER_BUNDLE_ID"
  VERSION=9.9.9
  WORK="$WORK/render"
  . "$BLOCK"
) > "$WORK/render.out" 2>&1; then
  DIST_XML="$WORK/render/distribution.xml"
else
  DIST_XML=""
fi
CASES=$((CASES + 1))
if [ -f "$DIST_XML" ]; then
  ok "rendered distribution.xml"
else
  bad "cannot render distribution.xml"
  sed 's/^/      /' "$WORK/render.out"
fi

# ---- 3. structural contract --------------------------------------------------
# The installer must refuse to run on a system older than the macOS 14 floor
# the app, driver and transcription helper are built for, and must refuse
# Intel Macs (hostArchitectures arm64 only). require-scripts is the other
# hardening option this script must keep.
check_xml() { # <description> <fixed-needle>
  CASES=$((CASES + 1))
  if [ -n "$DIST_XML" ] && grep -qF -- "$2" "$DIST_XML"; then
    ok "$1"
  else
    bad "$1 (missing \"$2\")"
  fi
}
check_xml_absent() { # <description> <fixed-needle>
  CASES=$((CASES + 1))
  if [ -n "$DIST_XML" ] && ! grep -qF -- "$2" "$DIST_XML"; then
    ok "$1"
  else
    bad "$1 (unexpected \"$2\")"
  fi
}
check_xml "distribution declares the macOS 14.0 minimum" '<os-version min="14.0"/>'
check_xml "the OS-version gate is inside allowed-os-versions" '<allowed-os-versions>'
check_xml "distribution keeps hostArchitectures arm64" 'hostArchitectures="arm64"'
check_xml "distribution keeps require-scripts" 'require-scripts="true"'
check_xml "distribution references the driver pkg" "pkg-ref id=\"$DRIVER_BUNDLE_ID\""
check_xml "distribution references the app pkg" "pkg-ref id=\"$APP_BUNDLE_ID\""
check_xml_absent "distribution has no x86_64 architecture" 'x86_64'
check_xml_absent "distribution has no pre-14.0 OS floor" '<os-version min="12.0"/>'

# The elements must nest in the order productbuild's schema expects:
# <allowed-os-versions> before <choices-outline>. A misplaced copy is otherwise
# easy to miss because productbuild only warns about unknown placements.
CASES=$((CASES + 1))
if [ -n "$DIST_XML" ]; then
  aov_line="$(grep -nF '<allowed-os-versions>' "$DIST_XML" | head -1 | cut -d: -f1 || true)"
  outline_line="$(grep -nF '<choices-outline>' "$DIST_XML" | head -1 | cut -d: -f1 || true)"
  min_line="$(grep -nF '<os-version min="14.0"/>' "$DIST_XML" | head -1 | cut -d: -f1 || true)"
  aov_close="$(grep -nF '</allowed-os-versions>' "$DIST_XML" | head -1 | cut -d: -f1 || true)"
  if [ -n "$aov_line" ] && [ -n "$min_line" ] && [ -n "$aov_close" ] && [ -n "$outline_line" ] \
     && [ "$aov_line" -lt "$min_line" ] && [ "$min_line" -lt "$aov_close" ] \
     && [ "$aov_close" -lt "$outline_line" ]; then
    ok "allowed-os-versions wraps exactly the min=\"14.0\" element before choices-outline"
  else
    bad "allowed-os-versions is missing, empty or misplaced"
  fi
else
  bad "cannot check allowed-os-versions ordering without a rendered file"
fi

# ---- 4. productbuild must accept the XML as written --------------------------
# Two throwaway component packages carry the identifiers and version the
# distribution references; productbuild resolves pkg-refs from --package-path.
mkdir -p "$WORK/pkgs/driver-root" "$WORK/pkgs/app-root"
# A payload file keeps pkgbuild on every supported OS from treating an empty
# root as a packaging error.
printf 'placeholder\n' > "$WORK/pkgs/driver-root/placeholder"
printf 'placeholder\n' > "$WORK/pkgs/app-root/placeholder"
if pkgbuild --root "$WORK/pkgs/driver-root" \
    --identifier "$DRIVER_BUNDLE_ID" --version 9.9.9 \
    "$WORK/pkgs/driver.pkg" > "$WORK/pkgbuild-driver.out" 2>&1 \
   && pkgbuild --root "$WORK/pkgs/app-root" \
    --identifier "$APP_BUNDLE_ID" --version 9.9.9 \
    "$WORK/pkgs/app.pkg" > "$WORK/pkgbuild-app.out" 2>&1; then
  CASES=$((CASES + 1))
  ok "built throwaway component packages"
  CASES=$((CASES + 1))
  if [ -n "$DIST_XML" ] && productbuild --distribution "$DIST_XML" \
      --package-path "$WORK/pkgs" "$WORK/out.pkg" > "$WORK/productbuild.out" 2>&1; then
    ok "productbuild accepts the generated distribution"
    CASES=$((CASES + 1))
    if pkgutil --expand "$WORK/out.pkg" "$WORK/expanded" > /dev/null 2>&1 \
       && grep -qF '<allowed-os-versions>' "$WORK/expanded/Distribution" \
       && grep -qF '<os-version min="14.0"/>' "$WORK/expanded/Distribution" \
       && grep -qF 'hostArchitectures="arm64"' "$WORK/expanded/Distribution" \
       && ! grep -qF 'x86_64' "$WORK/expanded/Distribution"; then
      ok "product archive keeps allowed-os-versions 14.0 and hostArchitectures arm64"
    else
      bad "product archive lost allowed-os-versions or arm64-only hostArchitectures"
      sed 's/^/      /' "$WORK/expanded/Distribution" 2>/dev/null || true
    fi
    CASES=$((CASES + 1))
    if [ -f "$WORK/expanded/Distribution" ] \
       && grep -qF "pkg-ref id=\"$DRIVER_BUNDLE_ID\"" "$WORK/expanded/Distribution" \
       && grep -qF "pkg-ref id=\"$APP_BUNDLE_ID\"" "$WORK/expanded/Distribution"; then
      ok "product archive references both components"
    else
      bad "product archive is missing a component reference"
    fi
  else
    bad "productbuild rejected the generated distribution"
    sed 's/^/      /' "$WORK/productbuild.out" 2>/dev/null
  fi
else
  bad "cannot build throwaway component packages"
  sed 's/^/      /' "$WORK/pkgbuild-driver.out" "$WORK/pkgbuild-app.out" 2>/dev/null
fi

if [ "$FAIL" -eq 0 ]; then
  echo "INSTALLER DISTRIBUTION TESTS: ALL PASS ($CASES checks, real Distribution block, temp pkgs only)"
else
  echo "INSTALLER DISTRIBUTION TESTS: FAILURES PRESENT" >&2
  exit 1
fi
