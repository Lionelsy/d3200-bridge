#!/usr/bin/env bash
# Publish-snapshot gate: build and test exactly what a stranger would clone.
#
# Two snapshot modes:
#   * default       materialises HEAD + working tree + untracked files, minus
#                   only the repository's own .gitignore rules (never a
#                   user-level core.excludesFile or .git/info/exclude),
#                   through a temporary index. It never touches the real
#                   index, the refs or the working tree.
#   * --head-only   materialises the committed HEAD tree only with
#                   `git archive HEAD`. That is what a plain clone checks out;
#                   uncommitted and untracked paths are ignored with a warning
#                   and must be committed before the gate can sign them off.
#                   The real index is fingerprinted before and after.
#
# The snapshot then goes through the documented build path: pub get, analyze,
# the full test suite (fresh TMPDIR), a debug macOS build, the standalone
# bridge compile + marker check, the driver build and (unless skipped) the
# one-click installer build. The installer file name comes from
# packaging/product.env (INSTALLER_NAME), never from a hardcoded product name.
#
# Its job is to catch a project that only works on the author's machine: a
# file that was never tracked, a dependency on an ignored build product, a
# script with a hardcoded home directory.
#
# Hygiene inventory: absolute-home-path, os-cruft, credential-shaped content
# and names, model weight/binary files (*.gguf, *.bin, *.safetensors, *.onnx)
# and files over 1 MiB. Model weight/binary files are forbidden unconditionally:
# they are never allowlistable and fail the hygiene stage even without
# --strict-hygiene, whether they sit in the snapshot tree or in the real git
# index. Only file names are printed, never content.
# Findings can be suppressed only by packaging/hygiene-allowlist.txt, one
# TAB-separated `category<TAB>path<TAB>reason` per line. Matching is exact on
# category + path; wildcards, absolute paths, directory entries (including
# dot segments and paths that exist as directories) and credential-shaped
# categories are rejected, and a missing or malformed allowlist fails the
# gate (a snapshot can never pass with the allowlist silently absent). The
# dynamic size of a large-file finding is not part of the key.
#
# It never installs anything, never uses sudo, never writes
# /Library/Audio/Plug-Ins/HAL, and never starts the helper or the app.
#
# Usage:
#   ./packaging/verify-publish-snapshot.sh [--keep] [--skip-heavy]
#                                          [--skip-installer] [--offline]
#                                          [--strict-hygiene] [--head-only]
#                                          [--hygiene-only] [--allow-untracked]
#
#   --keep             leave the snapshot directory behind (always kept when
#                      a stage fails)
#   --skip-heavy       skip the debug build, the driver build and the installer
#   --skip-installer   skip only the installer build
#   --offline          never fall back to a network `flutter pub get`
#   --strict-hygiene   fail when a hygiene finding is not allowlisted
#   --head-only        verify the committed HEAD tree only (git archive HEAD)
#   --hygiene-only     materialise the snapshot and run only the hygiene
#                      inventory; skip dependency, test and build stages
#   --allow-untracked  default mode only: keep going when the publish-as-is
#                      tree contains paths that are not in HEAD. This is a
#                      development convenience, never a publication sign-off.
#
# Default mode fails when the publish-as-is tree has paths that are not in
# HEAD (untracked or ignored-but-not-excluded files) and lists them; use
# --head-only for the only sign-off mode that matches a plain clone.
#
# Exit 0 only when every required stage passed.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KEEP=0
SKIP_HEAVY=0
SKIP_INSTALLER=0
OFFLINE=0
STRICT_HYGIENE=0
HEAD_ONLY=0
HYGIENE_ONLY=0
ALLOW_UNTRACKED=0
for arg in "$@"; do
  case "$arg" in
    --keep) KEEP=1 ;;
    --skip-heavy) SKIP_HEAVY=1 ;;
    --skip-installer) SKIP_INSTALLER=1 ;;
    --offline) OFFLINE=1 ;;
    --strict-hygiene) STRICT_HYGIENE=1 ;;
    --head-only) HEAD_ONLY=1 ;;
    --hygiene-only) HYGIENE_ONLY=1 ;;
    --allow-untracked) ALLOW_UNTRACKED=1 ;;
    -h|--help) sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done
