#!/bin/bash
# Dependency and license inventory consistency gate.
#
# Verifies that every dependency in soundcore-manager/pubspec.lock (direct and
# transitive) is described consistently across the public license inventory:
#   * THIRD-PARTY.md 5.1 direct-dependency table (exact set and version)
#   * LICENSES/pub-dependencies.tsv (one row per package in pubspec.lock,
#     version, direct/transitive column, non-empty license and obligations)
#   * LICENSES/ dedicated license texts for packages that ship separate files
#     (Flutter SDK, flutter_opus/libopus, pointycastle)
#   * license family allowlist: every license value in the TSV license column
#     must contain no non-commercial/custom/non-OSI qualifier (even inside
#     parenthesized notes), and after dropping parenthesized notes must be an
#     allowlisted OSI license family or a "+"-combined list of allowlisted
#     families; the aggregate marker 聚合许可 is accepted only for the
#     explicitly allowlisted existing SDK aggregate package (sky_engine)
#
# The dependency list and counts are read from pubspec.lock at run time;
# nothing is hardcoded beyond the package-name to license-file mapping and the
# license-family allowlist.
#
# Usage: bash packaging/ci/check-deps-license.sh
# Exit codes: 0 pass, 1 inventory mismatch, 2 missing input.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LOCK="$ROOT/soundcore-manager/pubspec.lock"
THIRD_PARTY="$ROOT/THIRD-PARTY.md"
TSV="$ROOT/LICENSES/pub-dependencies.tsv"
LICENSE_DIR="$ROOT/LICENSES"

for f in "$LOCK" "$THIRD_PARTY" "$TSV"; do
  if [ ! -f "$f" ]; then
    echo "missing required file: ${f#"$ROOT"/}" >&2
    echo "DEPS LICENSE CHECK: FAIL" >&2
    exit 2
  fi
done
if [ ! -d "$LICENSE_DIR" ]; then
  echo "missing required directory: LICENSES" >&2
  echo "DEPS LICENSE CHECK: FAIL" >&2
  exit 2
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/check-deps-license.XXXXXX")"
trap 'rm -rf "${WORK:?}"' EXIT

FAIL=0
PASS=0
ok() { PASS=$((PASS + 1)); printf 'OK    %s\n' "$*"; }
bad() { FAIL=1; printf 'FAIL  %s\n' "$*" >&2; }

report_diffs() { # <ok description> <diff file>
  local desc="$1" file="$2" line
  if [ -s "$file" ]; then
    while IFS= read -r line; do
      bad "$line"
    done < "$file"
  else
    ok "$desc"
  fi
}

