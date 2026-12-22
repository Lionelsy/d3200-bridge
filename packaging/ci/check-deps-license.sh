#!/bin/bash
# Dependency and license inventory consistency gate.
#
# Verifies that every dependency in soundcore-manager/pubspec.lock and the
# SwiftPM engine graph (engine/Package.resolved + engine/Package.swift +
# engine/build-helper.sh) is described consistently across the public license
# inventory:
#   * THIRD-PARTY.md 5.1 direct-dependency table (exact set and version)
#   * LICENSES/pub-dependencies.tsv (one row per package in pubspec.lock,
#     version, direct/transitive column, non-empty license and obligations)
#   * LICENSES/ dedicated license texts for pub packages that ship separate
#     files (Flutter SDK, flutter_opus/libopus, pointycastle)
#   * engine/Package.resolved pins (identity/version/revision/kind/location),
#     engine/Package.swift local path packages, and engine/build-helper.sh
#     pinned local tags/commits plus the Cmlx.xcframework binary artifact
#     (version / SHA-256 / download URL) are parsed and validated against the
#     built-in remote/local/artifact identity-to-license map.
#   * THIRD-PARTY.md 6.1.1 (SwiftPM rows) and 6.1.2 (vendored rows) plus
#     LICENSES/native-dependencies.tsv (7 columns, same shape as the pub TSV):
#     exact component set, version, commit/checksum, source/location and
#     license sync with Package.resolved / Package.swift / build-helper. The
#     required vendored set is MLX, mlx-c, fmt, nlohmann/json, metal-cpp,
#     BoringSSL, XKCP and libswiftCompatibilitySpan; PocketFFT is allowed as
#     an optional additional row (compiled into Cmlx.xcframework) and must stay
#     synchronized across both tables when present.
#   * license family allowlist: every license value in either TSV license
#     column must contain no non-commercial/custom/non-OSI qualifier (even
#     inside parenthesized notes), and after dropping parenthesized notes must
#     be an allowlisted OSI license family or a "+"-combined list of allowlisted
#     families; the aggregate marker 聚合许可 is accepted only for the
#     explicitly allowlisted existing SDK aggregate package (sky_engine).
#     CC0-1.0 is not OSI-approved and is accepted only for the XKCP row, which
#     is source-vendored in swift-crypto but not linked into the helper.
#   * dedicated per-component license texts (MIT / Apache-2.0 / BSD-3-Clause
#     family files, swift-crypto / swift-asn1 NOTICE, Swift Runtime Library
#     Exception, mlx-swift ACKNOWLEDGMENTS and XKCP-NOTICE).
#   * XKCP non-linkage symbol gate: when dist/r4/pcm2text exists, inspect it
#     (and any present Cmlx.framework binary / libswiftCompatibilitySpan.dylib
#     sidecar) with nm -a and strings -a and require 0 matches for
#     XKCP|Keccak|Kangaroo|FIPS202. When the helper artifact is absent (clean
#     checkout / CI), never silently skip: fail closed unless the pinned
#     symbol-check contract in engine/build-helper.sh (and packaging/verify-r4.sh
#     when present) and the engine/Sources/pcm2text source scan prove zero
#     matches.
#
# The pub dependency list and counts are read from pubspec.lock at run time.
# The engine remote pin list is read from engine/Package.resolved at run time;
# the package-identity to license/location mapping, vendored component mapping
# and license-file mapping are fixed here.
#
# Usage: bash packaging/ci/check-deps-license.sh
# Exit codes: 0 pass, 1 inventory mismatch, 2 missing input.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LOCK="$ROOT/soundcore-manager/pubspec.lock"
THIRD_PARTY="$ROOT/THIRD-PARTY.md"
TSV="$ROOT/LICENSES/pub-dependencies.tsv"
NATIVE_TSV="$ROOT/LICENSES/native-dependencies.tsv"
LICENSE_DIR="$ROOT/LICENSES"
PACKAGE_RESOLVED="$ROOT/engine/Package.resolved"
PACKAGE_SWIFT="$ROOT/engine/Package.swift"
BUILD_HELPER="$ROOT/engine/build-helper.sh"

for f in "$LOCK" "$THIRD_PARTY" "$TSV" "$NATIVE_TSV" \
         "$PACKAGE_RESOLVED" "$PACKAGE_SWIFT" "$BUILD_HELPER"; do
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

# --- 5. SwiftPM engine dependencies (Package.resolved + Package.swift + build-helper) ---
# The engine inventory is driven by engine/Package.resolved (every remote pin's
# identity/version/revision/kind/location), engine/Package.swift's local path
# packages and engine/build-helper.sh's pinned local tags/commits plus the
# Cmlx.xcframework binary artifact (version / SHA-256 / download URL).
# THIRD-PARTY.md 6.1.1 (SwiftPM) and 6.1.2 (vendored) must describe the exact
# same component set, versions, revisions/locations and licenses as
# LICENSES/native-dependencies.tsv (7-column TSV).

# 5a. Parse engine/Package.resolved pins.
RESOLVED_PINS="$WORK/resolved-pins.tsv"
RESOLVED_PARSE_ERR="$WORK/resolved-parse.err"
if ! awk '
  function trim(s) { gsub(/^[ \t\r]+|[ \t\r]+$/, "", s); return s }
  function jsonval(line, key, re, s) {
    re = "\"" key "\"[ \t]*:[ \t]*\"[^\"]*\""
    if (match(line, re)) {
      s = substr(line, RSTART, RLENGTH)
      sub("^.*:[ \t]*\"", "", s)
      sub("\"[ \t]*$", "", s)
      return s
    }
    return ""
  }
  BEGIN { inpins = 0; inobj = 0; depth = 0; n = 0; bad = 0 }
  {
    line = $0
    if (!inpins) {
      if (line ~ /"pins"[ \t]*:[ \t]*\[/) inpins = 1
      next
    }
    tmp = line; opens = gsub(/\{/, "{", tmp)
    tmp = line; closes = gsub(/\}/, "}", tmp)
    if (depth == 0 && opens > 0) {
      n++
      inobj = 1
      id = ""; kind = ""; loc = ""; rev = ""; ver = ""
    }
    if (inobj) {
      v = jsonval(line, "identity"); if (v != "") id = v
      v = jsonval(line, "kind"); if (v != "") kind = v
      v = jsonval(line, "location"); if (v != "") loc = v
      v = jsonval(line, "revision"); if (v != "") rev = v
      v = jsonval(line, "version"); if (v != "") ver = v
    }
    depth += opens - closes
    if (inobj && depth <= 0) {
      if (id == "" || kind == "" || loc == "" || rev == "" || ver == "") {
        printf "engine/Package.resolved pin %d is missing identity/kind/location/revision/version\n", n > "/dev/stderr"
        bad = 1
      } else {
        printf "%s\t%s\t%s\t%s\t%s\n", id, ver, rev, kind, loc
      }
      inobj = 0
      depth = 0
    }
    if (!inobj && depth == 0 && line ~ /\]/) inpins = 0
  }
  END {
    if (n == 0) { print "engine/Package.resolved has no pins" > "/dev/stderr"; bad = 1 }
    exit bad
  }