if [ "$ALLOW_UNTRACKED" -eq 1 ] && [ "$HEAD_ONLY" -eq 1 ]; then
  echo "--allow-untracked is only meaningful in the default snapshot mode (--head-only already ignores untracked paths)" >&2
  exit 2
fi

fail() { echo "ERROR: $*" >&2; exit 1; }
stage() { printf '\n==> %s\n' "$1"; }
need() {
  command -v "$1" >/dev/null 2>&1 || fail "missing required command: $1"
}

need git
need tar
need shasum
# A parent repository must not count: a ZIP export unpacked inside another
# checkout would otherwise "pass" against its parent's committed subtree.
top="$(git -C "$ROOT" rev-parse --show-toplevel 2>/dev/null || true)"
root_real="$(cd "$ROOT" && pwd -P)"
if [ -z "$top" ] || [ "$(cd "$top" 2>/dev/null && pwd -P)" != "$root_real" ]; then
  fail "no git repository at $ROOT: this gate materialises the published tree with git, and a parent repository does not count. A ZIP export has no .git (and --head-only needs one); use the documented build/test steps in docs/contributing/verification.md instead."
fi
if [ "$HYGIENE_ONLY" -eq 0 ]; then
  need flutter
  if [ "$SKIP_HEAVY" -eq 0 ]; then
    for tool in xcodebuild swiftc strings codesign; do need "$tool"; done
    if [ "$SKIP_INSTALLER" -eq 0 ]; then
      for tool in pkgbuild productbuild; do need "$tool"; done
    fi
  fi
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/soundcore-publish-snapshot.XXXXXX")"
SNAP="$WORK/repo"
IDX="$WORK/index"
mkdir -p "$SNAP" "$WORK/tmp" "$WORK/bin"
cleanup() {
  if [ "$KEEP" -eq 1 ]; then
    echo "snapshot kept at $WORK"
  else
    rm -rf "$WORK"
  fi
}
trap cleanup EXIT

