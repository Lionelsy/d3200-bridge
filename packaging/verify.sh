#!/bin/bash
# Concise packaging verification gate for D3200 Bridge.
#
#   bash packaging/verify.sh [--require-shellcheck]   static gate, macOS/Ubuntu, <5s
#   bash packaging/verify.sh --deployable             verify a built dist/ on macOS
#   bash packaging/verify.sh --driver-scripts <absolute dir> [label]
#                                                     check unpacked driver scripts (macOS)
#
# Static mode checks the open-source license boundary (including
# LICENSES/pub-dependencies.tsv vs pubspec.lock and the OSI license allowlist),
# public-tree hygiene (private paths, home paths, e-mails, secrets, weights,
# large files via packaging/hygiene-allowlist.txt, Chinese literals outside
# lib/l10n, app_en.arb quotes/CJK, killall coreaudiod placement), product
# identity/version sync, and shellcheck -S warning over packaging/*.sh,
# packaging/ci/*.sh, packaging/driver-scripts/preinstall and
# packaging/driver-scripts/postinstall (optional unless --require-shellcheck
# is passed).
#
# --deployable checks the built dist/ set (macOS): installer pkg, driver pkg,
# Release app (bundle ID, versions, entitlements, arm64/minos 14.0 helpers,
# markers, sidecars), D3200Mic.driver, final-only installer identities, manifest,
# SHA256SUMS, uninstall/notes consistency and payload equality; both driver
# packages also mount Scripts/preinstall and Scripts/postinstall, which must be
# regular executable files byte-identical to the repository sources.
#
# --driver-scripts runs the same unpacked-scripts check on one expanded
# component directory (macOS only); the optional label prefixes its ok/FAIL lines.
#
# All modes are read-only: no installs, no sudo, no HAL changes, no helper/app start.

set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2
PRODUCT_ENV="$ROOT/packaging/product.env"
[ -f "$PRODUCT_ENV" ] || { echo "missing required file: $PRODUCT_ENV" >&2; exit 2; }
# shellcheck disable=SC1090
. "$PRODUCT_ENV"

MODE=static
REQUIRE_SHELLCHECK=0
SCRIPTS_DIR=""
SCRIPTS_LABEL="driver-scripts"
SCRIPTS_LABEL_SET=0
USAGE="usage: $0 [--require-shellcheck] | $0 --deployable | $0 --driver-scripts <absolute dir> [label]"
while [ $# -gt 0 ]; do
  case "$1" in
    --deployable)
      if [ "$MODE" != static ]; then echo "conflicting or duplicate mode flags" >&2; exit 2; fi
      MODE=deployable
      ;;
    --driver-scripts)
      if [ "$MODE" != static ]; then echo "conflicting or duplicate mode flags" >&2; exit 2; fi
      if [ $# -lt 2 ]; then echo "--driver-scripts requires an absolute component directory" >&2; exit 2; fi
      MODE=driver-scripts
      SCRIPTS_DIR="$2"
      shift
      ;;
    --require-shellcheck) REQUIRE_SHELLCHECK=1 ;;
    -h|--help) sed -n '2,29p' "$0"; exit 0 ;;
    -*)
      echo "$USAGE" >&2
      exit 2
      ;;
    *)
      if [ "$MODE" = driver-scripts ] && [ "$SCRIPTS_LABEL_SET" -eq 0 ]; then
        SCRIPTS_LABEL="$1"
        SCRIPTS_LABEL_SET=1
      else
        echo "unexpected argument: $1" >&2
        echo "$USAGE" >&2
        exit 2
      fi
      ;;
  esac
  shift
done
if [ "$MODE" = deployable ] && [ "$REQUIRE_SHELLCHECK" -eq 1 ]; then
  echo "--require-shellcheck is only valid in static mode" >&2
  exit 2
fi
if [ "$MODE" = driver-scripts ] && [ "$REQUIRE_SHELLCHECK" -eq 1 ]; then
  echo "--require-shellcheck is only valid in static mode" >&2
  exit 2
