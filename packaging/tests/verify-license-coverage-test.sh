#!/bin/bash
# Coverage and permission tests for packaging/verify-license.sh.
#
# Builds a minimal public-tree fixture (no .git, like a source tarball) from
# the real checkout and checks:
#   - the baseline fixture passes;
#   - stale FlutterBluePlus wording injected into the fixture NOTICE fails
#     and reports "NOTICE no longer lists FlutterBluePlus";
#   - the public docs and dependency manifests copied into the fixture are
#     really scanned: injecting FlutterBluePlus / flutter_blue_plus into every
#     3b public doc or 3c manifest must fail with the matching
#     "<path> has no stale ... reference" / "<path> has no ... dependency"
#     lines (a path typo or a removed scan loop cannot pass vacuously);
#   - an extra file under LICENSES/ not listed in SHA256SUMS fails, and
#     SHA256SUMS missing entries, duplicate/malformed/self/outside entries and
#     hash mismatches all fail;
#   - the new SwiftPM engine license table (MIT / Apache-2.0 / BSD-3-Clause /
#     Swift Runtime / swift-crypto + swift-asn1 NOTICE / mlx-swift
#     ACKNOWLEDGMENTS / XKCP-NOTICE / native-dependencies.tsv) is really
#     checked: every required file missing or empty fails, the four obsolete
#     transcribe.cpp/ggml/miniz/silero_vad texts kept present fail, altered
#     attributions or removed statements in each license text fail, and the
#     native TSV header, 22-row count, malformed/incomplete rows, required
#     component list, XKCP CC0/non-linkage notes and per-component license
#     pairs are enforced;
#   - THIRD-PARTY.md 6.1 / 7.1 statements, license-file references, model ids,
#     revisions, sizes, and the reverse assertions that old transcribe.cpp /
#     ggml / miniz / silero_vad / GGUF / privy references stay removed are
#     really checked (injected stale tokens must fail);
#   - upstream MIT/GPL notices and the image/brand-rights boundary (root
#     LICENSE + NOTICE, soundcore-manager LICENSE / LICENSE.local,
#     blackhole-src LICENSE / NOTICE / BlackHole.c) are enforced;
#   - draft/candidate wording is rejected;
#   - driver-scripts without the executable bit (tarball loses -x) fail,
#     mode 0755 passes;
#   - with .git metadata present (directory, or a regular file holding a
#     `gitdir:` pointer as in linked worktrees/submodules), a PATH-stubbed
#     `git ls-files -s` must return exactly two 100755 entries; wrong mode,
#     empty output, non-zero exit, missing or extra path and a missing git
#     binary all fail, and both the index check and the packaging file
#     enumeration go through git;
#   - a tarball-style tree without .git never invokes git.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
VERIFY="$ROOT/packaging/verify-license.sh"
[ -f "$VERIFY" ] || { echo "missing verify-license.sh: $VERIFY" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/verify-license-coverage-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

make_tree() { # <dir>
  local t="$1"
  rm -rf "$t"
  mkdir -p "$t/packaging/driver-scripts" "$t/packaging/driver" "$t/packaging/ci" \
    "$t/LICENSES" "$t/soundcore-manager/macos/Flutter" "$t/blackhole-src/BlackHole" \
    "$t/docs/contributing" "$t/.github"
  cp "$ROOT/LICENSE" "$ROOT/NOTICE" "$ROOT/THIRD-PARTY.md" "$t/"
  cp -R "$ROOT/LICENSES/." "$t/LICENSES/"
  cp "$ROOT/soundcore-manager/LICENSE" "$ROOT/soundcore-manager/LICENSE.local" "$t/soundcore-manager/"
  cp "$ROOT/blackhole-src/LICENSE" "$ROOT/blackhole-src/NOTICE" "$t/blackhole-src/"
  cp "$ROOT/blackhole-src/BlackHole/BlackHole.c" "$t/blackhole-src/BlackHole/"
  cp "$ROOT/packaging/verify-license.sh" "$ROOT/packaging/product.env" \
     "$ROOT/packaging/README.md" "$ROOT/packaging/install-notes.txt" "$t/packaging/"
  cp "$ROOT/packaging/driver/DEPRECATED.md" "$t/packaging/driver/"
  cp "$ROOT/packaging/driver-scripts/preinstall" "$ROOT/packaging/driver-scripts/postinstall" \
     "$t/packaging/driver-scripts/"
  chmod 755 "$t/packaging/driver-scripts/preinstall" "$t/packaging/driver-scripts/postinstall"
  # Public docs scanned by section 3b and manifests scanned by section 3c.
  # lacks() passes vacuously for missing files, so the fixture must include
  # real copies for these loops to be exercised at all.
  local doc
  for doc in "${PUBLIC_DOCS_3B[@]}"; do
    case "$doc" in
      LICENSE|NOTICE|THIRD-PARTY.md) continue ;;
    esac
    cp "$ROOT/$doc" "$t/$doc"
  done
  cp "$ROOT/soundcore-manager/pubspec.yaml" "$ROOT/soundcore-manager/pubspec.lock" \
     "$t/soundcore-manager/"
  cp "$ROOT/soundcore-manager/macos/Flutter/GeneratedPluginRegistrant.swift" \
     "$t/soundcore-manager/macos/Flutter/"
}

PUBLIC_DOCS_3B=(
  LICENSE NOTICE THIRD-PARTY.md
  CONTRIBUTING.md
  README.md README.en.md
  INSTALL.md INSTALL.en.md
  DEPLOYMENT.md SECURITY.md
  docs/README.md docs/RELEASING.md
  docs/architecture.md docs/architecture.en.md
  docs/install-from-source.md docs/install-from-source.en.md
  docs/contributing/verification.md
  soundcore-manager/README.md
  packaging/README.md packaging/install-notes.txt
  packaging/ci/release-notes-template.md
  .github/pull_request_template.md
)

MANIFESTS_3C=(
  soundcore-manager/pubspec.yaml
  soundcore-manager/pubspec.lock
  soundcore-manager/macos/Flutter/GeneratedPluginRegistrant.swift
)

run_verify() { # <tree> <outfile> [PATH override via env already set]
  local t="$1" out="$2"
  ( cd "$t" && PATH="${VERIFY_PATH:-$PATH}" /bin/bash "$t/packaging/verify-license.sh" ) > "$out" 2>&1
}

expect_pass() { # <desc> <tree>
  local desc="$1" t="$2" out="$WORK/pass.out"
  CASES=$((CASES + 1))
  if run_verify "$t" "$out"; then
    ok "$desc"
  else
    bad "$desc (expected PASS)"
    grep -E '^FAIL' "$out" | head -5 | sed 's/^/      /'
  fi
}

expect_fail() { # <desc> <tree> <needle>
  local desc="$1" t="$2" needle="$3" out="$WORK/fail.out"
  CASES=$((CASES + 1))
  if run_verify "$t" "$out"; then
    bad "$desc (expected FAIL, got PASS)"
  elif grep -qF -- "$needle" "$out"; then
    ok "$desc"
  else
    bad "$desc (did not mention '$needle')"
    grep -E '^FAIL' "$out" | head -5 | sed 's/^/      /'
  fi
}