' "$PACKAGE_RESOLVED" > "$RESOLVED_PINS" 2> "$RESOLVED_PARSE_ERR"; then
  if [ -s "$RESOLVED_PARSE_ERR" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && bad "$line"
    done < "$RESOLVED_PARSE_ERR"
  else
    bad "cannot parse engine/Package.resolved"
  fi
  : > "$RESOLVED_PINS"
else
  if [ -s "$RESOLVED_PARSE_ERR" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && bad "$line"
    done < "$RESOLVED_PARSE_ERR"
  fi
  if [ ! -s "$RESOLVED_PINS" ]; then
    bad "engine/Package.resolved has no pins"
  else
    ok "engine/Package.resolved lists $(wc -l < "$RESOLVED_PINS" | tr -d ' ') pins"
  fi
fi

# 5b. Parse local path packages from engine/Package.swift.
LOCAL_PATHS="$WORK/package-local-paths.txt"
if ! awk '
  {
    line = $0
    while (match(line, /\.package\([ \t]*path:[ \t]*"[^"]*"/)) {
      s = substr(line, RSTART, RLENGTH)
      sub(/^.*path:[ \t]*"/, "", s)
      sub(/"$/, "", s)
      sub(/\/+$/, "", s)
      sub(/^\.\//, "", s)
      print s
      line = substr(line, RSTART + RLENGTH)
    }
  }
' "$PACKAGE_SWIFT" > "$LOCAL_PATHS"; then
  bad "cannot parse engine/Package.swift local package paths"
  : > "$LOCAL_PATHS"
else
  if [ ! -s "$LOCAL_PATHS" ]; then
    bad "engine/Package.swift declares no local path packages"
  else
    ok "engine/Package.swift declares $(wc -l < "$LOCAL_PATHS" | tr -d ' ') local path package(s)"
  fi
fi

# 5c. Read the pinned values from engine/build-helper.sh (without sourcing it).
helper_var() { # <variable name>
  local name="$1" line val
  line="$(awk -v key="$name" '
    {
      s = $0
      sub(/^[ \t]+/, "", s)
      if (index(s, key "=") == 1) { print s; exit }
    }
  ' "$BUILD_HELPER")"
  [ -n "$line" ] || return 1
  val="${line#*=}"
  case "$val" in
    \"*\") val="${val#\"}"; val="${val%\"}" ;;
    \'*\') val="${val#\'}"; val="${val%\'}" ;;
  esac
  printf '%s\n' "$val"
}

HELPER_VARS_OK=1
if ! MLX_SWIFT_TAG="$(helper_var MLX_SWIFT_TAG)"; then bad "engine/build-helper.sh is missing MLX_SWIFT_TAG"; HELPER_VARS_OK=0; fi
if ! MLX_SWIFT_COMMIT="$(helper_var MLX_SWIFT_COMMIT)"; then bad "engine/build-helper.sh is missing MLX_SWIFT_COMMIT"; HELPER_VARS_OK=0; fi
if ! MLX_SWIFT_URL="$(helper_var MLX_SWIFT_URL)"; then bad "engine/build-helper.sh is missing MLX_SWIFT_URL"; HELPER_VARS_OK=0; fi
if ! MLX_AUDIO_TAG="$(helper_var MLX_AUDIO_TAG)"; then bad "engine/build-helper.sh is missing MLX_AUDIO_TAG"; HELPER_VARS_OK=0; fi
if ! MLX_AUDIO_COMMIT="$(helper_var MLX_AUDIO_COMMIT)"; then bad "engine/build-helper.sh is missing MLX_AUDIO_COMMIT"; HELPER_VARS_OK=0; fi
if ! MLX_AUDIO_URL="$(helper_var MLX_AUDIO_URL)"; then bad "engine/build-helper.sh is missing MLX_AUDIO_URL"; HELPER_VARS_OK=0; fi
if ! CMLX_VERSION="$(helper_var CMLX_VERSION)"; then bad "engine/build-helper.sh is missing CMLX_VERSION"; HELPER_VARS_OK=0; fi
if ! CMLX_SHA256="$(helper_var CMLX_SHA256)"; then bad "engine/build-helper.sh is missing CMLX_SHA256"; HELPER_VARS_OK=0; fi
if ! MLX_SWIFT_REMOTE_CMLX_URL="$(helper_var MLX_SWIFT_REMOTE_CMLX_URL)"; then bad "engine/build-helper.sh is missing MLX_SWIFT_REMOTE_CMLX_URL"; HELPER_VARS_OK=0; fi
if ! CMLX_URL="$(helper_var CMLX_URL)"; then bad "engine/build-helper.sh is missing CMLX_URL"; HELPER_VARS_OK=0; fi

is_git_rev() {
  case "$1" in *[!0-9a-f]*|"") return 1 ;; esac
  [ "${#1}" -eq 40 ]
}
is_sha256() {
  case "$1" in *[!0-9a-f]*|"") return 1 ;; esac
  [ "${#1}" -eq 64 ]
}

if [ "$HELPER_VARS_OK" -eq 1 ]; then
  if is_git_rev "$MLX_SWIFT_COMMIT"; then :; else bad "engine/build-helper.sh MLX_SWIFT_COMMIT is not a 40-character lowercase git revision: $MLX_SWIFT_COMMIT"; fi
  if is_git_rev "$MLX_AUDIO_COMMIT"; then :; else bad "engine/build-helper.sh MLX_AUDIO_COMMIT is not a 40-character lowercase git revision: $MLX_AUDIO_COMMIT"; fi
  if is_sha256 "$CMLX_SHA256"; then :; else bad "engine/build-helper.sh CMLX_SHA256 is not a 64-character lowercase SHA-256: $CMLX_SHA256"; fi
  case "$MLX_SWIFT_REMOTE_CMLX_URL" in
    */Cmlx.xcframework.zip) : ;;
    *) bad "engine/build-helper.sh MLX_SWIFT_REMOTE_CMLX_URL does not point at Cmlx.xcframework.zip: $MLX_SWIFT_REMOTE_CMLX_URL" ;;
  esac
  CMLX_EXPECTED_LOCATION="$CMLX_URL"
  # shellcheck disable=SC2016 # literal reference text stored in build-helper.sh
  if [ "$CMLX_URL" = '$MLX_SWIFT_REMOTE_CMLX_URL' ]; then
    CMLX_EXPECTED_LOCATION="$MLX_SWIFT_REMOTE_CMLX_URL"
  elif [ "$CMLX_URL" != "$MLX_SWIFT_REMOTE_CMLX_URL" ]; then
    bad "engine/build-helper.sh CMLX_URL must resolve to MLX_SWIFT_REMOTE_CMLX_URL: $CMLX_URL"
  fi
else
  CMLX_EXPECTED_LOCATION=""
fi

# 5d. Build the canonical 13 SwiftPM / binary-artifact rows and validate every
#     resolved pin, Package.swift local package and build-helper pin against
#     the built-in expected identity/license map.
EXPECTED_ENGINE="$WORK/expected-engine.tsv"
RESOLVED_DIFF="$WORK/resolved-diff.txt"
: > "$EXPECTED_ENGINE"
awk -F'\t' -v OFS='\t' \
  -v mlx_ver="$MLX_SWIFT_TAG" -v mlx_rev="$MLX_SWIFT_COMMIT" -v mlx_url="$MLX_SWIFT_URL" \
  -v audio_ver="$MLX_AUDIO_TAG" -v audio_rev="$MLX_AUDIO_COMMIT" -v audio_url="$MLX_AUDIO_URL" \
  -v cmlx_ver="$CMLX_VERSION" -v cmlx_sha="$CMLX_SHA256" -v cmlx_url="$CMLX_EXPECTED_LOCATION" \
  -v expfile="$EXPECTED_ENGINE" '
  function err(msg) { print msg; bad = 1 }
  BEGIN {
    bad = 0
    n = 10
    rid[1]="eventsource"; rname[1]="EventSource"; rlic[1]="MIT"; rloc[1]="https://github.com/mattt/EventSource.git"
    rid[2]="swift-asn1"; rname[2]="swift-asn1"; rlic[2]="Apache-2.0"; rloc[2]="https://github.com/apple/swift-asn1.git"
    rid[3]="swift-collections"; rname[3]="swift-collections"; rlic[3]="Apache-2.0"; rloc[3]="https://github.com/apple/swift-collections.git"
    rid[4]="swift-crypto"; rname[4]="swift-crypto"; rlic[4]="Apache-2.0"; rloc[4]="https://github.com/apple/swift-crypto.git"
    rid[5]="swift-huggingface"; rname[5]="swift-huggingface"; rlic[5]="Apache-2.0"; rloc[5]="https://github.com/huggingface/swift-huggingface.git"
    rid[6]="swift-jinja"; rname[6]="swift-jinja"; rlic[6]="Apache-2.0"; rloc[6]="https://github.com/huggingface/swift-jinja.git"
    rid[7]="swift-numerics"; rname[7]="swift-numerics"; rlic[7]="Apache-2.0"; rloc[7]="https://github.com/apple/swift-numerics"
    rid[8]="swift-transformers"; rname[8]="swift-transformers"; rlic[8]="Apache-2.0"; rloc[8]="https://github.com/huggingface/swift-transformers.git"
    rid[9]="yyjson"; rname[9]="yyjson"; rlic[9]="MIT"; rloc[9]="https://github.com/ibireme/yyjson.git"
    rid[10]="zstd"; rname[10]="zstd"; rlic[10]="BSD-3-Clause"; rloc[10]="https://github.com/facebook/zstd.git"
    for (i = 1; i <= n; i++) ridx[rid[i]] = i
  }
  FILENAME == ARGV[1] {
    id = $1; ver = $2; rev = $3; kind = $4; loc = $5
    if (id in seen) { err("duplicate engine/Package.resolved pin identity: " id); next }
    seen[id] = 1
    if (id in ridx) {
      i = ridx[id]; nm = rname[i]
      if (kind != "remoteSourceControl") { err("engine/Package.resolved pin " nm " has unexpected kind: " kind); next }
      if (loc != rloc[i]) err("engine/Package.resolved location mismatch for " nm ": pin=" loc " expected=" rloc[i])
      if (ver == "") err("engine/Package.resolved pin " nm " has an empty version")
      if (rev == "") err("engine/Package.resolved pin " nm " has an empty revision")
      got[i] = 1
      over[nm] = ver; orev[nm] = rev; oloc[nm] = loc
      olic[nm] = rlic[i]; odir[nm] = "transitive"; okind[nm] = "remote"
      next
    }
    if (id == "mlx-swift" || id == "mlx-audio-swift") {
      if (kind != "localSourceControl" && kind != "local") { err("engine/Package.resolved pin " id " has unexpected kind: " kind); next }
      ev = (id == "mlx-swift" ? mlx_ver : audio_ver)
      er = (id == "mlx-swift" ? mlx_rev : audio_rev)
      ep = (id == "mlx-swift" ? ".build/mlx-swift" : ".build/mlx-audio-swift")
      if (ver != ev) err("engine/Package.resolved local pin version mismatch for " id ": pin=" ver " expected=" ev)
      if (rev != er) err("engine/Package.resolved local pin revision mismatch for " id ": pin=" rev " expected=" er)
      p = loc; sub(/\/+$/, "", p); sub(/^\.\//, "", p)
      if (p != ep) err("engine/Package.resolved local pin location mismatch for " id ": pin=" loc " expected=" ep)
      next
    }
    err("unexpected engine/Package.resolved pin: " id " (kind=" kind ")")
  }
  FILENAME == ARGV[2] {
    p = $0; sub(/\/+$/, "", p); sub(/^\.\//, "", p)
    if (p != "") gotpath[p] = 1
  }
  END {
    for (i = 1; i <= n; i++) {
      nm = rname[i]
      if (!(i in got)) err("missing engine/Package.resolved pin: " rid[i] " (" nm ")")
      else print nm, over[nm], orev[nm], oloc[nm], olic[nm], odir[nm], okind[nm] > expfile
    }
    want[".build/mlx-swift"] = 1
    want[".build/mlx-audio-swift"] = 1
    for (p in gotpath) if (!(p in want)) err("engine/Package.swift unexpected local package path: " p)
    for (p in want) if (!(p in gotpath)) err("engine/Package.swift missing local package path: " p)
    if (mlx_ver == "" || mlx_rev == "" || mlx_url == "") err("engine/build-helper.sh mlx-swift pin is incomplete")
    if (audio_ver == "" || audio_rev == "" || audio_url == "") err("engine/build-helper.sh mlx-audio-swift pin is incomplete")
    if (cmlx_ver == "" || cmlx_sha == "" || cmlx_url == "") err("engine/build-helper.sh Cmlx.xcframework artifact pin is incomplete")
    print "mlx-swift", mlx_ver, mlx_rev, mlx_url, "MIT", "direct", "local" > expfile
    print "mlx-audio-swift", audio_ver, audio_rev, audio_url, "MIT", "direct", "local" > expfile
    print "Cmlx.xcframework", cmlx_ver, cmlx_sha, cmlx_url, "MIT + Apache-2.0 + BSD-3-Clause", "transitive", "artifact" > expfile
    close(expfile)
    exit bad
  }
' "$RESOLVED_PINS" "$LOCAL_PATHS" > "$RESOLVED_DIFF"
RESOLVED_AWK_STATUS=$?
if [ "$RESOLVED_AWK_STATUS" -ne 0 ] && [ ! -s "$RESOLVED_DIFF" ]; then
  bad "engine/Package.resolved comparison failed before producing diagnostics"
fi
report_diffs "engine/Package.resolved + Package.swift + build-helper pins match the expected SwiftPM identity/license map" "$RESOLVED_DIFF"

# 5e. Fixed vendored-component map (name, version, source locator, license,
#     direct/transitive, optional flag). PocketFFT is allowed as an optional
#     additional vendored row (compiled into Cmlx.framework) and is required
#     to be synchronized whenever either table lists it.
VENDORED_MAP="$WORK/vendored-map.tsv"
cat > "$VENDORED_MAP" <<'EOF'
MLX	0.32.5	https://github.com/ml-explore/mlx	MIT	transitive	0
mlx-c	663004b70284a9b0dae055bd7e6391224446d7d9	https://github.com/ml-explore/mlx-c	MIT	transitive	0
fmt	12.1.0	https://github.com/fmtlib/fmt	MIT	transitive	0
nlohmann/json	3.11.3	https://github.com/nlohmann/json	MIT	transitive	0
metal-cpp	macOS15_iOS18-beta	https://developer.apple.com/metal/cpp/	Apache-2.0	transitive	0
PocketFFT	vendored	mlx-swift ACKNOWLEDGMENTS.md	BSD-3-Clause	transitive	1
BoringSSL	0226f30467f540a3f62ef48d453f93927da199b6	https://boringssl.googlesource.com/boringssl	Apache-2.0	transitive	0
XKCP	11297f5	https://github.com/XKCP/XKCP	CC0-1.0	transitive	0
libswiftCompatibilitySpan	Xcode toolchain	libswiftCompatibilitySpan.dylib	Apache-2.0	transitive	0
EOF

# 5f. Parse THIRD-PARTY.md 6.1.1 and 6.1.2 tables.
TP6_RAW="$WORK/tp6-raw.tsv"
TP6_PARSE_ERR="$WORK/tp6-parse.err"
if ! awk -F'|' '
  function clean(s) { gsub(/`/, "", s); gsub(/^[ \t\r]+|[ \t\r]+$/, "", s); return s }
  function is_vendored(n) {
    return (n == "MLX" || n == "mlx-c" || n == "fmt" || n == "nlohmann/json" || n == "metal-cpp" || n == "PocketFFT" || n == "BoringSSL" || n == "XKCP" || n == "libswiftCompatibilitySpan")
  }
  function cell(i) {
    if (i > 0 && i < NF) return clean($i)
    return ""
  }
  BEGIN {
    ins = 0; sec = 0; bad = 0
    name_col = 2; ver_col = 3; rev_col = 4; repo_col = 5; lic_col = 6; osi_col = 7
  }
  /^## / { if (ins) { ins = 0; sec = 0 } }
  /^### / {
    if ($0 ~ /^### 6[.]1([[:space:]]|$)/) {
      ins = 1; sec = 0
      name_col = 2; ver_col = 3; rev_col = 4; repo_col = 5; lic_col = 6; osi_col = 7
    } else if (ins) {
      ins = 0; sec = 0
    }
    next
  }
  /^#### 6[.]1[.]1([[:space:]]|$)/ { if (ins) sec = 1; next }
  /^#### 6[.]1[.]2([[:space:]]|$)/ { if (ins) sec = 2; next }
  /^#### / { if (ins) sec = 0; next }
  ins && /^\|/ {
    if (NF < 4) {
      printf "malformed THIRD-PARTY.md 6.1 table row at line %d\n", NR > "/dev/stderr"
      bad = 1
      next
    }
    # Detect a header row and map columns by header text so both the
    # two-subsection six-column format and a single 6.1 table with combined
    # "version · commit" cells or reordered columns can be parsed.
    is_header = 0
    for (i = 2; i < NF; i++) {
      c = clean($i); lc = tolower(c)
      if (c ~ /^(组件|包)$/ || lc ~ /^(name|package)$/) is_header = 1
    }
    if (is_header) {
      name_col = 0; ver_col = 0; rev_col = 0; repo_col = 0; lic_col = 0; osi_col = 0
      for (i = 2; i < NF; i++) {
        c = clean($i); lc = tolower(c)
        if (name_col == 0 && (c ~ /^(组件|包)$/ || lc ~ /^(name|package)$/)) name_col = i
        if (ver_col == 0 && (index(c, "版本") > 0 || lc ~ /^version$/)) ver_col = i
        if (rev_col == 0 && (index(c, "提交") > 0 || index(c, "校验") > 0 || lc ~ /commit|revision|checksum/)) rev_col = i
        if (repo_col == 0 && (index(c, "仓库") > 0 || index(c, "来源") > 0 || lc ~ /repo|source|location/)) repo_col = i
        if (lic_col == 0 && (index(c, "许可") > 0 || lc ~ /license/)) lic_col = i
        if (osi_col == 0 && (index(c, "OSI") > 0 || c ~ /是否/ || lc ~ /^osi$/)) osi_col = i
      }
      next
    }
    name = cell(name_col); ver = cell(ver_col); rev = cell(rev_col)
    repo = cell(repo_col); lic = cell(lic_col); osi = cell(osi_col)
    if (name == "" || name ~ /^-+$/) next
    if (name ~ /^[[:space:]]*$/ || name ~ /^[|:-]+$/) next
    if (name ~ /^组件$/ && ver ~ /^版本$/) next
    # Combined "version · commit/checksum" cell.
    if (index(ver, "·") > 0) {
      p = index(ver, "·")
      vver = clean(substr(ver, 1, p - 1))
      vrev = clean(substr(ver, p + length("·")))
      if (ver_col == rev_col || rev == "" || rev == ver) { ver = vver; rev = vrev }
    }
    secout = sec
    if (secout == 0) secout = is_vendored(name) ? 2 : 1
    printf "%d\t%s\t%s\t%s\t%s\t%s\t%s\n", secout, name, ver, rev, repo, lic, osi
  }
  END { exit bad }
' "$THIRD_PARTY" > "$TP6_RAW" 2> "$TP6_PARSE_ERR"; then
  if [ -s "$TP6_PARSE_ERR" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && bad "$line"
    done < "$TP6_PARSE_ERR"
  else
    bad "cannot parse THIRD-PARTY.md 6.1 tables"
  fi
fi
TP_ENGINE="$WORK/tp-engine.tsv"
TP_VENDORED="$WORK/tp-vendored.tsv"
awk -F'\t' '$1 == 1 { print $2 "\t" $3 "\t" $4 "\t" $5 "\t" $6 "\t" $7 }' "$TP6_RAW" > "$TP_ENGINE"
awk -F'\t' '$1 == 2 { print $2 "\t" $3 "\t" $4 "\t" $5 "\t" $6 "\t" $7 }' "$TP6_RAW" > "$TP_VENDORED"
if [ ! -s "$TP_ENGINE" ]; then
  bad "THIRD-PARTY.md 6.1.1 has no SwiftPM dependency table rows"
fi
if [ ! -s "$TP_VENDORED" ]; then
  bad "THIRD-PARTY.md 6.1.2 has no vendored component table rows"
fi

# 5g. Validate THIRD-PARTY.md 6.1.1 against the resolved/local/artifact map.
TP1_DIFF="$WORK/tp1-diff.txt"
awk -F'\t' '
  function trim(s) { gsub(/^[ \t\r]+|[ \t\r]+$/, "", s); return s }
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
  function license_ok(name, raw, stripped, n, i, part, parts, lower) {
    lower = tolower(raw)
    if (lower ~ /non-commercial|noncommercial|non commercial|non-osi|non_osi|non osi|非商业|非 ?osi|custom|自定义|proprietary|source-available|source available|commons clause|sspl|polyform|business source|evaluation|research only/) return 0
    stripped = trim(strip_notes(raw))
    if (length(stripped) == 0) return 0
    n = split(stripped, parts, /[ \t]*\+[ \t]*/)
    for (i = 1; i <= n; i++) {
      part = trim(parts[i])
      if (!(part in lic_allowed)) return 0
    }
    return 1
  }
  function init_license_allowlist() {
    lic_allowed["MIT"] = 1
    lic_allowed["BSD-2-Clause"] = 1
    lic_allowed["BSD-3-Clause"] = 1
    lic_allowed["Apache-2.0"] = 1
    lic_allowed["ISC"] = 1
    lic_allowed["MPL-2.0"] = 1
    lic_allowed["GPL-3.0-only"] = 1
    lic_allowed["GPL-3.0-or-later"] = 1
    lic_allowed["LGPL-2.1-only"] = 1
    lic_allowed["LGPL-3.0-only"] = 1
  }
  function normloc(s) { sub(/^https?:\/\//, "", s); gsub(/\.git/, "", s); return s }
  BEGIN { bad = 0; init_license_allowlist() }
  FILENAME == ARGV[1] {
    nm = trim($1); if (nm == "") next
    ev[nm] = trim($2); erev[nm] = trim($3); eloc[nm] = trim($4)
    elic[nm] = trim($5); edir[nm] = trim($6); ekind[nm] = trim($7)
    enames[nm] = 1
    next
  }
  {
    nm = trim($1); ver = trim($2); rev = trim($3); repo = trim($4); lic = trim($5); osi = trim($6)
    if (nm == "") next
    cnt[nm]++
    if (cnt[nm] > 1) {
      printf "duplicate THIRD-PARTY.md 6.1 row for %s\n", nm
      bad = 1
      next
    }
    if (!(nm in enames)) {
      printf "stale THIRD-PARTY.md 6.1 row (not an expected SwiftPM component): %s\n", nm
      bad = 1
      next
    }
    seen[nm] = 1
    if (ver != ev[nm]) {
      printf "THIRD-PARTY.md 6.1 version mismatch for %s: table=%s expected=%s\n", nm, ver, ev[nm]
      bad = 1
    }
    if (lic != elic[nm]) {
      printf "THIRD-PARTY.md 6.1 license mismatch for %s: table=%s expected=%s\n", nm, lic, elic[nm]
      bad = 1
    }
    if (!license_ok(nm, lic)) {
      printf "license family not allowlisted: %s: %s\n", nm, lic
      bad = 1
    }
    if (erev[nm] != "" && index(rev, erev[nm]) == 0) {
      printf "THIRD-PARTY.md 6.1 revision/checksum mismatch for %s: table=%s expected=%s\n", nm, rev, erev[nm]
      bad = 1
    }
    if (eloc[nm] != "" && index(normloc(repo), normloc(eloc[nm])) == 0) {
      printf "THIRD-PARTY.md 6.1 source/location mismatch for %s: table=%s expected=%s\n", nm, repo, eloc[nm]
      bad = 1
    }
    if (osi == "") {
      printf "THIRD-PARTY.md 6.1 OSI marker is empty for %s\n", nm
      bad = 1
    }
  }
  END {
    for (nm in enames) {
      if (!(nm in seen)) {
        printf "missing THIRD-PARTY.md 6.1 row for SwiftPM component: %s\n", nm
        bad = 1
      }
    }
    exit bad
  }
' "$EXPECTED_ENGINE" "$TP_ENGINE" > "$TP1_DIFF"
TP1_AWK_STATUS=$?
if [ "$TP1_AWK_STATUS" -ne 0 ] && [ ! -s "$TP1_DIFF" ]; then
  bad "THIRD-PARTY.md 6.1.1 comparison failed before producing diagnostics"
fi
report_diffs "THIRD-PARTY.md 6.1.1 matches engine/Package.resolved + local/artifact pins" "$TP1_DIFF"

# 5h. Validate THIRD-PARTY.md 6.1.2 against the vendored map (required rows
#     must be present; PocketFFT is optional; unknown rows are stale).
TP2_DIFF="$WORK/tp2-diff.txt"
awk -F'\t' '
  function trim(s) { gsub(/^[ \t\r]+|[ \t\r]+$/, "", s); return s }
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
  function license_ok(name, raw, stripped, n, i, part, parts, lower) {
    lower = tolower(raw)
    if (lower ~ /non-commercial|noncommercial|non commercial|non-osi|non_osi|non osi|非商业|非 ?osi|custom|自定义|proprietary|source-available|source available|commons clause|sspl|polyform|business source|evaluation|research only/) return 0
    stripped = trim(strip_notes(raw))
    if (length(stripped) == 0) return 0
    n = split(stripped, parts, /[ \t]*\+[ \t]*/)
    for (i = 1; i <= n; i++) {
      part = trim(parts[i])
      if (!(part in lic_allowed)) return 0
    }
    return 1
  }
  function init_license_allowlist() {
    lic_allowed["MIT"] = 1
    lic_allowed["BSD-2-Clause"] = 1
    lic_allowed["BSD-3-Clause"] = 1
    lic_allowed["Apache-2.0"] = 1
    lic_allowed["ISC"] = 1
    lic_allowed["MPL-2.0"] = 1
    lic_allowed["GPL-3.0-only"] = 1
    lic_allowed["GPL-3.0-or-later"] = 1
    lic_allowed["LGPL-2.1-only"] = 1
    lic_allowed["LGPL-3.0-only"] = 1
  }
  function normloc(s) { sub(/^https?:\/\//, "", s); gsub(/\.git/, "", s); return s }
  BEGIN { bad = 0; init_license_allowlist() }
  FILENAME == ARGV[1] {
    nm = trim($1); if (nm == "") next
    vver[nm] = trim($2); vorig[nm] = trim($3); vlic[nm] = trim($4)
    vdir[nm] = trim($5); vopt[nm] = trim($6)
    vnames[nm] = 1
    next
  }
  {
    nm = trim($1); ver = trim($2); rev = trim($3); repo = trim($4); lic = trim($5); osi = trim($6)
    if (nm == "") next
    cnt[nm]++
    if (cnt[nm] > 1) {
      printf "duplicate THIRD-PARTY.md 6.1 row for %s\n", nm
      bad = 1
      next
    }
    if (!(nm in vnames)) {
      printf "stale THIRD-PARTY.md 6.1 row (not an expected vendored component): %s\n", nm
      bad = 1
      next
    }
    seen[nm] = 1
    if (ver != vver[nm]) {
      printf "THIRD-PARTY.md 6.1 version mismatch for %s: table=%s expected=%s\n", nm, ver, vver[nm]
      bad = 1
    }
    if (lic != vlic[nm]) {
      printf "THIRD-PARTY.md 6.1 license mismatch for %s: table=%s expected=%s\n", nm, lic, vlic[nm]
      bad = 1
    }
    if (!(nm == "XKCP" && lic == "CC0-1.0") && !license_ok(nm, lic)) {
      printf "license family not allowlisted: %s: %s\n", nm, lic
      bad = 1
    }
    if (vorig[nm] != "" && index(normloc(repo), normloc(vorig[nm])) == 0) {
      printf "THIRD-PARTY.md 6.1 source/location mismatch for %s: table=%s expected=%s\n", nm, repo, vorig[nm]
      bad = 1
    }
    if (osi == "") {
      printf "THIRD-PARTY.md 6.1 OSI marker is empty for %s\n", nm
      bad = 1
    }
  }
  END {
    for (nm in vnames) {
      if (!(nm in seen) && vopt[nm] != "1") {
        printf "missing THIRD-PARTY.md 6.1 row for vendored component: %s\n", nm
        bad = 1
      }
    }
    exit bad
  }
' "$VENDORED_MAP" "$TP_VENDORED" > "$TP2_DIFF"
TP2_AWK_STATUS=$?
if [ "$TP2_AWK_STATUS" -ne 0 ] && [ ! -s "$TP2_DIFF" ]; then
  bad "THIRD-PARTY.md 6.1.2 comparison failed before producing diagnostics"
fi
report_diffs "THIRD-PARTY.md 6.1.2 lists the required vendored components with matching versions/licenses" "$TP2_DIFF"

# 5i. Format and row-level checks for LICENSES/native-dependencies.tsv.
NATIVE_FORMAT="$WORK/native-tsv-format.txt"
awk -F'\t' '
  /^#/ { next }
  $1 == "name" && $2 == "version" { next }
  NF != 7 {
    printf "LICENSES/native-dependencies.tsv line %d has %d column(s), expected 7\n", NR, NF
    bad = 1
  }
  END { exit bad }
' "$NATIVE_TSV" > "$NATIVE_FORMAT"
FORMAT_AWK_STATUS=$?
if [ "$FORMAT_AWK_STATUS" -ne 0 ] && [ ! -s "$NATIVE_FORMAT" ]; then
  bad "LICENSES/native-dependencies.tsv format check failed before producing diagnostics"
fi
report_diffs "LICENSES/native-dependencies.tsv data rows have 7 columns" "$NATIVE_FORMAT"

NATIVE_DATA="$WORK/native-data.tsv"
awk -F'\t' '
  /^#/ { next }
  $1 == "name" && $2 == "version" { next }
  { print }
' "$NATIVE_TSV" > "$NATIVE_DATA"
if [ ! -s "$NATIVE_DATA" ]; then
  bad "LICENSES/native-dependencies.tsv has no data rows"
fi

# Build the expected TSV row set: 13 SwiftPM/artifact rows plus required
# vendored rows, with PocketFFT included only when the THIRD-PARTY 6.1.2 table
# lists it (so a TSV-only extra row still fails as stale).
TP_HAS_POCKETFFT=0
if awk -F'\t' '
  {
    s = $1
    gsub(/^[ \t\r]+|[ \t\r]+$/, "", s)
    if (s == "PocketFFT") found = 1
  }
  END { exit !found }
' "$TP_VENDORED" 2>/dev/null; then
  TP_HAS_POCKETFFT=1
fi
EXPECTED_ALL="$WORK/expected-all.tsv"
awk -F'\t' -v OFS='\t' -v include_pocket="$TP_HAS_POCKETFFT" '
  FILENAME == ARGV[1] {
    print $1, $2, $4, $5, $6, $7, $3
    next
  }
  FILENAME == ARGV[2] {
    if ($6 == "1" && include_pocket != "1") next
    print $1, $2, $3, $4, $5, "vendored", ""
    next
  }
' "$EXPECTED_ENGINE" "$VENDORED_MAP" > "$EXPECTED_ALL"

# 5j. Compare native-dependencies.tsv with the expected set, versions, direct
#     column, licenses (OSI allowlist with the XKCP CC0 non-linked exception),
#     origin and obligation/notes fields.
NATIVE_DIFF="$WORK/native-diff.txt"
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
    lower = tolower(raw)
    if (lower ~ /non-commercial|noncommercial|non commercial|non-osi|non_osi|non osi|非商业|非 ?osi|custom|自定义|proprietary|source-available|source available|commons clause|sspl|polyform|business source|evaluation|research only/) return 1
    return 0
  }
  function license_family_allowed(name, raw, stripped, n, i, part, parts) {
    if (license_has_forbidden_qualifier(raw)) return 0
    stripped = trim(strip_notes(raw))
    if (length(stripped) == 0) return 0
    n = split(stripped, parts, /[ \t]*\+[ \t]*/)
    for (i = 1; i <= n; i++) {
      part = trim(parts[i])
      if (!(part in allowed)) return 0
    }
    return 1
  }
  BEGIN {
    bad = 0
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
  }
  FILENAME == ARGV[1] {
    nm = trim($1); if (nm == "") next
    xset[nm] = 1
    ever[nm] = trim($2); eorig[nm] = trim($3); elic[nm] = trim($4)
    edir[nm] = trim($5); ekind[nm] = trim($6); erev[nm] = trim($7)
    next
  }
  {
    name = trim($1); ver = trim($2); kind = trim($3); lic = trim($4)
    origin = trim($5); oblig = trim($6); notes = trim($7)
    if (name == "") {
      printf "LICENSES/native-dependencies.tsv row %d has an empty component name\n", FNR
      bad = 1
      next
    }
    rows[name]++
    if (rows[name] > 1) {
      printf "duplicate LICENSES/native-dependencies.tsv row for %s\n", name
      bad = 1
    }
    if (kind != "direct" && kind != "transitive") {
      printf "LICENSES/native-dependencies.tsv row for %s has unknown direct column: %s\n", name, kind
      bad = 1
    }
    if (ver == "") {
      printf "LICENSES/native-dependencies.tsv version is empty for %s\n", name
      bad = 1
    }
    if (origin == "") {
      printf "LICENSES/native-dependencies.tsv origin is empty for %s\n", name
      bad = 1
    }
    if (notes == "") {
      printf "LICENSES/native-dependencies.tsv notes are empty for %s\n", name
      bad = 1
    }
    if (lic == "") {
      printf "LICENSES/native-dependencies.tsv license is empty for %s\n", name
      bad = 1
    } else if (!(name == "XKCP" && lic == "CC0-1.0") && !license_family_allowed(name, lic)) {
      # CC0-1.0 is not OSI-approved; accepted only for the non-linked XKCP
      # source-vendored row. The symbol gate below guards non-linkage and
      # the dedicated XKCP-NOTICE.txt carries the written non-linkage evidence.
      printf "license family not allowlisted: %s: %s\n", name, lic
      bad = 1
    }
    if (oblig == "") {
      printf "LICENSES/native-dependencies.tsv obligations are empty for %s\n", name
      bad = 1
    }
    if (!(name in xset)) {
      printf "stale LICENSES/native-dependencies.tsv row (not in THIRD-PARTY.md 6.1): %s\n", name
      bad = 1
      next
    }
    if ((kind == "direct" || kind == "transitive") && kind != edir[name]) {
      printf "LICENSES/native-dependencies.tsv direct column mismatch for %s: tsv=%s expected=%s\n", name, kind, edir[name]
      bad = 1
    }
    if (ver != ever[name]) {
      printf "THIRD-PARTY.md 6.1 version mismatch for %s: table=%s tsv=%s\n", name, ever[name], ver
      bad = 1
    }
    if (lic != elic[name]) {
      printf "THIRD-PARTY.md 6.1 license mismatch for %s: table=%s tsv=%s\n", name, elic[name], lic
      bad = 1
    }
  }
  END {
    for (nm in xset) {
      if (!(nm in rows)) {
        printf "missing LICENSES/native-dependencies.tsv row for native component: %s\n", nm
        bad = 1
      }
    }
    exit bad
  }
' "$EXPECTED_ALL" "$NATIVE_DATA" > "$NATIVE_DIFF"
NATIVE_AWK_STATUS=$?
if [ "$NATIVE_AWK_STATUS" -ne 0 ] && [ ! -s "$NATIVE_DIFF" ]; then
  bad "LICENSES/native-dependencies.tsv comparison failed before producing diagnostics"
fi
report_diffs "LICENSES/native-dependencies.tsv matches Package.resolved / THIRD-PARTY.md 6.1" "$NATIVE_DIFF"

# 5k. Dedicated license texts for every engine component.
engine_license_files() { # <component name>
  case "$1" in
    mlx-swift)
      printf '%s\n' "LICENSES/MIT-LICENSE.txt" "LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt" ;;
    mlx-audio-swift|EventSource|yyjson|MLX|mlx-c|fmt|nlohmann/json)
      printf '%s\n' "LICENSES/MIT-LICENSE.txt" ;;
    swift-transformers|swift-huggingface|swift-jinja|metal-cpp|BoringSSL)
      printf '%s\n' "LICENSES/Apache-2.0-LICENSE.txt" ;;
    swift-crypto)
      printf '%s\n' "LICENSES/Apache-2.0-LICENSE.txt" "LICENSES/swift-crypto-NOTICE.txt" ;;
    swift-asn1)
      printf '%s\n' "LICENSES/Apache-2.0-LICENSE.txt" "LICENSES/swift-asn1-NOTICE.txt" ;;
    swift-collections|swift-numerics|libswiftCompatibilitySpan)
      printf '%s\n' "LICENSES/Apache-2.0-LICENSE.txt" "LICENSES/Swift-Runtime-LICENSE.txt" ;;
    zstd)
      printf '%s\n' "LICENSES/BSD-3-Clause-LICENSE.txt" ;;
    Cmlx.xcframework)
      printf '%s\n' "LICENSES/MIT-LICENSE.txt" "LICENSES/Apache-2.0-LICENSE.txt" \
        "LICENSES/BSD-3-Clause-LICENSE.txt" "LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt" ;;
    PocketFFT)
      printf '%s\n' "LICENSES/BSD-3-Clause-LICENSE.txt" "LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt" ;;
    XKCP)
      printf '%s\n' "LICENSES/XKCP-NOTICE.txt" ;;
    *)
      return 1 ;;
  esac
}

while IFS=$'\t' read -r name _rest; do
  [ -n "$name" ] || continue
  if ! lic_files="$(engine_license_files "$name")"; then
    bad "no dedicated license text mapping for engine component: $name"
    continue
  fi
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    check_license_file "$ROOT/$rel" "$name"
  done <<< "$lic_files"
done < "$NATIVE_DATA"

# --- 6. XKCP non-linkage symbol gate ----------------------------------------
# Preferred: inspect the packaged helper binary (and present sidecars) with
# nm -a and strings -a for zero matches of
#     XKCP|Keccak|Kangaroo|FIPS202.
# Clean checkout / CI without dist/r4/pcm2text: never silently skip. Fail-closed
# unless engine/build-helper.sh carries the exact pinned symbol pattern and
# invokes check_symbols_xkcp for helper/Cmlx/span (and packaging/verify-r4.sh,
# when present, carries the same pattern and checks), and engine/Sources/pcm2text
# contains zero matches. Any missing basis or non-zero match fails the gate.
XKCP_PATTERN='XKCP|Keccak|Kangaroo|FIPS202'

find_tool() { # <command name> <fallback absolute path>
  if command -v "$1" >/dev/null 2>&1; then
    command -v "$1"
    return 0
  fi
  if [ -x "$2" ]; then
    printf '%s\n' "$2"
    return 0
  fi
  return 1
}

inspect_binary_xkcp() { # <relative path> <absolute path>
  local rel="$1" bin="$2" nm_tool strings_tool nm_out str_out hits
  if [ ! -f "$bin" ] || [ -L "$bin" ]; then
    bad "XKCP symbol check: $rel is not a regular file"
    return 1
  fi
  nm_tool="$(find_tool nm /usr/bin/nm || true)"
  strings_tool="$(find_tool strings /usr/bin/strings || true)"
  if [ -z "$nm_tool" ] || [ -z "$strings_tool" ]; then
    bad "XKCP symbol check: nm/strings unavailable for $rel (cannot prove zero symbols)"
    return 1
  fi
  if ! nm_out="$("$nm_tool" -a "$bin" 2>/dev/null)"; then
    bad "XKCP symbol check: nm failed on $rel (cannot prove zero symbols)"
    return 1
  fi
  if [ -z "$nm_out" ] || printf '%s\n' "$nm_out" | grep -q 'no symbols'; then
    bad "XKCP symbol check: nm reported no symbols for $rel (cannot prove zero symbols)"
    return 1
  fi
  hits="$(printf '%s\n' "$nm_out" | grep -Ei "$XKCP_PATTERN" | head -n 3 || true)"
  if [ -n "$hits" ]; then
    bad "XKCP symbol check: forbidden XKCP/Keccak/Kangaroo/FIPS202 symbol(s) in $rel: $(printf '%s' "$hits" | tr '\n' ' ')"
    return 1
  fi
  if ! str_out="$("$strings_tool" -a "$bin" 2>/dev/null)"; then
    bad "XKCP symbol check: strings failed on $rel (cannot prove zero markers)"
    return 1
  fi
  hits="$(printf '%s\n' "$str_out" | grep -Ei "$XKCP_PATTERN" | head -n 3 || true)"
  if [ -n "$hits" ]; then
    bad "XKCP symbol check: forbidden XKCP/Keccak/Kangaroo/FIPS202 string(s) in $rel: $(printf '%s' "$hits" | tr '\n' ' ')"
    return 1
  fi
  ok "XKCP symbol check: 0 XKCP/Keccak/Kangaroo/FIPS202 symbols or strings in $rel"
  return 0
}

has_exact_contract_line() { # <file> <exact line>
  awk -v want="$2" '
    {
      s = $0
      sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s)
      if (s == want) found = 1
    }
    END { exit !found }
  ' "$1"
}

HELPER_BIN="$ROOT/dist/r4/pcm2text"
HELPER_LIBS="$ROOT/dist/r4/pcm2text-libs"
if [ -e "$HELPER_BIN" ]; then
  inspect_binary_xkcp "dist/r4/pcm2text" "$HELPER_BIN" || true
  if [ -d "$HELPER_LIBS" ]; then
    cmlx_bin=""
    for cand in \
      "$HELPER_LIBS/Cmlx.framework/Versions/A/Cmlx" \
      "$HELPER_LIBS/Cmlx.framework/Cmlx"; do
      if [ -e "$cand" ]; then cmlx_bin="$cand"; break; fi
    done
    if [ -n "$cmlx_bin" ]; then
      inspect_binary_xkcp "${cmlx_bin#"$ROOT"/}" "$cmlx_bin" || true
    fi
    span_bin="$HELPER_LIBS/libswiftCompatibilitySpan.dylib"
    if [ -e "$span_bin" ]; then
      inspect_binary_xkcp "${span_bin#"$ROOT"/}" "$span_bin" || true
    fi
  fi
else
  xkcp_basis_ok=1
  if ! has_exact_contract_line "$BUILD_HELPER" "HELPER_XKCP_SYMBOL_PATTERN='XKCP|Keccak|Kangaroo|FIPS202'"; then
    bad "XKCP symbol check: dist/r4/pcm2text absent and engine/build-helper.sh lacks the pinned HELPER_XKCP_SYMBOL_PATTERN contract"
    xkcp_basis_ok=0
  fi
  if ! awk '{
      s = $0; sub(/^[ \t]+/, "", s)
      if (s ~ /^check_symbols_xkcp[ \t]*\(\)/) found = 1
    } END { exit !found }' "$BUILD_HELPER"; then
    bad "XKCP symbol check: dist/r4/pcm2text absent and engine/build-helper.sh lacks check_symbols_xkcp()"
    xkcp_basis_ok=0
  fi
  helper_calls="$(awk '{
      s = $0; sub(/^[ \t]+/, "", s)
      if (s ~ /^check_symbols_xkcp[ \t]+"/) n++
    } END { print n + 0 }' "$BUILD_HELPER")"
  if [ "${helper_calls:-0}" -lt 3 ]; then
    bad "XKCP symbol check: engine/build-helper.sh does not invoke check_symbols_xkcp for helper/Cmlx/span (found ${helper_calls:-0}, need 3)"
    xkcp_basis_ok=0
  fi
  VERIFY_R4="$ROOT/packaging/verify-r4.sh"
  if [ -f "$VERIFY_R4" ]; then
    if ! has_exact_contract_line "$VERIFY_R4" "PCM2TEXT_SYMBOL_PATTERN='XKCP|Keccak|Kangaroo|FIPS202'"; then
      bad "XKCP symbol check: dist/r4/pcm2text absent and packaging/verify-r4.sh lacks the pinned PCM2TEXT_SYMBOL_PATTERN contract"
      xkcp_basis_ok=0
    fi
    if ! awk '{
        s = $0; sub(/^[ \t]+/, "", s)
        if (s ~ /^pcm2text_check_symbols[ \t]*\(\)/) found = 1
      } END { exit !found }' "$VERIFY_R4"; then
      bad "XKCP symbol check: dist/r4/pcm2text absent and packaging/verify-r4.sh lacks pcm2text_check_symbols()"
      xkcp_basis_ok=0
    fi
    r4_calls="$(awk '
      { s = $0; if (s ~ /pcm2text_check_symbols[ \t]+"/) n++ }
      END { print n + 0 }
    ' "$VERIFY_R4")"
    if [ "${r4_calls:-0}" -lt 3 ]; then
      bad "XKCP symbol check: packaging/verify-r4.sh does not invoke pcm2text_check_symbols for helper/Cmlx/span (found ${r4_calls:-0}, need 3)"
      xkcp_basis_ok=0
    fi
  fi
  SRC_DIR="$ROOT/engine/Sources/pcm2text"
  if [ -d "$SRC_DIR" ]; then
    src_hits="$(grep -REin "$XKCP_PATTERN" "$SRC_DIR" 2>/dev/null | head -n 3 || true)"
    if [ -n "$src_hits" ]; then
      bad "XKCP symbol check: source tree engine/Sources/pcm2text mentions XKCP/Keccak/Kangaroo/FIPS202: $(printf '%s' "$src_hits" | tr '\n' ' ')"
      xkcp_basis_ok=0
    fi
  fi
  if [ "$xkcp_basis_ok" -eq 1 ]; then
    ok "XKCP symbol check: dist/r4/pcm2text absent (clean checkout/CI); verified pinned build-time symbol-check contract in engine/build-helper.sh, packaging/verify-r4.sh and source tree (fail-closed; not silently skipped)"
  else
    bad "XKCP symbol check: helper artifact absent AND build/source/link contract incomplete; refusing to skip"
  fi
fi

# --- Summary ----------------------------------------------------------------
printf '\n'
if [ "$FAIL" -ne 0 ]; then
  printf 'DEPS LICENSE CHECK: FAIL\n' >&2
  exit 1
fi
printf 'DEPS LICENSE CHECK: PASS (%d checks)\n' "$PASS"
exit 0