fi
if [ "$MODE" = driver-scripts ]; then
  case "$SCRIPTS_DIR" in
    /*) ;;
    *) echo "--driver-scripts requires an absolute directory: $SCRIPTS_DIR" >&2; exit 2 ;;
  esac
  if [ ! -d "$SCRIPTS_DIR" ]; then
    echo "--driver-scripts target is not a directory: $SCRIPTS_DIR" >&2
    exit 2
  fi
fi

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'ok    %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$*" >&2; }
section() { printf '\n== %s ==\n' "$*"; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', expected '$3')"; fi; }
re() { if grep -Eq "$3" <<< "$2"; then ok "$1"; else bad "$1 (got '$2', expected /$3/)"; fi; }
has() { if [ -f "$1" ] && grep -Fq -- "$2" "$1"; then ok "$3"; else bad "$3 (missing '$2' in $1)"; fi; }
sha256_of() { shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'; }

TMPROOT="$(mktemp -d "${TMPDIR:-/tmp}/d3200-verify.XXXXXX")" || { echo "cannot create temp dir" >&2; exit 2; }
trap 'rm -rf "${TMPROOT:-}"' EXIT

DIST="$ROOT/dist"
OUT="$DIST/r4"
MANIFEST="$DIST/build-manifest.txt"
SUMS="$DIST/SHA256SUMS"
MANIFEST_DRIVER_SHA=""
MANIFEST_PCM2TEXT_SHA=""

VERSION=""
BUILD_NUMBER=""
parse_version() {
  local raw
  raw="$(sed -n 's/^version:[[:space:]]*\(.*\)$/\1/p' soundcore-manager/pubspec.yaml 2>/dev/null | head -1 | tr -d '[:space:]')"
  VERSION=""
  BUILD_NUMBER=""
  case "$raw" in *+*) VERSION="${raw%%+*}"; BUILD_NUMBER="${raw#*+}" ;; *) return 1 ;; esac
  grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' <<< "$VERSION" && grep -Eq '^[0-9]+$' <<< "$BUILD_NUMBER"
}

# ==========================================================================
# Static mode
# ==========================================================================

# Exact category<TAB>path<TAB>reason allowlist (only home paths / large files).
load_allowlist() {
  local lineno=0 line cat rest path reason bad=0
  : > "$TMPROOT/allow.keys"
  [ -f packaging/hygiene-allowlist.txt ] || { bad "missing packaging/hygiene-allowlist.txt"; return; }
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    case "$line" in ''|'#'*) continue ;; esac
    if [[ "$line" != *$'\t'*$'\t'* ]]; then
      bad "hygiene-allowlist.txt:$lineno: expected category<TAB>path<TAB>reason"; bad=1; continue
    fi
    cat="${line%%$'\t'*}"; rest="${line#*$'\t'}"; path="${rest%%$'\t'*}"; reason="${rest#*$'\t'}"
    case "$cat" in absolute-home-path|large-file-over-1MiB) ;; *)
      bad "hygiene-allowlist.txt:$lineno: category not allowlistable: $cat"; bad=1; continue ;; esac
    case "$path" in ''|/*|*/|*'*'*|*'?'*|*'['*|*']'*|.|..|./*|../*|*/.|*/..|*/./*|*/../*)
      bad "hygiene-allowlist.txt:$lineno: invalid path: $path"; bad=1; continue ;; esac
    case "$reason" in ''|[[:space:]]*) bad "hygiene-allowlist.txt:$lineno: missing reason"; bad=1; continue ;; esac
    if printf '%s\n' "$reason" | grep -Eiq '^[[:space:]]*(todo|tbd|pending|unknown|n/a|none|placeholder)[[:space:]]*$'; then
      bad "hygiene-allowlist.txt:$lineno: placeholder reason"; bad=1; continue
    fi
    if [ -d "$ROOT/$path" ] || [ ! -f "$ROOT/$path" ]; then
      bad "hygiene-allowlist.txt:$lineno: path is not a regular file: $path"; bad=1; continue
    fi
    if ! git -C "$ROOT" ls-files --error-unmatch -- "$path" >/dev/null 2>&1; then
      bad "hygiene-allowlist.txt:$lineno: path is not tracked: $path"; bad=1; continue
    fi
    if grep -Fqx -- "$cat"$'\t'"$path" "$TMPROOT/allow.keys" 2>/dev/null; then
      bad "hygiene-allowlist.txt:$lineno: duplicate entry $cat $path"; bad=1; continue
    fi
    printf '%s\t%s\n' "$cat" "$path" >> "$TMPROOT/allow.keys"
  done < packaging/hygiene-allowlist.txt
  [ "$bad" -eq 0 ] && ok "packaging/hygiene-allowlist.txt is well-formed" || bad "packaging/hygiene-allowlist.txt has errors"
}
allowlisted() { grep -Fqx -- "$1"$'\t'"$2" "$TMPROOT/allow.keys" 2>/dev/null; }

check_license_boundary() {
  section "license boundary"
  local f missing=0
  for f in LICENSE NOTICE THIRD-PARTY.md blackhole-src/LICENSE blackhole-src/NOTICE \
    LICENSES/pub-dependencies.tsv LICENSES/native-dependencies.tsv LICENSES/SHA256SUMS \
    LICENSES/swift-asn1-NOTICE.txt LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt \
    LICENSES/MIT-LICENSE.txt LICENSES/Apache-2.0-LICENSE.txt LICENSES/BSD-3-Clause-LICENSE.txt \
    LICENSES/Swift-Runtime-LICENSE.txt LICENSES/swift-crypto-NOTICE.txt LICENSES/GPL-3.0.txt \
    soundcore-manager/LICENSE soundcore-manager/LICENSE.local; do
    [ -s "$f" ] || { bad "missing or empty file: $f"; missing=1; }
  done
  [ "$missing" -eq 0 ] && ok "required license and notice files present"
  has LICENSE "MIT License" "LICENSE has MIT text"
  has LICENSE "GPL-3.0-only" "LICENSE scopes blackhole-src as GPL-3.0-only"
  has LICENSE "blackhole-src/" "LICENSE names blackhole-src/"
  has LICENSE "under an OSI-approved open-source license" "LICENSE states OSI dependency policy"
  has NOTICE "$DRIVER_BUNDLE_ID" "NOTICE names driver bundle ID"
  has NOTICE "GPL-3.0-only" "NOTICE scopes driver under GPL-3.0-only"
  has NOTICE "全部软件依赖均采用 OSI 认可的开源许可" "NOTICE states OSI dependency policy"
  has THIRD-PARTY.md "全部软件依赖均采用 OSI 认可的开源许可" "THIRD-PARTY.md states OSI dependency policy"
  has THIRD-PARTY.md "native-dependencies.tsv" "THIRD-PARTY.md references native-dependencies.tsv"
  has THIRD-PARTY.md "LICENSES/swift-asn1-NOTICE.txt" "THIRD-PARTY.md references swift-asn1 notice"
  has THIRD-PARTY.md "LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt" "THIRD-PARTY.md references mlx-swift acknowledgments"
  has blackhole-src/LICENSE "GNU GENERAL PUBLIC LICENSE" "blackhole-src LICENSE has GPL text"
  has blackhole-src/LICENSE "Version 3" "blackhole-src LICENSE is GPLv3"
  has blackhole-src/LICENSE "Existential Audio" "blackhole-src LICENSE keeps upstream reservation"
  has blackhole-src/NOTICE "GPL-3.0-only" "blackhole-src NOTICE states GPL-3.0-only"
  has blackhole-src/NOTICE "Copyright (C) 2019 Existential Audio Inc." "blackhole-src NOTICE keeps upstream copyright"
  has blackhole-src/NOTICE "Copyright (c) 2026 Lionelsy" "blackhole-src NOTICE declares modification"
  has blackhole-src/NOTICE "not relicensed" "blackhole-src NOTICE does not relicense upstream docs/assets"
  has blackhole-src/BlackHole/BlackHole.c "GPL-3.0-only" "BlackHole.c header carries GPL scope"
  has blackhole-src/BlackHole/BlackHole.c "Modified 2026-12 by Lionelsy" "BlackHole.c header carries modification notice"
  has soundcore-manager/LICENSE "MIT License" "upstream soundcore-manager LICENSE is MIT"
  has soundcore-manager/LICENSE "Copyright (c) 2026 Rocky Shi" "upstream MIT copyright preserved"
  has soundcore-manager/LICENSE.local "MIT License" "LICENSE.local is MIT"
  has soundcore-manager/LICENSE.local "Copyright (c) 2026 Lionelsy" "LICENSE.local names local copyright"
  local sha_ok=0
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 -c LICENSES/SHA256SUMS >/dev/null 2>&1 && sha_ok=1
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum -c LICENSES/SHA256SUMS >/dev/null 2>&1 && sha_ok=1
  fi
  [ "$sha_ok" -eq 1 ] && ok "LICENSES/SHA256SUMS verifies" || bad "LICENSES/SHA256SUMS does not verify (or no shasum/sha256sum)"
  awk 'length($1) == 64 && $2 != "" { print $2 }' LICENSES/SHA256SUMS | LC_ALL=C sort > "$TMPROOT/lic-listed"
  find LICENSES -type f ! -name SHA256SUMS -print | LC_ALL=C sort > "$TMPROOT/lic-actual"
  if cmp -s "$TMPROOT/lic-listed" "$TMPROOT/lic-actual"; then
    ok "LICENSES/ files and SHA256SUMS entries match"
  else
    bad "LICENSES/ files and SHA256SUMS entries differ"
  fi
}

check_python_inventory_and_l10n() {
  if ! command -v python3 >/dev/null 2>&1; then
    bad "python3 is required for dependency inventory and l10n hygiene checks"
    return
  fi
  local py_out py_rc saw=0 line
  py_out="$(python3 - "$ROOT" <<'PY'
import json, pathlib, re, sys
root = pathlib.Path(sys.argv[1])
errors = []

# --- pubspec.lock <-> LICENSES/pub-dependencies.tsv + OSI license families ---
ALLOWED = {'MIT', 'BSD-2-Clause', 'BSD-3-Clause', 'Apache-2.0', 'ISC', 'MPL-2.0',
           'GPL-3.0-only', 'GPL-3.0-or-later', 'LGPL-2.1-only', 'LGPL-3.0-only'}
FORBIDDEN = re.compile(
    r'non-commercial|noncommercial|non commercial|non-osi|non_osi|non osi|非商业|非 ?osi|'
    r'custom|自定义|proprietary|source-available|source available|commons clause|sspl|'
    r'polyform|business source|evaluation|research only', re.I)

def lic_ok(name, raw):
    if FORBIDDEN.search(raw):
        return False
    text = raw
    while True:
        stripped = re.sub(r'\([^()]*\)|（[^（）]*）', '', text)
        if stripped == text:
            break
        text = stripped
    text = text.strip()
    if text == '聚合许可':
        return name == 'sky_engine'
    return bool(text) and all(p.strip() in ALLOWED for p in re.split(r'\s*\+\s*', text))

lock_text = (root / 'soundcore-manager/pubspec.lock').read_text(encoding='utf-8')
lock, cur, in_pkgs = {}, None, False
for line in lock_text.splitlines():
    if line == 'packages:':
        in_pkgs = True; continue
    if line == 'sdks:':
        in_pkgs = False; continue
    if not in_pkgs:
        continue
    m = re.match(r'^  ([A-Za-z0-9_]+):\s*$', line)
    if m:
        cur = m.group(1); lock[cur] = ['', '']; continue
    if not cur:
        continue
    if line.startswith('    dependency:'):
        lock[cur][0] = line.split(':', 1)[1].strip().strip('"')
    elif line.startswith('    version:'):
        lock[cur][1] = line.split(':', 1)[1].strip().strip('"')
packages = {}
for name, (dep, ver) in lock.items():
    if not ver:
        errors.append(f'pubspec.lock: {name} has no version')
    elif dep.startswith('direct'):
        packages[name] = (ver, 'direct')
    elif dep == 'transitive':
        packages[name] = (ver, 'transitive')
    else:
        errors.append(f'pubspec.lock: {name} has unknown dependency {dep!r}')
if not packages:
    errors.append('pubspec.lock has no packages')
rows = {}
for lineno, line in enumerate((root / 'LICENSES/pub-dependencies.tsv').read_text(encoding='utf-8').splitlines(), 1):
    if not line.strip() or line.startswith('#') or line.startswith('name\tversion\t'):
        continue
    cols = line.split('\t')
    if len(cols) != 7:
        errors.append(f'TSV line {lineno}: {len(cols)} columns, expected 7'); continue
    name, ver, kind, lic, _origin, oblig, _notes = [c.strip() for c in cols]
    if not name:
        errors.append(f'TSV line {lineno}: empty name'); continue
    if name in rows:
        errors.append(f'TSV duplicate row: {name}')
    rows[name] = (ver, kind, lic, oblig)
    if name not in packages:
        errors.append(f'TSV stale row not in pubspec.lock: {name}'); continue
    if kind != packages[name][1]:
        errors.append(f'TSV direct column mismatch for {name}: tsv={kind} lock={packages[name][1]}')
    if ver != packages[name][0]:
        errors.append(f'TSV version mismatch for {name}: tsv={ver} lock={packages[name][0]}')
    if not lic:
        errors.append(f'TSV empty license for {name}')
    elif not lic_ok(name, lic):
        errors.append(f'license family not allowlisted: {name}: {lic}')
    if not oblig:
        errors.append(f'TSV empty obligations for {name}')
for name in packages:
    if name not in rows:
        errors.append(f'missing TSV row for pubspec.lock package: {name}')
if errors:
    print('FAIL license inventory: ' + ' | '.join(errors[:12]))
else:
    print(f'PASS license inventory: LICENSES/pub-dependencies.tsv matches pubspec.lock ({len(packages)} packages) and OSI allowlist')

# --- Chinese literals outside lib/l10n + app_en.arb quote/CJK checks ---
CJK = re.compile('[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\U00020000-\U0002a6df\U0002a700-\U0002ebef\U00030000-\U000323af]')
LOGS = {'debugPrint', 'logAppError', 'log', '_log', 'print'}
DIAG = '__diag__'
ALLOW = {
    'lib/ble/advertisement.dart': {'录音'},
    'lib/platform/diagnostics_export.dart': DIAG,
    'lib/ui/widgets/batch_rename_dialog.dart': {
        '{原名称}', '{序号}', '{序号:02}', '{日期}', '{时间}',
        r'\{(原名称|original|日期|date|时间|time|(?:序号|seq)(?::\d+)?)\}',
        '原名称', '日期', '时间'},
    'lib/ble/realtime_stream/models.dart': {'实时接收 '},
    'lib/state/transcript_text.dart': {r'^说话人\s+([^：\r\n]+)：'},
    'lib/ble/ble_error_text.dart': {'请', '重试', '重新'},
    'lib/wifi/wifi_export_error.dart': {'已取消', '设备拒绝', '请', '重试', '重新'},
    'lib/platform/bridge_health.dart': {
        '麦克风权限未授予，无声检测已停用，请在系统设置中允许 D3200 Bridge 使用麦克风',
        '麦克风权限未授予，回读检测受限', '在系统设置中允许麦克风'},
    'lib/platform/bridge_health_notify.dart': {'（正在重试）', '，正在重试'},
    'lib/platform/asr_transport.dart': {'API Key 格式无效：不能包含空格、换行或非 ASCII 字符，请重新输入'},
    'lib/state/app_settings_store.dart': {'已保存'},
    'lib/state/recorder_controller.dart': {
        '正在准备设备', '正在播放', '正在准备播放', '正在获取录音列表',
        '录音中', '录音中 · ', '无法导出 WAV，请重试'},
    'lib/state/recorder_controller/connection_lifecycle.dart': {'正在准备设备…'},
    'lib/state/recorder_controller/local_library.dart': {
        '无法准备播放，录音已保留，请重试', '转写库读取失败，已停止写盘'},
    'lib/platform/asr_service/take_session.dart': {'WebSocket 关闭'},
}
violations = []

def unescape(text):
    def rep(m):
        if m.group(1) or m.group(2) or m.group(3):
            return chr(int(m.group(1) or m.group(2) or m.group(3), 16))
        return {'n': '\n', 't': '\t', 'r': '\r', 'b': '\b', 'f': '\f', 'v': '\v'}.get(m.group(4), m.group(4))
    return re.sub(r'\\u\{([0-9a-fA-F]+)\}|\\u([0-9a-fA-F]{4})|\\x([0-9a-fA-F]{2})|\\(.)', rep, text)

def scan_dart(path, src):
    i, line = 0, 1
    chunks_all = ALLOW.get(path)
    stack = []

    def idc(c):
        return c.isalnum() or c in '_$'

    def callee(pos):
        j = pos - 1
        while j >= 0 and src[j].isspace():
            j -= 1
        end = j + 1
        while j >= 0 and idc(src[j]):
            j -= 1
        name = src[j + 1:end]
        if name == 'call':
            k = j
            while k >= 0 and src[k].isspace():
                k -= 1
            if k >= 0 and src[k] == '.':
                k -= 1
                if k >= 0 and src[k] == '?':
                    k -= 1
                while k >= 0 and src[k].isspace():
                    k -= 1
                rend = k + 1
                while k >= 0 and idc(src[k]):
                    k -= 1
                if src[k + 1:rend] == 'log':
                    return 'log'
        return name

    def record(text, start_line):
        if not CJK.search(text) or any(m in LOGS for m in stack):
            return
        if chunks_all == DIAG:
            if '密码' in text or r'\u5bc6\u7801' in text:
                return
        elif chunks_all and text in chunks_all:
            return
        violations.append(f'{path}:{start_line}: {text!r}')

    def parse_string():
        nonlocal i, line
        start_line = line
        raw = src[i] == 'r'
        if raw:
            i += 1
        q = src[i]
        delim = q * 3 if src.startswith(q * 3, i) else q
        i += len(delim)
        chunks, buf = [], []

        def flush():
            nonlocal buf
            chunks.append(''.join(buf) if raw else unescape(''.join(buf)))
            buf = []

        while i < len(src):
            if src.startswith(delim, i):
                i += len(delim)
                break
            c = src[i]
            if c == '\n':
                line += 1
                i += 1
                flush()
                continue
            if not raw and c == '\\' and i + 1 < len(src):
                buf.append(c)
                buf.append(src[i + 1])
                i += 2
                continue
            if not raw and c == '$' and i + 1 < len(src):
                if src[i + 1] == '{':
                    flush()
                    i += 2
                    scan_code(True)
                    continue
                if src[i + 1].isalpha() or src[i + 1] == '_':
                    flush()
                    i += 2
                    while i < len(src) and idc(src[i]):
                        i += 1
                    continue
            buf.append(c)
            i += 1
        flush()
        record(''.join(chunks), start_line)

    def scan_code(stop_at_brace=False):
        nonlocal i, line
        depth = 0
        while i < len(src):
            c = src[i]
            if c == '\n':
                line += 1
                i += 1
                continue
            if c == '/' and i + 1 < len(src):
                if src[i + 1] == '/':
                    i += 2
                    while i < len(src) and src[i] != '\n':
                        i += 1
                    continue
                if src[i + 1] == '*':
                    cdepth = 1
                    i += 2
                    while i < len(src) and cdepth > 0:
                        if src.startswith('/*', i):
                            cdepth += 1; i += 2
                        elif src.startswith('*/', i):
                            cdepth -= 1; i += 2
                        else:
                            if src[i] == '\n':
                                line += 1
                            i += 1
                    continue
            if c in "'\"" or (c == 'r' and i + 1 < len(src) and src[i + 1] in "'\""
                              and (i == 0 or not idc(src[i - 1]))):
                parse_string()
                continue
            if c == '(':
                stack.append(callee(i))
                i += 1
                continue
            if c == ')':
                if stack:
                    stack.pop()
                i += 1
                continue
            if stop_at_brace:
                if c == '{':
                    depth += 1; i += 1; continue
                if c == '}':
                    i += 1
                    if depth == 0:
                        return
                    depth -= 1
                    continue
            i += 1

    scan_code()