expect_fail_mentions() { # <desc> <tree> <needle>...
  local desc="$1" t="$2" out="$WORK/fail.out" needle missing=0
  shift 2
  CASES=$((CASES + 1))
  if run_verify "$t" "$out"; then
    bad "$desc (expected FAIL, got PASS)"
    return
  fi
  for needle in "$@"; do
    if ! grep -qF -- "$needle" "$out"; then
      missing=1
      printf '      missing failure line: %s\n' "$needle" >&2
    fi
  done
  if [ "$missing" -eq 0 ]; then
    ok "$desc"
  else
    bad "$desc (missing expected failure lines)"
    grep -E '^FAIL' "$out" | head -8 | sed 's/^/      /'
  fi
}

replace_fixed() { # <file> <exact old text> <replacement without the old text>
  local file="$1" old="$2" new="$3" tmp="$WORK/replace.tmp"
  if ! grep -qF -- "$old" "$file"; then
    bad "test setup: missing '$old' in ${file#"$WORK"/}"
    return 0
  fi
  case "$new" in
    *"$old"*) bad "test setup: replacement still contains '$old'"; return 0 ;;
  esac
  awk -v old="$old" -v new="$new" '{
    line = $0
    while ((p = index(line, old)) > 0) {
      line = substr(line, 1, p - 1) new substr(line, p + length(old))
    }
    print line
  }' "$file" > "$tmp"
  mv "$tmp" "$file"
}

T="$WORK/tree"

# 1. baseline tarball-style tree (no .git) passes.
make_tree "$T"
expect_pass "baseline fixture without .git passes" "$T"

# 1a. engine/ must be explicitly listed in the LICENSE and NOTICE scope.
make_tree "$T"
grep -v '^- engine/ ' "$T/LICENSE" > "$WORK/license.tmp"
mv "$WORK/license.tmp" "$T/LICENSE"
expect_fail "LICENSE missing engine/ scope bullet is rejected" "$T" "LICENSE scopes engine/ under the MIT grant"

make_tree "$T"
grep -v '^- \*\*engine/\*\*' "$T/NOTICE" > "$WORK/notice.tmp"
mv "$WORK/notice.tmp" "$T/NOTICE"
expect_fail "NOTICE missing engine/ attribution bullet is rejected" "$T" "NOTICE lists engine/ ownership and license scope"

# 1b. stale FlutterBluePlus wording in NOTICE fails.
make_tree "$T"
printf '\nFlutterBluePlus\n' >> "$T/NOTICE"
expect_fail "NOTICE listing FlutterBluePlus is rejected" "$T" "NOTICE no longer lists FlutterBluePlus"

# 1c. every public doc in the 3b list is really scanned for stale wording.
make_tree "$T"
needles=()
for doc in "${PUBLIC_DOCS_3B[@]}"; do
  printf '\nFlutterBluePlus\n' >> "$T/$doc"
  needles+=("$doc has no stale FlutterBluePlus reference")
done
expect_fail_mentions "every 3b public doc rejects FlutterBluePlus" "$T" "${needles[@]}"

make_tree "$T"
needles=()
for doc in "${PUBLIC_DOCS_3B[@]}"; do
  printf '\nflutter_blue_plus\n' >> "$T/$doc"
  needles+=("$doc has no stale flutter_blue_plus reference")
done
expect_fail_mentions "every 3b public doc rejects flutter_blue_plus" "$T" "${needles[@]}"

# 1d. every dependency manifest in the 3c list is really scanned.
make_tree "$T"
needles=()
for doc in "${MANIFESTS_3C[@]}"; do
  printf '\nflutter_blue_plus\n' >> "$T/$doc"
  needles+=("$doc has no flutter_blue_plus dependency")
done
expect_fail_mentions "every 3c manifest rejects flutter_blue_plus" "$T" "${needles[@]}"

make_tree "$T"
needles=()
for doc in "${MANIFESTS_3C[@]}"; do
  printf '\nFlutterBluePlus\n' >> "$T/$doc"
  needles+=("$doc has no FlutterBluePlus dependency")
done
expect_fail_mentions "every 3c manifest rejects FlutterBluePlus" "$T" "${needles[@]}"

# 2. unlisted extra file under LICENSES/ fails.
make_tree "$T"
printf 'extra license\n' > "$T/LICENSES/extra-unlisted.txt"
expect_fail "extra file under LICENSES/ is rejected" "$T" "LICENSES/ files and SHA256SUMS entries differ"

# 3. SHA256SUMS missing an entry fails.
make_tree "$T"
grep -vF 'LICENSES/libopus-COPYING.txt' "$T/LICENSES/SHA256SUMS" > "$WORK/sums.missing"
mv "$WORK/sums.missing" "$T/LICENSES/SHA256SUMS"
expect_fail "SHA256SUMS missing an entry is rejected" "$T" "LICENSES/ files and SHA256SUMS entries differ"

# 4. SHA256SUMS hash mismatch fails.
make_tree "$T"
printf '\nmodified\n' >> "$T/LICENSES/libopus-COPYING.txt"
expect_fail "SHA256SUMS hash mismatch is rejected" "$T" "does not verify"

# 5. driver-scripts without the executable bit fail; 0755 passes.
make_tree "$T"
chmod 644 "$T/packaging/driver-scripts/postinstall"
expect_fail "postinstall mode 0644 is rejected" "$T" "missing or not executable"
chmod 755 "$T/packaging/driver-scripts/postinstall"
expect_pass "postinstall mode 0755 passes" "$T"

# 6. .git present: stub git ls-files -s outcomes.
GIT_STUB="$WORK/gitbin"
mkdir -p "$GIT_STUB"
cat > "$GIT_STUB/git" <<'EOF'
#!/bin/bash
root="$PWD"
if [ "${1:-}" = "-C" ]; then root="$2"; shift 2; fi
if [ -n "${GIT_STUB_LOG:-}" ]; then
  printf '%s\n' "$*" >> "$GIT_STUB_LOG"
fi
if [ "${1:-}" = "ls-files" ]; then
  shift
  if [ "${1:-}" = "-s" ]; then
    case "${GIT_STUB_MODE:-ok}" in
      ok)
        printf '100755 %064d 0\tpackaging/driver-scripts/preinstall\n' 0
        printf '100755 %064d 0\tpackaging/driver-scripts/postinstall\n' 0
        ;;
      mode644)
        printf '100755 %064d 0\tpackaging/driver-scripts/preinstall\n' 0
        printf '100644 %064d 0\tpackaging/driver-scripts/postinstall\n' 0
        ;;
      empty) : ;;
      fail) exit 128 ;;
      one)
        printf '100755 %064d 0\tpackaging/driver-scripts/preinstall\n' 0
        ;;
      extra)
        printf '100755 %064d 0\tpackaging/driver-scripts/preinstall\n' 0
        printf '100755 %064d 0\tpackaging/driver-scripts/postinstall\n' 0
        printf '100755 %064d 0\tpackaging/driver-scripts/extra\n' 0
        ;;
    esac
    exit 0
  fi
  ( cd "$root" && find packaging -type f \( -name '*.sh' -o -name '*.md' -o -name '*.txt' -o -name 'product.env' \) -print | sort )
  exit 0
