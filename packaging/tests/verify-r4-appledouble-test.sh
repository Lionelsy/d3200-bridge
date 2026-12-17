#!/bin/bash
# AppleDouble classification tests for verify-r4.sh's check_pkg_appledouble.
#
# The real function is lifted from packaging/verify-r4.sh and run against a
# stubbed pkgutil/xattr so every classification is deterministic:
#   - no ._ entries                          -> ok, no warning
#   - paired entry, target xattr provenance  -> ok, no warning
#   - orphan / extra xattr / missing target / empty xattr / expand failure
#                                            -> FAIL
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
VERIFY_R4="$ROOT/packaging/verify-r4.sh"
[ -f "$VERIFY_R4" ] || { echo "verify-r4.sh not found: $VERIFY_R4" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/verify-r4-appledouble-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0
CASES=0

t_ok()  { printf 'OK    %s\n' "$*"; }
t_bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

FN="$(awk '
  /^check_pkg_appledouble\(\) \{/ { flag=1 }
  flag { print }
  flag && /^\}$/ { exit }
' "$VERIFY_R4")"
[ -n "$FN" ] || { echo "cannot extract check_pkg_appledouble from verify-r4.sh" >&2; exit 2; }

# Controlled pkgutil/xattr stubs.
STUB="$WORK/stub"
FIX="$WORK/fixture"
mkdir -p "$STUB" "$FIX"
cat > "$STUB/pkgutil" <<'EOF'
#!/bin/bash
case "${1:-}" in
  --payload-files)
    cat "$FIXTURE_DIR/payload-files"
    ;;
  --expand-full)
    if [ -f "$FIXTURE_DIR/expand-fail" ]; then
      echo "simulated expand failure" >&2
      exit 1
    fi
    dest="$3"
    mkdir -p "$dest/Payload"
    if [ -f "$FIXTURE_DIR/copy-list" ]; then
      while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        mkdir -p "$dest/Payload/$(dirname "$rel")"
        printf 'fixture\n' > "$dest/Payload/$rel"
      done < "$FIXTURE_DIR/copy-list"
    fi
    ;;
  *)
    exit 1
    ;;
esac
EOF
cat > "$STUB/xattr" <<'EOF'
#!/bin/bash
target="${1:-}"
base="$(basename "$target")"
if [ -f "$FIXTURE_DIR/xattr/fail-$base" ]; then
  exit 1
fi
if [ -f "$FIXTURE_DIR/xattr/$base" ]; then
  cat "$FIXTURE_DIR/xattr/$base"
fi
exit 0
EOF
chmod +x "$STUB/pkgutil" "$STUB/xattr"
export FIXTURE_DIR="$FIX"
export PATH="$STUB:$PATH"

RESULT_OUT=""
CASE_FAIL=0
ok()  { printf 'ok    %s\n' "$*" >> "$RESULT_OUT"; }
bad() { printf 'FAIL  %s\n' "$*" >> "$RESULT_OUT"; CASE_FAIL=1; }
warn() { printf 'warn  %s\n' "$*" >> "$RESULT_OUT"; CASE_FAIL=1; }
mk_tmp() { mktemp -d "$WORK/tmp.XXXXXX"; }

reset_fixture() {
  rm -rf "$FIX"
  mkdir -p "$FIX/xattr"
}

run_case() { # <name>
  local name="$1" had_e=0
  RESULT_OUT="$WORK/$name.out"
  : > "$RESULT_OUT"
  CASE_FAIL=0
  case "$-" in *e*) had_e=1 ;; esac
  # verify-r4.sh runs with `set -uo pipefail` (no -e); helper pipelines may
  # return non-zero on empty input without aborting the script.
  set +e
  {
    eval "$FN"
    check_pkg_appledouble "$WORK/fake.pkg" "fixture"
  } >> "$RESULT_OUT" 2>&1
  [ "$had_e" -eq 1 ] && set -e
  return 0
}

expect_ok() { # <name> <desc>
  CASES=$((CASES + 1))
  if [ "$CASE_FAIL" -eq 0 ] && grep -qF 'ok    fixture' "$RESULT_OUT" \
     && ! grep -qF 'warn' "$RESULT_OUT"; then
    t_ok "$2"
  else
    t_bad "$2"
    sed 's/^/      /' "$RESULT_OUT"
  fi
}
expect_fail() { # <name> <desc> <needle>
  CASES=$((CASES + 1))
  if [ "$CASE_FAIL" -eq 1 ] && grep -qF 'FAIL' "$RESULT_OUT" \
     && grep -qF -- "$3" "$RESULT_OUT"; then
    t_ok "$2"
  else
    t_bad "$2"
    sed 's/^/      /' "$RESULT_OUT"
  fi
}