lib_dir = root / 'soundcore-manager/lib'
dart_files = sorted(p for p in lib_dir.rglob('*.dart') if 'l10n' not in p.relative_to(lib_dir).parts)
for dart_file in dart_files:
    scan_dart(dart_file.relative_to(root / 'soundcore-manager').as_posix(), dart_file.read_text(encoding='utf-8'))
arb = json.loads((root / 'soundcore-manager/lib/l10n/app_en.arb').read_text(encoding='utf-8'))
for key, value in arb.items():
    if key.startswith('@') or not isinstance(value, str):
        continue
    if "'" in value:
        violations.append(f'app_en.arb:{key}: straight quote')
    if CJK.search(value) and key not in {'settingsLanguageTitle', 'settingsLanguageZh'}:
        violations.append(f'app_en.arb:{key}: CJK not whitelisted')
if violations:
    print('FAIL l10n source hygiene: ' + ' | '.join(violations[:12]))
else:
    print(f'PASS l10n source hygiene: scanned {len(dart_files)} Dart files outside lib/l10n; app_en.arb quotes/CJK clean')
PY
)"
  py_rc=$?
  while IFS= read -r line; do
    case "$line" in
      PASS\ *) ok "${line#PASS }"; saw=$((saw + 1)) ;;
      FAIL\ *) bad "${line#FAIL }"; saw=$((saw + 1)) ;;
    esac
  done <<< "$py_out"
  [ "$saw" -ge 2 ] || bad "python static checks did not report results (rc=$py_rc): $py_out"
}