fi
exit 1
EOF
chmod +x "$GIT_STUB/git"

make_tree "$T"
mkdir -p "$T/.git"
export GIT_STUB_MODE=ok
export VERIFY_PATH="$GIT_STUB:$PATH"
expect_pass "git index with two 100755 driver-scripts passes" "$T"

GIT_STUB_MODE=mode644 expect_fail "git index 100644 driver-script is rejected" "$T" "mode 100755"
GIT_STUB_MODE=empty expect_fail "empty git ls-files -s output is rejected" "$T" "mode 100755"
GIT_STUB_MODE=fail expect_fail "non-zero git ls-files -s exit is rejected" "$T" "git ls-files -s for driver-scripts failed"
GIT_STUB_MODE=one expect_fail "single git ls-files -s entry is rejected" "$T" "mode 100755"
GIT_STUB_MODE=extra expect_fail "extra git index path is rejected" "$T" "mode 100755"

# 6b. .git as a regular file (`gitdir:` pointer in linked worktrees/submodules).
make_tree "$T"
printf 'gitdir: /tmp/fake-worktree-gitdir\n' > "$T/.git"
export GIT_STUB_LOG="$WORK/git-calls.log"
: > "$GIT_STUB_LOG"
export GIT_STUB_MODE=ok
expect_pass ".git gitdir file with two 100755 driver-scripts passes" "$T"
CASES=$((CASES + 1))
if grep -qxF -- "ls-files -s -- packaging/driver-scripts/preinstall packaging/driver-scripts/postinstall" "$GIT_STUB_LOG" \
   && grep -qxF -- "ls-files -- packaging" "$GIT_STUB_LOG"; then
  ok ".git file runs git index check and public packaging enumeration"
else
  bad ".git file did not call git ls-files for index and packaging enumeration"
  sed 's/^/      /' "$GIT_STUB_LOG"
fi
GIT_STUB_MODE=mode644 expect_fail ".git file with 100644 driver-script is rejected" "$T" "mode 100755"