# 1. no AppleDouble entries -> ok, no warning.
reset_fixture
printf '%s\n' '.' './dir' './dir/file1' > "$FIX/payload-files"
printf '%s\n' 'dir/file1' > "$FIX/copy-list"
run_case none
expect_ok none "no ._ entries is reported ok without a warning"

# 2. paired entry with only com.apple.provenance -> ok, no warning.
reset_fixture
printf '%s\n' '.' './dir' './dir/file1' './dir/._file1' > "$FIX/payload-files"
printf '%s\n' 'dir/file1' > "$FIX/copy-list"
printf '%s\n' 'com.apple.provenance' > "$FIX/xattr/file1"
run_case paired
expect_ok paired "paired provenance AppleDouble entry is ok without a warning"

# 3. orphan AppleDouble entry -> FAIL.
reset_fixture
printf '%s\n' '.' './dir' './dir/file1' './dir/._file1' './dir/._orphan' > "$FIX/payload-files"
printf '%s\n' 'dir/file1' > "$FIX/copy-list"
printf '%s\n' 'com.apple.provenance' > "$FIX/xattr/file1"
run_case orphan
expect_fail orphan "orphan AppleDouble entry fails" "orphan"

# 4. paired entry with an extra xattr -> FAIL.
reset_fixture
printf '%s\n' '.' './dir' './dir/file1' './dir/._file1' > "$FIX/payload-files"
printf '%s\n' 'dir/file1' > "$FIX/copy-list"
printf '%s\n' 'com.apple.provenance' 'com.example.extra' > "$FIX/xattr/file1"
run_case extra_xattr
expect_fail extra_xattr "paired entry with an extra xattr fails" "unexpected xattrs"

# 5. paired entry whose target is missing after expansion -> FAIL.
reset_fixture
printf '%s\n' '.' './dir' './dir/file1' './dir/._file1' > "$FIX/payload-files"
printf '%s\n' 'dir/other' > "$FIX/copy-list"
printf '%s\n' 'com.apple.provenance' > "$FIX/xattr/file1"
run_case missing_target
expect_fail missing_target "paired entry with a missing expanded target fails" "paired file missing"

# 6. paired entry whose target has no xattrs -> FAIL.
reset_fixture
printf '%s\n' '.' './dir' './dir/file1' './dir/._file1' > "$FIX/payload-files"
printf '%s\n' 'dir/file1' > "$FIX/copy-list"
: > "$FIX/xattr/file1"
run_case no_xattr
expect_fail no_xattr "paired entry with no provenance xattr fails" "unexpected xattrs"

# 7. xattr read failure -> FAIL.
reset_fixture
printf '%s\n' '.' './dir' './dir/file1' './dir/._file1' > "$FIX/payload-files"
printf '%s\n' 'dir/file1' > "$FIX/copy-list"
: > "$FIX/xattr/fail-file1"
run_case xattr_fail
expect_fail xattr_fail "unreadable xattr fails" "cannot read xattrs"

# 8. expand-full failure -> FAIL.
reset_fixture
printf '%s\n' '.' './dir' './dir/file1' './dir/._file1' > "$FIX/payload-files"
printf '%s\n' 'dir/file1' > "$FIX/copy-list"
: > "$FIX/expand-fail"
printf '%s\n' 'com.apple.provenance' > "$FIX/xattr/file1"
run_case expand_fail
expect_fail expand_fail "expansion failure fails" "cannot expand"

# 9. a second paired entry in a subdirectory (relative ./ handling).
reset_fixture
printf '%s\n' '.' './Library' './Library/file1' './Library/._file1' './Library/file2' './Library/._file2' > "$FIX/payload-files"
printf '%s\n' 'Library/file1' 'Library/file2' > "$FIX/copy-list"
printf '%s\n' 'com.apple.provenance' > "$FIX/xattr/file1"
printf '%s\n' 'com.apple.provenance' > "$FIX/xattr/file2"
run_case multiple
expect_ok multiple "multiple paired provenance entries are all accepted"

if [ "$FAIL" -eq 0 ]; then
  echo "VERIFY-R4 APPLEDOUBLE TESTS: ALL PASS ($CASES checks, lifted function, stubbed pkgutil/xattr)"
else
  echo "VERIFY-R4 APPLEDOUBLE TESTS: FAILURES PRESENT" >&2
  exit 1
fi
