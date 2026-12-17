#!/bin/bash
# Shared dist checksum helper for the "soundcore Work" installer set.
#
#   bash packaging/checksums.sh write  <dist-dir>
#   bash packaging/checksums.sh verify <dist-dir>
#
# The required set is the deployable dist payload, in a fixed order:
#   D3200Bridge-Installer.pkg
#   D3200Mic-Driver.pkg
#   INSTALL-NOTES.txt
#   uninstall.sh
#   build-manifest.txt   (only when it exists)
#
# SHA256SUMS itself and directories are never listed. `shasum -a 256 -c` alone
# is not enough: it returns 0 for duplicate lines, extra entries and malformed
# lines, so this helper also checks the exact name set and line format.
#
# write: removes any previous SHA256SUMS first (fail-closed), then hashes every
# required file into SHA256SUMS.new and renames it. A missing required file
# leaves no checksum file behind.
#
# Exit codes: 0 = OK, 1 = check/write failed, 2 = usage.
# Read-only except `write`, which replaces <dist-dir>/SHA256SUMS atomically.
# Never installs and never escalates privileges.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
PRODUCT_ENV="$ROOT/packaging/product.env"
if [ ! -f "$PRODUCT_ENV" ]; then
  echo "missing required file: $PRODUCT_ENV" >&2
  exit 2
fi
# shellcheck disable=SC1090
. "$PRODUCT_ENV"

REQUIRED_NAMES=(
  "$INSTALLER_NAME"
  "$DRIVER_PKG_NAME"
  "$NOTES_NAME"
  "uninstall.sh"
)
MANIFEST_NAME="build-manifest.txt"
SUMS_NAME="SHA256SUMS"
FAILS=0

fail() { # <code> <detail>
  FAILS=$((FAILS + 1))
  printf 'fail: %s  %s\n' "$1" "${2:-}"
}

ok() { printf 'ok: %s\n' "$*"; }

usage() {
  echo "usage: $0 write|verify <dist-dir>" >&2
  exit 2
}

expected_names() { # <dist-dir>
  local dist="$1" name
  for name in "${REQUIRED_NAMES[@]}"; do
    printf '%s\n' "$name"
  done
  if [ -f "$dist/$MANIFEST_NAME" ]; then
    printf '%s\n' "$MANIFEST_NAME"
  fi
}

write_sums() { # <dist-dir>
  local dist="$1" name tmp="$1/$SUMS_NAME.new"
  local names=() count=0 got
  # Fail-closed: an old checksum file must never survive a failed rebuild.
  rm -f "$dist/$SUMS_NAME" "$tmp"
  for name in "${REQUIRED_NAMES[@]}"; do
    if [ ! -f "$dist/$name" ]; then
      fail missing-file "$name"
    fi
  done
  if [ "$FAILS" -ne 0 ]; then
    return 1
  fi
  while IFS= read -r name; do
    names+=("$name")
  done < <(expected_names "$dist")
  if ! ( cd "$dist" && shasum -a 256 "${names[@]}" ) > "$tmp"; then
    rm -f "$tmp"
    fail hash-check "cannot hash the required files"
    return 1
  fi
  count=${#names[@]}
  got=$(wc -l < "$tmp" | tr -d ' ')
  if [ "$got" != "$count" ]; then
    rm -f "$tmp"
    fail hash-check "wrote $got line(s), expected $count"
    return 1
  fi
  if ! mv "$tmp" "$dist/$SUMS_NAME"; then
    rm -f "$tmp"
    fail write-failed "$SUMS_NAME"
    return 1
  fi
  for name in "${names[@]}"; do
    ok "$name"
  done
  return 0
}

verify_sums() { # <dist-dir>
  local dist="$1" sums="$1/$SUMS_NAME" line name count n=0 out
  local names_file expected_file
  if [ ! -f "$sums" ]; then
    fail missing-file "$SUMS_NAME"
    return 1
  fi
  names_file="$(mktemp "${TMPDIR:-/tmp}/checksums-names.XXXXXX")" || {
    fail io "cannot create a temporary file"
    return 1
  }
  expected_file="$(mktemp "${TMPDIR:-/tmp}/checksums-expected.XXXXXX")" || {
    rm -f "$names_file"
    fail io "cannot create a temporary file"
    return 1
  }
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    if ! printf '%s\n' "$line" | grep -Eq '^[0-9a-f]{64}  .+$'; then
      fail malformed-line "line $n"
      continue
    fi
    name="$(printf '%s\n' "$line" | sed 's/^[0-9a-f]\{64\}  //')"
    printf '%s\n' "$name" >> "$names_file"
  done < "$sums"

  expected_names "$dist" > "$expected_file"
  while IFS= read -r name; do
    count=$(awk -v want="$name" '$0 == want {c++} END {print c+0}' "$names_file")
    if [ "$count" -eq 0 ]; then
      fail missing-line "$name"
    elif [ "$count" -gt 1 ]; then
      fail duplicate-line "$name"
    elif [ ! -f "$dist/$name" ]; then
      fail missing-file "$name"
    else
      ok "$name"
    fi
  done < "$expected_file"

  # Any entry outside the expected set is a defect even when the file exists
  # (SHA256SUMS itself, directories, dist/r4 files, app bundles, ...).
  while IFS= read -r name; do
    if ! grep -F -x -q -- "$name" "$expected_file"; then
      fail unexpected-entry "$name"
    fi
  done < "$names_file"

  rm -f "$names_file" "$expected_file"

  if out=$( cd "$dist" && shasum -a 256 -c "$SUMS_NAME" 2>&1 ); then
    ok "shasum -a 256 -c $SUMS_NAME"
  else
    fail hash-check "$(printf '%s\n' "$out" | grep -E 'FAILED|WARNING' | head -3 | tr '\n' ';')"
  fi

  [ "$FAILS" -eq 0 ]
}

[ "$#" -eq 2 ] || usage
DIST="$2"
if [ ! -d "$DIST" ]; then
  fail missing-file "$DIST"
  echo "RESULT: FAIL"
  exit 1
fi

case "$1" in
  write) write_sums "$DIST" ;;
  verify) verify_sums "$DIST" ;;
  *) usage ;;
esac
rc=$?

if [ "$rc" -eq 0 ] && [ "$FAILS" -eq 0 ]; then
  echo "RESULT: OK"
  exit 0
fi
echo "RESULT: FAIL"
exit 1
