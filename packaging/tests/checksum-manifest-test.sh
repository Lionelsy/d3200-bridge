#!/bin/bash
# Behaviour tests for packaging/checksums.sh and its integration points.
#
# Every case executes the real helper against a temporary dist directory; no
# repo artifact is modified and nothing is installed. The `shasum -c` blind
# spots (duplicate/extra/malformed lines return 0) are asserted on the same
# fixtures so the helper's extra checks cannot silently regress.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
HELPER="$ROOT/packaging/checksums.sh"
VERIFY_R4="$ROOT/packaging/verify-r4.sh"
BUILD_INSTALLER="$ROOT/packaging/build-installer.sh"
PRODUCT_ENV="$ROOT/packaging/product.env"
[ -f "$HELPER" ] || { echo "missing helper: $HELPER" >&2; exit 2; }
[ -f "$VERIFY_R4" ] || { echo "missing verify-r4: $VERIFY_R4" >&2; exit 2; }
[ -f "$BUILD_INSTALLER" ] || { echo "missing build-installer: $BUILD_INSTALLER" >&2; exit 2; }
[ -f "$PRODUCT_ENV" ] || { echo "missing product env: $PRODUCT_ENV" >&2; exit 2; }
# shellcheck disable=SC1090
. "$PRODUCT_ENV"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/checksum-manifest-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

make_dist() { # <dir> [with-manifest]
  local dir="$1" manifest="${2:-yes}"
  rm -rf "$dir"
  mkdir -p "$dir"
  printf 'installer bytes\n' > "$dir/$INSTALLER_NAME"
  printf 'driver bytes\n' > "$dir/$DRIVER_PKG_NAME"
  printf 'notes bytes\n' > "$dir/$NOTES_NAME"
  printf '#!/bin/sh\nexit 0\n' > "$dir/uninstall.sh"
  if [ "$manifest" = "yes" ]; then
    printf 'built_at=fixture\ndriver_sha256=fixture\n' > "$dir/build-manifest.txt"
  fi
}

write_sums() { # <dir>
  bash "$HELPER" write "$1"
}

verify_sums() { # <dir>
  bash "$HELPER" verify "$1"
}

expect_rc() { # <desc> <expected-rc> <dir> <mode> [needle]
  local desc="$1" want="$2" dir="$3" mode="$4" needle="${5:-}" out rc
  out="$(bash "$HELPER" "$mode" "$dir" 2>&1)"
  rc=$?
  CASES=$((CASES + 1))
  if [ "$rc" -eq "$want" ] && { [ -z "$needle" ] || printf '%s\n' "$out" | grep -F -- "$needle" >/dev/null; }; then
    ok "$desc"
  else
    bad "$desc (rc=$rc, want $want, needle '$needle')"
    printf '%s\n' "$out" | sed 's/^/      /'
  fi
}

line_count() { # <dir>
  wc -l < "$1/SHA256SUMS" | tr -d ' '
}

naked_shasum() { # <dir>; prints rc only
  ( cd "$1" && shasum -a 256 -c SHA256SUMS >/dev/null 2>&1 )
  echo $?
}

# 1. five files -> five lines, verify OK, no self/dir entries.
D="$WORK/dist-five"
make_dist "$D"
write_sums "$D" >/dev/null
CASES=$((CASES + 1))
if [ "$(line_count "$D")" = "5" ] && verify_sums "$D" | grep -qxF 'RESULT: OK'; then
  ok "5-file write -> 5 lines and verify OK"
else
  bad "5-file write -> 5 lines and verify OK"
fi
CASES=$((CASES + 1))
if [ "$(naked_shasum "$D")" = "0" ]; then
  ok "write output passes shasum -a 256 -c directly"
else
  bad "write output fails shasum -a 256 -c directly"
fi
CASES=$((CASES + 1))
if grep -qF '  build-manifest.txt' "$D/SHA256SUMS"; then
  ok "present build-manifest.txt is included"
else
  bad "present build-manifest.txt is missing from SHA256SUMS"
fi
CASES=$((CASES + 1))
if ! grep -F 'SHA256SUMS' "$D/SHA256SUMS" >/dev/null \
   && ! sed 's/^[0-9a-f]\{64\}  //' "$D/SHA256SUMS" | grep -E '(^|/)$' >/dev/null; then
  ok "SHA256SUMS does not list itself or a directory"
else
  bad "SHA256SUMS lists itself or a directory"