# --- 1. Parse pubspec.lock packages (direct and transitive) -----------------
LOCK_ALL="$WORK/lock-all.tsv"
PARSE_OK=1
if ! awk '
  BEGIN { inpkg = 0; n = 0; cur = ""; bad = 0 }
  /^packages:[[:space:]]*$/ { inpkg = 1; next }
  /^sdks:[[:space:]]*$/ { inpkg = 0; next }
  inpkg && /^  [A-Za-z0-9_]+:[[:space:]]*$/ {
    cur = $0
    sub(/^  /, "", cur)
    sub(/:[[:space:]]*$/, "", cur)
    n++
    order[n] = cur
    next
  }
  inpkg && cur != "" && /^    dependency:/ {
    v = $0
    sub(/^    dependency:[[:space:]]*/, "", v)
    gsub(/"/, "", v)
    deps[cur] = v
    next
  }
  inpkg && cur != "" && /^    version:/ {
    v = $0
    sub(/^    version:[[:space:]]*/, "", v)
    gsub(/"/, "", v)
    vers[cur] = v
    next
  }
  END {
    for (i = 1; i <= n; i++) {
      name = order[i]
      d = deps[name]
      v = vers[name]
      if (v == "") { bad = 1; continue }
      if (d == "direct main" || d == "direct dev") {
        kind = "direct"
      } else if (d == "transitive") {
        kind = "transitive"
      } else {
        bad = 1
        continue
      }
      printf "%s\t%s\t%s\n", name, v, kind
    }
    if (n == 0) bad = 1
    exit bad
  }
' "$LOCK" > "$LOCK_ALL"; then
  bad "cannot parse soundcore-manager/pubspec.lock"
  : > "$LOCK_ALL"
  PARSE_OK=0
fi
if [ "$PARSE_OK" -eq 1 ]; then
  if [ ! -s "$LOCK_ALL" ]; then
    bad "soundcore-manager/pubspec.lock has no packages"
    PARSE_OK=0
  else
    ok "pubspec.lock lists $(wc -l < "$LOCK_ALL" | tr -d ' ') packages"
  fi
fi
LOCK_DIRECT="$WORK/lock-direct.tsv"
awk -F'\t' '$3 == "direct" { print $1 "\t" $2 "\t" $3 }' "$LOCK_ALL" > "$LOCK_DIRECT"
LOCK_DIRECT_COUNT="$(wc -l < "$LOCK_DIRECT" | tr -d ' ')"
if [ "$PARSE_OK" -eq 1 ]; then
  if [ "$LOCK_DIRECT_COUNT" -eq 0 ]; then
    bad "soundcore-manager/pubspec.lock has no direct dependencies"
  else
    ok "pubspec.lock lists $LOCK_DIRECT_COUNT direct dependencies"
  fi
fi

# --- 2. THIRD-PARTY.md 5.1 direct-dependency table --------------------------
TP_ROWS="$WORK/third-party-rows.tsv"
if ! awk -F'|' '
  /^### / { if (ins) ins = 0 }
  /^### 5[.]1([[:space:]]|$)/ { ins = 1; next }
  ins && /^\|/ {
    name = $2
    ver = $3
    gsub(/`/, "", name)
    gsub(/`/, "", ver)
    gsub(/^[ \t\r]+|[ \t\r]+$/, "", name)
    gsub(/^[ \t\r]+|[ \t\r]+$/, "", ver)
    if (name == "" || ver == "") next
    if (name == "-" || name ~ /^-+$/) next
    if (name == "包" && ver == "版本") next
    printf "%s\t%s\n", name, ver
  }
' "$THIRD_PARTY" > "$TP_ROWS"; then
  bad "cannot parse THIRD-PARTY.md 5.1"
  : > "$TP_ROWS"
fi
TP_NORM="$WORK/third-party-direct.tsv"
: > "$TP_NORM"
while IFS=$'\t' read -r name ver; do
  [ -n "$name" ] || continue
  # Drop parenthesized notes from the version cell, e.g. 0.0.0（SDK）.
  ver="${ver%%[（(]*}"
  ver="$(printf '%s' "$ver" | tr -d '[:space:]')"
  printf '%s\t%s\n' "$name" "$ver" >> "$TP_NORM"
done < "$TP_ROWS"
if [ ! -s "$TP_NORM" ]; then
  bad "THIRD-PARTY.md 5.1 has no direct-dependency table rows"
fi
TP_DIFF="$WORK/tp-diff.txt"
awk -F'\t' '
  FILENAME == ARGV[1] { lock_ver[$1] = $2; next }
  {
    name = $1
    ver = $2
    if (name in seen) {
      printf "duplicate THIRD-PARTY.md 5.1 row for %s\n", name
      bad = 1
      next
    }
    seen[name] = 1
    if (!(name in lock_ver)) {
      printf "stale THIRD-PARTY.md 5.1 row (not a direct dependency): %s\n", name
      bad = 1
      next
    }
    if (ver != lock_ver[name]) {
      printf "THIRD-PARTY.md 5.1 version mismatch for %s: table=%s lock=%s\n", name, ver, lock_ver[name]
      bad = 1
    }
  }
  END {
    for (n in lock_ver) {
      if (!(n in seen)) {
        printf "missing THIRD-PARTY.md 5.1 row for direct dependency: %s\n", n
        bad = 1
      }
    }
    exit bad
  }
' "$LOCK_DIRECT" "$TP_NORM" > "$TP_DIFF" || true
report_diffs "THIRD-PARTY.md 5.1 matches pubspec.lock direct dependencies" "$TP_DIFF"

# --- 3. LICENSES/pub-dependencies.tsv ---------------------------------------
TSV_FORMAT="$WORK/tsv-format.txt"
awk -F'\t' '
  /^#/ { next }
  $1 == "name" && $2 == "version" { next }
  NF != 7 {
    printf "LICENSES/pub-dependencies.tsv line %d has %d column(s), expected 7\n", NR, NF
    bad = 1
  }
  END { exit bad }
' "$TSV" > "$TSV_FORMAT" || true
report_diffs "LICENSES/pub-dependencies.tsv data rows have 7 columns" "$TSV_FORMAT"

TSV_DATA="$WORK/tsv-data.tsv"
awk -F'\t' '
  /^#/ { next }
  $1 == "name" && $2 == "version" { next }
  { print }
' "$TSV" > "$TSV_DATA"

TSV_DIFF="$WORK/tsv-diff.txt"
awk -F'\t' '
  function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
  function strip_notes(s, start, stop, rest, olen, clen, changed) {
    olen = length("（")
    clen = length("）")
    while (1) {
      changed = 0
      if (gsub(/\([^()]*\)/, "", s) > 0) changed = 1
      start = index(s, "（")
      if (start > 0) {
        rest = substr(s, start + olen)
        stop = index(rest, "）")
        if (stop > 0) {
          s = substr(s, 1, start - 1) substr(rest, stop + clen)
          changed = 1
        }
      }
      if (!changed) break
    }
    return s
  }
  function license_has_forbidden_qualifier(raw, lower) {
    # Scan the ORIGINAL license value, including text inside parentheses.
    # A qualifier such as "MIT (non-commercial)" must never be stripped down
    # to a bare allowlisted family.
    lower = tolower(raw)
    if (lower ~ /non-commercial|noncommercial|non commercial|non-osi|non_osi|non osi|非商业|非 ?osi|custom|自定义|proprietary|source-available|source available|commons clause|sspl|polyform|business source|evaluation|research only/) return 1
    return 0
  }
  function license_family_allowed(name, raw, stripped, n, i, part, parts) {
    if (license_has_forbidden_qualifier(raw)) return 0
    stripped = trim(strip_notes(raw))
    # Use an anchored regex rather than == for the non-ASCII marker: macOS awk
    # compares multibyte strings collation-aware, where distinct hanzi can
    # compare equal. Only the existing SDK engine aggregate package is
    # allowed to use this marker; arbitrary packages cannot bypass the list.
    if (stripped ~ /^聚合许可$/) return (name in aggregate_allowed)
    if (length(stripped) == 0) return 0
    n = split(stripped, parts, /[ \t]*\+[ \t]*/)
    for (i = 1; i <= n; i++) {
      part = trim(parts[i])
      if (!(part in allowed)) return 0
    }
    return 1
  }
  BEGIN {
    allowed["MIT"] = 1
    allowed["BSD-2-Clause"] = 1
    allowed["BSD-3-Clause"] = 1
    allowed["Apache-2.0"] = 1
    allowed["ISC"] = 1
    allowed["MPL-2.0"] = 1
    allowed["GPL-3.0-only"] = 1
    allowed["GPL-3.0-or-later"] = 1
    allowed["LGPL-2.1-only"] = 1
    allowed["LGPL-3.0-only"] = 1
    # Explicit allowlist of existing aggregate-license rows. Currently the
    # Dart/Flutter SDK engine package sky_engine is the only such entry in
    # LICENSES/pub-dependencies.tsv.
    aggregate_allowed["sky_engine"] = 1
  }
  FILENAME == ARGV[1] {
    lock_ver[$1] = $2
    lock_kind[$1] = $3
    next
  }
  {
    name = trim($1)
    ver = trim($2)
    kind = trim($3)
    lic = trim($4)
    oblig = trim($6)
    if (name == "") {
      printf "LICENSES/pub-dependencies.tsv row %d has an empty package name\n", FNR
      bad = 1
      next
    }
    rows[name]++
    if (rows[name] > 1) {
      printf "duplicate LICENSES/pub-dependencies.tsv row for %s\n", name
      bad = 1
    }
    if (kind != "direct" && kind != "transitive") {
      printf "LICENSES/pub-dependencies.tsv row for %s has unknown direct column: %s\n", name, kind
      bad = 1
    }
    if (!(name in lock_ver)) {
      printf "stale LICENSES/pub-dependencies.tsv row (not in pubspec.lock): %s\n", name
      bad = 1
      next
    }
    if ((kind == "direct" || kind == "transitive") && kind != lock_kind[name]) {
      if (lock_kind[name] == "direct") {
        printf "LICENSES/pub-dependencies.tsv row for %s is not marked direct\n", name
      } else {
        printf "LICENSES/pub-dependencies.tsv row for %s is marked %s but pubspec.lock lists it as %s\n", name, kind, lock_kind[name]
      }
      bad = 1
    }
    if (ver != lock_ver[name]) {
      printf "LICENSES/pub-dependencies.tsv version mismatch for %s: tsv=%s lock=%s\n", name, ver, lock_ver[name]
      bad = 1
    }
    if (lic == "") {
      printf "LICENSES/pub-dependencies.tsv license is empty for %s\n", name
      bad = 1
    } else if (!license_family_allowed(name, lic)) {
      printf "license family not allowlisted: %s: %s\n", name, lic
      bad = 1
    }
    if (oblig == "") {
      printf "LICENSES/pub-dependencies.tsv obligations are empty for %s\n", name
      bad = 1
    }
  }
  END {
    for (n in lock_ver) {
      if (!(n in rows)) {
        if (lock_kind[n] == "direct") {
          printf "missing LICENSES/pub-dependencies.tsv row for direct dependency: %s\n", n
        } else {
          printf "missing LICENSES/pub-dependencies.tsv row for transitive dependency: %s\n", n
        }
        bad = 1
      }
    }
    exit bad
  }
' "$LOCK_ALL" "$TSV_DATA" > "$TSV_DIFF" || true
report_diffs "LICENSES/pub-dependencies.tsv matches all pubspec.lock packages" "$TSV_DIFF"

# --- 4. Dedicated license texts under LICENSES/ -----------------------------
check_license_file() { # <absolute path> <package>
  local file="$1" pkg="$2"
  if [ -s "$file" ]; then
    ok "dedicated license for $pkg: LICENSES/${file#"$LICENSE_DIR"/}"
  else
    bad "missing or empty dedicated license for $pkg: LICENSES/${file#"$LICENSE_DIR"/}"
  fi
}

while IFS=$'\t' read -r name ver dep; do
  [ -n "$name" ] || continue
  if [ -z "${dep:-}" ]; then
    bad "pubspec.lock parser lost dependency kind for $name"
  fi
  case "$name" in
    flutter|flutter_test)
      check_license_file "$LICENSE_DIR/Flutter-SDK-LICENSE.txt" "$name"
      ;;
    flutter_opus)
      check_license_file "$LICENSE_DIR/flutter_opus-${ver}-LICENSE.txt" "$name"
      check_license_file "$LICENSE_DIR/libopus-COPYING.txt" "$name"
      ;;
    pointycastle)
      check_license_file "$LICENSE_DIR/pointycastle-${ver}-LICENSE.txt" "$name"
      check_license_file "$LICENSE_DIR/pointycastle-${ver}-LICENSE-scrypt.txt" "$name"
      check_license_file "$LICENSE_DIR/pointycastle-${ver}-ATTRIBUTION.txt" "$name"
      ;;
  esac
done < "$LOCK_DIRECT"

# --- Summary ----------------------------------------------------------------
printf '\n'
if [ "$FAIL" -ne 0 ]; then
  printf 'DEPS LICENSE CHECK: FAIL\n' >&2
  exit 1
fi
printf 'DEPS LICENSE CHECK: PASS (%d checks)\n' "$PASS"
exit 0