check_public_hygiene() {
  section "public tree hygiene"
  if ! command -v git >/dev/null 2>&1 || ! git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    bad "git repository metadata is required to enumerate the public tree"
    return
  fi
  load_allowlist
  local hits bad_list f
  hits="$(git -C "$ROOT" ls-files | grep -E '^(AGENTS\.md|CLAUDE\.md|\.work/|\.zcode/|dist/|patches/|asr/|workflows/|official-docs/|docs/open-source/|docs/offline-backlog\.md|docs/improvement-roadmap\.md|soundcore-manager/PROTOCOL\.md|soundcore-manager/android/|soundcore-manager/ios/|soundcore-manager/scripts/install-ios\.sh|updatelog\.html|issues\.json|issue9-comments\.json|tacshi-[^/]*\.md|docs/ui/.*(audit|implementation|实现)|packaging/driver/.*\.driver(/|$))' || true)"
  hits="$hits
$(LC_ALL=C git -C "$ROOT" ls-files | LC_ALL=C grep -E '^[^/]*[^ -~][^/]*$' || true)
$(git -C "$ROOT" ls-files | grep -E '(^|/)(\.DS_Store|\._)' || true)"
  hits="$(printf '%s\n' "$hits" | grep -v '^$' | head -8 | tr '\n' ' ')"
  [ -z "$hits" ] && ok "tracked tree contains no private, non-ASCII root or macOS cruft paths" || bad "tracked tree contains private/cruft paths: $hits"

  hits="$(git -C "$ROOT" grep -n -I -E 'AGENTS\.md|CLAUDE\.md|\.work/|\.zcode/' -- . 2>/dev/null | awk -F: '$1 != "packaging/verify.sh"' | head -4 | tr '\n' ' ' || true)"
  [ -z "$hits" ] && ok "public tracked files reference no private workflow material" || bad "public tracked files reference private material: $hits"

  bad_list=""
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    allowlisted absolute-home-path "$f" || bad_list="$bad_list $f"
  done <<< "$(git -C "$ROOT" grep -l -I -E '/Users/[^/[:space:]]+' -- . 2>/dev/null || true)"
  [ -z "$bad_list" ] && ok "no unallowlisted absolute home paths in tracked files" || bad "absolute home path in tracked file(s):$bad_list"

  hits="$(git -C "$ROOT" grep -n -I -E '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' -- . 2>/dev/null | awk -F: '$1 != "packaging/verify.sh" && $1 !~ /^LICENSES\// && $0 !~ /example\.(com|org|net)|@invalid|noreply@|@localhost/' | head -4 | tr '\n' ' ' || true)"
  [ -z "$hits" ] && ok "no real e-mail addresses in tracked files" || bad "email address in tracked file(s): $hits"

  hits="$(git -C "$ROOT" grep -n -I -E '(-----BEGIN [A-Z ]*PRIVATE KEY-----|ghp_[A-Za-z0-9]{30,}|AKIA[0-9A-Z]{16}|sk-[A-Za-z0-9]{32,})' -- . 2>/dev/null | awk -F: '$1 != "packaging/verify.sh"' | head -4 | tr '\n' ' ' || true)"
  [ -z "$hits" ] && ok "no credential-shaped content in tracked files" || bad "credential-shaped content in tracked file(s): $hits"

  hits="$(git -C "$ROOT" ls-files | grep -Ei '\.(gguf|bin|safetensors|onnx)$' | head -4 | tr '\n' ' ' || true)"
  [ -z "$hits" ] && ok "no model-weight files tracked" || bad "model-weight file(s) tracked: $hits"

  hits="$(git -C "$ROOT" ls-files | grep -E '(^|/)(\.env(\..*)?|.*\.pem|.*\.p12|.*\.mobileprovision|id_rsa.*)$' | head -4 | tr '\n' ' ' || true)"
  [ -z "$hits" ] && ok "no credential-shaped file names tracked" || bad "credential-shaped file name(s) tracked: $hits"

  bad_list=""
  while IFS= read -r f; do
    [ -f "$ROOT/$f" ] || continue
    if [ "$(wc -c < "$ROOT/$f" | tr -d ' ')" -gt 1048576 ] && ! allowlisted large-file-over-1MiB "$f"; then
      bad_list="$bad_list $f"
    fi
  done < <(git -C "$ROOT" ls-files)
  [ -z "$bad_list" ] && ok "no unallowlisted tracked files over 1 MiB" || bad "tracked file(s) over 1 MiB not allowlisted:$bad_list"

  bad_list=""
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    case "$f" in packaging/verify.sh|packaging/uninstall.sh|packaging/build-installer.sh|packaging/driver-scripts/*) continue ;; esac
    grep -q 'killall' "$ROOT/$f" 2>/dev/null && bad_list="$bad_list $f"
  done < <( { find packaging -maxdepth 2 -type f -name '*.sh' -print; find bridge -maxdepth 1 -type f -name '*.sh' -print; } | LC_ALL=C sort -u )
  [ -z "$bad_list" ] && ok "killall only in packaging/uninstall.sh, driver-scripts/ and build-installer.sh" || bad "killall appears outside allowed scripts:$bad_list"
  if grep -Eq '(^|[^[:alnum:]_])/bin/killall([^[:alnum:]_]|$)' packaging/driver-scripts/postinstall packaging/uninstall.sh packaging/build-installer.sh 2>/dev/null; then
    bad "killall referenced as /bin/killall (macOS ships /usr/bin/killall)"
  else
    ok "CoreAudio reload never uses /bin/killall"
  fi
  for f in packaging/driver-scripts/postinstall packaging/uninstall.sh; do
    has "$f" '/usr/bin/killall coreaudiod' "$f calls /usr/bin/killall coreaudiod"
  done
}

check_identity_and_shellcheck() {
  section "product identity and version sync"
  eq "product.env APP_BUNDLE_ID" "$APP_BUNDLE_ID" "io.github.lionelsy.d3200bridge"
  eq "product.env DRIVER_BUNDLE_ID" "$DRIVER_BUNDLE_ID" "io.github.lionelsy.d3200mic.driver"
  eq "product.env DRIVER_NAME" "$DRIVER_NAME" "D3200Mic.driver"
  eq "product.env DRIVER_EXECUTABLE" "$DRIVER_EXECUTABLE" "D3200Mic"
  eq "product.env DRIVER_CFBUNDLE_NAME" "$DRIVER_CFBUNDLE_NAME" "D3200 Mic"
  eq "product.env DEVICE_NAME" "$DEVICE_NAME" "soundcore Work"
  eq "product.env INSTALLER_NAME" "$INSTALLER_NAME" "D3200Bridge-Installer.pkg"
  eq "product.env DRIVER_PKG_NAME" "$DRIVER_PKG_NAME" "D3200Mic-Driver.pkg"
  if parse_version; then ok "pubspec.yaml version $VERSION+$BUILD_NUMBER"; else bad "pubspec.yaml has no parseable MAJOR.MINOR.PATCH+BUILD version"; fi
  has soundcore-manager/macos/Runner/Info.plist '$(PRODUCT_BUNDLE_IDENTIFIER)' "Info.plist derives bundle ID from project"
  has soundcore-manager/macos/Runner/Info.plist '$(FLUTTER_BUILD_NAME)' "Info.plist uses FLUTTER_BUILD_NAME"
  has soundcore-manager/macos/Runner/Info.plist '$(FLUTTER_BUILD_NUMBER)' "Info.plist uses FLUTTER_BUILD_NUMBER"
  has soundcore-manager/macos/Runner/Configs/AppInfo.xcconfig "PRODUCT_BUNDLE_IDENTIFIER = $APP_BUNDLE_ID" "AppInfo.xcconfig bundle ID matches product.env"
  has soundcore-manager/macos/Runner/Configs/AppInfo.xcconfig "PRODUCT_NAME = $APP_DISPLAY_NAME" "AppInfo.xcconfig product name matches product.env"
  if grep -Eq 'kDriver_Name[[:space:]]+"soundcore Work"' blackhole-src/BlackHole/BlackHole.c; then ok 'BlackHole.c kDriver_Name = "soundcore Work"'; else bad 'BlackHole.c kDriver_Name is not "soundcore Work"'; fi
  if grep -Eq 'kPlugIn_BundleID[[:space:]]+"io.github.lionelsy.d3200mic.driver"' blackhole-src/BlackHole/BlackHole.c; then ok "BlackHole.c kPlugIn_BundleID matches driver bundle ID"; else bad "BlackHole.c kPlugIn_BundleID is not io.github.lionelsy.d3200mic.driver"; fi
  if grep -Eq 'kHas_Driver_Name_Format[[:space:]]+false' blackhole-src/BlackHole/BlackHole.c; then ok "BlackHole.c kHas_Driver_Name_Format = false"; else bad "BlackHole.c kHas_Driver_Name_Format must stay false"; fi

  section "shellcheck"
  if command -v shellcheck >/dev/null 2>&1; then
    local sc_fail=0 sc_count=0 sc_file
    for sc_file in packaging/*.sh packaging/ci/*.sh packaging/driver-scripts/preinstall packaging/driver-scripts/postinstall; do
      [ -f "$sc_file" ] || continue
      sc_count=$((sc_count + 1))
      if ! shellcheck --shell=bash --severity=warning -- "$sc_file"; then
        bad "shellcheck reported issues in $sc_file"; sc_fail=$((sc_fail + 1))
      fi
    done
    [ "$sc_fail" -eq 0 ] && ok "shellcheck -S warning passed ($sc_count files)"
  elif [ "$REQUIRE_SHELLCHECK" -eq 1 ]; then
    echo "shellcheck is required but not installed (brew install shellcheck / apt-get install shellcheck)" >&2
    exit 2
  else
    echo "SKIP  shellcheck not installed (pass --require-shellcheck to require it)"
  fi
}

check_static() {
  check_license_boundary
  check_python_inventory_and_l10n
  check_public_hygiene
  check_identity_and_shellcheck
}

# ==========================================================================
# Deployable mode (macOS built-artifact acceptance)
# ==========================================================================

plist_get() { local v; v="$(plutil -extract "$2" raw -o - "$1" 2>/dev/null)" || v=""; printf '%s' "$v"; }
arch_minos() { # <binary> <label> [exact|arch-only|slice]
  local bin="$1" label="$2" mode="${3:-exact}" archs norm minos
  [ -f "$bin" ] || { bad "$label missing: ${bin#"$ROOT"/}"; return; }
  archs="$(lipo -archs "$bin" 2>/dev/null || true)"
  norm="$(printf '%s' "$archs" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')"
  if [ "$mode" = slice ]; then
    case " $norm " in *" arm64 "*) ok "$label carries arm64 ($norm)" ;; *) bad "$label lacks arm64 (lipo: '$archs')" ;; esac
    return
  fi
  if [ "$norm" = arm64 ]; then ok "$label is arm64-only"; else bad "$label is not arm64-only (lipo: '$archs')"; fi
  [ "$mode" = arch-only ] && return
  minos="$(vtool -show-build "$bin" 2>/dev/null | awk '$1 == "platform" { m = ($2 == "MACOS"); next } $1 == "minos" && m { print $2; exit }')"
  if [ "$minos" = "14.0" ]; then ok "$label minos 14.0"; else bad "$label minos '${minos:-unknown}', expected 14.0"; fi
}
signed() { # <label> <path> [deep]
  if [ "${3:-}" = deep ]; then
    if codesign --verify --deep --strict "$2" >/dev/null 2>&1; then ok "$1 codesign (deep, strict)"; else bad "$1 codesign failed"; fi
  elif codesign --verify --strict "$2" >/dev/null 2>&1; then ok "$1 codesign (strict)"; else bad "$1 codesign failed"; fi
}
markers() { # <binary> <label> <required|forbidden> <marker>...
  local bin="$1" label="$2" mode="$3" dump m hit=0 miss=0
  shift 3
  dump="$(mktemp "$TMPROOT/str.XXXXXX")"
  strings -a "$bin" > "$dump" 2>/dev/null || true
  for m in "$@"; do
    if grep -Fq -- "$m" "$dump"; then
      if [ "$mode" = forbidden ]; then bad "$label contains forbidden marker: $m"; hit=1; fi
    elif [ "$mode" = required ]; then bad "$label missing marker: $m"; miss=1; fi
  done
  rm -f "$dump"
  if [ "$mode" = required ] && [ "$miss" -eq 0 ]; then ok "$label required markers present"; fi
  if [ "$mode" = forbidden ] && [ "$hit" -eq 0 ]; then ok "$label forbidden markers absent"; fi
}
xkcp() { # <binary> <label>
  local dump
  dump="$(mktemp "$TMPROOT/xkcp.XXXXXX")"
  strings -a "$1" > "$dump" 2>/dev/null || true
  if grep -Eiq 'XKCP|Keccak|Kangaroo|FIPS202' "$dump"; then bad "$2 contains forbidden XKCP/Keccak/Kangaroo/FIPS202 strings"; else ok "$2 has no XKCP/Keccak/Kangaroo/FIPS202 strings"; fi
  rm -f "$dump"
}

check_pcm2text() { # <helper> <label>
  local h="$1" l="$2" libs entries fw cmlx span cand
  [ -x "$h" ] || { bad "$l missing or not executable: ${h#"$ROOT"/}"; return; }
  signed "$l" "$h"
  if bash packaging/ci/check-helper-arch.sh "$h" >/dev/null 2>&1; then
    ok "$l passes check-helper-arch.sh (arm64, minos, rpath, deps, symbols)"
  else
    bad "$l fails check-helper-arch.sh"; bash packaging/ci/check-helper-arch.sh "$h" >&2 || true
  fi
  markers "$h" "$l" required 'pcm2text - local transcription helper (loopback only)' '--token-stdin' '--max-seconds' 'X-D3200-Token' '/health' '/inference' '/v1/audio/transcriptions' '127.0.0.1'
  markers "$h" "$l" forbidden 'PCM2TEXT_STUB_' 'stub[' 'transcribe.cpp' 'transcribe_abi' 'libtranscribe.dylib' 'libggml' 'silero_vad' 'prebuilt-dlopen'
  xkcp "$h" "$l"
  libs="$(dirname "$h")/pcm2text-libs"
  [ -d "$libs" ] || { bad "$l sidecar directory pcm2text-libs missing"; return; }
  entries="$(find "$libs" -mindepth 1 -maxdepth 1 -exec basename {} \; 2>/dev/null | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
  eq "$l sidecar set" "$entries" "Cmlx.framework libswiftCompatibilitySpan.dylib"
  fw="$libs/Cmlx.framework"; cmlx=""
  for cand in "$fw/Versions/A/Cmlx" "$fw/Cmlx"; do
    if [ -f "$cand" ]; then cmlx="$cand"; break; fi
  done
  if [ -z "$cmlx" ]; then bad "$l Cmlx.framework binary missing"; else
    arch_minos "$cmlx" "$l Cmlx.framework"; signed "$l Cmlx.framework" "$fw"; xkcp "$cmlx" "$l Cmlx.framework"
  fi
  span="$libs/libswiftCompatibilitySpan.dylib"
  if [ ! -f "$span" ]; then bad "$l libswiftCompatibilitySpan.dylib missing"; else
    arch_minos "$span" "$l libswiftCompatibilitySpan.dylib" arch-only
    signed "$l libswiftCompatibilitySpan.dylib" "$span"
    xkcp "$span" "$l libswiftCompatibilitySpan.dylib"
  fi
}

check_bridge() { # <binary> <label>
  [ -x "$1" ] || { bad "$2 missing or not executable: ${1#"$ROOT"/}"; return; }
  signed "$2" "$1"
  arch_minos "$1" "$2"
  markers "$1" "$2" required '--parent-pid' 'engine restart succeeded' '--monitor-idle-sleep' "$DEVICE_NAME" "$DRIVER_BUNDLE_ID"
  markers "$1" "$2" forbidden 'Anker Mic'
}

check_release_app() { # <app> <label>
  local app="$1" l="$2" plist exe fw aot ents k
  [ -d "$app" ] || { bad "$l missing: ${app#"$ROOT"/}"; return; }
  signed "$l" "$app" deep
  plist="$app/Contents/Info.plist"
  eq "$l CFBundleIdentifier" "$(plist_get "$plist" CFBundleIdentifier)" "$APP_BUNDLE_ID"
  eq "$l CFBundleShortVersionString" "$(plist_get "$plist" CFBundleShortVersionString)" "$VERSION"
  eq "$l CFBundleVersion" "$(plist_get "$plist" CFBundleVersion)" "$BUILD_NUMBER"
  eq "$l LSMinimumSystemVersion" "$(plist_get "$plist" LSMinimumSystemVersion)" "14.0"
  exe="$(plist_get "$plist" CFBundleExecutable)"
  [ -n "$exe" ] && arch_minos "$app/Contents/MacOS/$exe" "$l main executable" || bad "$l has no readable CFBundleExecutable"
  fw="$app/Contents/Frameworks/FlutterMacOS.framework/Versions/A/FlutterMacOS"
  [ -f "$fw" ] || fw="$app/Contents/Frameworks/FlutterMacOS.framework/FlutterMacOS"
  arch_minos "$fw" "$l FlutterMacOS" slice
  aot="$app/Contents/Frameworks/App.framework/Versions/A/App"
  [ -f "$aot" ] || aot="$app/Contents/Frameworks/App.framework/App"
  if [ -f "$aot" ]; then
    arch_minos "$aot" "$l App.framework AOT" arch-only
    markers "$aot" "$l App.framework AOT" required 'helper args parent-pid' '--parent-pid'
  else
    bad "$l has no App.framework AOT image"
  fi
  ents="$(codesign -d --entitlements - --xml "$app" 2>/dev/null || true)"
  if [ -z "$ents" ]; then bad "$l has no readable entitlements"; else
    for k in com.apple.security.network.server com.apple.security.device.audio-input; do
      case "$ents" in *"$k"*) ok "$l entitlements keep $k" ;; *) bad "$l entitlements lack $k" ;; esac
    done
    case "$ents" in *com.apple.security.get-task-allow*) bad "$l entitlements contain get-task-allow" ;; *) ok "$l entitlements have no get-task-allow" ;; esac
  fi
  check_bridge "$app/Contents/Resources/pcm2blackhole" "$l embedded bridge"
  check_pcm2text "$app/Contents/Resources/pcm2text" "$l transcription helper"
}

check_driver() { # <driver-dir>
  local drv="$1" plist exe f
  [ -d "$drv" ] || { bad "dist/r4/$DRIVER_NAME missing"; return; }
  plist="$drv/Contents/Info.plist"
  eq "driver CFBundleIdentifier" "$(plist_get "$plist" CFBundleIdentifier)" "$DRIVER_BUNDLE_ID"
  eq "driver CFBundleName" "$(plist_get "$plist" CFBundleName)" "$DRIVER_CFBUNDLE_NAME"
  eq "driver CFBundleExecutable" "$(plist_get "$plist" CFBundleExecutable)" "$DRIVER_EXECUTABLE"
  eq "driver CFBundleShortVersionString" "$(plist_get "$plist" CFBundleShortVersionString)" "$VERSION"
  eq "driver CFBundleVersion" "$(plist_get "$plist" CFBundleVersion)" "$BUILD_NUMBER"
  eq "driver LSMinimumSystemVersion" "$(plist_get "$plist" LSMinimumSystemVersion)" "14.0"
  exe="$drv/Contents/MacOS/$DRIVER_EXECUTABLE"
  [ -x "$exe" ] || { bad "driver executable missing or not executable"; return; }
  signed "driver" "$drv" deep
  arch_minos "$exe" "driver executable"
  for f in "$drv/Contents/Resources/LICENSE" "$drv/Contents/Resources/NOTICE"; do
    [ -s "$f" ] && ok "driver resource ${f##*/}" || bad "driver missing ${f##*/}"
  done
  markers "$exe" "driver" required "$DEVICE_NAME" "$DRIVER_BUNDLE_ID"
  markers "$exe" "driver" forbidden 'Anker Mic'
}

