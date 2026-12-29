#!/bin/bash
# Offline regression tests for exact validation of the patched helper build
# checkouts, and for keeping a drifted checkout directory intact.
#
# Every fixture repository lives under a temporary directory created by this
# script. The developer cache under engine/.build is never read or modified.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HELPER="$ROOT/engine/build-helper.sh"
RUN_SH="$ROOT/engine/tests/run.sh"

if [ ! -f "$HELPER" ]; then
  echo "FAIL: missing build script: $HELPER" >&2
  exit 1
fi

T="$(mktemp -d "${TMPDIR:-/tmp}/build-helper-checkout-tests.XXXXXX")"
T="$(cd "$T" && pwd -P)"
trap 'rm -rf "$T"' EXIT

export HOME="$T/home"
export GIT_CONFIG_NOSYSTEM=1
export XDG_CONFIG_HOME="$HOME/.config"
mkdir -p "$HOME"
git config --file "$HOME/.gitconfig" advice.detachedHead false
git config --file "$HOME/.gitconfig" init.defaultBranch main
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
  GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS 2>/dev/null || true

MARKER="FixturePatched"

fail_msg() {
  printf '  ASSERTION FAILED: %s\n' "$*" >&2
  return 1
}

assert_eq() { # <label> <expected> <actual>
  if [ "$2" != "$3" ]; then
    fail_msg "$1: expected [$2] got [$3]"
  fi
}

assert_ne() { # <label> <unexpected> <actual>
  if [ "$2" = "$3" ]; then
    fail_msg "$1: did not expect [$2]"
  fi
}

assert_contains() { # <label> <haystack> <needle>
  case "$2" in
    *"$3"*) ;;
    *) fail_msg "$1: output does not contain [$3]; output was [$2]" ;;
  esac
}

assert_file_contains() { # <label> <file> <needle>
  if ! grep -qF -- "$3" "$2" 2>/dev/null; then
    fail_msg "$1: [$2] does not contain [$3]"
  fi
}

assert_exists() { # <label> <path>
  if [ ! -e "$2" ]; then
    fail_msg "$1: missing path [$2]"
  fi
}

assert_not_exists() { # <label> <path>
  if [ -e "$2" ]; then
    fail_msg "$1: path should not exist [$2]"
  fi
}

assert_files_equal() { # <label> <a> <b>
  if ! cmp -s "$2" "$3"; then
    fail_msg "$1: files differ: [$2] vs [$3]"
  fi
}

assert_symlink() { # <label> <path>
  if [ ! -L "$2" ]; then
    fail_msg "$1: not a symlink: [$2]"
  fi
}

assert_nonempty_file() { # <label> <file>
  if [ ! -s "$2" ]; then
    fail_msg "$1: file is empty: [$2]"
  fi
}

write_upstream() { # <dir> [attributes-line]
  local dir="$1"
  local attrs="${2:-}"
  mkdir -p "$dir/Sources/pkg" || return 1
  cat > "$dir/Package.swift" <<'SWIFT' || return 1
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FixturePkg",
    products: [
        .library(name: "pkg", targets: ["pkg"]),
    ],
    targets: [
        .target(name: "pkg", path: "Sources/pkg"),
    ]
)
SWIFT
  printf '%s\n' 'public func fixtureValue() -> Int { return 1 }' > "$dir/Sources/pkg/a.swift" || return 1
  printf '%s\n' 'public let untouched = true' > "$dir/Sources/pkg/untouched.swift" || return 1
  printf '%s\n' '# fixture readme' > "$dir/README.md" || return 1
  printf '%s\n' '*.log' '.build/' > "$dir/.gitignore" || return 1
  if [ -n "$attrs" ]; then
    printf '%s\n' "$attrs" > "$dir/.gitattributes" || return 1
  fi
  git -C "$dir" init -q || return 1
  git -C "$dir" add -A || return 1
  git -C "$dir" -c user.name=fixture -c user.email=test@invalid commit -q -m "fixture base" || return 1
  git -C "$dir" tag v1 || return 1
}

make_patch() { # <upstream-dir> <patch-file> <lf|crlf>
  local up="$1"
  local out="$2"
  local mode="$3"
  local tmp="$T/.patch-source.$$.tmp"
  awk -v repl='name: "FixturePatched"' '{ gsub(/name: "FixturePkg"/, repl); print }' \
    "$up/Package.swift" > "$tmp" || return 1
  cp "$tmp" "$up/Package.swift" || return 1
  rm -f "$tmp" || return 1
  git -C "$up" diff --no-ext-diff > "$out" || return 1
  git -C "$up" checkout -q -- . || return 1
  if [ "$mode" = "crlf" ]; then
    awk '{ printf "%s\r\n", $0 }' "$out" > "$out.crlf" || return 1
    mv "$out.crlf" "$out" || return 1
  fi
}

# Fixture repositories: an LF upstream and a CRLF upstream whose Package.swift
# is checked out with CRLF line endings; each has a tag v1 and a forward patch.
UP="$T/up"
PATCH="$T/fix.patch"
write_upstream "$UP" "" || { echo "FAIL: fixture repository setup failed" >&2; exit 1; }
make_patch "$UP" "$PATCH" lf || { echo "FAIL: fixture patch setup failed" >&2; exit 1; }
COMMIT="$(git -C "$UP" rev-parse HEAD)"

UP_CRLF="$T/up-crlf"
PATCH_CRLF="$T/fix-crlf.patch"
write_upstream "$UP_CRLF" "Package.swift text eol=crlf" \
  || { echo "FAIL: crlf fixture repository setup failed" >&2; exit 1; }
make_patch "$UP_CRLF" "$PATCH_CRLF" crlf \
  || { echo "FAIL: crlf fixture patch setup failed" >&2; exit 1; }
COMMIT_CRLF="$(git -C "$UP_CRLF" rev-parse HEAD)"

PKG_SRC="$T/pkg-src"
mkdir -p "$PKG_SRC/Sources/app" || exit 1
printf '%s\n' '// fixture package source' > "$PKG_SRC/Package.swift" || exit 1
printf '%s\n' '{"pins":[]}' > "$PKG_SRC/Package.resolved" || exit 1
printf '%s\n' 'public let app = 1' > "$PKG_SRC/Sources/app/main.swift" || exit 1

tree_hash() { # <dir>
  (
    cd "$1" || exit 1
    find . -type f -print | LC_ALL=C sort | while IFS= read -r f; do
      printf '%s ' "$f"
      shasum -a 256 "$f" | awk '{print $1}'
    done
  ) | shasum -a 256 | awk '{print $1}'
}

snapshot_outer_files() { # <outer-repo>
  (
    cd "$1" || exit 1
    for f in .gitignore Package.swift README.md Sources/pkg/a.swift Sources/pkg/untouched.swift; do
      printf '%s ' "$f"
      shasum -a 256 "$f" | awk '{print $1}'
    done
  )
}

fresh_work() {
  rm -rf "$T/work"
  mkdir -p "$T/work"
}

clean_dir_for() { # <checkout-dir>
  printf '%s/clean/pkg/.build/%s\n' "$(dirname "$1")" "$(basename "$1")"
}