# The real index must come out byte-identical: every git write goes through
# GIT_INDEX_FILE below. (Another process may touch it meanwhile; that is only
# worth a warning, the gate itself never opens it for writing.)
REAL_INDEX="$(git -C "$ROOT" rev-parse --git-path index)"
case "$REAL_INDEX" in /*) ;; *) REAL_INDEX="$ROOT/$REAL_INDEX" ;; esac
index_fingerprint() {
  if [ -f "$REAL_INDEX" ]; then shasum -a 256 "$REAL_INDEX" | cut -d' ' -f1; else echo none; fi
}
INDEX_BEFORE="$(index_fingerprint)"

FAILED=""
run_stage() { # <label> <stage function>
  stage "$1"
  # errexit is suspended inside an `if` condition, so every stage function
  # propagates its own failures with an explicit `|| return 1`.
  if "$2"; then
    echo "    PASS  $1"
  else
    echo "    FAIL  $1" >&2
    FAILED="$FAILED$1; "
  fi
}

TREE_FILE="$WORK/tree"
VERSION=""

# stt_removal_adversarial_test.dart runs `git diff HEAD -- <two audio-path files>` and
# expects exit 0. A bare export has no .git, so that test would fail with
# "not a git repository" -- an artefact of the snapshot, not something a
# stranger sees (a clone has .git). Give the snapshot a throwaway repository
# whose HEAD is exactly the exported tree, so the test runs its real assertion
# (a clean diff) instead of a git-not-found error. `-f` is required because
# tracked-but-ignored files such as dist/SHA256SUMS are present in the export.
make_snapshot_repo() {
  (
    cd "$SNAP" || exit 1
    git init -q || exit 1
    # core.excludesFile=/dev/null keeps a user-level global ignore file from
    # leaving the snapshot repo dirty.
    git -c core.excludesFile=/dev/null add -A -f -- . || exit 1
    git -c user.name="publish snapshot" -c user.email="publish-snapshot@invalid" \
        -c commit.gpgsign=false -c core.excludesFile=/dev/null -c gc.auto=0 \
        commit -q --no-verify -m "publish snapshot" || exit 1
    if [ -n "$(git -c core.excludesFile=/dev/null status --porcelain)" ]; then
      echo "snapshot repository is not clean after the snapshot commit" >&2
      exit 1
    fi
  )
}

# `git add -A` in the real repository also honours `.git/info/exclude` and a
# user-level `core.excludesFile`; either can hide an untracked file from the
# publish snapshot, so --strict-hygiene could pass without ever seeing a
# leak. Stage through a throwaway git directory instead: it borrows the real
# object database read-only (objects/info/alternates), carries the HEAD
# commit directly, and has an empty info/exclude. Only the worktree
# .gitignore files remain as exclude rules; every git call below also forces
# core.excludesFile=/dev/null.
STAGE_GITDIR="$WORK/stage-gitdir"
prepare_stage_gitdir() {
  local commit objects
  commit="$(git -C "$ROOT" rev-parse HEAD)" || return 1
  objects="$(git -C "$ROOT" rev-parse --git-path objects)" || return 1
  case "$objects" in /*) ;; *) objects="$ROOT/$objects" ;; esac
  [ -d "$objects" ] || {
    echo "cannot locate the object database at $objects" >&2
    return 1
  }
  mkdir -p "$STAGE_GITDIR/objects/info" "$STAGE_GITDIR/info" "$STAGE_GITDIR/refs" || return 1
  printf '[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = false\n' \
    > "$STAGE_GITDIR/config" || return 1
  printf '%s\n' "$objects" > "$STAGE_GITDIR/objects/info/alternates" || return 1
  printf '%s\n' "$commit" > "$STAGE_GITDIR/HEAD" || return 1
  : > "$STAGE_GITDIR/info/exclude" || return 1
}

stage_snapshot() {
  local tree tracked published materialised dirty
  # An empty marker means "no complete snapshot": later stages only run when
  # this file is non-empty.
  : > "$TREE_FILE"
  if [ "$HEAD_ONLY" -eq 1 ]; then
    # `git status` normally refreshes the real index as a side effect; the
    # opt-out keeps this read-only, as the header promises.
    dirty="$(GIT_OPTIONAL_LOCKS=0 git -C "$ROOT" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
    if [ "$dirty" -ne 0 ]; then
      echo "    WARN  --head-only verifies HEAD only: $dirty working-tree path(s) are ignored" >&2
      GIT_OPTIONAL_LOCKS=0 git -C "$ROOT" status --porcelain | head -10 | sed 's/^/          /' >&2
      if [ "$dirty" -gt 10 ]; then echo "          ... $((dirty - 10)) more" >&2; fi
      echo "    WARN  commit them before treating this run as a publication sign-off" >&2
    fi
    # `git archive HEAD` is the export a clone/ZIP download starts from. It
    # reads the commit directly and never needs a checked-out index.
    ( cd "$ROOT" && git archive --format=tar HEAD ) | tar -x -C "$SNAP" || return 1
    tree="$(git -C "$ROOT" log -1 --format=%H)"
    printf '%s\n' "$tree" > "$TREE_FILE"
    tracked="$(git -C "$ROOT" ls-tree -r --name-only HEAD | wc -l | tr -d ' ')"
    published="$tracked"
    materialised="$(find "$SNAP" \( -type f -o -type l \) | wc -l | tr -d ' ')"
    echo "    HEAD: $tree (committed tree only)"
    echo "    paths in HEAD:                  $tracked"
    echo "    files materialised:              $materialised"
    echo "    size: $(du -sh "$SNAP" | cut -f1)"
    [ -n "$tree" ] || return 1
    [ "$published" = "$materialised" ] || {
      echo "materialised file count differs from the HEAD tree" >&2
      return 1
    }
  else
    prepare_stage_gitdir || { : > "$TREE_FILE"; return 1; }
    (
      cd "$ROOT"
      export GIT_DIR="$STAGE_GITDIR" GIT_WORK_TREE="$ROOT" GIT_INDEX_FILE="$IDX"
      unset GIT_COMMON_DIR 2>/dev/null || true
      git -c core.excludesFile=/dev/null read-tree HEAD || exit 1
      # What a "publish everything as-is" would stage: tracked changes plus
      # untracked files, minus only the worktree .gitignore rules. The staging
      # gitdir has an empty info/exclude and core.excludesFile is /dev/null,
      # so the real .git/info/exclude and any user-level exclude file cannot
      # hide a path from the snapshot.
      if ! git -c core.excludesFile=/dev/null add -A -- . ':(exclude).git' \
          >"$WORK/git-add.log" 2>&1; then
        cat "$WORK/git-add.log" >&2
        exit 1
      fi
      git -c core.excludesFile=/dev/null write-tree > "$TREE_FILE" || exit 1
      git -c core.excludesFile=/dev/null checkout-index --all --force \
        --prefix="$SNAP/" || exit 1
    ) || { : > "$TREE_FILE"; return 1; }
    tree="$(cat "$TREE_FILE")"
    tracked="$(git -C "$ROOT" ls-files | wc -l | tr -d ' ')"
    published="$(GIT_INDEX_FILE="$IDX" git -C "$ROOT" ls-files | wc -l | tr -d ' ')"
    materialised="$(find "$SNAP" \( -type f -o -type l \) | wc -l | tr -d ' ')"
    echo "    tree: $tree"
    echo "    paths git tracks today:        $tracked"
    echo "    paths a publish-as-is contains: $published"
    echo "    files materialised:              $materialised"
    echo "    size: $(du -sh "$SNAP" | cut -f1)"
    [ -n "$tree" ] || return 1
    [ "$published" = "$materialised" ] || {
      echo "materialised file count differs from the publish tree" >&2
      return 1
    }
    # Collection difference against HEAD: paths this tree would publish that
    # a plain clone would not contain. On a maintainer machine those are the
    # private files excluded only through .git/info/exclude. Publishing them
    # would leak them, so the default mode refuses unless the caller opts in.
    tracked_paths="$WORK/tracked.paths"
    published_paths="$WORK/published.paths"
    git -C "$ROOT" ls-tree -r --name-only HEAD | sort > "$tracked_paths" || return 1
    GIT_INDEX_FILE="$IDX" git -C "$ROOT" ls-files | sort > "$published_paths" || return 1
    added="$(comm -13 "$tracked_paths" "$published_paths" || true)"
    added_count=$(printf '%s\n' "$added" | grep -c . || true)
    if [ "$added_count" -gt 0 ]; then
      if [ "$ALLOW_UNTRACKED" -eq 1 ]; then
        echo "    WARN  publish-as-is includes $added_count path(s) that are not in HEAD (--allow-untracked)"
        printf '%s\n' "$added" | head -20 | sed 's/^/          /'
        if [ "$added_count" -gt 20 ]; then
          echo "          ... $((added_count - 20)) more"
        fi
        echo "    WARN  --allow-untracked is a development mode; --head-only is the only publication sign-off"
      else
        echo "    FAIL  publish-as-is includes $added_count path(s) that are not in HEAD:" >&2
        printf '%s\n' "$added" | head -20 | sed 's/^/          /' >&2
        if [ "$added_count" -gt 20 ]; then
          echo "          ... $((added_count - 20)) more" >&2
        fi
        echo "    FAIL  commit them, or rerun with --head-only (the only publication sign-off); --allow-untracked keeps going but cannot sign off" >&2
        : > "$TREE_FILE"
        return 1
      fi
    fi
  fi
  if ! make_snapshot_repo; then
    : > "$TREE_FILE"
    return 1
  fi
}

# Only these categories may be suppressed. A credential-shaped or model-weight
# finding must never be allowlisted; os-cruft is a deletion, not a decision.
HYGIENE_CATEGORIES="absolute-home-path large-file-over-1MiB"
FINDINGS="$WORK/hygiene.tsv"
ALLOWED_KEYS="$WORK/hygiene-allowed.keys"
UNALLOWED="$WORK/hygiene-unallowed.tsv"

record_finding() { # <category> <path> <detail>
  printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$FINDINGS"
}

parse_hygiene_allowlist() { # <file> <keys-out>
  local file="$1" keys="$2" lineno=0 line cat rest path reason
  : > "$keys"
  if [ ! -f "$file" ]; then
    echo "missing hygiene allowlist: ${file#"$SNAP"/} (a snapshot may not pass without it)" >&2
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    case "$line" in
      ''|'#'*) continue ;;
    esac
    case "$line" in
      *$'\t'*$'\t'*) ;;
      *) echo "allowlist:${lineno}: expected category<TAB>path<TAB>reason" >&2; return 1 ;;
    esac
    cat="${line%%$'\t'*}"
    rest="${line#*$'\t'}"
    path="${rest%%$'\t'*}"
    reason="${rest#*$'\t'}"
    case " $HYGIENE_CATEGORIES " in
      *" $cat "*) ;;
      *) echo "allowlist:${lineno}: category '$cat' cannot be allowlisted; only: $HYGIENE_CATEGORIES" >&2; return 1 ;;
    esac
    [ -n "$path" ] || { echo "allowlist:${lineno}: empty path" >&2; return 1; }
    case "$path" in
      /*) echo "allowlist:${lineno}: '$path' is absolute; use a repo-relative file path" >&2; return 1 ;;
      */) echo "allowlist:${lineno}: '$path' is a directory; list exact files" >&2; return 1 ;;
      *'*'*|*'?'*|*'['*|*']'*) echo "allowlist:${lineno}: '$path' uses a wildcard; exact file paths only" >&2; return 1 ;;
      .|..|./*|../*|*/./*|*/../*|*/.|*/..) echo "allowlist:${lineno}: '$path' is not a repo-relative file path (dot segments are not allowed)" >&2; return 1 ;;
    esac
    if [ -d "$SNAP/$path" ]; then
      echo "allowlist:${lineno}: '$path' is a directory; list exact files" >&2
      return 1
    fi
    if [ -z "$reason" ] || [ -z "$(printf '%s' "$reason" | tr -d '[:space:]')" ]; then
      echo "allowlist:${lineno}: missing reason (category, path and reason are mandatory)" >&2
      return 1
    fi
    if printf '%s' "$reason" | grep -qiE '^[[:space:]]*(todo|tbd|pending|unknown|n/a|none)[[:space:]]*$'; then
      echo "allowlist:${lineno}: placeholder reason '$reason' is not a decision" >&2
      return 1
    fi
    if grep -F -x -q -- "$cat"$'\t'"$path" "$keys"; then
      echo "allowlist:${lineno}: duplicate entry for $cat $path" >&2
      return 1
    fi
    printf '%s\t%s\n' "$cat" "$path" >> "$keys"
  done < "$file"
}