fi

# 2. no manifest -> four lines.
D="$WORK/dist-four"
make_dist "$D" no
write_sums "$D" >/dev/null
CASES=$((CASES + 1))
if [ "$(line_count "$D")" = "4" ] && verify_sums "$D" | grep -qxF 'RESULT: OK'; then
  ok "no manifest -> 4 lines and verify OK"
else
  bad "no manifest -> 4 lines and verify OK"
fi
CASES=$((CASES + 1))
if ! grep -qF 'build-manifest.txt' "$D/SHA256SUMS"; then
  ok "absent build-manifest.txt is not required"
else
  bad "absent build-manifest.txt still appears in SHA256SUMS"
fi

# 3. write with a missing driver pkg must fail (non-zero) and leave no
#    checksum file behind.
D="$WORK/dist-write-missing"
make_dist "$D"
rm -f "$D/$DRIVER_PKG_NAME"
printf 'stale\n' > "$D/SHA256SUMS"
out="$(write_sums "$D" 2>&1)"
rc=$?
CASES=$((CASES + 1))
if [ "$rc" -ne 0 ] && [ ! -e "$D/SHA256SUMS" ] && [ ! -e "$D/SHA256SUMS.new" ]; then
  ok "write with missing file fails closed (rc=$rc, no SHA256SUMS left)"
else
  bad "write with missing file did not fail closed (rc=$rc)"
  printf '%s\n' "$out" | sed 's/^/      /'
fi

# Baseline good fixture for the verify-only cases.
D="$WORK/dist-verify"
make_dist "$D"
write_sums "$D" >/dev/null
cp "$D/SHA256SUMS" "$WORK/good.sums"

# 4. missing required line; naked shasum -c still returns 0.
grep -vF "$DRIVER_PKG_NAME" "$WORK/good.sums" > "$D/SHA256SUMS"
expect_rc "missing line -> missing-line" 1 "$D" verify "missing-line  $DRIVER_PKG_NAME"
CASES=$((CASES + 1))
[ "$(naked_shasum "$D")" = "0" ] \
  && ok "blind spot confirmed: naked shasum -c passes a missing line" \
  || bad "blind spot changed: naked shasum -c no longer passes a missing line"

# 5. duplicate required line; naked shasum -c still returns 0.
{ cat "$WORK/good.sums"; grep -F "$DRIVER_PKG_NAME" "$WORK/good.sums"; } > "$D/SHA256SUMS"
expect_rc "duplicate line -> duplicate-line" 1 "$D" verify "duplicate-line  $DRIVER_PKG_NAME"
CASES=$((CASES + 1))
[ "$(naked_shasum "$D")" = "0" ] \
  && ok "blind spot confirmed: naked shasum -c passes a duplicate line" \
  || bad "blind spot changed: naked shasum -c no longer passes a duplicate line"

# 6. extra entry outside the required set; naked shasum -c still returns 0.
mkdir -p "$D/r4"
printf 'extra\n' > "$D/r4/$DRIVER_NAME"
extra_hash="$(shasum -a 256 "$D/r4/$DRIVER_NAME" | awk '{print $1}')"
{ cat "$WORK/good.sums"; printf '%s  r4/%s\n' "$extra_hash" "$DRIVER_NAME"; } > "$D/SHA256SUMS"
expect_rc "extra entry -> unexpected-entry" 1 "$D" verify "unexpected-entry  r4/$DRIVER_NAME"
CASES=$((CASES + 1))
[ "$(naked_shasum "$D")" = "0" ] \
  && ok "blind spot confirmed: naked shasum -c passes an extra entry" \
  || bad "blind spot changed: naked shasum -c no longer passes an extra entry"

# 6b. SHA256SUMS itself must never be an entry, even as a valid-looking line.
D="$WORK/dist-self"
make_dist "$D" no
write_sums "$D" >/dev/null
{ cat "$D/SHA256SUMS"; printf '%064d  SHA256SUMS\n' 0; } > "$WORK/self.sums"
mv "$WORK/self.sums" "$D/SHA256SUMS"
expect_rc "SHA256SUMS listed as an entry -> unexpected-entry" 1 "$D" verify 'unexpected-entry  SHA256SUMS'

# 7. stale hash.
D="$WORK/dist-verify"
cp "$WORK/good.sums" "$D/SHA256SUMS"
printf 'tampered\n' > "$D/$INSTALLER_NAME"
expect_rc "stale hash -> hash-check" 1 "$D" verify 'hash-check'

