#!/bin/bash
# APP_SRC resolution + --build-app exclusivity test for build-installer.sh
# (R13 B 项).
#
# This test NEVER runs build-installer.sh itself (it really builds an
# installer) and never installs anything. Instead it extracts the REAL
# parsing blocks from the current script with sed and executes only those,
# inside a mktemp stub tree with a controlled ROOT and PWD. Because the
# blocks are lifted from the script body, a refactor that moves or renames
# them fails this test instead of silently testing a stale copy.
#
# Covered (见 usage 与 :25-130 注释承诺):
#   1. APP_SRC unset        -> default Release path, IS_DEFAULT=1
#   2. APP_SRC empty string -> default (same ${VAR:-} semantics as VERSION)
#   3. explicit absolute path that exists    -> used verbatim, IS_DEFAULT=0
#   4. explicit absolute path that is absent -> kept literal, IS_DEFAULT=0
#   5. relative path (existing stub)         -> normalized to $PWD-prefixed
#      absolute path, IS_DEFAULT=0
#   6. relative path that resolves to the default -> IS_DEFAULT=1 (an
#      explicitly exported default path must not be refused by --build-app),
#      exercised both through the exists branch (cd+pwd) and the fallback
#      concatenation branch
#   7. non-default APP_SRC + --build-app  -> exit 2, refuses before any
#      state change (source-order: after arg parsing, before manifest rm)
#   8. default APP_SRC + --build-app      -> passes the exclusivity check
#   9. unset APP_SRC + --build-app        -> passes the exclusivity check
#  10. unknown argument                   -> exit 2
#  11. script order: arg while < exclusivity if < first `rm -f "$MANIFEST"`
#      < the Flutter `--build-app` build step
set -euo pipefail

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/build-installer.sh"
[ -f "$SCRIPT" ] || { echo "build-installer.sh not found: $SCRIPT" >&2; exit 2; }
PACKAGING_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PRODUCT_ENV="$PACKAGING_DIR/product.env"
[ -f "$PRODUCT_ENV" ] || { echo "missing product env: $PRODUCT_ENV" >&2; exit 2; }
# shellcheck disable=SC1090
. "$PRODUCT_ENV"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/app-src-test.XXXXXX")"
# Normalize the double slash a trailing-slash TMPDIR produces in the mktemp
# template: literal concatenation and `cd X && pwd` must agree byte-for-byte
# or the IS_DEFAULT comparison in the extracted block would see two paths.
WORK="$(cd "$WORK" && pwd)"
trap 'rm -rf "$WORK"' EXIT
FAIL=0
CASE_N=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

# ---- Extract the real blocks from the script body --------------------------------
# Anchors are located with grep -F (fixed strings; BSD sed/grep BRE quirks
# around `\$` make in-pattern escaping unreliable), then the blocks are cut
# by line range so what runs here is literally the script's own code.

# <start-line> <end-line> for the first line matching $1 (fixed string),
# closed by the next line equal to $2 (regex anchor like '^done$').
block_range() { # <fixed-start-string> <end-anchor-regex>
  local start end
  start="$(grep -nF -- "$1" "$SCRIPT" | head -1 | cut -d: -f1)"
  [ -n "$start" ] || return 1
  end="$(awk -v s="$start" -v re="$2" 'NR>s && $0 ~ re {print NR; exit}' "$SCRIPT")"
  [ -n "$end" ] || return 1
  sed -n "${start},${end}p" "$SCRIPT"
}

