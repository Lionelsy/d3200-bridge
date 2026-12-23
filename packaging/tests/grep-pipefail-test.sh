#!/bin/bash
# Pipeline checks for packaging guards that scan large tool output under
# `set -euo pipefail`.
#
# `find ... | grep -q ...` and `lsbom ... | grep -q ...` fail with 141 when the
# producer takes SIGPIPE after grep -q exits on the first match, so real
# AppleDouble detritus or a stale BOM entry is misread as "no match". The lifted
# guards are exercised against trees/listings far larger than a pipe buffer:
#   - build-driver.sh AppleDouble guard fails the build on residual ._* files
#   - build-installer.sh AppleDouble guard refuses a staged tree with ._*
#   - build-driver.sh one_click_is_stale detects a stale BOM entry early in a
#     long lsbom listing, and still reports a clean package as current
#   - verify-r4.sh's driver AppleDouble check reports residual ._* files in a
#     bundle that carries thousands of them, and a clean bundle as clean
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
for tool in mkbom lsbom mktemp; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing required command: $tool" >&2; exit 2; }
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/grep-pipefail-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

extract_if_around() { # <file> <literal needle in guard body>
  local file="$1" needle="$2" ln start end
  ln="$(grep -nF -- "$needle" "$file" | head -1 | cut -d: -f1)"
  [ -n "$ln" ] || return 1
  start="$(awk -v n="$ln" 'NR <= n && /^[[:space:]]*if / { s = NR } END { print s }' "$file")"
  end="$(awk -v n="$ln" 'NR >= n && /^[[:space:]]*fi$/ { print NR; exit }' "$file")"
  [ -n "$start" ] && [ -n "$end" ] || return 1
  sed -n "${start},${end}p" "$file"
}

extract_func() { # <name>
  awk -v fn="$1" '
    $0 ~ "^" fn "\\(\\) \\{" { flag=1 }
    flag { print }
    flag && /^\}$/ { exit }
  ' "$BUILD_DRIVER"
}

DRIVER_GUARD="$(extract_if_around "$BUILD_DRIVER" 'AppleDouble files still present in $OUT/$DRIVER_NAME')" \
  || { echo "cannot extract the AppleDouble guard from build-driver.sh" >&2; exit 2; }
INSTALLER_GUARD="$(extract_if_around "$BUILD_INSTALLER" 'AppleDouble files still present under $WORK/driver-root')" \
  || { echo "cannot extract the AppleDouble guard from build-installer.sh" >&2; exit 2; }
ONE_CLICK_FN="$(extract_func one_click_is_stale)"
[ -n "$ONE_CLICK_FN" ] || { echo "cannot extract one_click_is_stale from build-driver.sh" >&2; exit 2; }
R4_GUARD="$(extract_if_around "$VERIFY_R4" 'AppleDouble (._*) files inside $DRIVER_NAME')" \
  || { echo "cannot extract the AppleDouble check from verify-r4.sh" >&2; exit 2; }

# 3000 entries keeps the producer's output well above a pipe buffer, so a
# grep -q that exits on the first match would otherwise SIGPIPE the producer.
ENTRY_COUNT=3000

make_appledouble_tree() { # <tree>
  local dir="$1" i=1
  rm -rf "$dir"
  mkdir -p "$dir/Contents"
  while [ "$i" -le "$ENTRY_COUNT" ]; do
    : > "$dir/Contents/._file$i"
    i=$((i + 1))
  done
}

# ---- 1. build-driver.sh AppleDouble guard ------------------------------------
DRIVER_OUT="$WORK/driver-out"
make_appledouble_tree "$DRIVER_OUT/D3200Mic.driver"
CASES=$((CASES + 1))
set +e
(
  set -euo pipefail
  fail() { echo "ERROR: $*" >&2; exit 1; }
  OUT="$DRIVER_OUT"
  DRIVER_NAME="D3200Mic.driver"
  eval "$DRIVER_GUARD"
) > "$WORK/driver-guard.out" 2>&1
rc=$?
set -e
if [ "$rc" -ne 0 ] && grep -qF 'AppleDouble files still present' "$WORK/driver-guard.out"; then
  ok "build-driver.sh AppleDouble guard detects $ENTRY_COUNT residual files"
else
  bad "build-driver.sh AppleDouble guard missed residual files (rc=$rc)"
  sed 's/^/      /' "$WORK/driver-guard.out"
fi