check_driver_scripts() { # <expanded component dir> <label>
  local comp="$1" label="$2" name info src script src_mode script_mode
  info="$comp/PackageInfo"
  for name in preinstall postinstall; do
    src="$ROOT/packaging/driver-scripts/$name"
    script="$comp/Scripts/$name"
    if [ -f "$info" ] && grep -Eq "<${name}[[:space:]]+file=\"\\./${name}\"" "$info" 2>/dev/null; then
      ok "$label $name: PackageInfo mounts ./$name"
    else
      bad "$label $name: PackageInfo does not mount ./$name"
    fi
    if [ -d "$comp/Scripts" ] && [ ! -L "$comp/Scripts" ]; then
      ok "$label $name: Scripts directory present"
    else
      bad "$label $name: Scripts directory is missing or a symlink"
    fi
    if [ -f "$script" ] && [ ! -L "$script" ]; then
      ok "$label $name: Scripts/$name is a regular file"
    else
      bad "$label $name: Scripts/$name is missing, not a regular file, or a symlink"
      continue
    fi
    if [ -x "$script" ]; then
      ok "$label $name: Scripts/$name is executable"
    else
      bad "$label $name: Scripts/$name is not executable"
    fi
    src_mode="$(stat -f '%Lp' "$src" 2>/dev/null)"
    script_mode="$(stat -f '%Lp' "$script" 2>/dev/null)"
    if [ -n "$src_mode" ] && [ "$script_mode" = "$src_mode" ]; then
      ok "$label $name: Scripts/$name mode $script_mode matches source"
    else
      bad "$label $name: Scripts/$name mode '${script_mode:-unknown}' differs from source '${src_mode:-unknown}'"
    fi
    if cmp -s "$script" "$src"; then
      ok "$label $name: Scripts/$name matches repository source"
    else
      bad "$label $name: Scripts/$name differs from repository source"
    fi
  done
}