stage_hygiene() {
  local n allowed=0 blocked=0 cat path detail
  local weight_findings weight_list weight_rel
  : > "$FINDINGS"
  while IFS= read -r f; do
    [ -n "$f" ] && record_finding "absolute-home-path" "${f#"$SNAP"/}" "contains an absolute /Users/ path"
  done < <(grep -rIl --exclude-dir=.git -e '/Users/' "$SNAP" || true)
  while IFS= read -r f; do
    [ -n "$f" ] && record_finding "os-cruft" "${f#"$SNAP"/}" "macOS metadata file"
  done < <(find "$SNAP" -path "$SNAP/.git" -prune -o \
    \( -name '.DS_Store' -o -name '._*' \) -print || true)
  while IFS= read -r f; do
    [ -n "$f" ] && record_finding "credential-shaped-content" "${f#"$SNAP"/}" \
      "matches a credential-shaped pattern (content not printed)"
  done < <(grep -rIlE --exclude-dir=.git \
    '(-----BEGIN [A-Z ]*PRIVATE KEY-----|ghp_[A-Za-z0-9]{30,}|AKIA[0-9A-Z]{16}|sk-[A-Za-z0-9]{32,})' \
    "$SNAP" || true)
  while IFS= read -r f; do
    [ -n "$f" ] && record_finding "credential-shaped-name" "${f#"$SNAP"/}" "credential-shaped file name"
  done < <(find "$SNAP" -path "$SNAP/.git" -prune -o \
    \( -name '.env' -o -name '.env.*' -o -name '*.pem' -o -name '*.p12' \
      -o -name '*.mobileprovision' -o -name 'id_rsa*' \) -print || true)
  # Model weights and binary model files must never be tracked or published.
  # Match only the trailing extension so text, scripts and fixtures whose
  # names merely mention a weight (e.g. model.bin.txt) are untouched.
  weight_list=""
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    weight_rel="${f#"$SNAP"/}"
    record_finding "model-weight-file" "$weight_rel" \
      "model weight/binary file must never be tracked or published"
    weight_list="$weight_list$weight_rel"$'\n'
  done < <(find "$SNAP" -path "$SNAP/.git" -prune -o \
    \( -type f -o -type l \) \
    \( -iname '*.gguf' -o -iname '*.bin' -o -iname '*.safetensors' -o -iname '*.onnx' \) -print || true)
  # The publish snapshot can drop a working-tree deletion while the repository
  # still tracks the weight in HEAD/index, so scan the real index as well.
  if git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    while IFS= read -r weight_rel; do
      [ -n "$weight_rel" ] || continue
      if printf '%s' "$weight_list" | grep -Fx -- "$weight_rel" >/dev/null; then
        continue
      fi
      record_finding "model-weight-file" "$weight_rel" \
        "tracked file has a forbidden model-weight extension"
      weight_list="$weight_list$weight_rel"$'\n'
    done < <(git -C "$ROOT" ls-files | grep -Ei '\.(gguf|bin|safetensors|onnx)$' || true)
  fi
  while IFS= read -r f; do
    [ -n "$f" ] && record_finding "large-file-over-1MiB" "${f#"$SNAP"/}" "$(du -h "$f" | cut -f1)"
  done < <(find "$SNAP" -path "$SNAP/.git" -prune -o -type f -size +1M -print | sort || true)

  n="$(wc -l < "$FINDINGS" | tr -d ' ')"
  weight_findings="$(awk -F'\t' '$1 == "model-weight-file" { c++ } END { print c + 0 }' "$FINDINGS")"
  echo "    $n hygiene finding(s); file names only, never their content"

  parse_hygiene_allowlist "$SNAP/packaging/hygiene-allowlist.txt" "$ALLOWED_KEYS" || return 1

  : > "$UNALLOWED"
  while IFS=$'\t' read -r cat path detail; do
    [ -n "$cat" ] || continue
    if grep -F -x -q -- "$cat"$'\t'"$path" "$ALLOWED_KEYS"; then
      allowed=$((allowed + 1))
      echo "    allow  $cat  $path"
    else
      blocked=$((blocked + 1))
      printf '%s\t%s\t%s\n' "$cat" "$path" "$detail" >> "$UNALLOWED"
    fi
  done < "$FINDINGS"
  echo "    allowlisted: $allowed; not allowlisted: $blocked"
  if [ "$blocked" -gt 0 ]; then
    echo "    not allowlisted (these fail --strict-hygiene):"
    head -80 "$UNALLOWED" | while IFS=$'\t' read -r cat path detail; do
      printf '      %-26s %s (%s)\n' "$cat" "$path" "$detail"
    done
    if [ "$blocked" -gt 80 ]; then echo "      ... $((blocked - 80)) more" >&2; fi
  fi
  # Weight files are a hard failure even without --strict-hygiene and cannot
  # be suppressed by the allowlist.
  if [ "$weight_findings" -gt 0 ]; then
    echo "    FAIL  $weight_findings model weight/binary file(s) found in the publish tree or git index:" >&2
    awk -F'\t' '$1 == "model-weight-file" { print "      " $2 " (" $3 ")" }' "$FINDINGS" >&2
    echo "    FAIL  remove them from the repository: *.gguf, *.bin, *.safetensors and *.onnx must never be tracked or published" >&2
    return 1
  fi
  if [ "$STRICT_HYGIENE" -eq 1 ] && [ "$blocked" -ne 0 ]; then return 1; fi
  return 0
}