# 8. required file missing after the sums were written.
D="$WORK/dist-missing-file"
make_dist "$D"
write_sums "$D" >/dev/null
rm -f "$D/$NOTES_NAME"
expect_rc "missing required file -> missing-file" 1 "$D" verify "missing-file  $NOTES_NAME"

# 9. manifest deleted after the sums were written (its line becomes foreign).
D="$WORK/dist-manifest-gone"
make_dist "$D"
write_sums "$D" >/dev/null
rm -f "$D/build-manifest.txt"
CASES=$((CASES + 1))
out="$(verify_sums "$D" 2>&1)"
if [ $? -ne 0 ] && printf '%s\n' "$out" | grep -E 'unexpected-entry  build-manifest.txt|missing-file  build-manifest.txt' >/dev/null; then
  ok "manifest deleted after write -> stale checksum fails"
else
  bad "manifest deleted after write -> stale checksum did not fail"
  printf '%s\n' "$out" | sed 's/^/      /'
fi

# 10. malformed line; naked shasum -c only warns and still returns 0.
D="$WORK/dist-verify2"
make_dist "$D"
write_sums "$D" >/dev/null
{ cat "$WORK/good.sums"; printf 'not-a-hash  uninstall.sh\n'; } > "$D/SHA256SUMS"
expect_rc "malformed line -> malformed-line" 1 "$D" verify 'malformed-line  line 6'
CASES=$((CASES + 1))
[ "$(naked_shasum "$D")" = "0" ] \
  && ok "blind spot confirmed: naked shasum -c passes a malformed line" \
  || bad "blind spot changed: naked shasum -c no longer passes a malformed line"

# 11. write is idempotent and recovers from a garbage SHA256SUMS.
D="$WORK/dist-idempotent"
make_dist "$D"
write_sums "$D" >/dev/null
cp "$D/SHA256SUMS" "$WORK/first.sums"
write_sums "$D" >/dev/null
CASES=$((CASES + 1))
if cmp -s "$WORK/first.sums" "$D/SHA256SUMS"; then
  ok "two writes are byte-identical"
else
  bad "two writes differ"
fi
printf 'garbage\n' > "$D/SHA256SUMS"
write_sums "$D" >/dev/null
expect_rc "write replaces a garbage SHA256SUMS" 0 "$D" verify 'RESULT: OK'

# 12. fake-root integration: the real verify-r4 must consume the helper.
FAKE="$WORK/fakeroot"
mkdir -p "$FAKE/packaging" "$FAKE/dist"
cp "$VERIFY_R4" "$FAKE/packaging/verify-r4.sh"
cp "$HELPER" "$FAKE/packaging/checksums.sh"
cp "$PRODUCT_ENV" "$FAKE/packaging/product.env"
make_dist "$FAKE/dist"
bash "$FAKE/packaging/checksums.sh" write "$FAKE/dist" >/dev/null
out="$(bash "$FAKE/packaging/verify-r4.sh" --require-deployable 2>&1 || true)"
CASES=$((CASES + 1))
if printf '%s\n' "$out" | grep -F 'ok    dist/SHA256SUMS covers the deployable set' >/dev/null; then
  ok "verify-r4 --require-deployable accepts a complete SHA256SUMS"
else
  bad "verify-r4 --require-deployable did not accept a complete SHA256SUMS"
  printf '%s\n' "$out" | grep -F 'SHA256SUMS' | sed 's/^/      /'
fi
grep -vF "$DRIVER_PKG_NAME" "$FAKE/dist/SHA256SUMS" > "$FAKE/dist/SHA256SUMS.tmp"
mv "$FAKE/dist/SHA256SUMS.tmp" "$FAKE/dist/SHA256SUMS"
out="$(bash "$FAKE/packaging/verify-r4.sh" --require-deployable 2>&1 || true)"
CASES=$((CASES + 1))
if printf '%s\n' "$out" | grep -F 'FAIL  dist/SHA256SUMS is incomplete or stale (NOT deployable)' >/dev/null \
   && printf '%s\n' "$out" | grep -F "missing-line  $DRIVER_PKG_NAME" >/dev/null; then
  ok "verify-r4 --require-deployable rejects a missing line"
else
  bad "verify-r4 --require-deployable did not reject a missing line"
  printf '%s\n' "$out" | grep -F 'SHA256SUMS' | sed 's/^/      /'