check_driver_pkg() { # <pkg> <label>
  local pkg="$1" l="$2" exp distxml ids forbidden bad_id="" comp info id bin
  [ -f "$pkg" ] || { bad "$l missing: ${pkg#"$ROOT"/}"; return; }
  exp="$(mktemp -d "$TMPROOT/drvpkg.XXXXXX")"
  if ! pkgutil --expand-full "$pkg" "$exp/x" >/dev/null 2>&1; then bad "$l cannot expand"; rm -rf "$exp"; return; fi
  distxml="$exp/x/Distribution"
  if [ ! -f "$distxml" ]; then
    bad "$l missing Distribution XML (must be a productbuild archive enforcing arm64 and macOS 14.0)"
    rm -rf "$exp"
    return
  fi
  ids="$(grep -o 'pkg-ref[^>]*id="[^"]*"' "$distxml" 2>/dev/null | sed -n 's/.*id="\([^"]*\)".*/\1/p' | LC_ALL=C sort -u | tr '\n' ' ' | sed 's/ $//')"
  eq "$l Distribution pkg-ref identity" "$ids" "$DRIVER_BUNDLE_ID"
  for forbidden in "$LEGACY_DRIVER_NAME_A" "$LEGACY_DRIVER_NAME_B" "$LEGACY_DRIVER_ID_A" "$LEGACY_DRIVER_ID_B" "dev.d3200.bridge" "soundcoreWork"; do
    grep -Fq -- "$forbidden" "$distxml" && bad_id="$bad_id $forbidden"
  done
  [ -z "$bad_id" ] && ok "$l Distribution writes only final identity" || bad "$l Distribution contains legacy/preview identity:$bad_id"
  if grep -Fq 'hostArchitectures="arm64"' "$distxml" && ! grep -Fq 'x86_64' "$distxml"; then
    ok "$l Distribution restricts hostArchitectures to arm64"
  else
    bad "$l Distribution does not restrict hostArchitectures to arm64"
  fi
  if grep -Fq '<os-version min="14.0"/>' "$distxml"; then
    ok "$l Distribution requires macOS 14.0"
  else
    bad "$l Distribution lacks <os-version min=\"14.0\"/>"
  fi
  comp="$exp/x/driver.pkg"
  if [ ! -d "$comp" ]; then
    bad "$l missing embedded driver.pkg component"
    rm -rf "$exp"
    return
  fi
  info="$comp/PackageInfo"
  id="$(grep -m1 -o 'identifier="[^"]*"' "$info" 2>/dev/null | cut -d'"' -f2)"
  eq "$l PackageInfo identifier" "$id" "$DRIVER_BUNDLE_ID"
  if grep -Fq 'relocatable="false"' "$info" 2>/dev/null; then ok "$l relocatable=false"; else bad "$l lacks relocatable=false"; fi
  if grep -Fq "version=\"$VERSION\"" "$info" && grep -Fq "CFBundleShortVersionString=\"$VERSION\"" "$info" && grep -Fq "CFBundleVersion=\"$BUILD_NUMBER\"" "$info"; then
    ok "$l version/build matches $VERSION+$BUILD_NUMBER"
  else
    bad "$l PackageInfo version/build does not match $VERSION+$BUILD_NUMBER"
  fi
  bin="$comp/Payload/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME/Contents/MacOS/$DRIVER_EXECUTABLE"
  if [ -f "$bin" ]; then
    ok "$l payload includes HAL/$DRIVER_NAME"
    if [ -n "$MANIFEST_DRIVER_SHA" ]; then eq "$l driver payload matches manifest driver_sha256" "$(sha256_of "$bin")" "$MANIFEST_DRIVER_SHA"; fi
    if [ -f "$OUT/$DRIVER_NAME/Contents/MacOS/$DRIVER_EXECUTABLE" ]; then
      cmp -s "$bin" "$OUT/$DRIVER_NAME/Contents/MacOS/$DRIVER_EXECUTABLE" && ok "$l payload matches dist/r4 driver binary" || bad "$l payload differs from dist/r4 driver binary"
    fi
  else
    bad "$l payload missing HAL/$DRIVER_NAME executable"
  fi
  [ -s "$comp/Payload/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME/Contents/Resources/NOTICE" ] && ok "$l payload includes NOTICE" || bad "$l payload missing NOTICE"
  check_driver_scripts "$comp" "$l"
  rm -rf "$exp"
}