stage_pub_get() {
  if [ "$OFFLINE" -eq 1 ]; then
    (cd "$SNAP/soundcore-manager" && flutter pub get --offline) || return 1
    return 0
  fi
  # Offline first because it is hermetic; the network is the fallback a
  # stranger with an empty pub cache would take.
  (cd "$SNAP/soundcore-manager" && flutter pub get --offline) \
    || (cd "$SNAP/soundcore-manager" && flutter pub get) \
    || return 1
}

stage_analyze() {
  (cd "$SNAP/soundcore-manager" && flutter analyze) || return 1
}

stage_test() {
  # Same contract as packaging/verify-offline.sh: a fresh TMPDIR makes any
  # shared systemTemp/AnkerRecorder write visible, and the suite runs at its
  # default concurrency so cross-file races stay visible too.
  local d13="$WORK/tmp"
  local status=0
  (cd "$SNAP/soundcore-manager" && TMPDIR="$d13" flutter test) || status=$?
  if [ -e "$d13/AnkerRecorder" ]; then
    echo "D13 gate failed: flutter test wrote to the shared temp root" >&2
    find "$d13/AnkerRecorder" -maxdepth 3 >&2 || true
    return 1
  fi
  [ "$status" -eq 0 ] || return 1
}

stage_debug_build() {
  # A fresh checkout has no macos/Pods: this is the step that runs pod install.
  (cd "$SNAP/soundcore-manager" && flutter build macos --debug) || return 1
}