CASES=$((CASES + 1))
rm -rf "$DRIVER_OUT/D3200Mic.driver"
mkdir -p "$DRIVER_OUT/D3200Mic.driver/Contents"
printf 'binary\n' > "$DRIVER_OUT/D3200Mic.driver/Contents/D3200Mic"
set +e
(
  set -euo pipefail
  fail() { echo "ERROR: $*" >&2; exit 1; }
  OUT="$DRIVER_OUT"
  DRIVER_NAME="D3200Mic.driver"
  eval "$DRIVER_GUARD"
) > "$WORK/driver-guard-clean.out" 2>&1
rc=$?
set -e
if [ "$rc" -eq 0 ]; then
  ok "build-driver.sh AppleDouble guard accepts a clean tree"
else
  bad "build-driver.sh AppleDouble guard rejected a clean tree (rc=$rc)"
  sed 's/^/      /' "$WORK/driver-guard-clean.out"
fi

# ---- 2. build-installer.sh AppleDouble guard ---------------------------------
STAGE_WORK="$WORK/installer-out"
make_appledouble_tree "$STAGE_WORK/driver-root"
CASES=$((CASES + 1))
set +e
(
  set -euo pipefail
  WORK="$STAGE_WORK"
  eval "$INSTALLER_GUARD"
) > "$WORK/installer-guard.out" 2>&1
rc=$?
set -e
if [ "$rc" -ne 0 ] && grep -qF 'AppleDouble files still present' "$WORK/installer-guard.out"; then
  ok "build-installer.sh AppleDouble guard detects $ENTRY_COUNT residual files"
else
  bad "build-installer.sh AppleDouble guard missed residual files (rc=$rc)"
  sed 's/^/      /' "$WORK/installer-guard.out"
fi

CASES=$((CASES + 1))
rm -rf "$STAGE_WORK/driver-root"
mkdir -p "$STAGE_WORK/driver-root/Contents"
printf 'binary\n' > "$STAGE_WORK/driver-root/Contents/D3200Mic"
set +e
(
  set -euo pipefail
  WORK="$STAGE_WORK"
  eval "$INSTALLER_GUARD"
) > "$WORK/installer-guard-clean.out" 2>&1
rc=$?
set -e
if [ "$rc" -eq 0 ]; then
  ok "build-installer.sh AppleDouble guard accepts a clean tree"
else
  bad "build-installer.sh AppleDouble guard rejected a clean tree (rc=$rc)"
  sed 's/^/      /' "$WORK/installer-guard-clean.out"
fi

# ---- 3. one_click_is_stale with a long BOM listing ---------------------------
# shellcheck disable=SC1090
. "$PRODUCT_ENV"
STUB="$WORK/stubbin"
mkdir -p "$STUB"
cat > "$STUB/pkgutil" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "--expand" ]; then
  cp -R "$EXPANDED_FIXTURE" "$3"
  exit 0
fi
exit 1
EOF
chmod +x "$STUB/pkgutil"

make_expanded_pkg() { # <dir> <bom-root>
  local dir="$1" bom_root="$2"
  rm -rf "$dir"
  mkdir -p "$dir/driver.pkg"
  cat > "$dir/Distribution" <<'EOF'
<?xml version="1.0"?>
<installer-gui-script minSpecVersion="2">
  <options customize="never"/>
  <choices-outline><line choice="default"/></choices-outline>
  <choice id="default" title="Virtual microphone soundcore Work"/>
</installer-gui-script>
EOF
  cat > "$dir/driver.pkg/PackageInfo" <<EOF
<pkg-info identifier="$DRIVER_BUNDLE_ID" version="1.2.0"/>
EOF
  mkbom "$bom_root" "$dir/driver.pkg/Bom"
}

STALE_ROOT="$WORK/bom-stale"
mkdir -p "$STALE_ROOT/0/soundcoreWork.driver" "$STALE_ROOT/z"
printf 'x\n' > "$STALE_ROOT/0/soundcoreWork.driver/f"
i=1
while [ "$i" -le "$ENTRY_COUNT" ]; do
  : > "$STALE_ROOT/z/f$i"
  i=$((i + 1))
done
STALE_FIXTURE="$WORK/expanded-stale"
make_expanded_pkg "$STALE_FIXTURE" "$STALE_ROOT"

set +e
verdict="$(
  (
    set -euo pipefail
    PATH="$STUB:$PATH"
    EXPANDED_FIXTURE="$STALE_FIXTURE"
    export PATH EXPANDED_FIXTURE
    eval "$ONE_CLICK_FN"
    if one_click_is_stale "$WORK/fake-one-click.pkg"; then
      echo STALE
    else
      echo CURRENT
    fi
  ) 2>"$WORK/one-click-stale.err"
)"
rc=$?
set -e
CASES=$((CASES + 1))
if [ "$rc" -eq 0 ] && [ "$verdict" = "STALE" ]; then
  ok "one_click_is_stale detects a stale BOM entry early in a $ENTRY_COUNT-entry listing"