check_one_click() { # <pkg>
  local pkg="$1" exp distxml ids expected forbidden id info drvbin app_payload dist_app daot paot lib bad_id=""
  [ -f "$pkg" ] || { bad "dist/$INSTALLER_NAME missing"; return; }
  exp="$(mktemp -d "$TMPROOT/onepkg.XXXXXX")"
  if ! pkgutil --expand-full "$pkg" "$exp/x" >/dev/null 2>&1; then bad "dist/$INSTALLER_NAME cannot expand"; rm -rf "$exp"; return; fi
  distxml="$exp/x/Distribution"
  ids="$(grep -o 'pkg-ref[^>]*id="[^"]*"' "$distxml" 2>/dev/null | sed -n 's/.*id="\([^"]*\)".*/\1/p' | LC_ALL=C sort -u | tr '\n' ' ' | sed 's/ $//')"
  expected="$(printf '%s\n%s\n' "$APP_BUNDLE_ID" "$DRIVER_BUNDLE_ID" | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
  eq "installer Distribution pkg-ref identities" "$ids" "$expected"
  for forbidden in "$LEGACY_DRIVER_NAME_A" "$LEGACY_DRIVER_NAME_B" "$LEGACY_DRIVER_ID_A" "$LEGACY_DRIVER_ID_B" "dev.d3200.bridge" "soundcoreWork"; do
    grep -Fq -- "$forbidden" "$distxml" && bad_id="$bad_id $forbidden"
  done
  [ -z "$bad_id" ] && ok "installer Distribution writes only final identities" || bad "installer Distribution contains legacy/preview identity:$bad_id"
  if grep -Fq 'hostArchitectures="arm64"' "$distxml" && ! grep -Fq 'x86_64' "$distxml"; then ok 'installer Distribution restricts hostArchitectures to arm64'; else bad "installer Distribution does not restrict hostArchitectures to arm64"; fi
  if grep -Fq '<os-version min="14.0"/>' "$distxml"; then ok 'installer Distribution requires macOS 14.0'; else bad 'installer Distribution lacks <os-version min="14.0"/>'; fi
  for id in driver app; do
    info="$exp/x/$id.pkg/PackageInfo"
    if [ -f "$info" ]; then
      local pkg_id
      pkg_id="$(grep -m1 -o 'identifier="[^"]*"' "$info" 2>/dev/null | cut -d'"' -f2)"
      if [ "$id" = driver ]; then eq "installer driver.pkg identifier" "$pkg_id" "$DRIVER_BUNDLE_ID"; else eq "installer app.pkg identifier" "$pkg_id" "$APP_BUNDLE_ID"; fi
      grep -Fq 'relocatable="false"' "$info" && ok "installer $id.pkg relocatable=false" || bad "installer $id.pkg lacks relocatable=false"
    else
      bad "installer $id.pkg PackageInfo missing"
    fi
  done
  drvbin="$exp/x/driver.pkg/Payload/Library/Audio/Plug-Ins/HAL/$DRIVER_NAME/Contents/MacOS/$DRIVER_EXECUTABLE"
  if [ -f "$drvbin" ]; then
    if [ -n "$MANIFEST_DRIVER_SHA" ]; then eq "installer driver payload matches manifest driver_sha256" "$(sha256_of "$drvbin")" "$MANIFEST_DRIVER_SHA"; fi
  else
    bad "installer driver.pkg payload missing HAL/$DRIVER_NAME executable"
  fi
  app_payload="$exp/x/app.pkg/Payload/$APP_NAME"
  if [ -d "$app_payload" ]; then check_release_app "$app_payload" "installer app payload"; else bad "installer app.pkg payload missing $APP_NAME"; fi
  dist_app="$DIST/$APP_NAME"
  if [ -d "$dist_app" ] && [ -d "$app_payload" ]; then
    for rel in "Contents/Resources/pcm2blackhole" "Contents/Resources/pcm2text"; do
      cmp -s "$dist_app/$rel" "$app_payload/$rel" && ok "installer $rel matches dist app" || bad "installer $rel differs from dist app"
    done
    daot="$dist_app/Contents/Frameworks/App.framework/Versions/A/App"
    paot="$app_payload/Contents/Frameworks/App.framework/Versions/A/App"
    if [ ! -f "$daot" ]; then
      daot="$dist_app/Contents/Frameworks/App.framework/App"; paot="$app_payload/Contents/Frameworks/App.framework/App"
    fi
    [ -f "$daot" ] && [ -f "$paot" ] && cmp -s "$daot" "$paot" && ok "installer App.framework AOT matches dist app" || bad "installer App.framework AOT differs from dist app"
    for lib in Cmlx.framework libswiftCompatibilitySpan.dylib; do
      if diff -rq "$dist_app/Contents/Resources/pcm2text-libs/$lib" "$app_payload/Contents/Resources/pcm2text-libs/$lib" >/dev/null 2>&1; then
        ok "installer pcm2text-libs/$lib matches dist app"
      else
        bad "installer pcm2text-libs/$lib differs from dist app"
      fi
    done
  fi
  check_driver_scripts "$exp/x/driver.pkg" "installer driver.pkg"
  rm -rf "$exp"
}

