#!/bin/bash
# Offline tests for the model-weight hygiene gate in
# packaging/verify-publish-snapshot.sh.
#
# Builds a tiny throwaway git repository in a mktemp directory, copies the
# real gate script into it and exercises the hygiene stage in --hygiene-only
# mode (no Flutter, no network, no build, no install):
#   * clean text/script fixtures whose names merely mention a weight
#     (model.bin.txt, weights.gguf.md, a *.gguf directory, a script that
#     lists *.gguf/*.bin/*.safetensors/*.onnx) still pass;
#   * committed *.gguf / *.bin / *.safetensors / *.onnx files fail even
#     without --strict-hygiene, with clear errors naming every file;
#   * an untracked weight in the default publish-as-is tree fails;
#   * a weight still tracked in the real git index after its working-tree
#     copy was deleted fails (the snapshot alone cannot see it);
#   * model-weight-file cannot be allowlisted.
#
# Final line: PUBLISH SNAPSHOT HYGIENE TESTS: ALL PASS | FAILURES PRESENT

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
GATE_SRC="$ROOT/packaging/verify-publish-snapshot.sh"
[ -f "$GATE_SRC" ] || { echo "missing required file: $GATE_SRC" >&2; exit 2; }
for tool in git tar shasum find grep; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing required command: $tool" >&2; exit 2; }
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/publish-hygiene-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FIX="$WORK/repo"
GATE_TMP="$WORK/gate-tmp"
mkdir -p "$FIX/packaging" "$GATE_TMP" "$WORK/bin"
FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

fixture_git() {
  git -C "$FIX" \
    -c user.name="publish snapshot test" \
    -c user.email="publish-snapshot@invalid" \
    -c commit.gpgsign=false \
    -c core.excludesFile=/dev/null \
    -c gc.auto=0 "$@"
}

commit_all() { # <message>
  fixture_git add -A -- . >/dev/null 2>&1 || return 1
  fixture_git commit -q --no-verify -m "$1" >/dev/null 2>&1 || return 1
}

reset_fixture() {
  fixture_git reset --hard -q "$BASE" >/dev/null 2>&1
  fixture_git clean -fdq >/dev/null 2>&1
}

run_gate() { # <args...>
  GATE_OUT="$WORK/gate.out"
  ( cd "$FIX" && TMPDIR="$GATE_TMP" bash packaging/verify-publish-snapshot.sh "$@" ) \
    > "$GATE_OUT" 2>&1
  GATE_RC=$?
}

gate_has() { grep -qF -- "$1" "$GATE_OUT"; }

expect_pass() { # <desc>
  CASES=$((CASES + 1))
  if [ "$GATE_RC" -eq 0 ] \
     && gate_has "RESULT: PUBLISH SNAPSHOT VERIFY PASSED" \
     && ! gate_has "model weight/binary file"; then
    ok "$1"
  else
    bad "$1 (rc=$GATE_RC)"
    sed 's/^/      /' "$GATE_OUT"
  fi
}

expect_weight_fail() { # <desc> <needle>...
  local desc="$1" n
  shift
  CASES=$((CASES + 1))
  local good=1
  if [ "$GATE_RC" -eq 0 ] || ! gate_has "RESULT: PUBLISH SNAPSHOT VERIFY FAILED"; then
    good=0
  fi
  for n in "$@"; do
    gate_has "$n" || good=0
  done
  if [ "$good" -eq 1 ]; then
    ok "$desc"
  else
    bad "$desc (rc=$GATE_RC, need: $*)"
    sed 's/^/      /' "$GATE_OUT"
  fi
}

# ---- fixture repository ------------------------------------------------------
cp "$GATE_SRC" "$FIX/packaging/verify-publish-snapshot.sh"
chmod +x "$FIX/packaging/verify-publish-snapshot.sh"
# The copied gate carries its own absolute-home scan-pattern literal; allow
# exactly that self path (same base minimum as the real repository allowlist).
{
  printf '# Fixture hygiene allowlist for the copied gate script.\n'
  printf 'absolute-home-path\tpackaging/verify-publish-snapshot.sh\t%s\n' \
    "the copied gate script contains its own scan-pattern literal"
} > "$FIX/packaging/hygiene-allowlist.txt"

mkdir -p "$FIX/docs" "$FIX/scripts" "$FIX/docs/hold.gguf"
printf 'D3200 Bridge publish-snapshot hygiene fixture\n' > "$FIX/README.md"
# Text and scripts that mention weight extensions in their contents or in a
# non-final extension must never be flagged.
printf 'Model files (weights.gguf, model.bin, x.safetensors, y.onnx) are forbidden.\n' \
  > "$FIX/docs/weight-policy.md"
printf '#!/bin/bash\n# lists *.gguf *.bin *.safetensors *.onnx\n' \
  > "$FIX/scripts/check-model-files.sh"
printf 'not a weight\n' > "$FIX/model.bin.txt"
printf 'not a weight\n' > "$FIX/weights.gguf.md"
printf 'not a weight\n' > "$FIX/docs/hold.gguf/notes.txt"

