#!/bin/bash
# Coverage and permission tests for packaging/verify-license.sh.
#
# Builds a minimal public-tree fixture (no .git, like a source tarball) and
# checks:
#   - the baseline fixture passes;
#   - stale FlutterBluePlus wording injected into the fixture NOTICE fails
#     and reports "NOTICE no longer lists FlutterBluePlus";
#   - the public docs and dependency manifests copied into the fixture are
#     really scanned: injecting FlutterBluePlus / flutter_blue_plus into every
#     3b public doc or 3c manifest must fail with the matching
#     "<path> has no stale ... reference" / "<path> has no ... dependency"
#     lines (a path typo or a removed scan loop cannot pass vacuously);
#   - an extra file under LICENSES/ not listed in SHA256SUMS fails;
#   - a SHA256SUMS missing entry or a hash mismatch fails;
#   - the native engine license texts, native-dependencies.tsv and the
#     THIRD-PARTY.md native/optional-weight statements are really checked:
#     missing texts/TSV, malformed or incomplete TSV rows, altered upstream
#     attribution, removed native statements and a missing SHA256SUMS entry
#     must all fail;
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
    grep -E '^FAIL' "$out" | head -5 | sed 's/^/      /'
  fi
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

# 9. native engine license texts, native-dependencies.tsv and THIRD-PARTY 6.1.
for lic in \
  transcribe.cpp-0.6.0-LICENSE.txt \
  ggml-LICENSE.txt \
  miniz-LICENSE.txt \
  silero_vad-LICENSE.txt; do
  make_tree "$T"
  rm -f "$T/LICENSES/$lic"
  expect_fail "missing LICENSES/$lic is rejected" "$T" "LICENSES/$lic missing or empty"
done

make_tree "$T"
rm -f "$T/LICENSES/native-dependencies.tsv"
expect_fail "missing native-dependencies.tsv is rejected" "$T" "LICENSES/native-dependencies.tsv missing or empty"

make_tree "$T"
awk -F'\t' -v OFS='\t' '$1 == "ggml" { $7 = "" } { print }' \
  "$T/LICENSES/native-dependencies.tsv" > "$WORK/native.tmp"
mv "$WORK/native.tmp" "$T/LICENSES/native-dependencies.tsv"
expect_fail "native-dependencies.tsv row with an empty field is rejected" "$T" \
  "native-dependencies.tsv has malformed or empty rows"

make_tree "$T"
awk -F'\t' -v OFS='\t' '$1 == "miniz" { NF = 6 } { print }' \
  "$T/LICENSES/native-dependencies.tsv" > "$WORK/native.tmp"
mv "$WORK/native.tmp" "$T/LICENSES/native-dependencies.tsv"
expect_fail "native-dependencies.tsv row with 6 columns is rejected" "$T" \
  "line 5 has 6 column(s), expected 7"

make_tree "$T"
grep -v '^silero_vad[[:space:]]' "$T/LICENSES/native-dependencies.tsv" > "$WORK/native.tmp"
mv "$WORK/native.tmp" "$T/LICENSES/native-dependencies.tsv"
expect_fail "native-dependencies.tsv missing a required component is rejected" "$T" \
  "native-dependencies.tsv is missing required component silero_vad"

make_tree "$T"
sed 's/Copyright (c) 2023-2026 The ggml authors/Copyright (c) 9999 Somebody Else/' \
  "$T/LICENSES/ggml-LICENSE.txt" > "$WORK/ggml.tmp"
mv "$WORK/ggml.tmp" "$T/LICENSES/ggml-LICENSE.txt"
expect_fail "altered ggml attribution is rejected" "$T" \
  "ggml license keeps upstream copyright"

make_tree "$T"
sed 's/未使用任何第三方 HTTP 库/使用了第三方 HTTP 库/' "$T/THIRD-PARTY.md" > "$WORK/tp.tmp"
mv "$WORK/tp.tmp" "$T/THIRD-PARTY.md"
expect_fail "removed no-third-party-HTTP statement is rejected" "$T" \
  "THIRD-PARTY.md states pcm2text uses no third-party HTTP library"

make_tree "$T"
sed 's/模型权重不进入仓库，也不随仓库捆绑/模型权重随仓库捆绑/' "$T/THIRD-PARTY.md" > "$WORK/tp.tmp"
mv "$WORK/tp.tmp" "$T/THIRD-PARTY.md"
expect_fail "removed no-bundled-weights statement is rejected" "$T" \
  "THIRD-PARTY.md states model weights are not bundled"

make_tree "$T"
sed 's/silero_vad/silero_removed/g' "$T/THIRD-PARTY.md" > "$WORK/tp.tmp"
mv "$WORK/tp.tmp" "$T/THIRD-PARTY.md"
expect_fail "THIRD-PARTY.md missing a native component is rejected" "$T" \
  "THIRD-PARTY.md lists silero_vad"

make_tree "$T"
grep -vF 'LICENSES/ggml-LICENSE.txt' "$T/LICENSES/SHA256SUMS" > "$WORK/sums.tmp"
mv "$WORK/sums.tmp" "$T/LICENSES/SHA256SUMS"
expect_fail "SHA256SUMS missing the ggml license entry is rejected" "$T" \
  "SHA256SUMS is missing a checksum entry for LICENSES/ggml-LICENSE.txt"

if [ "$FAIL" -eq 0 ]; then
  echo "VERIFY-LICENSE COVERAGE TESTS: ALL PASS ($CASES checks, temp fixture trees only)"
else
  echo "VERIFY-LICENSE COVERAGE TESTS: FAILURES PRESENT" >&2
  exit 1
fi