# Block 1: DEFAULT_APP_SRC ... normalization ... IS_DEFAULT (ends before RELEASE_ENT=)
ln_default_start="$(grep -n '^DEFAULT_APP_SRC=' "$SCRIPT" | head -1 | cut -d: -f1)"
ln_release_ent="$(grep -n '^RELEASE_ENT=' "$SCRIPT" | head -1 | cut -d: -f1)"
[ -n "$ln_default_start" ] && [ -n "$ln_release_ent" ] || {
  echo "extraction anchor broken for the APP_SRC block; build-installer.sh was restructured" >&2
  exit 2
}
BLOCK_APP_SRC="$(sed -n "${ln_default_start},$((ln_release_ent - 1))p" "$SCRIPT")"
# Block 2: the argument-parsing while loop
BLOCK_ARGS="$(block_range 'while [ $# -gt 0 ]; do' '^done$' || true)"
# Block 3: the --build-app exclusivity check (if-form)
BLOCK_MUTEX="$(block_range 'if [ "$BUILD_APP" -eq 1 ] && [ "$APP_SRC_IS_DEFAULT" -eq 0 ]; then' '^fi$' || true)"

# Extraction sanity: if the anchors drifted (script restructured), fail loudly
# instead of executing the wrong lines.
if ! printf '%s\n' "$BLOCK_APP_SRC" | grep -q '^DEFAULT_APP_SRC=' \
   || ! printf '%s\n' "$BLOCK_APP_SRC" | grep -q 'APP_SRC_IS_DEFAULT=1'; then
  echo "extraction anchor broken for the APP_SRC block; build-installer.sh was restructured" >&2
  exit 2
fi
if ! printf '%s\n' "$BLOCK_ARGS" | grep -q -- '--build-app) BUILD_APP=1'; then
  echo "extraction anchor broken for the argument block" >&2
  exit 2
fi
if ! printf '%s\n' "$BLOCK_MUTEX" | grep -q 'cannot be combined with an explicit APP_SRC' \
   || ! printf '%s\n' "$BLOCK_MUTEX" | grep -q 'exit 2'; then
  echo "extraction anchor broken for the exclusivity block" >&2
  exit 2
fi

# Safety: the extracted blocks must contain no build/install machinery, so
# this test can never build or install anything by accident.
if printf '%s\n%s\n%s\n' "$BLOCK_APP_SRC" "$BLOCK_ARGS" "$BLOCK_MUTEX" \
   | grep -nE 'pkgbuild|productbuild|flutter|swiftc|codesign|ditto|lsbom|pkgutil|lipo|shasum|rm '; then
  echo "extracted blocks contain build/install commands; refusing to execute" >&2
  exit 2
fi

# ---- Stub tree -------------------------------------------------------------------

FAKE_ROOT="$WORK/fake-root"
mkdir -p "$FAKE_ROOT/stubs" "$FAKE_ROOT/cwd"
STUB_APP="$FAKE_ROOT/stubs/My Pinned.app"          # exists (cd+pwd branch)
mkdir -p "$STUB_APP/Contents"
FAKE_DEFAULT="$FAKE_ROOT/soundcore-manager/build/macos/Build/Products/Release/$APP_NAME"

# ---- Case runner -----------------------------------------------------------------
# stdin: optional case body (e.g. APP_SRC=... lines) run BEFORE the extracted
# APP_SRC block, exactly like an exported APP_SRC. Remaining args go to the
# extracted argument parser. Prints the case script path.
mkcase() {
  local path="$WORK/case-$((CASE_N+=1)).sh"
  {
    echo '#!/bin/bash'
    echo 'set -euo pipefail'
    echo "usage() { :; } # stub: usage output is out of scope here"
    echo "ROOT='$FAKE_ROOT'"
    echo "APP_NAME='$APP_NAME'"
    cat
    printf '%s\n' "$BLOCK_APP_SRC"
    echo 'BUILD_APP=0'
    printf '%s\n' "$BLOCK_ARGS"
    printf '%s\n' "$BLOCK_MUTEX"
    echo 'printf "RESULT APP_SRC=%s IS_DEFAULT=%s BUILD_APP=%s\\n" "${APP_SRC:-}" "${APP_SRC_IS_DEFAULT:-}" "${BUILD_APP:-}"'
    echo 'echo REACHED_AFTER_MUTEX'
  } > "$path"
  printf '%s' "$path"
}