make_exact_checkout() { # <dir> <url> <commit> <patch>
  local dir="$1"
  local url="$2"
  local commit="$3"
  local patch="$4"
  mkdir -p "$(dirname "$dir")" || return 1
  git clone --quiet --depth 1 --branch v1 "$url" "$dir" || return 1
  ( cd "$dir" && git apply "$patch" ) || return 1
  assert_eq "fixture clone HEAD" "$commit" "$(git -C "$dir" rev-parse HEAD)" || return 1
  assert_eq "fixture clone status" " M Package.swift" "$(git -C "$dir" status --porcelain)" || return 1
  assert_file_contains "fixture clone marker" "$dir/Package.swift" "$MARKER" || return 1
}

# The helper runs each build-script function in a fresh subshell that sources
# the script. State is written from an EXIT trap so that a failing function is
# still observable and the caller's errexit is not triggered.

call_ensure() { # <state-dir> <dir> <url> <tag> <commit> <patch> <marker>
  local state="$1"
  shift
  mkdir -p "$state"
  (
    # shellcheck source=/dev/null
    . "$HELPER"
    _finish() {
      local status=$?
      printf '%s\n' "$status" > "$state/rc"
      printf '%s\n' "${CHECKOUT_DRIFTED-__unset__}" > "$state/drifted"
      printf '%s\n' "${CHECKOUT_USED_DIR-__unset__}" > "$state/used"
    }
    trap _finish EXIT
    ensure_pinned_checkout "$@" >"$state/out" 2>&1
  ) || true
}

call_exact() { # <state-dir> <dir> <commit> <patch>
  local state="$1"
  shift
  mkdir -p "$state"
  (
    # shellcheck source=/dev/null
    . "$HELPER"
    _finish() { printf '%s\n' "$?" > "$state/rc"; }
    trap _finish EXIT
    checkout_is_exact "$@" >"$state/out" 2>&1
  ) || true
}

call_expected_tree() { # <state-dir> <dir> <patch>
  local state="$1"
  shift
  mkdir -p "$state"
  (
    # shellcheck source=/dev/null
    . "$HELPER"
    _finish() { printf '%s\n' "$?" > "$state/rc"; }
    trap _finish EXIT
    checkout_expected_tree "$@" >"$state/out" 2>"$state/err"
  ) || true
}

call_mirror() { # <state-dir> <work> <package-source-dir> <name> <commit> <patch> [...]
  local state="$1"
  shift
  mkdir -p "$state"
  (
    # shellcheck source=/dev/null
    . "$HELPER"
    _finish() { printf '%s\n' "$?" > "$state/rc"; }
    trap _finish EXIT
    prepare_clean_package_mirror "$@" >"$state/out" 2>"$state/err"
  ) || true
}

assert_clean_checkout_exact() { # <label> <clean-dir> <commit> <patch> <marker>
  local label="$1"
  local clean="$2"
  local commit="$3"
  local patch="$4"
  local marker="$5"
  assert_eq "$label: clean checkout HEAD" "$commit" "$(git -C "$clean" rev-parse HEAD)"
  assert_file_contains "$label: clean checkout marker" "$clean/Package.swift" "$marker"
  call_exact "$T/st/$(printf '%s' "$label" | tr ' /' '__')-exact" "$clean" "$commit" "$patch"
  assert_eq "$label: clean checkout is exact" "0" \
    "$(cat "$T/st/$(printf '%s' "$label" | tr ' /' '__')-exact/rc")"
}

assert_drift_result() { # <label> <state> <cache> <clean> <cache-hash-before> <commit> <patch> <marker>
  local label="$1"
  local state="$2"
  local cache="$3"
  local clean="$4"
  local before="$5"
  local commit="$6"
  local patch="$7"
  local marker="$8"
  local output
  output="$(cat "$state/out")"
  assert_eq "$label: drift return code" "0" "$(cat "$state/rc")"
  assert_eq "$label: drift flag" "1" "$(cat "$state/drifted")"
  assert_eq "$label: used dir is the clean checkout" "$clean" "$(cat "$state/used")"
  assert_eq "$label: drifted checkout is preserved byte-for-byte" "$before" "$(tree_hash "$cache")"
  assert_contains "$label: message names the preserved checkout" "$output" "$cache"
  assert_contains "$label: message names the clean checkout" "$output" "$clean"
  assert_clean_checkout_exact "$label" "$clean" "$commit" "$patch" "$marker"
}

# ---------------------------------------------------------------------------
# Source anchors for the build wiring in main()
# ---------------------------------------------------------------------------