stage_bridge() {
  local bin="$WORK/bin/pcm2blackhole" bridge_strings
  (cd "$SNAP/bridge" && swiftc -swift-version 5 -o "$bin" \
    main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift \
    -framework AVFoundation -framework CoreAudio) || return 1
  bridge_strings="$(strings -a "$bin")"
  printf '%s' "$bridge_strings" | grep -F -- '--parent-pid' >/dev/null || {
    echo "bridge binary is missing the --parent-pid marker" >&2
    return 1
  }
  printf '%s' "$bridge_strings" | grep -F -- 'engine restart succeeded' >/dev/null || {
    echo "bridge binary is missing the 'engine restart succeeded' recovery log" >&2
    return 1
  }
  printf '%s' "$bridge_strings" | grep -F -- '--monitor-idle-sleep' >/dev/null || {
    echo "bridge binary is missing the --monitor-idle-sleep marker" >&2
    return 1
  }
}

read_version() {
  VERSION="$(sed -n 's/^version:[[:space:]]*\([0-9][0-9A-Za-z.-]*\)+.*/\1/p' \
    "$SNAP/soundcore-manager/pubspec.yaml" | head -1)"
  [ -n "$VERSION" ] || { echo "could not read the app version from pubspec.yaml" >&2; return 1; }
  echo "    VERSION=$VERSION (read from pubspec.yaml)"
}