expect_result() { # <desc> <expected RESULT line>
  local desc="$1" expected="$2" out="$3"
  if printf '%s\n' "$out" | grep -qxF "$expected"; then
    ok "$desc"
  else
    bad "$desc — expected: $expected / got: $(printf '%s\n' "$out" | grep '^RESULT' || true)"
  fi
}

# ---- 1/2: unset and empty fall back to the default --------------------------------

p="$(mkcase </dev/null)"
out="$(bash "$p")"
expect_result "1 未设置 APP_SRC → 默认 Release 路径 + IS_DEFAULT=1" \
  "RESULT APP_SRC=$FAKE_DEFAULT IS_DEFAULT=1 BUILD_APP=0" "$out"

p="$(mkcase <<<"APP_SRC=")"
out="$(bash "$p")"
expect_result "2 空串 APP_SRC → 默认（同 VERSION 的 \${VAR:-} 语义）" \
  "RESULT APP_SRC=$FAKE_DEFAULT IS_DEFAULT=1 BUILD_APP=0" "$out"

# ---- 3/4: explicit absolute path ---------------------------------------------------

p="$(mkcase <<<"APP_SRC='$STUB_APP'")"
out="$(bash "$p")"
expect_result "3 显式绝对路径（存在，走 cd+pwd 分支）→ 原样使用 + IS_DEFAULT=0" \
  "RESULT APP_SRC=$STUB_APP IS_DEFAULT=0 BUILD_APP=0" "$out"
printf '%s\n' "$out" | grep -q 'REACHED_AFTER_MUTEX' \
  && ok "3 该路径不被互斥拒绝（无 --build-app）" \
  || bad "3 该路径不被互斥拒绝（无 --build-app）"

p="$(mkcase <<<"APP_SRC='$FAKE_ROOT/nope/None.app'")"
out="$(bash "$p")"
expect_result "4 显式绝对路径（不存在，走拼接分支）→ 字面保留 + IS_DEFAULT=0" \
  "RESULT APP_SRC=$FAKE_ROOT/nope/None.app IS_DEFAULT=0 BUILD_APP=0" "$out"

# ---- 5/6: relative paths ----------------------------------------------------------

# Run from a controlled cwd so $PWD in the normalization is deterministic.
p="$(mkcase <<<"APP_SRC='stubs/My Pinned.app'")"
out="$(cd "$FAKE_ROOT" && bash "$p")"
expect_result "5 相对路径（存在）→ 归一到 \$PWD 前缀的绝对路径 + IS_DEFAULT=0" \
  "RESULT APP_SRC=$STUB_APP IS_DEFAULT=0 BUILD_APP=0" "$out"

# 6a: absent directory -> fallback concatenation still lands on the default.
p="$(mkcase <<<"APP_SRC='soundcore-manager/build/macos/Build/Products/Release/$APP_NAME'")"
out="$(cd "$FAKE_ROOT" && bash "$p")"
expect_result "6a 相对路径解析后==默认（拼接分支）→ IS_DEFAULT=1，不误拒" \
  "RESULT APP_SRC=$FAKE_DEFAULT IS_DEFAULT=1 BUILD_APP=0" "$out"

# 6b: directory actually exists -> cd+pwd branch must also land on the default.
mkdir -p "$FAKE_DEFAULT/Contents"
p="$(mkcase <<<"APP_SRC='soundcore-manager/build/macos/Build/Products/Release/$APP_NAME'")"
out="$(cd "$FAKE_ROOT" && bash "$p")"
expect_result "6b 相对路径解析后==默认（cd+pwd 分支）→ IS_DEFAULT=1，不误拒" \
  "RESULT APP_SRC=$FAKE_DEFAULT IS_DEFAULT=1 BUILD_APP=0" "$out"

# ---- 7-11: --build-app exclusivity and ordering ------------------------------------