# 7. git binary missing while .git metadata exists fails closed (directory and file).
NOGIT="$WORK/nogitbin"
mkdir -p "$NOGIT"
for cmd in bash sh env sed grep head tail cut tr sort uniq wc cat find mktemp rm cp mv ln ls mkdir rmdir chmod dirname basename pwd shasum cmp diff awk stat date; do
  p="$(command -v "$cmd" 2>/dev/null || true)"
  case "$p" in
    /*) [ -x "$p" ] && ln -sf "$p" "$NOGIT/$cmd" ;;
  esac
done
if [ ! -x "$NOGIT/git" ]; then
  make_tree "$T"
  mkdir -p "$T/.git"
  CASES=$((CASES + 1))
  set +e
  ( cd "$T" && PATH="$NOGIT" /bin/bash "$T/packaging/verify-license.sh" ) > "$WORK/nogit.out" 2>&1
  nogit_rc=$?
  set -e
  if [ "$nogit_rc" -eq 0 ]; then
    bad "missing git with .git directory was accepted"
  elif grep -qF 'git is unavailable' "$WORK/nogit.out"; then
    ok "missing git with .git directory fails closed"
  else
    bad "missing git failure did not explain itself"
    sed 's/^/      /' "$WORK/nogit.out" | tail -10
  fi

  make_tree "$T"
  printf 'gitdir: /tmp/fake-worktree-gitdir\n' > "$T/.git"
  CASES=$((CASES + 1))
  set +e
  ( cd "$T" && PATH="$NOGIT" /bin/bash "$T/packaging/verify-license.sh" ) > "$WORK/nogit-file.out" 2>&1
  nogit_rc=$?
  set -e
  if [ "$nogit_rc" -eq 0 ]; then
    bad "missing git with .git file was accepted"
  elif grep -qF 'git is unavailable' "$WORK/nogit-file.out"; then
    ok "missing git with .git file fails closed"
  else
    bad "missing git (file) failure did not explain itself"
    sed 's/^/      /' "$WORK/nogit-file.out" | tail -10
  fi
else
  bad "test setup failed: git stub leaked into nogit PATH"
fi

# 8. tarball-style tree without .git must not invoke git even when it is on PATH.
make_tree "$T"
: > "$GIT_STUB_LOG"
GIT_STUB_MODE=ok expect_pass "tarball without .git passes without git calls" "$T"
CASES=$((CASES + 1))
if [ ! -s "$GIT_STUB_LOG" ]; then
  ok "tarball without .git never invokes git"
else
  bad "tarball without .git unexpectedly invoked git"
  sed 's/^/      /' "$GIT_STUB_LOG"
fi

# ---------------------------------------------------------------------------
# 9. New SwiftPM engine license table and text assertions.
# ---------------------------------------------------------------------------

# 9a. Required LICENSES/ files (new SwiftPM family texts) missing/empty.
for lic in \
  MIT-LICENSE.txt \
  Apache-2.0-LICENSE.txt \
  BSD-3-Clause-LICENSE.txt \
  Swift-Runtime-LICENSE.txt \
  swift-crypto-NOTICE.txt \
  swift-asn1-NOTICE.txt \
  mlx-swift-ACKNOWLEDGMENTS.txt \
  XKCP-NOTICE.txt \
  native-dependencies.tsv; do
  make_tree "$T"
  rm -f "$T/LICENSES/$lic"
  expect_fail "missing LICENSES/$lic is rejected" "$T" "LICENSES/$lic missing or empty"
done

for lic in \
  MIT-LICENSE.txt \
  Apache-2.0-LICENSE.txt \
  BSD-3-Clause-LICENSE.txt \
  Swift-Runtime-LICENSE.txt \
  swift-crypto-NOTICE.txt \
  swift-asn1-NOTICE.txt \
  mlx-swift-ACKNOWLEDGMENTS.txt \
  XKCP-NOTICE.txt \
  native-dependencies.tsv; do
  make_tree "$T"
  : > "$T/LICENSES/$lic"
  expect_fail "empty LICENSES/$lic is rejected" "$T" "LICENSES/$lic missing or empty"
done

# 9b. The four obsolete transcribe.cpp/ggml/miniz/silero_vad license texts must
# stay removed.
for lic in \
  transcribe.cpp-0.6.0-LICENSE.txt \
  ggml-LICENSE.txt \
  miniz-LICENSE.txt \
  silero_vad-LICENSE.txt; do
  make_tree "$T"
  printf 'obsolete license text\n' > "$T/LICENSES/$lic"
  expect_fail "obsolete LICENSES/$lic present is rejected" "$T" \
    "obsolete engine license text still present: LICENSES/$lic"
done

# 9c. SHA256SUMS: exact file set, duplicate/malformed/self/outside entries and
# per-file entries for the new SwiftPM license files.
make_tree "$T"
grep -vF 'LICENSES/MIT-LICENSE.txt' "$T/LICENSES/SHA256SUMS" > "$WORK/sums.tmp"
mv "$WORK/sums.tmp" "$T/LICENSES/SHA256SUMS"
expect_fail_mentions "SHA256SUMS missing MIT-LICENSE.txt entry is rejected" "$T" \
  "LICENSES/ files and SHA256SUMS entries differ" \
  "SHA256SUMS is missing a checksum entry for LICENSES/MIT-LICENSE.txt"

make_tree "$T"
grep -vF 'LICENSES/XKCP-NOTICE.txt' "$T/LICENSES/SHA256SUMS" > "$WORK/sums.tmp"
mv "$WORK/sums.tmp" "$T/LICENSES/SHA256SUMS"
expect_fail "SHA256SUMS missing the XKCP-NOTICE.txt entry is rejected" "$T" \
  "SHA256SUMS is missing a checksum entry for LICENSES/XKCP-NOTICE.txt"

make_tree "$T"
grep -vF 'LICENSES/native-dependencies.tsv' "$T/LICENSES/SHA256SUMS" > "$WORK/sums.tmp"
mv "$WORK/sums.tmp" "$T/LICENSES/SHA256SUMS"
expect_fail "SHA256SUMS missing the native-dependencies.tsv entry is rejected" "$T" \
  "SHA256SUMS is missing a checksum entry for LICENSES/native-dependencies.tsv"

make_tree "$T"
printf 'not-a-valid-checksum-line\n' >> "$T/LICENSES/SHA256SUMS"
expect_fail "malformed SHA256SUMS line is rejected" "$T" \
  "SHA256SUMS contains malformed, duplicate or missing entries"

make_tree "$T"
grep -F 'LICENSES/MIT-LICENSE.txt' "$T/LICENSES/SHA256SUMS" >> "$T/LICENSES/SHA256SUMS"
expect_fail "duplicate SHA256SUMS entry is rejected" "$T" \
  "SHA256SUMS contains malformed, duplicate or missing entries"

make_tree "$T"
printf '%064d  LICENSES/SHA256SUMS\n' 0 >> "$T/LICENSES/SHA256SUMS"
expect_fail "SHA256SUMS self-entry is rejected" "$T" \
  "SHA256SUMS contains malformed, duplicate or missing entries"

make_tree "$T"
printf '%064d  THIRD-PARTY.md\n' 0 >> "$T/LICENSES/SHA256SUMS"
expect_fail "SHA256SUMS entry outside LICENSES/ is rejected" "$T" \
  "SHA256SUMS contains malformed, duplicate or missing entries"

# 9d. native-dependencies.tsv structure, component set, XKCP notes and license
# pairs.
make_tree "$T"
awk -F'\t' -v OFS='\t' '$1 == "MLX" { $7 = "" } { print }' \
  "$T/LICENSES/native-dependencies.tsv" > "$WORK/native.tmp"
mv "$WORK/native.tmp" "$T/LICENSES/native-dependencies.tsv"
expect_fail "native-dependencies.tsv row with an empty field is rejected" "$T" \
  "native-dependencies.tsv has malformed or empty rows"

make_tree "$T"
fmt_line="$(awk -F'\t' '$1 == "fmt" { print NR; exit }' "$T/LICENSES/native-dependencies.tsv")"
awk -F'\t' -v OFS='\t' '$1 == "fmt" { NF = 6 } { print }' \
  "$T/LICENSES/native-dependencies.tsv" > "$WORK/native.tmp"
mv "$WORK/native.tmp" "$T/LICENSES/native-dependencies.tsv"
expect_fail "native-dependencies.tsv row with 6 columns is rejected" "$T" \
  "line $fmt_line has 6 column(s), expected 7"

make_tree "$T"
grep -v '^zstd[[:space:]]' "$T/LICENSES/native-dependencies.tsv" > "$WORK/native.tmp"
mv "$WORK/native.tmp" "$T/LICENSES/native-dependencies.tsv"
expect_fail_mentions "native-dependencies.tsv missing a required component is rejected" "$T" \
  "native-dependencies.tsv is missing required component zstd" \
  "native-dependencies.tsv has 21 component rows, expected 22"

make_tree "$T"
grep -v '^name[[:space:]]' "$T/LICENSES/native-dependencies.tsv" > "$WORK/native.tmp"
mv "$WORK/native.tmp" "$T/LICENSES/native-dependencies.tsv"
expect_fail "native-dependencies.tsv missing the 7-column header is rejected" "$T" \
  "native-dependencies.tsv is missing the 7-column pub-TSV header"

make_tree "$T"
awk -F'\t' -v OFS='\t' '$1 == "XKCP" { $4 = "MIT" } { print }' \
  "$T/LICENSES/native-dependencies.tsv" > "$WORK/native.tmp"
mv "$WORK/native.tmp" "$T/LICENSES/native-dependencies.tsv"
expect_fail "native-dependencies.tsv XKCP license not CC0-1.0 is rejected" "$T" \
  "native-dependencies.tsv XKCP license is not CC0-1.0: MIT"

make_tree "$T"
awk -F'\t' -v OFS='\t' '$1 == "XKCP" { $7 = "plain note" } { print }' \
  "$T/LICENSES/native-dependencies.tsv" > "$WORK/native.tmp"
mv "$WORK/native.tmp" "$T/LICENSES/native-dependencies.tsv"
expect_fail "native-dependencies.tsv XKCP notes without non-linkage proof are rejected" "$T" \
  "native-dependencies.tsv XKCP notes lack non-linkage/zero-symbol evidence"

make_tree "$T"
awk -F'\t' -v OFS='\t' '$1 == "zstd" { $4 = "MIT" } { print }' \
  "$T/LICENSES/native-dependencies.tsv" > "$WORK/native.tmp"
mv "$WORK/native.tmp" "$T/LICENSES/native-dependencies.tsv"
expect_fail "native-dependencies.tsv zstd license mismatch is rejected" "$T" \
  "native-dependencies.tsv license for zstd is MIT, expected BSD-3-Clause"

# 9e. Deduplicated MIT text + component attributions.
make_tree "$T"
replace_fixed "$T/LICENSES/MIT-LICENSE.txt" "MIT License" "Other License"
replace_fixed "$T/LICENSES/MIT-LICENSE.txt" "Permission is hereby granted, free of charge" "Permission is given"
replace_fixed "$T/LICENSES/MIT-LICENSE.txt" "THE SOFTWARE IS PROVIDED" "THE SOFTWARE IS NOT PROVIDED"
replace_fixed "$T/LICENSES/MIT-LICENSE.txt" "Optional exception from the {fmt} license" "No exception from the {fmt} license"
replace_fixed "$T/LICENSES/MIT-LICENSE.txt" "- mlx-swift: Copyright" "- mlx-swift-removed: Copyright"
replace_fixed "$T/LICENSES/MIT-LICENSE.txt" "- mlx-audio-swift: Copyright" "- mlx-audio-swift-removed: Copyright"
replace_fixed "$T/LICENSES/MIT-LICENSE.txt" "- MLX: Copyright" "- MLX-removed: Copyright"
replace_fixed "$T/LICENSES/MIT-LICENSE.txt" "- mlx-c: Copyright" "- mlx-c-removed: Copyright"
replace_fixed "$T/LICENSES/MIT-LICENSE.txt" "- {fmt}: Copyright" "- fmt-removed: Copyright"
replace_fixed "$T/LICENSES/MIT-LICENSE.txt" "- nlohmann/json: Copyright" "- nlohmann-json-removed: Copyright"
replace_fixed "$T/LICENSES/MIT-LICENSE.txt" "- EventSource: Copyright" "- EventSource-removed: Copyright"
replace_fixed "$T/LICENSES/MIT-LICENSE.txt" "- yyjson: Copyright" "- yyjson-removed: Copyright"
expect_fail_mentions "MIT-LICENSE.txt text and attribution assertions are enforced" "$T" \
  "MIT license text carries the MIT title" \
  "MIT license keeps MIT grant" \
  "MIT license keeps MIT disclaimer" \
  "MIT license keeps the {fmt} optional exception" \
  "MIT license keeps mlx-swift attribution" \
  "MIT license keeps mlx-audio-swift attribution" \
  "MIT license keeps MLX attribution" \
  "MIT license keeps mlx-c attribution" \
  "MIT license keeps {fmt} attribution" \
  "MIT license keeps nlohmann/json attribution" \
  "MIT license keeps EventSource attribution" \
  "MIT license keeps yyjson attribution"

# 9f. Deduplicated Apache-2.0 text + component attributions.
make_tree "$T"
replace_fixed "$T/LICENSES/Apache-2.0-LICENSE.txt" "Apache License" "Other License"
replace_fixed "$T/LICENSES/Apache-2.0-LICENSE.txt" "Version 2.0, January 2004" "Version 1.0, January 2004"
replace_fixed "$T/LICENSES/Apache-2.0-LICENSE.txt" "TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION" "TERMS FOR USE"
replace_fixed "$T/LICENSES/Apache-2.0-LICENSE.txt" "http://www.apache.org/licenses/LICENSE-2.0" "https://example.com/licenses/LICENSE-2.0"
replace_fixed "$T/LICENSES/Apache-2.0-LICENSE.txt" "Component attributions covered by this file" "Component notes covered by this file"
replace_fixed "$T/LICENSES/Apache-2.0-LICENSE.txt" "Copyright 2022 Hugging Face SAS." "Copyright 1999 Hugging Face SAS."
replace_fixed "$T/LICENSES/Apache-2.0-LICENSE.txt" "Copyright 2025 Hugging Face SAS." "Copyright 1999 Hugging Face SAS."
replace_fixed "$T/LICENSES/Apache-2.0-LICENSE.txt" "Copyright 2019 Apple Inc. and the SwiftCrypto project" "Copyright 1999 Apple Inc. and the SwiftCrypto project"
replace_fixed "$T/LICENSES/Apache-2.0-LICENSE.txt" "Copyright 2022 The SwiftASN1 Project" "Copyright 1999 The SwiftASN1 Project"
replace_fixed "$T/LICENSES/Apache-2.0-LICENSE.txt" "Copyright (c) 2021-2026 Apple Inc." "Copyright (c) 1999-2000 Apple Inc."
replace_fixed "$T/LICENSES/Apache-2.0-LICENSE.txt" "Copyright (c) 2019-2025 Apple Inc." "Copyright (c) 1999-2000 Apple Inc."
replace_fixed "$T/LICENSES/Apache-2.0-LICENSE.txt" "Copyright © 2023 Apple Inc." "Copyright © 1999 Apple Inc."
replace_fixed "$T/LICENSES/Apache-2.0-LICENSE.txt" "Copyright 1995-2016 The" "Copyright 1999 The"
replace_fixed "$T/LICENSES/Apache-2.0-LICENSE.txt" "OpenSSL Project Authors" "Other Project Authors"
expect_fail_mentions "Apache-2.0-LICENSE.txt text and attribution assertions are enforced" "$T" \
  "Apache license text is Apache-2.0" \
  "Apache license text is Version 2.0" \
  "Apache license keeps its terms" \
  "Apache license keeps license URL" \
  "Apache license carries component attributions" \
  "Apache license keeps Hugging Face 2022 copyright" \
  "Apache license keeps Hugging Face 2025 copyright" \
  "Apache license keeps swift-crypto copyright" \
  "Apache license keeps swift-asn1 copyright" \
  "Apache license keeps swift-collections copyright" \
  "Apache license keeps swift-numerics copyright" \
  "Apache license keeps metal-cpp copyright" \
  "Apache license keeps BoringSSL copyright" \
  "Apache license keeps OpenSSL attribution"

# 9g. Zstandard BSD-3-Clause text.
make_tree "$T"
replace_fixed "$T/LICENSES/BSD-3-Clause-LICENSE.txt" "BSD License" "Other License"
replace_fixed "$T/LICENSES/BSD-3-Clause-LICENSE.txt" "For Zstandard software" "For other software"
replace_fixed "$T/LICENSES/BSD-3-Clause-LICENSE.txt" "Copyright (c) Meta Platforms, Inc. and affiliates. All rights reserved." "Copyright (c) 1999 Somebody Else. All rights reserved."
replace_fixed "$T/LICENSES/BSD-3-Clause-LICENSE.txt" "Redistribution and use in source and binary forms" "Redistribution is not permitted"
replace_fixed "$T/LICENSES/BSD-3-Clause-LICENSE.txt" "Neither the name Facebook, nor Meta" "Neither the name Example"
replace_fixed "$T/LICENSES/BSD-3-Clause-LICENSE.txt" "THIS SOFTWARE IS PROVIDED" "THIS SOFTWARE IS NOT PROVIDED"
expect_fail_mentions "BSD-3-Clause-LICENSE.txt zstd text assertions are enforced" "$T" \
  "BSD license text carries the BSD title" \
  "BSD license text is Zstandard's license" \
  "BSD license keeps zstd copyright" \
  "BSD license keeps redistribution terms" \
  "BSD license keeps non-endorsement clause" \
  "BSD license keeps warranty disclaimer"

# 9h. Swift Runtime Library License provenance and exception.
make_tree "$T"
replace_fixed "$T/LICENSES/Swift-Runtime-LICENSE.txt" "Swift Runtime Library License" "Other Runtime Library License"
replace_fixed "$T/LICENSES/Swift-Runtime-LICENSE.txt" "libswiftCompatibilitySpan.dylib" "libswiftSpan.dylib"
replace_fixed "$T/LICENSES/Swift-Runtime-LICENSE.txt" "does not ship a standalone LICENSE.txt" "ships a standalone LICENSE.txt"
replace_fixed "$T/LICENSES/Swift-Runtime-LICENSE.txt" "Apple Inc. and the Swift project authors ( Swift )" "Other Authors ( Swift )"
replace_fixed "$T/LICENSES/Swift-Runtime-LICENSE.txt" "Copyright © 2014-2015 Apple Inc. and the Swift project authors" "Copyright © 1999-2000 Other Authors"
replace_fixed "$T/LICENSES/Swift-Runtime-LICENSE.txt" "Licensed under Apache License v2.0 with Runtime Library Exception." "Licensed under a different license."
replace_fixed "$T/LICENSES/Swift-Runtime-LICENSE.txt" "Runtime Library Exception to the Apache 2.0 License:" "Different exception heading:"
replace_fixed "$T/LICENSES/Swift-Runtime-LICENSE.txt" "Sections 4(a), 4(b) and 4(d)" "Sections 9(a) and 9(b)"
replace_fixed "$T/LICENSES/Swift-Runtime-LICENSE.txt" "Acknowledgments.pdf" "Acknowledgments.txt"
replace_fixed "$T/LICENSES/Swift-Runtime-LICENSE.txt" "08d855918383e2b661381a593c0a7d1f4760a19b393b982d5ba11f930e1a81f1" "0000000000000000000000000000000000000000000000000000000000000000"
expect_fail_mentions "Swift-Runtime-LICENSE.txt provenance assertions are enforced" "$T" \
  "Swift runtime license title present" \
  "Swift runtime license names the shim dylib" \
  "Swift runtime license records the missing standalone toolchain file" \
  "Swift runtime license keeps Apple attribution" \
  "Swift runtime license keeps copyright line" \
  "Swift runtime license states Apache-2.0 with exception" \
  "Swift runtime license carries exception heading" \
  "Swift runtime license carries exception text" \
  "Swift runtime license records Xcode Acknowledgements.pdf provenance" \
  "Swift runtime license records Acknowledgments.pdf SHA-256"

# 9i. Upstream NOTICE files, mlx-swift acknowledgments and XKCP notice.
make_tree "$T"
replace_fixed "$T/LICENSES/swift-crypto-NOTICE.txt" "The SwiftCrypto Project" "The Other Project"
replace_fixed "$T/LICENSES/swift-crypto-NOTICE.txt" "wycheproof" "other-vectors"
replace_fixed "$T/LICENSES/swift-crypto-NOTICE.txt" "swift-nio" "other-nio"
replace_fixed "$T/LICENSES/swift-asn1-NOTICE.txt" "The SwiftASN1 Project" "The Other Project"
replace_fixed "$T/LICENSES/swift-asn1-NOTICE.txt" "swift-nio" "other-nio"
replace_fixed "$T/LICENSES/swift-asn1-NOTICE.txt" "swift-openapi-generator" "other-generator"
replace_fixed "$T/LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt" "## PocketFFT" "## OtherFFT"
replace_fixed "$T/LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt" "Copyright (C) 2010-2018 Max-Planck-Society" "Copyright (C) 1999 Somebody"
replace_fixed "$T/LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt" "## metal-cpp" "## metal-other"
replace_fixed "$T/LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt" "Apache License" "Other License"
replace_fixed "$T/LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt" "## nlohmann json" "## other json"
replace_fixed "$T/LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt" "Copyright (c) 2013-2022 Niels Lohmann" "Copyright (c) 1999 Somebody Else"
replace_fixed "$T/LICENSES/XKCP-NOTICE.txt" "XKCP (eXtended Keccak Code Package)" "XKCP package"
replace_fixed "$T/LICENSES/XKCP-NOTICE.txt" "heads/master-0-g11297f5" "heads/master-0-g0000000"
replace_fixed "$T/LICENSES/XKCP-NOTICE.txt" "http://creativecommons.org/publicdomain/zero/1.0/" "https://example.com/zero"
replace_fixed "$T/LICENSES/XKCP-NOTICE.txt" "CC0 1.0" "CC0 2.0"
replace_fixed "$T/LICENSES/XKCP-NOTICE.txt" "not an OSI-approved open-source" "an OSI-approved open-source"
replace_fixed "$T/LICENSES/XKCP-NOTICE.txt" "Brian Gladman" "Some Author"
replace_fixed "$T/LICENSES/XKCP-NOTICE.txt" "Non-linkage statement" "Linkage statement"
replace_fixed "$T/LICENSES/XKCP-NOTICE.txt" "XKCP is NOT linked" "XKCP is linked"
replace_fixed "$T/LICENSES/XKCP-NOTICE.txt" "XKCP|Keccak|Kangaroo|FIPS202" "XKCP|Other"
replace_fixed "$T/LICENSES/XKCP-NOTICE.txt" "zero such matches" "some matches"
replace_fixed "$T/LICENSES/XKCP-NOTICE.txt" "CryptoKit" "OtherKit"
expect_fail_mentions "NOTICE/ACKNOWLEDGMENTS/XKCP text assertions are enforced" "$T" \
  "swift-crypto NOTICE present" \
  "swift-crypto NOTICE keeps copyright" \
  "swift-crypto NOTICE keeps wycheproof attribution" \
  "swift-crypto NOTICE keeps swift-nio attribution" \
  "swift-asn1 NOTICE present" \
  "swift-asn1 NOTICE keeps copyright" \
  "swift-asn1 NOTICE keeps swift-nio attribution" \
  "swift-asn1 NOTICE keeps swift-openapi-generator attribution" \
  "mlx-swift acknowledgments keep PocketFFT" \
  "mlx-swift acknowledgments keep PocketFFT copyright" \
  "mlx-swift acknowledgments keep metal-cpp" \
  "mlx-swift acknowledgments keep metal-cpp Apache text" \
  "mlx-swift acknowledgments keep nlohmann json" \
  "mlx-swift acknowledgments keep nlohmann json copyright" \
  "XKCP notice present" \
  "XKCP notice records the vendored revision" \
  "XKCP notice reproduces the CC0 waiver URL" \
  "XKCP notice documents CC0 1.0" \
  "XKCP notice states CC0 is not OSI-approved" \
  "XKCP notice keeps Brian Gladman license" \
  "XKCP notice carries the non-linkage statement" \
  "XKCP notice states XKCP is not linked" \
  "XKCP notice records the symbol pattern" \
  "XKCP notice records zero symbol/string matches" \
  "XKCP notice records the macOS CryptoKit path"

# 9j. THIRD-PARTY.md 6.0 statements and license file references.
make_tree "$T"
replace_fixed "$T/THIRD-PARTY.md" "libswiftCompatibilitySpan" "libswiftSpanRemoved"
replace_fixed "$T/THIRD-PARTY.md" "PocketFFT" "PocketRemoved"
replace_fixed "$T/THIRD-PARTY.md" "engine/Package.resolved" "engine/Package.removed"
replace_fixed "$T/THIRD-PARTY.md" "native-dependencies.tsv" "native-deps-removed.tsv"
replace_fixed "$T/THIRD-PARTY.md" "未使用任何第三方 HTTP 库" "使用了第三方 HTTP 库"
replace_fixed "$T/THIRD-PARTY.md" "模型权重不进入仓库，也不随仓库捆绑" "模型权重随仓库捆绑"
replace_fixed "$T/THIRD-PARTY.md" "可选下载" "必须下载"
replace_fixed "$T/THIRD-PARTY.md" "096f91a34e760cf1b255a9c9bcad4131f9a6b856bb2ea0b460ce353d4610531d" "0000000000000000000000000000000000000000000000000000000000000000"
replace_fixed "$T/THIRD-PARTY.md" "Swift Runtime Library Exception" "No Runtime Exception"
replace_fixed "$T/THIRD-PARTY.md" "Acknowledgments.pdf" "Acknowledgments.txt"
replace_fixed "$T/THIRD-PARTY.md" "CC0" "OtherLic"
replace_fixed "$T/THIRD-PARTY.md" "未链接" "已链接"
replace_fixed "$T/THIRD-PARTY.md" "符号/字符串数为 0" "符号/字符串数不为 0"
expect_fail_mentions "THIRD-PARTY.md engine statements and references are enforced" "$T" \
  "THIRD-PARTY.md lists libswiftCompatibilitySpan" \
  "THIRD-PARTY.md lists PocketFFT" \
  "THIRD-PARTY.md references engine/Package.resolved" \
  "THIRD-PARTY.md references native-dependencies.tsv" \
  "THIRD-PARTY.md states pcm2text uses no third-party HTTP library" \
  "THIRD-PARTY.md states model weights are not bundled" \
  "THIRD-PARTY.md marks model weights as optional downloads" \
  "THIRD-PARTY.md records the pinned Cmlx.xcframework SHA-256" \
  "THIRD-PARTY.md records the Swift Runtime Library Exception" \
  "THIRD-PARTY.md records the Swift runtime license provenance" \
  "THIRD-PARTY.md documents XKCP CC0/non-OSI status" \
  "THIRD-PARTY.md records XKCP is not linked" \
  "THIRD-PARTY.md records zero XKCP symbols/strings"

# 9k. Every LICENSES/<new-file> reference in THIRD-PARTY.md is enforced.
make_tree "$T"
needles=()
for f in \
  MIT-LICENSE.txt \
  Apache-2.0-LICENSE.txt \
  BSD-3-Clause-LICENSE.txt \
  Swift-Runtime-LICENSE.txt \
  swift-crypto-NOTICE.txt \
  swift-asn1-NOTICE.txt \
  mlx-swift-ACKNOWLEDGMENTS.txt \
  XKCP-NOTICE.txt; do
  replace_fixed "$T/THIRD-PARTY.md" "LICENSES/$f" "LICENSES/removed-$f"
  needles+=("THIRD-PARTY.md references LICENSES/$f")
done
expect_fail_mentions "every THIRD-PARTY LICENSES file reference is enforced" "$T" "${needles[@]}"

# 9l. Model catalog entries (ids, source, format, sizes, revisions).
make_tree "$T"
replace_fixed "$T/THIRD-PARTY.md" "cohere-transcribe-2.0-nano-8bit" "cohere-removed"
replace_fixed "$T/THIRD-PARTY.md" "qwen3-asr-0.6b-8bit" "qwen06-removed"
replace_fixed "$T/THIRD-PARTY.md" "qwen3-asr-1.7b-8bit" "qwen17-removed"
replace_fixed "$T/THIRD-PARTY.md" "glm-asr-nano-2512-4bit" "glm-removed"
replace_fixed "$T/THIRD-PARTY.md" "whisper-large-v3-turbo-asr-8bit" "whisper-removed"
replace_fixed "$T/THIRD-PARTY.md" "mlx-community" "other-community"
replace_fixed "$T/THIRD-PARTY.md" "safetensors" "weightsbin"
replace_fixed "$T/THIRD-PARTY.md" "568,348,043 B" "0 B"
replace_fixed "$T/THIRD-PARTY.md" "1,010,771,234 B" "0 B"
replace_fixed "$T/THIRD-PARTY.md" "2,467,856,503 B" "0 B"
replace_fixed "$T/THIRD-PARTY.md" "1,288,403,898 B" "0 B"
replace_fixed "$T/THIRD-PARTY.md" "868,345,830 B" "0 B"
replace_fixed "$T/THIRD-PARTY.md" "a672c2ff33b580749bd81473b4526a1a0b021e9f" "0000000000000000000000000000000000000000"
replace_fixed "$T/THIRD-PARTY.md" "89e96d92ba34aca20b3e29fb10cc284097d1219f" "0000000000000000000000000000000000000000"
replace_fixed "$T/THIRD-PARTY.md" "a8379a2e2f9e313c9292cdf1af4055ab56d50d55" "0000000000000000000000000000000000000000"
replace_fixed "$T/THIRD-PARTY.md" "35553fa5bebfcc3ece3ce7d47b98827cb0ac9eef" "0000000000000000000000000000000000000000"
replace_fixed "$T/THIRD-PARTY.md" "f0fca477e0a885ef4a61088d6cbbc8fc25e53268" "0000000000000000000000000000000000000000"
expect_fail_mentions "THIRD-PARTY.md model catalog assertions are enforced" "$T" \
  "THIRD-PARTY.md lists model cohere-transcribe-2.0-nano-8bit" \
  "THIRD-PARTY.md lists model qwen3-asr-0.6b-8bit" \
  "THIRD-PARTY.md lists model qwen3-asr-1.7b-8bit" \
  "THIRD-PARTY.md lists model glm-asr-nano-2512-4bit" \
  "THIRD-PARTY.md lists model whisper-large-v3-turbo-asr-8bit" \
  "THIRD-PARTY.md names the mlx-community model source" \
  "THIRD-PARTY.md describes safetensors model weights" \
  "THIRD-PARTY.md records model size 568,348,043 B" \
  "THIRD-PARTY.md records model size 1,010,771,234 B" \
  "THIRD-PARTY.md records model size 2,467,856,503 B" \
  "THIRD-PARTY.md records model size 1,288,403,898 B" \
  "THIRD-PARTY.md records model size 868,345,830 B" \
  "THIRD-PARTY.md records Cohere model revision" \
  "THIRD-PARTY.md records Qwen3-ASR-0.6B model revision" \
  "THIRD-PARTY.md records Qwen3-ASR-1.7B model revision" \
  "THIRD-PARTY.md records GLM-ASR model revision" \
  "THIRD-PARTY.md records Whisper model revision"

# 9m. Obsolete transcribe.cpp / ggml / miniz / silero_vad / GGUF / old-model
# references stay removed from THIRD-PARTY.md.
make_tree "$T"
cat >> "$T/THIRD-PARTY.md" <<'STALE'

stale transcribe.cpp ggml miniz silero_vad GGUF .gguf handy-computer/
transcribe-native-0.6.0 whisper-base-q8_0 qwen3-asr-0.6b-q4km
qwen3-asr-1.7b-q4km whisper-large-v3-turbo-q5km
STALE
expect_fail_mentions "obsolete engine and model references are rejected" "$T" \
  "THIRD-PARTY.md no longer lists transcribe.cpp" \
  "THIRD-PARTY.md no longer lists ggml" \
  "THIRD-PARTY.md no longer lists miniz" \
  "THIRD-PARTY.md no longer lists silero_vad" \
  "THIRD-PARTY.md no longer describes GGUF models" \
  "THIRD-PARTY.md no longer lists .gguf files" \
  "THIRD-PARTY.md no longer lists handy-computer repositories" \
  "THIRD-PARTY.md no longer records transcribe-native artifacts" \
  "THIRD-PARTY.md no longer lists old model whisper-base-q8_0" \
  "THIRD-PARTY.md no longer lists old model qwen3-asr-0.6b-q4km" \
  "THIRD-PARTY.md no longer lists old model qwen3-asr-1.7b-q4km" \
  "THIRD-PARTY.md no longer lists old model whisper-large-v3-turbo-q5km"

# 9n. Root LICENSE boundary: holder, upstream MIT attribution, scope, OSI and
# image/brand-rights exclusion.
make_tree "$T"
replace_fixed "$T/LICENSE" "not covered by the MIT or GPL-3.0-only grants" "covered by the MIT grant"
replace_fixed "$T/LICENSE" "Copyright (c) 2026 Lionelsy" "Copyright (c) 1999 Nobody"
replace_fixed "$T/LICENSE" "Portions Copyright (c) 2026 Rocky Shi" "Portions Copyright (c) 1999 Nobody"
replace_fixed "$T/LICENSE" "under an OSI-approved open-source license" "under various licenses"
replace_fixed "$T/LICENSE" "License scope" "Scope"
replace_fixed "$T/LICENSE" "local transcription helper" "transcription helper"
replace_fixed "$T/LICENSE" "examples/asr-shims/README.md" "examples/README.md"
replace_fixed "$T/LICENSE" "GPL-3.0-only" "GPL-3.0"
expect_fail_mentions "LICENSE holder, scope, OSI and brand-rights boundary are enforced" "$T" \
  "LICENSE excludes image/brand rights" \
  "root copyright holder is Lionelsy" \
  "upstream MIT attribution kept in LICENSE" \
  "LICENSE states all software dependencies use OSI-approved licenses" \
  "LICENSE states the license scope" \
  "LICENSE describes engine/ as the local transcription helper" \
  "LICENSE names the optional ASR examples" \
  "LICENSE scopes blackhole-src as GPL-3.0-only"

# 9o. Root NOTICE boundary: identity, attribution, GPL scope, OSI and
# image/brand-rights exclusion.
make_tree "$T"
replace_fixed "$T/NOTICE" "不在本项目的 MIT 或 GPL-3.0-only 授权范围内" "在授权范围内"
replace_fixed "$T/NOTICE" "同名但不是同一个对象" "同名对象"
replace_fixed "$T/NOTICE" "本地转写 helper" "转写 helper"
replace_fixed "$T/NOTICE" "blackhole-src/NOTICE" "blackhole-src/OTHER"
replace_fixed "$T/NOTICE" "Rocky Shi" "Nobody"
replace_fixed "$T/NOTICE" "全部软件依赖均采用 OSI 认可的开源许可" "全部软件依赖均有许可"
replace_fixed "$T/NOTICE" "图片与品牌素材" "图像素材"
replace_fixed "$T/NOTICE" "D3200Mic.driver" "Other.driver"
replace_fixed "$T/NOTICE" "io.github.lionelsy.d3200mic.driver" "io.example.other"
replace_fixed "$T/NOTICE" "GPL-3.0-only" "GPL-3.0"
replace_fixed "$T/NOTICE" "**engine/**" "**engine-removed/**"
replace_fixed "$T/NOTICE" "examples/" "example/"
replace_fixed "$T/NOTICE" "soundcoreWork.driver" "old.driver"
replace_fixed "$T/NOTICE" "com.anker.ankermic.driver" "com.example.other"
expect_fail_mentions "NOTICE identity, attribution, OSI and brand-rights boundary are enforced" "$T" \
  "NOTICE excludes image/brand rights" \
  "NOTICE explains the same-name/different-object rule" \
  "NOTICE describes engine/ as the local transcription helper" \
  "NOTICE points at the GPL modification notice" \
  "NOTICE keeps the upstream MIT attribution" \
  "NOTICE states all software dependencies use OSI-approved licenses" \
  "NOTICE has an image/brand-rights section" \
  "NOTICE names the driver bundle" \
  "NOTICE names the driver bundle ID" \
  "NOTICE scopes the driver under GPL-3.0-only" \
  "NOTICE lists engine/ ownership and license scope" \
  "NOTICE includes examples/ in the root license scope" \
  "NOTICE lists the oldest legacy bundle" \
  "NOTICE lists the second legacy bundle ID"

# 9p. Upstream soundcore-manager MIT and local modification notice intact.
make_tree "$T"
replace_fixed "$T/soundcore-manager/LICENSE" "MIT License" "Other License"
replace_fixed "$T/soundcore-manager/LICENSE" "Copyright (c) 2026 Rocky Shi" "Copyright (c) 1999 Nobody"
replace_fixed "$T/soundcore-manager/LICENSE.local" "MIT License" "Other License"
replace_fixed "$T/soundcore-manager/LICENSE.local" "Copyright (c) 2026 Lionelsy" "Copyright (c) 1999 Nobody"
replace_fixed "$T/soundcore-manager/LICENSE.local" "Rocky Shi" "Nobody"
replace_fixed "$T/soundcore-manager/LICENSE.local" "replace or modify the upstream notice" "remove the upstream notice"
expect_fail_mentions "upstream soundcore-manager MIT notice assertions are enforced" "$T" \
  "upstream soundcore-manager LICENSE is MIT" \
  "upstream MIT copyright preserved verbatim" \
  "LICENSE.local is MIT" \
  "LICENSE.local names the local copyright" \
  "LICENSE.local keeps the upstream notice" \
  "LICENSE.local does not replace the upstream license"

# 9q. Upstream blackhole-src GPL-3.0-only scope, reservation and 5(a) notice.
make_tree "$T"
replace_fixed "$T/blackhole-src/LICENSE" "GNU GENERAL PUBLIC LICENSE" "GNU LESSER PUBLIC LICENSE"
replace_fixed "$T/blackhole-src/LICENSE" "Version 3" "Version 2"
replace_fixed "$T/blackhole-src/LICENSE" "Existential Audio" "Somebody Else"
replace_fixed "$T/blackhole-src/NOTICE" "Copyright (C) 2019 Existential Audio Inc." "Copyright (C) 1999 Somebody Inc."
replace_fixed "$T/blackhole-src/NOTICE" "Copyright (c) 2026 Lionelsy" "Copyright (c) 1999 Nobody"
replace_fixed "$T/blackhole-src/NOTICE" "GPL-3.0-only" "GPL-2.0-only"
replace_fixed "$T/blackhole-src/NOTICE" "not relicensed" "relicensed"
replace_fixed "$T/blackhole-src/BlackHole/BlackHole.c" "GPL-3.0-only" "GPL-2.0-only"
replace_fixed "$T/blackhole-src/BlackHole/BlackHole.c" "Modified 2026-12 by Lionelsy" "Modified 2026-12 by Somebody"
expect_fail_mentions "blackhole-src GPL scope, reservation and 5(a) notice are enforced" "$T" \
  "blackhole-src LICENSE contains the GPL text" \
  "blackhole-src LICENSE is GPLv3" \
  "blackhole-src LICENSE keeps the upstream reservation" \
  "blackhole-src NOTICE keeps upstream copyright" \
  "blackhole-src NOTICE declares the modification" \
  "blackhole-src NOTICE states GPL-3.0-only" \
  "blackhole-src NOTICE does not relicense upstream docs/assets" \
  "BlackHole.c header carries the GPL scope" \
  "BlackHole.c header carries the GPLv3 5(a) modification notice"

# 9r. Draft / candidate / placeholder wording is rejected.
make_tree "$T"
printf '\nSTATUS: DRAFT\n' >> "$T/NOTICE"
expect_fail "draft wording in NOTICE is rejected" "$T" \
  "NOTICE still contains draft/candidate wording:"

if [ "$FAIL" -eq 0 ]; then
  echo "VERIFY-LICENSE COVERAGE TESTS: ALL PASS ($CASES checks, temp fixture trees only)"
else
  echo "VERIFY-LICENSE COVERAGE TESTS: FAILURES PRESENT" >&2
  exit 1
fi