# Print the logical lines of main() as "<line><TAB><text>", joining backslash
# continuations and skipping comment-only lines.
main_logical_lines() { # <script>
  awk '
    /^main\(\) \{$/ { inside = 1; next }
    inside && /^\}$/ { exit }
    !inside { next }
    {
      if (pending) {
        text = text " " $0
      } else {
        if ($0 ~ /^[ \t]*#/) { next }
        start = NR
        text = $0
      }
      if (text ~ /\\$/) {
        sub(/\\$/, "", text)
        pending = 1
      } else {
        print start "\t" text
        pending = 0
        text = ""
      }
    }
    END {
      if (pending) print start "\t" text
    }
  ' "$1"
}

load_main_lines() {
  MAIN_LINES="$(main_logical_lines "$HELPER")"
  if [ -z "$MAIN_LINES" ]; then
    fail_msg "cannot find main() in $HELPER"
  fi
}

main_line_count() { # <fixed-string>
  printf '%s\n' "$MAIN_LINES" | grep -cF -- "$1" || true
}

main_line_first_number() { # <fixed-string>
  printf '%s\n' "$MAIN_LINES" | grep -F -- "$1" | head -n 1 | cut -f1 || true
}

main_occurrences() { # <fixed-string>
  printf '%s\n' "$MAIN_LINES" | grep -oF -- "$1" | wc -l | tr -d ' ' || true
}

# Print the text of the logical line that comes <offset> logical lines after
# <start-line> in main(), with runs of whitespace collapsed.
main_line_text_after() { # <start-line> <offset>
  printf '%s\n' "$MAIN_LINES" | awk -F '\t' -v start="$1" -v skip="$2" '
    ($1 + 0) > (start + 0) {
      n++
      if (n == skip + 0) { print $2; exit }
    }
  ' | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'
}

# ---------------------------------------------------------------------------
# Test cases
# ---------------------------------------------------------------------------

case_sourcing_defines_helpers() {
  local out="$T/sourcing.out"
  local rc=0
  (
    set -- --help
    # shellcheck source=/dev/null
    . "$HELPER"
    for fn in checkout_expected_tree checkout_is_exact ensure_pinned_checkout prepare_clean_package_mirror; do
      if ! declare -F "$fn" >/dev/null 2>&1; then
        echo "missing function: $fn"
        exit 1
      fi
    done
    echo "sourced-ok"
  ) > "$out" 2>&1 || rc=$?
  assert_eq "sourcing exit status" "0" "$rc"
  assert_eq "sourcing defines the helpers without running main" "sourced-ok" "$(cat "$out")"
}

case_clone_missing_checkout() {
  fresh_work
  local cache="$T/work/mlx-swift"
  local clean
  clean="$(clean_dir_for "$cache")"
  local state="$T/st/clone"
  call_ensure "$state" "$cache" "file://$UP" v1 "$COMMIT" "$PATCH" "$MARKER"
  assert_eq "clone return code" "0" "$(cat "$state/rc")"
  assert_eq "clone drift flag" "0" "$(cat "$state/drifted")"
  assert_eq "clone used dir" "$cache" "$(cat "$state/used")"
  assert_exists "clone creates the checkout directory" "$cache"
  assert_eq "clone HEAD" "$COMMIT" "$(git -C "$cache" rev-parse HEAD)"
  assert_file_contains "clone marker" "$cache/Package.swift" "$MARKER"
  assert_not_exists "clone creates no clean checkout" "$clean"
  assert_not_exists "clone creates no clean directory" "$T/work/clean"
  call_exact "$T/st/clone-exact" "$cache" "$COMMIT" "$PATCH"
  assert_eq "cloned checkout is exact" "0" "$(cat "$T/st/clone-exact/rc")"
}

case_cache_hit_untouched() {
  fresh_work
  local cache="$T/work/mlx-swift"
  local clean
  clean="$(clean_dir_for "$cache")"
  local setup="$T/st/hit-setup"
  call_ensure "$setup" "$cache" "file://$UP" v1 "$COMMIT" "$PATCH" "$MARKER"
  assert_eq "cache hit setup return code" "0" "$(cat "$setup/rc")"
  assert_exists "cache hit setup creates the checkout" "$cache"
  local before
  local after
  before="$(tree_hash "$cache")"
  call_ensure "$T/st/hit" "$cache" "file://$UP" v1 "$COMMIT" "$PATCH" "$MARKER"
  assert_eq "cache hit return code" "0" "$(cat "$T/st/hit/rc")"
  assert_eq "cache hit is silent" "" "$(cat "$T/st/hit/out")"
  after="$(tree_hash "$cache")"
  assert_eq "cache hit leaves the checkout byte-for-byte unchanged" "$before" "$after"
  assert_not_exists "cache hit creates no clean checkout" "$clean"
  assert_not_exists "cache hit creates no clean directory" "$T/work/clean"
  assert_eq "cache hit drift flag" "0" "$(cat "$T/st/hit/drifted")"
  assert_eq "cache hit used dir" "$cache" "$(cat "$T/st/hit/used")"
}

case_pristine_unpatched_applied_in_place() {
  fresh_work
  local cache="$T/work/mlx-swift"
  local clean
  clean="$(clean_dir_for "$cache")"
  git clone --quiet --depth 1 --branch v1 "file://$UP" "$cache"
  assert_eq "pristine checkout starts clean" "" "$(git -C "$cache" status --porcelain)"
  assert_eq "pristine checkout starts at pinned commit" "$COMMIT" "$(git -C "$cache" rev-parse HEAD)"
  assert_eq "pristine checkout starts without marker" "0" \
    "$(grep -cF -- "$MARKER" "$cache/Package.swift" || true)"
  call_ensure "$T/st/pristine" "$cache" "file://$UP" v1 "$COMMIT" "$PATCH" "$MARKER"
  assert_eq "pristine apply return code" "0" "$(cat "$T/st/pristine/rc")"
  assert_eq "pristine apply drift flag" "0" "$(cat "$T/st/pristine/drifted")"
  assert_eq "pristine apply used dir" "$cache" "$(cat "$T/st/pristine/used")"
  assert_eq "pristine apply status" " M Package.swift" "$(git -C "$cache" status --porcelain)"
  assert_file_contains "pristine apply marker" "$cache/Package.swift" "$MARKER"
  assert_not_exists "pristine apply creates no clean checkout" "$clean"
  call_exact "$T/st/pristine-exact" "$cache" "$COMMIT" "$PATCH"
  assert_eq "patched checkout is exact" "0" "$(cat "$T/st/pristine-exact/rc")"
}

case_unpatched_with_developer_edit_is_drift() {
  fresh_work
  local cache="$T/work/mlx-swift"
  local clean
  clean="$(clean_dir_for "$cache")"
  git clone --quiet --depth 1 --branch v1 "file://$UP" "$cache"
  printf '%s\n' '// developer local edit' >> "$cache/Package.swift"
  assert_eq "developer edit passes apply --check" "0" \
    "$(git -C "$cache" apply --check "$PATCH" >/dev/null 2>&1; echo $?)"
  local before
  before="$(tree_hash "$cache")"
  call_ensure "$T/st/unpatched-edit" "$cache" "file://$UP" v1 "$COMMIT" "$PATCH" "$MARKER"
  assert_drift_result "unpatched developer edit" "$T/st/unpatched-edit" "$cache" "$clean" \
    "$before" "$COMMIT" "$PATCH" "$MARKER"
  assert_file_contains "unpatched developer edit is kept" "$cache/Package.swift" "developer local edit"
  assert_eq "unpatched clean checkout has no developer edit" "0" \
    "$(grep -cF 'developer local edit' "$clean/Package.swift" || true)"
}

case_drift_extra_change_in_patched_file() {
  fresh_work
  local cache="$T/work/mlx-swift"
  local clean
  clean="$(clean_dir_for "$cache")"
  make_exact_checkout "$cache" "file://$UP" "$COMMIT" "$PATCH"
  printf '%s\n' '// developer local edit' >> "$cache/Package.swift"
  local before
  before="$(tree_hash "$cache")"
  call_ensure "$T/st/extra-pkg" "$cache" "file://$UP" v1 "$COMMIT" "$PATCH" "$MARKER"
  assert_drift_result "extra change in Package.swift" "$T/st/extra-pkg" "$cache" "$clean" \
    "$before" "$COMMIT" "$PATCH" "$MARKER"
  assert_file_contains "extra change in Package.swift is kept" "$cache/Package.swift" "developer local edit"
  assert_eq "clean checkout has no developer change" "0" \
    "$(grep -cF 'developer local edit' "$clean/Package.swift" || true)"
}

case_drift_extra_change_in_untouched_file() {
  fresh_work
  local cache="$T/work/mlx-swift"
  local clean
  clean="$(clean_dir_for "$cache")"
  make_exact_checkout "$cache" "file://$UP" "$COMMIT" "$PATCH"
  printf '%s\n' 'developer readme edit' >> "$cache/README.md"
  local before
  before="$(tree_hash "$cache")"
  call_ensure "$T/st/extra-readme" "$cache" "file://$UP" v1 "$COMMIT" "$PATCH" "$MARKER"
  assert_drift_result "extra change in an untouched file" "$T/st/extra-readme" "$cache" "$clean" \
    "$before" "$COMMIT" "$PATCH" "$MARKER"
  assert_file_contains "extra change in an untouched file is kept" "$cache/README.md" "developer readme edit"
  assert_eq "clean checkout has no developer readme edit" "0" \
    "$(grep -cF 'developer readme edit' "$clean/README.md" 2>/dev/null || true)"
}

case_drift_extra_untracked_source_file() {
  fresh_work
  local cache="$T/work/mlx-swift"
  local clean
  clean="$(clean_dir_for "$cache")"
  make_exact_checkout "$cache" "file://$UP" "$COMMIT" "$PATCH"
  printf '%s\n' 'public let extra = 1' > "$cache/Sources/pkg/extra.swift"
  local before
  before="$(tree_hash "$cache")"
  call_ensure "$T/st/extra-untracked" "$cache" "file://$UP" v1 "$COMMIT" "$PATCH" "$MARKER"
  assert_drift_result "extra untracked source file" "$T/st/extra-untracked" "$cache" "$clean" \
    "$before" "$COMMIT" "$PATCH" "$MARKER"
  assert_exists "extra untracked source file is kept" "$cache/Sources/pkg/extra.swift"
  assert_not_exists "clean checkout has no extra untracked source file" "$clean/Sources/pkg/extra.swift"
}

case_drift_ignored_file() {
  fresh_work
  local cache="$T/work/mlx-swift"
  local clean
  clean="$(clean_dir_for "$cache")"
  make_exact_checkout "$cache" "file://$UP" "$COMMIT" "$PATCH"
  printf '%s\n' 'debug line' > "$cache/debug.log"
  assert_eq "ignored file stays invisible to git status" " M Package.swift" \
    "$(git -C "$cache" status --porcelain)"
  local before
  before="$(tree_hash "$cache")"
  call_ensure "$T/st/ignored" "$cache" "file://$UP" v1 "$COMMIT" "$PATCH" "$MARKER"
  assert_drift_result "ignored file" "$T/st/ignored" "$cache" "$clean" \
    "$before" "$COMMIT" "$PATCH" "$MARKER"
  assert_exists "ignored file is kept" "$cache/debug.log"
  assert_not_exists "clean checkout has no ignored file" "$clean/debug.log"
}

case_drift_wrong_commit() {
  fresh_work
  local cache="$T/work/mlx-swift"
  local clean
  clean="$(clean_dir_for "$cache")"
  make_exact_checkout "$cache" "file://$UP" "$COMMIT" "$PATCH"
  git -C "$cache" -c user.name=fixture -c user.email=test@invalid -c commit.gpgsign=false \
    commit -q -a -m "fixture local commit"
  local local_head
  local_head="$(git -C "$cache" rev-parse HEAD)"
  assert_ne "wrong-commit fixture HEAD differs from pinned commit" "$COMMIT" "$local_head"
  local before
  before="$(tree_hash "$cache")"
  call_ensure "$T/st/wrong-commit" "$cache" "file://$UP" v1 "$COMMIT" "$PATCH" "$MARKER"
  assert_drift_result "wrong commit" "$T/st/wrong-commit" "$cache" "$clean" \
    "$before" "$COMMIT" "$PATCH" "$MARKER"
  assert_eq "wrong-commit checkout keeps its local commit" "$local_head" \
    "$(git -C "$cache" rev-parse HEAD)"
}

case_drift_non_git_dir_inside_outer_repo() {
  fresh_work
  local outer="$T/work/outer"
  local dir="$outer/work/mlx-swift"
  local clean
  clean="$(clean_dir_for "$dir")"
  git clone --quiet --depth 1 --branch v1 "file://$UP" "$outer"
  mkdir -p "$dir/Sources/pkg"
  printf '%s\n' '// developer non-git manifest' > "$dir/Package.swift"
  printf '%s\n' 'public let dev = 1' > "$dir/Sources/pkg/dev.swift"
  local outer_git_before
  local outer_files_before
  local dir_before
  outer_git_before="$(tree_hash "$outer/.git")"
  outer_files_before="$(snapshot_outer_files "$outer")"
  dir_before="$(tree_hash "$dir")"
  call_ensure "$T/st/nongit" "$dir" "file://$UP" v1 "$COMMIT" "$PATCH" "$MARKER"
  local output
  output="$(cat "$T/st/nongit/out")"
  assert_eq "non-git drift return code" "0" "$(cat "$T/st/nongit/rc")"
  assert_eq "non-git drift flag" "1" "$(cat "$T/st/nongit/drifted")"
  assert_eq "non-git used dir is the clean checkout" "$clean" "$(cat "$T/st/nongit/used")"
  assert_eq "non-git directory is preserved byte-for-byte" "$dir_before" "$(tree_hash "$dir")"
  assert_eq "outer repository .git is untouched" "$outer_git_before" "$(tree_hash "$outer/.git")"
  assert_eq "outer repository files are untouched" "$outer_files_before" \
    "$(snapshot_outer_files "$outer")"
  assert_contains "non-git drift message names the preserved directory" "$output" "$dir"
  assert_contains "non-git drift message names the clean checkout" "$output" "$clean"
  assert_clean_checkout_exact "non-git drift" "$clean" "$COMMIT" "$PATCH" "$MARKER"
  call_exact "$T/st/nongit-exact" "$dir" "$COMMIT" "$PATCH"
  assert_eq "non-git directory is not an exact checkout" "1" "$(cat "$T/st/nongit-exact/rc")"
  assert_eq "checkout_is_exact leaves the non-git directory unchanged" "$dir_before" \
    "$(tree_hash "$dir")"
  assert_eq "checkout_is_exact leaves the outer repository untouched" "$outer_git_before" \
    "$(tree_hash "$outer/.git")"
}

case_forward_patch_leaving_difference_fails() {
  fresh_work
  local cache="$T/work/mlx-swift"
  git clone --quiet --depth 1 --branch v1 "file://$UP_CRLF" "$cache"
  assert_eq "forward-diff fixture starts clean" "" "$(git -C "$cache" status --porcelain)"
  assert_eq "forward-diff fixture starts at pinned commit" "$COMMIT_CRLF" \
    "$(git -C "$cache" rev-parse HEAD)"
  assert_eq "forward-diff fixture patch passes apply --check" "0" \
    "$(git -C "$cache" apply --check "$PATCH_CRLF" >/dev/null 2>&1; echo $?)"
  call_ensure "$T/st/fwd-diff" "$cache" "file://$UP_CRLF" v1 "$COMMIT_CRLF" "$PATCH_CRLF" "$MARKER"
  local output
  output="$(cat "$T/st/fwd-diff/out")"
  assert_eq "forward patch leaving a difference fails" "1" "$(cat "$T/st/fwd-diff/rc")"
  assert_contains "failure message names the patch" "$output" "$PATCH_CRLF"
  assert_contains "failure message names the directory" "$output" "$cache"
  assert_exists "directory is left in place on failure" "$cache"
  assert_eq "directory HEAD is unchanged on failure" "$COMMIT_CRLF" \
    "$(git -C "$cache" rev-parse HEAD)"
  assert_file_contains "patch marker is present after the in-place apply" \
    "$cache/Package.swift" "$MARKER"
}

case_clone_failure_removes_dir() {
  fresh_work
  local cache="$T/work/mlx-swift"
  call_ensure "$T/st/clone-fail" "$cache" "file://$T/no-such-upstream" v1 "$COMMIT" "$PATCH" "$MARKER"
  assert_eq "clone failure return code" "1" "$(cat "$T/st/clone-fail/rc")"
  assert_not_exists "clone failure removes the directory" "$cache"
  assert_not_exists "clone failure creates no clean directory" "$T/work/clean"
}

case_expected_tree_prints_id_without_writing() {
  fresh_work
  local exact="$T/work/patched"
  local plain="$T/work/plain"
  make_exact_checkout "$exact" "file://$UP" "$COMMIT" "$PATCH"
  git clone --quiet --depth 1 --branch v1 "file://$UP" "$plain"
  local exact_before
  local plain_before
  exact_before="$(tree_hash "$exact")"
  plain_before="$(tree_hash "$plain")"
  call_expected_tree "$T/st/tree-exact" "$exact" "$PATCH"
  call_expected_tree "$T/st/tree-plain" "$plain" "$PATCH"
  assert_eq "expected tree on patched checkout return code" "0" "$(cat "$T/st/tree-exact/rc")"
  assert_eq "expected tree on pristine clone return code" "0" "$(cat "$T/st/tree-plain/rc")"
  local id_exact
  local id_plain
  id_exact="$(cat "$T/st/tree-exact/out")"
  id_plain="$(cat "$T/st/tree-plain/out")"
  assert_eq "expected tree prints one tree id" "1" \
    "$(printf '%s\n' "$id_exact" | grep -Ec '^[0-9a-f]{40}$')"
  assert_eq "expected tree id depends only on the pinned commit and patch" "$id_exact" "$id_plain"
  assert_eq "expected tree leaves the patched checkout unchanged" "$exact_before" "$(tree_hash "$exact")"
  assert_eq "expected tree leaves the pristine clone unchanged" "$plain_before" "$(tree_hash "$plain")"
}

case_exact_check_leaves_tree_unchanged() {
  fresh_work
  local cache="$T/work/mlx-swift"
  make_exact_checkout "$cache" "file://$UP" "$COMMIT" "$PATCH"
  local before
  local after
  before="$(tree_hash "$cache")"
  call_exact "$T/st/exact-true" "$cache" "$COMMIT" "$PATCH"
  assert_eq "exact checkout is exact" "0" "$(cat "$T/st/exact-true/rc")"
  after="$(tree_hash "$cache")"
  assert_eq "checkout_is_exact leaves an exact checkout unchanged" "$before" "$after"
  call_exact "$T/st/exact-wrong-commit" "$cache" "$COMMIT_CRLF" "$PATCH"
  assert_eq "checkout at another commit is not exact" "1" "$(cat "$T/st/exact-wrong-commit/rc")"
  assert_eq "commit mismatch check leaves the checkout unchanged" "$before" "$(tree_hash "$cache")"
  printf '%s\n' '// developer local edit' >> "$cache/Package.swift"
  before="$(tree_hash "$cache")"
  call_exact "$T/st/exact-false" "$cache" "$COMMIT" "$PATCH"
  assert_eq "modified checkout is not exact" "1" "$(cat "$T/st/exact-false/rc")"
  after="$(tree_hash "$cache")"
  assert_eq "checkout_is_exact leaves a modified checkout unchanged" "$before" "$after"
}

case_mirror_mixed_drift() {
  fresh_work
  local work="$T/work"
  local swift_cache="$work/mlx-swift"
  local audio_cache="$work/mlx-audio-swift"
  make_exact_checkout "$swift_cache" "file://$UP" "$COMMIT" "$PATCH"
  make_exact_checkout "$audio_cache" "file://$UP" "$COMMIT" "$PATCH"
  printf '%s\n' '// developer local edit' >> "$swift_cache/Package.swift"
  local mirror="$work/clean/pkg"
  local swift_mirror="$mirror/.build/mlx-swift"
  local audio_mirror="$mirror/.build/mlx-audio-swift"
  mkdir -p "$mirror/.build"
  git clone --quiet --depth 1 --branch v1 "file://$UP" "$swift_mirror"
  ( cd "$swift_mirror" && git apply "$PATCH" )
  assert_eq "mixed drift fixture clean checkout HEAD" "$COMMIT" \
    "$(git -C "$swift_mirror" rev-parse HEAD)"
  assert_eq "mixed drift fixture clean checkout status" " M Package.swift" \
    "$(git -C "$swift_mirror" status --porcelain)"
  assert_file_contains "mixed drift fixture clean checkout marker" "$swift_mirror/Package.swift" "$MARKER"
  local swift_mirror_inode
  swift_mirror_inode="$(stat -f '%i' "$swift_mirror")"
  mkdir -p "$mirror/Sources" "$mirror/.build/Cmlx.xcframework"
  printf '%s\n' 'stale source' > "$mirror/Sources/stale.txt"
  printf '%s\n' 'stale framework' > "$mirror/.build/Cmlx.xcframework/stale.txt"
  mkdir -p "$work/Cmlx.xcframework"
  printf '%s\n' 'framework payload' > "$work/Cmlx.xcframework/payload.txt"
  local swift_hash_before
  local audio_hash_before
  swift_hash_before="$(tree_hash "$swift_cache")"
  audio_hash_before="$(tree_hash "$audio_cache")"
  call_mirror "$T/st/mirror" "$work" "$PKG_SRC" \
    mlx-swift "$COMMIT" "$PATCH" mlx-audio-swift "$COMMIT" "$PATCH"
  assert_eq "mirror return code" "0" "$(cat "$T/st/mirror/rc")"
  assert_eq "mirror prints only the package path on stdout" "$mirror" "$(cat "$T/st/mirror/out")"
  assert_eq "mirror keeps an exact clean checkout without re-copying" "$swift_mirror_inode" \
    "$(stat -f '%i' "$swift_mirror")"
  assert_files_equal "mirror Package.swift matches the package source" \
    "$PKG_SRC/Package.swift" "$mirror/Package.swift"
  assert_files_equal "mirror Package.resolved matches the package source" \
    "$PKG_SRC/Package.resolved" "$mirror/Package.resolved"
  assert_files_equal "mirror Sources match the package source" \
    "$PKG_SRC/Sources/app/main.swift" "$mirror/Sources/app/main.swift"
  assert_not_exists "mirror removes a stale Sources entry" "$mirror/Sources/stale.txt"
  assert_clean_checkout_exact "mirror mlx-swift" "$swift_mirror" "$COMMIT" "$PATCH" "$MARKER"
  assert_clean_checkout_exact "mirror mlx-audio-swift" "$audio_mirror" "$COMMIT" "$PATCH" "$MARKER"
  local link="$mirror/.build/Cmlx.xcframework"
  assert_symlink "mirror Cmlx entry is a symlink" "$link"
  local resolved_target
  local resolved_expected
  resolved_target="$(cd "$mirror/.build" && cd Cmlx.xcframework && pwd -P || true)"
  resolved_expected="$(cd "$work/Cmlx.xcframework" && pwd -P || true)"
  assert_eq "mirror Cmlx symlink resolves to the work xcframework" "$resolved_expected" \
    "$resolved_target"
  assert_exists "mirror Cmlx symlink reaches the work xcframework" "$link/payload.txt"
  assert_not_exists "mirror removes the stale Cmlx entry" "$link/stale.txt"
  assert_eq "mirror leaves the drifted mlx-swift cache unchanged" "$swift_hash_before" \
    "$(tree_hash "$swift_cache")"
  assert_eq "mirror leaves the exact mlx-audio-swift cache unchanged" "$audio_hash_before" \
    "$(tree_hash "$audio_cache")"
}

case_mirror_replaces_stale_clean_dir_stray_file() {
  fresh_work
  local work="$T/work"
  local cache="$work/mlx-swift"
  make_exact_checkout "$cache" "file://$UP" "$COMMIT" "$PATCH"
  local mirror="$work/clean/pkg/.build/mlx-swift"
  mkdir -p "$work/clean/pkg/.build"
  cp -R "$cache" "$mirror"
  printf '%s\n' 'stray' > "$mirror/Sources/pkg/stray.swift"
  local cache_before
  cache_before="$(tree_hash "$cache")"
  call_mirror "$T/st/mirror-stray" "$work" "$PKG_SRC" mlx-swift "$COMMIT" "$PATCH"
  assert_eq "stale stray mirror return code" "0" "$(cat "$T/st/mirror-stray/rc")"
  assert_eq "stale stray mirror prints the package path" "$work/clean/pkg" \
    "$(cat "$T/st/mirror-stray/out")"
  assert_not_exists "stale stray file is gone" "$mirror/Sources/pkg/stray.swift"
  assert_clean_checkout_exact "stale stray mirror" "$mirror" "$COMMIT" "$PATCH" "$MARKER"
  assert_eq "stale stray replacement leaves the cache unchanged" "$cache_before" \
    "$(tree_hash "$cache")"
}

case_mirror_replaces_stale_clean_dir_edited_source() {
  fresh_work
  local work="$T/work"
  local cache="$work/mlx-swift"
  make_exact_checkout "$cache" "file://$UP" "$COMMIT" "$PATCH"
  local mirror="$work/clean/pkg/.build/mlx-swift"
  mkdir -p "$work/clean/pkg/.build"
  cp -R "$cache" "$mirror"
  printf '%s\n' '// stale edit' >> "$mirror/Sources/pkg/a.swift"
  local cache_before
  cache_before="$(tree_hash "$cache")"
  call_mirror "$T/st/mirror-edit" "$work" "$PKG_SRC" mlx-swift "$COMMIT" "$PATCH"
  assert_eq "stale edited mirror return code" "0" "$(cat "$T/st/mirror-edit/rc")"
  assert_eq "stale edited mirror prints the package path" "$work/clean/pkg" \
    "$(cat "$T/st/mirror-edit/out")"
  assert_files_equal "edited source is restored from the exact cache" \
    "$cache/Sources/pkg/a.swift" "$mirror/Sources/pkg/a.swift"
  assert_clean_checkout_exact "stale edited mirror" "$mirror" "$COMMIT" "$PATCH" "$MARKER"
  assert_eq "stale edited replacement leaves the cache unchanged" "$cache_before" \
    "$(tree_hash "$cache")"
}

case_mirror_keeps_exact_clean_dir() {
  fresh_work
  local work="$T/work"
  local cache="$work/mlx-swift"
  make_exact_checkout "$cache" "file://$UP" "$COMMIT" "$PATCH"
  local mirror="$work/clean/pkg/.build/mlx-swift"
  mkdir -p "$work/clean/pkg/.build"
  cp -R "$cache" "$mirror"
  assert_eq "exact clean dir fixture HEAD" "$COMMIT" "$(git -C "$mirror" rev-parse HEAD)"
  assert_eq "exact clean dir fixture status" " M Package.swift" \
    "$(git -C "$mirror" status --porcelain)"
  assert_file_contains "exact clean dir fixture marker" "$mirror/Package.swift" "$MARKER"
  local inode_before
  local cache_before
  inode_before="$(stat -f '%i' "$mirror")"
  cache_before="$(tree_hash "$cache")"
  call_mirror "$T/st/mirror-keep" "$work" "$PKG_SRC" mlx-swift "$COMMIT" "$PATCH"
  assert_eq "exact clean dir return code" "0" "$(cat "$T/st/mirror-keep/rc")"
  assert_eq "exact clean dir prints the package path" "$work/clean/pkg" \
    "$(cat "$T/st/mirror-keep/out")"
  assert_eq "exact clean dir is kept without re-copying (same directory inode)" "$inode_before" \
    "$(stat -f '%i' "$mirror")"
  call_exact "$T/st/mirror-keep-exact" "$mirror" "$COMMIT" "$PATCH"
  assert_eq "kept clean checkout is still exact" "0" "$(cat "$T/st/mirror-keep-exact/rc")"
  assert_eq "exact clean dir reuse leaves the cache unchanged" "$cache_before" "$(tree_hash "$cache")"
}

case_mirror_fails_without_exact_source() {
  fresh_work
  local work="$T/work"
  local mirror="$work/clean/pkg/.build/mlx-swift"
  mkdir -p "$mirror/Sources"
  printf '%s\n' 'stale' > "$mirror/Sources/stale.swift"
  call_mirror "$T/st/mirror-nosource" "$work" "$PKG_SRC" mlx-swift "$COMMIT" "$PATCH"
  assert_eq "missing cache source return code" "1" "$(cat "$T/st/mirror-nosource/rc")"
  assert_eq "missing cache source prints nothing on stdout" "" "$(cat "$T/st/mirror-nosource/out")"
  assert_nonempty_file "missing cache source prints an error on stderr" "$T/st/mirror-nosource/err"
  fresh_work
  local cache="$work/mlx-swift"
  make_exact_checkout "$cache" "file://$UP" "$COMMIT" "$PATCH"
  printf '%s\n' '// developer local edit' >> "$cache/Package.swift"
  local cache_before
  cache_before="$(tree_hash "$cache")"
  mkdir -p "$mirror/Sources"
  printf '%s\n' 'stale' > "$mirror/Sources/stale.swift"
  call_mirror "$T/st/mirror-nonexact" "$work" "$PKG_SRC" mlx-swift "$COMMIT" "$PATCH"
  assert_eq "non-exact cache source return code" "1" "$(cat "$T/st/mirror-nonexact/rc")"
  assert_eq "non-exact cache source prints nothing on stdout" "" "$(cat "$T/st/mirror-nonexact/out")"
  assert_nonempty_file "non-exact cache source prints an error on stderr" "$T/st/mirror-nonexact/err"
  assert_eq "failed mirror leaves a non-exact cache unchanged" "$cache_before" "$(tree_hash "$cache")"
}

case_run_sh_hooks_checkout_tests() {
  assert_exists "engine tests runner exists" "$RUN_SH"
  local hook_line
  local harness_line
  local success_line
  hook_line="$(grep -nF 'bash "$ROOT/engine/tests/build-helper-checkout-tests.sh"' "$RUN_SH" | head -n 1 | cut -d: -f1 || true)"
  harness_line="$(grep -nF 'PCM2TEXT_ENGINE_ROOT="$ROOT/engine" "$OUT" "$@"' "$RUN_SH" | head -n 1 | cut -d: -f1 || true)"
  success_line="$(grep -nF 'All engine offline tests passed' "$RUN_SH" | head -n 1 | cut -d: -f1 || true)"
  if [ -z "$hook_line" ]; then
    fail_msg "engine/tests/run.sh does not invoke the checkout tests with bash and the repository root"
  fi
  if [ -z "$harness_line" ]; then
    fail_msg "engine/tests/run.sh Swift suite invocation line not found"
  fi
  if [ -z "$success_line" ]; then
    fail_msg "engine/tests/run.sh success line not found"
  fi
  if [ "$hook_line" -le "$harness_line" ]; then
    fail_msg "checkout tests run before the Swift suites (hook line $hook_line, swift line $harness_line)"
  fi
  if [ "$hook_line" -ge "$success_line" ]; then
    fail_msg "checkout tests run after the success line (hook line $hook_line, success line $success_line)"
  fi
}

case_main_anchor_mlx_dir() {
  load_main_lines
  assert_eq "main assigns the checkout directory selected by ensure_pinned_checkout once" \
    "1" "$(main_line_count 'mlx_dir="$CHECKOUT_USED_DIR"')"
  local mlx_line
  local checks_line
  mlx_line="$(main_line_first_number 'mlx_dir="$CHECKOUT_USED_DIR"')"
  checks_line="$(main_line_first_number '"$mlx_dir/Package.swift"')"
  assert_ne "manifest check anchor line number" "" "$checks_line"
  if [ "$mlx_line" -ge "$checks_line" ]; then
    fail_msg "mlx_dir must be assigned before the manifest checks (assigned at line $mlx_line, first check at line $checks_line)"
  fi
}

case_main_anchor_manifest_checks() {
  load_main_lines
  local checks
  checks="$(printf '%s\n' "$MAIN_LINES" | grep -F 'Package.swift' | grep -F 'grep' || true)"
  assert_eq "main has three manifest checks reading Package.swift" "3" \
    "$(printf '%s\n' "$checks" | grep -c . || true)"
  assert_eq "manifest checksum check reads the selected checkout" "1" \
    "$(main_line_count 'grep -qF "$CMLX_SHA256" "$mlx_dir/Package.swift"')"
  assert_eq "manifest binary target check reads the selected checkout" "1" \
    "$(main_line_count "grep -qF 'Target.binaryTarget(' \"\$mlx_dir/Package.swift\"")"
  assert_eq "manifest remote archive check reads the selected checkout" "1" \
    "$(main_line_count 'if grep -qF "$MLX_SWIFT_REMOTE_CMLX_URL" "$mlx_dir/Package.swift"; then')"
  local other_paths
  other_paths="$(printf '%s\n' "$checks" | grep -vF '"$mlx_dir/Package.swift"' || true)"
  assert_eq "every manifest check reads the selected checkout" "" "$other_paths"
}