read_product_value() { # <product.env> <variable name>; prints the value
  local f="$1" key="$2" line value
  [ -f "$f" ] || { echo "missing packaging/product.env ($key contract)" >&2; return 1; }
  line="$(grep -E "^[[:space:]]*(export[[:space:]]+)?${key}[[:space:]]*=" "$f" | tail -1 || true)"
  [ -n "$line" ] || { echo "$key is not set in packaging/product.env" >&2; return 1; }
  value="${line#*=}"
  value="$(printf '%s' "$value" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  case "$value" in
    \"*\") value="${value#\"}"; value="${value%\"}" ;;
    \'*\') value="${value#\'}"; value="${value%\'}" ;;
  esac
  case "$value" in
    ''|*/*|.|..) echo "$key in packaging/product.env is not a plain file name: '$value'" >&2; return 1 ;;
  esac
  printf '%s\n' "$value"
}

read_installer_name() { # <product.env>; prints INSTALLER_NAME
  read_product_value "$1" INSTALLER_NAME
}

read_driver_name() { # <product.env>; prints DRIVER_NAME
  read_product_value "$1" DRIVER_NAME
}

stage_driver() {
  # build-driver.sh quarantines stale artifacts in dist/ and writes only under
  # the snapshot's dist/ and build-packaging-r4/.
  local drv
  drv="$(read_driver_name "$SNAP/packaging/product.env")" || return 1
  read_version || return 1
  (cd "$SNAP" && VERSION="$VERSION" ./packaging/build-driver.sh) || return 1
  [ -d "$SNAP/dist/r4/$drv" ] || {
    echo "driver bundle missing: dist/r4/$drv (DRIVER_NAME from packaging/product.env)" >&2
    return 1
  }
}

stage_installer() {
  local name pkg helper_swift nums major minor
  name="$(read_installer_name "$SNAP/packaging/product.env")" || return 1
  pkg="$SNAP/dist/$name"
  read_version || return 1
  # Flutter uses the active default toolchain. Only build-installer's Swift MLX
  # helper build receives PCM2TEXT_HELPER_TOOLCHAIN when a caller sets it (CI
  # dispatches from macos-15, whose default Xcode is older than Swift 6.3).
  (cd "$SNAP/soundcore-manager" && flutter build macos --release) || return 1
  if [ -n "${PCM2TEXT_HELPER_TOOLCHAIN:-}" ]; then
    helper_swift="$(DEVELOPER_DIR="$PCM2TEXT_HELPER_TOOLCHAIN" swift --version 2>&1)" || {
      echo "cannot run Swift with helper toolchain: $PCM2TEXT_HELPER_TOOLCHAIN" >&2
      return 1
    }
    printf '%s\n' "$helper_swift"
    nums="$(printf '%s\n' "$helper_swift" | sed -n -E 's/.*(Apple )?Swift version ([0-9]+)\.([0-9]+).*/\2 \3/p' | head -n 1)"
    if [ -z "$nums" ]; then
      echo "unable to parse helper Swift version (need Swift >= 6.3)" >&2
      return 1
    fi
    read -r major minor <<< "$nums"
    if [ "$major" -lt 6 ] || { [ "$major" -eq 6 ] && [ "$minor" -lt 3 ]; }; then
      echo "Swift >= 6.3 is required for the Swift MLX helper (found ${major}.${minor})" >&2
      return 1
    fi
    (cd "$SNAP" && VERSION="$VERSION" DEVELOPER_DIR="$PCM2TEXT_HELPER_TOOLCHAIN" ./packaging/build-installer.sh) || return 1
  else
    (cd "$SNAP" && VERSION="$VERSION" ./packaging/build-installer.sh) || return 1
  fi
  [ -f "$pkg" ] || {
    echo "installer missing: ${pkg#"$SNAP"/} (INSTALLER_NAME=$name from packaging/product.env)" >&2
    return 1
  }
  echo "    built: $(ls -l "$pkg" | awk '{print $5}') B ($name)"
  (cd "$SNAP/dist" && shasum -a 256 "$name") || return 1
}

run_stage "materialise the publish snapshot" stage_snapshot
if [ -s "$TREE_FILE" ]; then
  run_stage "hygiene inventory of the publish tree" stage_hygiene
  if [ "$HYGIENE_ONLY" -eq 0 ]; then
    run_stage "flutter pub get (snapshot)" stage_pub_get
    run_stage "flutter analyze (snapshot)" stage_analyze
    run_stage "full flutter test (snapshot, fresh TMPDIR)" stage_test
    if [ "$SKIP_HEAVY" -eq 0 ]; then
      run_stage "flutter build macos --debug (snapshot)" stage_debug_build
      run_stage "standalone bridge compile + markers (snapshot)" stage_bridge
      run_stage "driver build (snapshot)" stage_driver
      if [ "$SKIP_INSTALLER" -eq 0 ]; then
        run_stage "one-click installer build (snapshot)" stage_installer
      fi
    fi
  else
    echo "    --hygiene-only: skipping pub get, analyze, test and build stages"
  fi
else
  echo "snapshot was not produced; skipping every later stage" >&2
fi

stage "real git index"
if [ "$(index_fingerprint)" = "$INDEX_BEFORE" ]; then
  echo "    PASS  real git index untouched"
else
  echo "    WARN  the real git index changed while the gate ran (another process touched it)" >&2
fi

printf '\n'
if [ -n "$FAILED" ]; then
  KEEP=1
  echo "RESULT: PUBLISH SNAPSHOT VERIFY FAILED (${FAILED%; })" >&2
  exit 1
fi
echo "RESULT: PUBLISH SNAPSHOT VERIFY PASSED"