p="$(mkcase <<<"APP_SRC='$STUB_APP'")"
set +e
out="$(bash "$p" --build-app 2>"$WORK/mutex.err")"
rc=$?
set -e
if [ "$rc" -eq 2 ] \
   && grep -q 'cannot be combined with an explicit APP_SRC' "$WORK/mutex.err" \
   && ! printf '%s\n' "$out" | grep -q 'REACHED_AFTER_MUTEX'; then
  ok "7 非默认 APP_SRC + --build-app → exit 2，报错并停在互斥检查"
else
  bad "7 非默认 APP_SRC + --build-app → exit 2（rc=$rc, err=$(cat "$WORK/mutex.err" | head -1))"
fi

p="$(mkcase <<<"APP_SRC='$FAKE_DEFAULT'")"
set +e
out="$(bash "$p" --build-app 2>/dev/null)"
rc8=$?
set -e
if [ "$rc8" -eq 0 ] \
   && printf '%s\n' "$out" | grep -q 'REACHED_AFTER_MUTEX' \
   && printf '%s\n' "$out" | grep -qxF "RESULT APP_SRC=$FAKE_DEFAULT IS_DEFAULT=1 BUILD_APP=1"; then
  ok "8 显式设置默认路径 + --build-app → 通过互斥（不误拒）"
else
  bad "8 显式设置默认路径 + --build-app → 通过互斥（rc=$rc8）"
fi

p="$(mkcase </dev/null)"
set +e
out="$(bash "$p" --build-app 2>/dev/null)"
rc9=$?
set -e
if [ "$rc9" -eq 0 ] \
   && printf '%s\n' "$out" | grep -q 'REACHED_AFTER_MUTEX' \
   && printf '%s\n' "$out" | grep -qxF "RESULT APP_SRC=$FAKE_DEFAULT IS_DEFAULT=1 BUILD_APP=1"; then
  ok "9 未设置 APP_SRC + --build-app → 通过互斥"
else
  bad "9 未设置 APP_SRC + --build-app → 通过互斥（rc=$rc9）"
fi

p="$(mkcase </dev/null)"
set +e
bash "$p" --nope >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 2 ] && ok "10 未知参数 → exit 2" || bad "10 未知参数 → exit 2（rc=$rc）"

# 11: source order inside the real script — the exclusivity check must sit
# after the argument loop and before the first `rm -f "$MANIFEST"` and before
# the Flutter build step, so refusing never deletes state or starts a build.
ln_args="$(grep -nF 'while [ $# -gt 0 ]; do' "$SCRIPT" | head -1 | cut -d: -f1)"
ln_mutex="$(grep -nF 'if [ "$BUILD_APP" -eq 1 ] && [ "$APP_SRC_IS_DEFAULT" -eq 0 ]; then' "$SCRIPT" | head -1 | cut -d: -f1)"
ln_manifest="$(grep -nF 'rm -f "$MANIFEST"' "$SCRIPT" | awk -F: -v m="$ln_mutex" '$1 > m {print $1; exit}')"
ln_flutter="$(grep -nF 'flutter build macos --release' "$SCRIPT" | head -1 | cut -d: -f1)"
if [ -n "$ln_args" ] && [ -n "$ln_mutex" ] && [ -n "$ln_manifest" ] && [ -n "$ln_flutter" ] \
   && [ "$ln_args" -lt "$ln_mutex" ] \
   && [ "$ln_mutex" -lt "$ln_manifest" ] \
   && [ "$ln_mutex" -lt "$ln_flutter" ]; then
  ok "11 脚本顺序：参数解析($ln_args) < 互斥($ln_mutex) < 首个 rm manifest($ln_manifest) / flutter 构建($ln_flutter)"
else
  bad "11 脚本顺序：args=$ln_args mutex=$ln_mutex manifest=$ln_manifest flutter=$ln_flutter"
fi

# ---- result ------------------------------------------------------------------------

if [ "$FAIL" -eq 0 ]; then
  echo "APP-SRC RESOLUTION TESTS: ALL PASS（未运行 build-installer.sh 本体，未构建/安装任何东西）"
else
  echo "APP-SRC RESOLUTION TESTS: FAILURES PRESENT" >&2
  exit 1
fi