case_main_anchor_package_selection() {
  load_main_lines
  assert_eq "main defaults the package path to the engine directory once" "1" \
    "$(main_line_count 'pkg="$engine"')"
  assert_eq "main assigns the clean package mirror from the engine source once" "1" \
    "$(main_line_count 'pkg="$(prepare_clean_package_mirror "$work" "$engine"')"
  assert_eq "main assigns the package path in exactly two places" "2" \
    "$(printf '%s\n' "$MAIN_LINES" | awk -F '\t' '$2 ~ /^[ \t]*pkg=/ { n++ } END { print n + 0 }')"
  local default_line
  local if_line
  local fi_line
  local mirror_line
  default_line="$(main_line_first_number 'pkg="$engine"')"
  if_line="$(main_line_first_number 'if [ "$drifted" = "1" ]; then')"
  assert_ne "main has a drift branch guarded by the drifted flag" "" "$if_line"
  if [ "$default_line" -ge "$if_line" ]; then
    fail_msg "the default package path must be assigned before the drift branch (default at line $default_line, branch at line $if_line)"
  fi
  fi_line="$(printf '%s\n' "$MAIN_LINES" | awk -F '\t' -v start="$if_line" '
    ($1 + 0) > (start + 0) && $2 ~ /^[ \t]*fi[ \t]*$/ { print $1; exit }
  ')"
  assert_ne "the drift branch has a closing fi" "" "$fi_line"
  mirror_line="$(main_line_first_number 'pkg="$(prepare_clean_package_mirror "$work" "$engine"')"
  if [ "$mirror_line" -le "$if_line" ] || [ "$mirror_line" -ge "$fi_line" ]; then
    fail_msg "prepare_clean_package_mirror must be assigned inside the drift branch (branch lines $if_line..$fi_line, mirror at line $mirror_line)"
  fi
}

case_main_anchor_swift_build_calls() {
  load_main_lines
  local builds
  builds="$(printf '%s\n' "$MAIN_LINES" | grep -F -- 'swift build -c release' || true)"
  assert_eq "main has two swift build calls" "2" \
    "$(printf '%s\n' "$builds" | grep -c . || true)"
  assert_eq "both swift build calls select the package variable" "2" \
    "$(printf '%s\n' "$builds" | grep -cF -- '--package-path "$pkg"' || true)"
  assert_eq "both swift build calls select the work scratch path" "2" \
    "$(printf '%s\n' "$builds" | grep -cF -- '--scratch-path "$work/spm"' || true)"
  assert_eq "main has exactly two package-path options" "2" \
    "$(main_occurrences '--package-path')"
  assert_eq "every package-path option selects the package variable" "2" \
    "$(main_occurrences '--package-path "$pkg"')"
  assert_eq "main has exactly two scratch-path options" "2" \
    "$(main_occurrences '--scratch-path')"
  assert_eq "every scratch-path option selects the work scratch directory" "2" \
    "$(main_occurrences '--scratch-path "$work/spm"')"
  local first_build
  local default_line
  first_build="$(main_line_first_number 'swift build -c release')"
  default_line="$(main_line_first_number 'pkg="$engine"')"
  assert_ne "default package anchor line number" "" "$default_line"
  if [ "$first_build" -le "$default_line" ]; then
    fail_msg "swift build calls must follow the package selection (build at line $first_build, selection at line $default_line)"
  fi
}

# The drift flag that selects the package mirror must come from the checkouts:
# it starts as the verdict of the first checkout, read after that call and
# before the second one, and the second checkout can only raise it.
case_main_anchor_drifted_derivation() {
  load_main_lines
  local first_checkout
  local second_checkout
  local flag_line
  local raise_line
  local branch_line
  local branch_close
  local elses
  first_checkout="$(main_line_first_number 'ensure_pinned_checkout "$work/mlx-swift"')"
  second_checkout="$(main_line_first_number 'ensure_pinned_checkout "$work/mlx-audio-swift"')"
  assert_ne "first checkout anchor line number" "" "$first_checkout"
  assert_ne "second checkout anchor line number" "" "$second_checkout"
  assert_eq "main reads the drift verdict of the first checkout once" "1" \
    "$(main_line_count 'drifted="$CHECKOUT_DRIFTED"')"
  flag_line="$(main_line_first_number 'drifted="$CHECKOUT_DRIFTED"')"
  assert_ne "drift verdict line number" "" "$flag_line"
  if [ "$flag_line" -le "$first_checkout" ] || [ "$flag_line" -ge "$second_checkout" ]; then
    fail_msg "the drift verdict must be read after the first checkout and before the second one (first checkout at line $first_checkout, verdict at line $flag_line, second checkout at line $second_checkout)"
  fi
  assert_eq "main raises the drift flag for the second checkout once" "1" \
    "$(main_line_count 'if [ "$CHECKOUT_DRIFTED" = "1" ]; then')"
  raise_line="$(main_line_first_number 'if [ "$CHECKOUT_DRIFTED" = "1" ]; then')"
  assert_ne "second checkout drift branch line number" "" "$raise_line"
  if [ "$raise_line" -le "$second_checkout" ]; then
    fail_msg "the drift branch of the second checkout must follow that checkout (checkout at line $second_checkout, branch at line $raise_line)"
  fi
  assert_eq "the second checkout drift branch sets the flag" "drifted=1" \
    "$(main_line_text_after "$raise_line" 1)"
  assert_eq "the second checkout drift branch closes right after setting the flag" "fi" \
    "$(main_line_text_after "$raise_line" 2)"
  assert_eq "main assigns the drift flag in exactly two places" "2" \
    "$(printf '%s\n' "$MAIN_LINES" | awk -F '\t' '$2 ~ /^[ \t]*drifted=/ { n++ } END { print n + 0 }')"
  branch_line="$(main_line_first_number 'if [ "$drifted" = "1" ]; then')"
  assert_ne "drift flag branch line number" "" "$branch_line"
  if [ "$branch_line" -le "$raise_line" ]; then
    fail_msg "the package selection must read the drift flag after both checkouts set it (flag raised at line $raise_line, branch at line $branch_line)"
  fi
  branch_close="$(printf '%s\n' "$MAIN_LINES" | awk -F '\t' -v start="$branch_line" '
    ($1 + 0) > (start + 0) && $2 ~ /^[ \t]*fi[ \t]*$/ { print $1; exit }
  ')"
  assert_ne "the package selection branch has a closing fi" "" "$branch_close"
  elses="$(printf '%s\n' "$MAIN_LINES" | awk -F '\t' -v a="$branch_line" -v b="$branch_close" '
    ($1 + 0) > (a + 0) && ($1 + 0) < (b + 0) {
      text = $2
      gsub(/^[ \t]+|[ \t]+$/, "", text)
      if (text == "else") print $1
    }
  ')"
  assert_eq "the package selection branch has no else arm" "" "$elses"
}

# ---------------------------------------------------------------------------
# Runner
# ---------------------------------------------------------------------------

TESTS_PASSED=0
TESTS_FAILED=0

run_test() { # <name> <function>
  local name="$1"
  local fn="$2"
  local rc=0
  printf 'TEST: %s\n' "$name"
  ( set -e; "$fn" )
  rc=$?
  if [ "$rc" -eq 0 ]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf 'PASS: %s\n' "$name"
  else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf 'FAIL: %s\n' "$name"
  fi
}

run_test "sourcing the build script defines the checkout helpers without running main" \
  case_sourcing_defines_helpers
run_test "ensure_pinned_checkout clones a missing checkout at the pinned commit and applies the patch" \
  case_clone_missing_checkout
run_test "ensure_pinned_checkout treats an exact checkout as a silent cache hit and leaves it untouched" \
  case_cache_hit_untouched
run_test "ensure_pinned_checkout applies the patch in place to a pristine unpatched checkout" \
  case_pristine_unpatched_applied_in_place
run_test "ensure_pinned_checkout treats an unpatched checkout with a developer edit as drift" \
  case_unpatched_with_developer_edit_is_drift
run_test "ensure_pinned_checkout keeps an extra change in Package.swift and selects a clean checkout" \
  case_drift_extra_change_in_patched_file
run_test "ensure_pinned_checkout keeps an extra change in an untouched tracked file and selects a clean checkout" \
  case_drift_extra_change_in_untouched_file
run_test "ensure_pinned_checkout keeps an extra untracked source file and selects a clean checkout" \
  case_drift_extra_untracked_source_file
run_test "ensure_pinned_checkout keeps an ignored file and selects a clean checkout" \
  case_drift_ignored_file
run_test "ensure_pinned_checkout keeps a checkout at a wrong commit and selects a clean checkout" \
  case_drift_wrong_commit
run_test "ensure_pinned_checkout keeps a non-git directory inside an outer repository and selects a clean checkout" \
  case_drift_non_git_dir_inside_outer_repo
run_test "ensure_pinned_checkout fails when a forward patch leaves a difference" \
  case_forward_patch_leaving_difference_fails
run_test "ensure_pinned_checkout fails and removes the directory when the clone fails" \
  case_clone_failure_removes_dir
run_test "checkout_expected_tree prints the expected tree id without writing into the checkout" \
  case_expected_tree_prints_id_without_writing
run_test "checkout_is_exact leaves the checkout directory byte-for-byte unchanged" \
  case_exact_check_leaves_tree_unchanged
run_test "prepare_clean_package_mirror builds a clean package mirror on mixed drift" \
  case_mirror_mixed_drift
run_test "prepare_clean_package_mirror replaces a stale clean checkout with a stray file" \
  case_mirror_replaces_stale_clean_dir_stray_file
run_test "prepare_clean_package_mirror replaces a stale clean checkout with an edited source file" \
  case_mirror_replaces_stale_clean_dir_edited_source
run_test "prepare_clean_package_mirror keeps an exact clean checkout without re-copying" \
  case_mirror_keeps_exact_clean_dir
run_test "prepare_clean_package_mirror fails when a stale clean checkout has no exact source" \
  case_mirror_fails_without_exact_source
run_test "engine/tests/run.sh runs the checkout tests between the Swift suites and the success line" \
  case_run_sh_hooks_checkout_tests
run_test "main() uses the checkout directory selected by ensure_pinned_checkout" \
  case_main_anchor_mlx_dir
run_test "main() manifest checks read the selected mlx-swift checkout" \
  case_main_anchor_manifest_checks
run_test "main() builds the clean package mirror only when a checkout has drifted" \
  case_main_anchor_package_selection
run_test "main() runs both swift build calls against the selected package and work scratch path" \
  case_main_anchor_swift_build_calls
run_test "main() derives the drift flag from both checkouts before selecting the package" \
  case_main_anchor_drifted_derivation

printf '\nbuild-helper checkout tests: %s passed, %s failed\n' "$TESTS_PASSED" "$TESTS_FAILED"
if [ "$TESTS_FAILED" -ne 0 ]; then
  exit 1
fi
exit 0