else
  bad "one_click_is_stale missed a stale BOM entry (rc=$rc verdict=$verdict)"
  sed 's/^/      /' "$WORK/one-click-stale.err"
fi

FRESH_ROOT="$WORK/bom-fresh"
mkdir -p "$FRESH_ROOT/z"
i=1
while [ "$i" -le "$ENTRY_COUNT" ]; do
  : > "$FRESH_ROOT/z/f$i"
  i=$((i + 1))
done
FRESH_FIXTURE="$WORK/expanded-fresh"
make_expanded_pkg "$FRESH_FIXTURE" "$FRESH_ROOT"

set +e
verdict="$(
  (
    set -euo pipefail
    PATH="$STUB:$PATH"
    EXPANDED_FIXTURE="$FRESH_FIXTURE"
    export PATH EXPANDED_FIXTURE
    eval "$ONE_CLICK_FN"
    if one_click_is_stale "$WORK/fake-one-click.pkg"; then
      echo STALE
    else
      echo CURRENT
    fi
  ) 2>"$WORK/one-click-fresh.err"
)"
rc=$?
set -e
CASES=$((CASES + 1))
if [ "$rc" -eq 0 ] && [ "$verdict" = "CURRENT" ]; then
  ok "one_click_is_stale accepts a current package with a $ENTRY_COUNT-entry BOM"
else
  bad "one_click_is_stale misclassified a current package (rc=$rc verdict=$verdict)"
  sed 's/^/      /' "$WORK/one-click-fresh.err"
fi

# ---- 4. verify-r4.sh driver AppleDouble check ----------------------------------
# The check is a top-level `if` in the driver section (verify-r4.sh runs with
# `set -uo pipefail`), so it is lifted as a block and evaluated the same way.
R4_OUT="$WORK/verify-r4-out"
make_appledouble_tree "$R4_OUT/D3200Mic.driver"
CASES=$((CASES + 1))
set +e
(
  set -uo pipefail
  ok()  { echo "ok    $*"; }
  bad() { echo "bad   $*"; return 1; }
  DRIVER="$R4_OUT/D3200Mic.driver"
  DRIVER_NAME="D3200Mic.driver"
  export DRIVER DRIVER_NAME # consumed by the eval'd guard
  eval "$R4_GUARD"
) > "$WORK/verify-r4-guard.out" 2>&1
rc=$?
set -e
if [ "$rc" -ne 0 ] && grep -qF 'AppleDouble (._*) files inside' "$WORK/verify-r4-guard.out"; then
  ok "verify-r4.sh AppleDouble check reports $ENTRY_COUNT residual files"
else
  bad "verify-r4.sh AppleDouble check missed residual files (rc=$rc)"
  sed 's/^/      /' "$WORK/verify-r4-guard.out"
fi

CASES=$((CASES + 1))
rm -rf "$R4_OUT/D3200Mic.driver"
mkdir -p "$R4_OUT/D3200Mic.driver/Contents"
printf 'binary\n' > "$R4_OUT/D3200Mic.driver/Contents/D3200Mic"
set +e
(
  set -uo pipefail
  ok()  { echo "ok    $*"; }
  bad() { echo "bad   $*"; return 1; }
  DRIVER="$R4_OUT/D3200Mic.driver"
  DRIVER_NAME="D3200Mic.driver"
  export DRIVER DRIVER_NAME # consumed by the eval'd guard
  eval "$R4_GUARD"
) > "$WORK/verify-r4-guard-clean.out" 2>&1
rc=$?
set -e
if [ "$rc" -eq 0 ] && grep -qF 'no AppleDouble files' "$WORK/verify-r4-guard-clean.out"; then
  ok "verify-r4.sh AppleDouble check accepts a clean driver bundle"
else
  bad "verify-r4.sh AppleDouble check rejected a clean driver bundle (rc=$rc)"
  sed 's/^/      /' "$WORK/verify-r4-guard-clean.out"
fi

if [ "$FAIL" -eq 0 ]; then
  echo "PACKAGING PIPE TESTS: ALL PASS ($CASES checks, lifted guards, temp fixtures)"
else
  echo "PACKAGING PIPE TESTS: FAILURES PRESENT" >&2
  exit 1
fi
