#!/bin/bash
# Coverage and permission tests for packaging/verify-license.sh.
#
# Builds a minimal public-tree fixture (no .git, like a source tarball) and
# checks:
#   - the baseline fixture passes;
#   - an extra file under LICENSES/ not listed in SHA256SUMS fails;
#   - a SHA256SUMS missing entry or a hash mismatch fails;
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
  mkdir -p "$t/packaging/driver-scripts" "$t/packaging/driver" "$t/LICENSES" \
    "$t/soundcore-manager" "$t/blackhole-src/BlackHole"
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
}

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

T="$WORK/tree"

# 1. baseline tarball-style tree (no .git) passes.
make_tree "$T"
expect_pass "baseline fixture without .git passes" "$T"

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

if [ "$FAIL" -eq 0 ]; then
  echo "VERIFY-LICENSE COVERAGE TESTS: ALL PASS ($CASES checks, temp fixture trees only)"
else
  echo "VERIFY-LICENSE COVERAGE TESTS: FAILURES PRESENT" >&2
  exit 1
fi