fi
out="$(bash "$FAKE/packaging/verify-r4.sh" --require-artifacts 2>&1 || true)"
CASES=$((CASES + 1))
if printf '%s\n' "$out" | grep -F 'warn  dist/SHA256SUMS is incomplete or stale' >/dev/null; then
  ok "verify-r4 --require-artifacts only warns about SHA256SUMS"
else
  bad "verify-r4 --require-artifacts did not warn about SHA256SUMS"
  printf '%s\n' "$out" | grep -F 'SHA256SUMS' | sed 's/^/      /'
fi
out="$(bash "$FAKE/packaging/verify-r4.sh" --check-present 2>&1 || true)"
CASES=$((CASES + 1))
if printf '%s\n' "$out" | grep -F 'FAIL  dist/SHA256SUMS is incomplete or stale (NOT deployable)' >/dev/null \
   && printf '%s\n' "$out" | grep -F "missing-line  $DRIVER_PKG_NAME" >/dev/null; then
  ok "verify-r4 --check-present rejects a present but incomplete SHA256SUMS"
else
  bad "verify-r4 --check-present did not reject an incomplete SHA256SUMS"
  printf '%s\n' "$out" | grep -F 'SHA256SUMS' | sed 's/^/      /'
fi
bash "$FAKE/packaging/checksums.sh" write "$FAKE/dist" >/dev/null
out="$(bash "$FAKE/packaging/verify-r4.sh" --check-present 2>&1 || true)"
CASES=$((CASES + 1))
if printf '%s\n' "$out" | grep -F 'ok    dist/SHA256SUMS covers the deployable set' >/dev/null; then
  ok "verify-r4 --check-present accepts a complete SHA256SUMS"
else
  bad "verify-r4 --check-present did not accept a complete SHA256SUMS"
  printf '%s\n' "$out" | grep -F 'SHA256SUMS' | sed 's/^/      /'
fi

# 13. build-installer wiring: cleanup function is executable and SHA is written
#     after the manifest and before verify-r4.
BLOCK="$(grep -nF 'fail_undeliverable() {' "$BUILD_INSTALLER" | head -1 | cut -d: -f1)"
if [ -n "$BLOCK" ]; then
  BLOCK="$(sed -n "${BLOCK},/^}/p" "$BUILD_INSTALLER")"
fi
CASES=$((CASES + 1))
if [ -n "$BLOCK" ]; then
  printf 'x\n' > "$WORK/m.txt"
  printf 'y\n' > "$WORK/s.txt"
  ( MANIFEST="$WORK/m.txt" SUMS="$WORK/s.txt"; eval "$BLOCK"; fail_undeliverable "fixture failure" ) 2>/dev/null
  if [ ! -e "$WORK/m.txt" ] && [ ! -e "$WORK/s.txt" ]; then
    ok "fail_undeliverable removes both the manifest and SHA256SUMS"
  else
    bad "fail_undeliverable did not remove both files"
  fi
else
  bad "fail_undeliverable() not found in build-installer.sh"
fi

ln_manifest="$(grep -nF 'cat > "$MANIFEST" <<EOF' "$BUILD_INSTALLER" | head -1 | cut -d: -f1)"
ln_write="$(grep -nF 'checksums.sh" write' "$BUILD_INSTALLER" | head -1 | cut -d: -f1)"
ln_verify="$(grep -nF 'verify-r4.sh" --require-deployable' "$BUILD_INSTALLER" | head -1 | cut -d: -f1)"
ln_note="$(grep -nF 'Any rebuild invalidates the previous deployment fingerprint' "$BUILD_INSTALLER" | head -1 | cut -d: -f1)"
ln_cleanup="$(grep -nF 'rm -f "$MANIFEST" "$SUMS"' "$BUILD_INSTALLER" \
  | awk -F: -v m="${ln_note:-0}" '$1 > m {print $1; exit}')"
ln_build="$(grep -nF 'flutter build macos --release' "$BUILD_INSTALLER" | head -1 | cut -d: -f1)"
CASES=$((CASES + 1))
if [ -n "$ln_manifest" ] && [ -n "$ln_write" ] && [ -n "$ln_verify" ] \
   && [ -n "$ln_note" ] && [ -n "$ln_cleanup" ] && [ -n "$ln_build" ] \
   && [ "$ln_cleanup" -lt "$ln_build" ] \
   && [ "$ln_manifest" -lt "$ln_write" ] \
   && [ "$ln_write" -lt "$ln_verify" ]; then
  ok "build-installer order: cleanup < build < manifest < SHA < verify-r4"