check_deployable() {
  local f d tool required built_at
  section "deployable artifacts"
  for tool in pkgutil plutil lipo vtool codesign strings nm otool cmp shasum stat; do
    if ! command -v "$tool" >/dev/null 2>&1; then echo "deployable mode requires macOS build tools; missing: $tool" >&2; exit 2; fi
  done
  if ! parse_version; then bad "soundcore-manager/pubspec.yaml has no parseable version"; return; fi
  ok "pubspec.yaml version $VERSION+$BUILD_NUMBER"
  for f in "$DIST/$INSTALLER_NAME" "$DIST/$DRIVER_PKG_NAME" "$OUT/$DRIVER_PKG_NAME" "$MANIFEST" "$SUMS"; do
    [ -s "$f" ] && ok "artifact ${f#"$ROOT"/}" || bad "missing or empty artifact: ${f#"$ROOT"/}"
  done
  for d in "$DIST/$APP_NAME" "$OUT/$DRIVER_NAME"; do
    [ -d "$d" ] && ok "artifact ${d#"$ROOT"/}" || bad "missing artifact directory: ${d#"$ROOT"/}"
  done
  if [ -x "$DIST/uninstall.sh" ] && cmp -s packaging/uninstall.sh "$DIST/uninstall.sh"; then ok "dist/uninstall.sh matches packaging/uninstall.sh"; else bad "dist/uninstall.sh missing, not executable or differs from packaging/uninstall.sh"; fi
  if [ -f "$DIST/$NOTES_NAME" ] && cmp -s packaging/install-notes.txt "$DIST/$NOTES_NAME"; then ok "dist/$NOTES_NAME matches packaging/install-notes.txt"; else bad "dist/$NOTES_NAME missing or differs from packaging/install-notes.txt"; fi
  if [ -f "$MANIFEST" ]; then
    built_at="$(sed -n 's/^built_at=//p' "$MANIFEST" | head -1)"
    re "manifest built_at" "$built_at" '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
    MANIFEST_DRIVER_SHA="$(sed -n 's/^driver_sha256=//p' "$MANIFEST" | head -1)"
    MANIFEST_PCM2TEXT_SHA="$(sed -n 's/^pcm2text_sha256=//p' "$MANIFEST" | head -1)"
    re "manifest driver_sha256" "$MANIFEST_DRIVER_SHA" '^[0-9a-f]{64}$'
    re "manifest pcm2text_sha256" "$MANIFEST_PCM2TEXT_SHA" '^[0-9a-f]{64}$'
    for required in "driver_source=dist/r4/$DRIVER_NAME" "app_aot_marker=helper args parent-pid" \
      "app_name=$APP_NAME" "pcm2text_source=mlx-swift" "pcm2text_mlx=mlx-swift 0.33.1 / mlx-audio-swift v0.2.2"; do
      if grep -Fqx -- "$required" "$MANIFEST" 2>/dev/null; then ok "manifest has $required"; else bad "manifest missing exact line: $required"; fi
    done
    if grep -Eq '^pcm2text_backend_mode=' "$MANIFEST"; then bad "manifest contains removed pcm2text_backend_mode"; else ok "manifest has no pcm2text_backend_mode"; fi
  fi
  if bash packaging/checksums.sh verify "$DIST" >/dev/null 2>&1; then ok "dist/SHA256SUMS covers the deployable set"; else bad "dist/SHA256SUMS is stale or incomplete"; fi
  check_release_app "$DIST/$APP_NAME" "dist/$APP_NAME"
  check_driver "$OUT/$DRIVER_NAME"
  if [ -n "$MANIFEST_DRIVER_SHA" ] && [ -x "$OUT/$DRIVER_NAME/Contents/MacOS/$DRIVER_EXECUTABLE" ]; then
    eq "driver binary matches manifest driver_sha256" "$(sha256_of "$OUT/$DRIVER_NAME/Contents/MacOS/$DRIVER_EXECUTABLE")" "$MANIFEST_DRIVER_SHA"
  fi
  if [ -n "$MANIFEST_PCM2TEXT_SHA" ] && [ -f "$DIST/$APP_NAME/Contents/Resources/pcm2text" ]; then
    eq "embedded pcm2text matches manifest pcm2text_sha256" "$(sha256_of "$DIST/$APP_NAME/Contents/Resources/pcm2text")" "$MANIFEST_PCM2TEXT_SHA"
  fi
  check_driver_pkg "$DIST/$DRIVER_PKG_NAME" "dist/$DRIVER_PKG_NAME"
  check_driver_pkg "$OUT/$DRIVER_PKG_NAME" "dist/r4/$DRIVER_PKG_NAME"
  check_one_click "$DIST/$INSTALLER_NAME"
}

if [ "$MODE" = deployable ]; then
  check_deployable
elif [ "$MODE" = driver-scripts ]; then
  for tool in stat grep cmp; do
    if ! command -v "$tool" >/dev/null 2>&1; then echo "driver-scripts mode requires macOS tools; missing: $tool" >&2; exit 2; fi
  done
  check_driver_scripts "$SCRIPTS_DIR" "$SCRIPTS_LABEL"
else
  check_static
fi
printf '\nverify: %d ok, %d failed\n' "$PASS" "$FAIL"
if [ "$FAIL" -ne 0 ]; then echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: PASS"