(
  cd "$FIX" || exit 2
  git init -q >/dev/null 2>&1 || exit 2
) || exit 2
commit_all "base fixture" || { echo "failed to create fixture commit" >&2; exit 2; }
BASE="$(fixture_git rev-parse HEAD)" || { echo "failed to resolve fixture HEAD" >&2; exit 2; }

# ---- clean fixture: no false positives --------------------------------------
echo "==> clean text/script fixtures are untouched"
run_gate --head-only --hygiene-only --strict-hygiene
expect_pass "clean fixture passes --head-only --strict-hygiene without weight findings"
if ! gate_has "model.bin.txt" && ! gate_has "weights.gguf.md" \
   && ! gate_has "hold.gguf" && ! gate_has "check-model-files.sh"; then
  ok "clean fixture output does not mention allowed text/script fixtures"
else
  bad "clean fixture flagged a text/script fixture"
  sed 's/^/      /' "$GATE_OUT"
fi

run_gate --hygiene-only --strict-hygiene
expect_pass "clean fixture passes default publish-as-is hygiene without weight findings"

# ---- --hygiene-only needs no Flutter toolchain -------------------------------
echo "==> strict head-only hygiene runs without Flutter on PATH"
GATE_OUT="$WORK/gate-minpath.out"
( cd "$FIX" && PATH="/usr/bin:/bin:/usr/sbin:/sbin" TMPDIR="$GATE_TMP" \
    /bin/bash packaging/verify-publish-snapshot.sh --head-only --hygiene-only --strict-hygiene ) \
  > "$GATE_OUT" 2>&1
GATE_RC=$?
CASES=$((CASES + 1))
if [ "$GATE_RC" -eq 0 ] \
   && gate_has "RESULT: PUBLISH SNAPSHOT VERIFY PASSED" \
   && gate_has "--hygiene-only: skipping pub get, analyze, test and build stages"; then
  ok "--head-only --strict-hygiene --hygiene-only passes with no flutter on PATH"
else
  bad "--hygiene-only needs no Flutter toolchain (rc=$GATE_RC)"
  sed 's/^/      /' "$GATE_OUT"
fi

# ---- committed weight files fail without --strict-hygiene -------------------
echo "==> committed weight/binary files fail unconditionally"
mkdir -p "$FIX/weights"
printf 'fake\n' > "$FIX/weights/a.gguf"
printf 'fake\n' > "$FIX/weights/b.bin"
printf 'fake\n' > "$FIX/weights/c.safetensors"
printf 'fake\n' > "$FIX/weights/d.onnx"
printf 'fake\n' > "$FIX/weights/E.GGUF"
commit_all "add model weight fixtures" || { echo "failed to commit weight fixtures" >&2; exit 2; }
run_gate --head-only --hygiene-only
expect_weight_fail "committed weights fail --head-only hygiene even without --strict-hygiene" \
  "model weight/binary file(s) found" \
  "weights/a.gguf" "weights/b.bin" "weights/c.safetensors" "weights/d.onnx" "weights/E.GGUF" \
  "5 model weight/binary file(s)" \
  "remove them from the repository: *.gguf, *.bin, *.safetensors and *.onnx must never be tracked or published"
reset_fixture

# ---- untracked weight in the publish-as-is tree -----------------------------
echo "==> untracked weight in the publish-as-is tree"
mkdir -p "$FIX/weights"
printf 'fake\n' > "$FIX/weights/untracked.onnx"
run_gate --hygiene-only --allow-untracked
expect_weight_fail "untracked weight fails default hygiene (--allow-untracked keeps going to the check)" \
  "weights/untracked.onnx" "model weight/binary file(s) found"
reset_fixture

# ---- tracked weight deleted from the worktree only --------------------------
echo "==> weight still tracked in the real git index"
mkdir -p "$FIX/weights"
printf 'fake\n' > "$FIX/weights/deleted.gguf"
commit_all "add tracked weight fixture" || { echo "failed to commit tracked weight" >&2; exit 2; }
rm -f "$FIX/weights/deleted.gguf"
run_gate --hygiene-only
expect_weight_fail "weight deleted from the worktree but still in the git index fails the hybrid scan" \
  "weights/deleted.gguf" "tracked file has a forbidden model-weight extension"
reset_fixture

# ---- model-weight-file cannot be allowlisted --------------------------------
echo "==> model-weight-file is not allowlistable"
printf 'model-weight-file\tweights/a.gguf\tattempt to ignore a weight\n' \
  >> "$FIX/packaging/hygiene-allowlist.txt"
commit_all "add invalid weight allowlist entry" || { echo "failed to commit allowlist edit" >&2; exit 2; }
run_gate --head-only --hygiene-only
expect_weight_fail "allowlisting model-weight-file is rejected" \
  "category 'model-weight-file' cannot be allowlisted"
reset_fixture

if [ "$FAIL" -eq 0 ]; then
  echo "PUBLISH SNAPSHOT HYGIENE TESTS: ALL PASS ($CASES checks)"
else
  echo "PUBLISH SNAPSHOT HYGIENE TESTS: FAILURES PRESENT" >&2
  exit 1
fi