else
  bad "build-installer order wrong (cleanup=$ln_cleanup build=$ln_build manifest=$ln_manifest write=$ln_write verify=$ln_verify)"
fi

# 14. verify-r4 rejects app/installer outputs left by a previous product name.
FOREIGN="$WORK/foreign-root"
mkdir -p "$FOREIGN/packaging" "$FOREIGN/dist"
cp "$VERIFY_R4" "$FOREIGN/packaging/verify-r4.sh"
cp "$HELPER" "$FOREIGN/packaging/checksums.sh"
cp "$PRODUCT_ENV" "$FOREIGN/packaging/product.env"
make_dist "$FOREIGN/dist" no
mkdir -p "$FOREIGN/dist/OldName.app"
: > "$FOREIGN/dist/OldName-Installer.pkg"
out="$(bash "$FOREIGN/packaging/verify-r4.sh" --check-present 2>&1 || true)"
CASES=$((CASES + 1))
if printf '%s\n' "$out" | grep -F 'unexpected app bundle in dist/: OldName.app' >/dev/null \
   && printf '%s\n' "$out" | grep -F 'unexpected one-click installer in dist/: OldName-Installer.pkg' >/dev/null; then
  ok "verify-r4 rejects app/installer outputs from a previous product name"
else
  bad "verify-r4 did not reject outputs from a previous product name"
  printf '%s\n' "$out" | grep -F 'unexpected ' | sed 's/^/      /'
fi

# 15. build-installer actually moves app/installer/driver outputs from a
#     previous product name into dist/archive/ and keeps the current names
#     ($DRIVER_PKG_NAME must be passed explicitly: the extracted function is
#     evaluated in a subshell, so it has no product.env).
QFN="$(grep -nF 'quarantine_foreign_outputs() {' "$BUILD_INSTALLER" | head -1 | cut -d: -f1)"
if [ -n "$QFN" ]; then
  QFN="$(sed -n "${QFN},/^}/p" "$BUILD_INSTALLER")"
fi
Q="$WORK/quarantine-root"
mkdir -p "$Q/dist/OldName.app" "$Q/dist/$APP_NAME"
: > "$Q/dist/OldName-Installer.pkg"
: > "$Q/dist/$INSTALLER_NAME"
: > "$Q/dist/OldName-Driver.pkg"
: > "$Q/dist/$DRIVER_PKG_NAME"
CASES=$((CASES + 1))
if [ -n "$QFN" ]; then
  ( ROOT="$Q" DIST="$Q/dist" APP_NAME="$APP_NAME" INSTALLER_NAME="$INSTALLER_NAME" \
    DRIVER_PKG_NAME="$DRIVER_PKG_NAME"
    eval "$QFN"
    quarantine_foreign_outputs ) >/dev/null 2>&1
  if [ ! -e "$Q/dist/OldName.app" ] && [ ! -e "$Q/dist/OldName-Installer.pkg" ] \
     && [ ! -e "$Q/dist/OldName-Driver.pkg" ] \
     && [ -d "$Q/dist/$APP_NAME" ] && [ -e "$Q/dist/$INSTALLER_NAME" ] \
     && [ -e "$Q/dist/$DRIVER_PKG_NAME" ] \
     && [ -n "$(find "$Q/dist/archive" -name 'OldName.app' -print -quit 2>/dev/null)" ] \
     && [ -n "$(find "$Q/dist/archive" -name 'OldName-Installer.pkg' -print -quit 2>/dev/null)" ] \
     && [ -n "$(find "$Q/dist/archive" -name 'OldName-Driver.pkg' -print -quit 2>/dev/null)" ]; then
    ok "build-installer archives app/installer/driver outputs from a previous product name"
  else
    bad "build-installer did not archive outputs from a previous product name"
    find "$Q/dist" -maxdepth 2 | sed 's/^/      /'
  fi
else
  bad "quarantine_foreign_outputs() not found in build-installer.sh"
fi

if [ "$FAIL" -eq 0 ]; then
  echo "CHECKSUM MANIFEST TESTS: ALL PASS ($CASES checks, real helper, no product touched)"
else
  echo "CHECKSUM MANIFEST TESTS: FAILURES PRESENT" >&2
  exit 1
fi
