#!/bin/bash
# License, notice and public-identity gate.
#
# Checks that the files a public source release ships tell one consistent
# story about licensing and product identity:
#   1. root LICENSE — MIT text for the project's own code + explicit scope
#   2. NOTICE — attribution, same-name/different-object rule, image rights
#   3. THIRD-PARTY.md — third-party inventory + all-OSI-approved dependency
#      statement, plus reverse assertions against stale FlutterBluePlus /
#      non-OSI / commercial-license wording in LICENSE, NOTICE and
#      THIRD-PARTY.md
#   4. upstream notices — soundcore-manager (MIT) and blackhole-src
#      (GPL-3.0-only modified build) kept intact
#   5. LICENSES/ — vendored texts present (including the native engine
#      components), LICENSES/native-dependencies.tsv well-formed, and
#      SHA256SUMS verifies
#   6. no draft / candidate / placeholder wording in license-facing docs
#   7. packaging docs agree with packaging/product.env, and the public tree
#      contains no preview bundle ID, private-doc reference or personal path
#   8. public docs and dependency manifests carry no stale FlutterBluePlus
#      wording (CHANGELOG.md is intentionally excluded: it keeps history)
#
# It works with or without .git metadata (a `.git` directory, a `.git` gitdir
# pointer file in a linked worktree or submodule, or none inside `git archive`),
# never runs flutter/xcodebuild, never needs sudo and touches no system path.
#
# Usage:
#   ./packaging/verify-license.sh
#
# Exit 0 only when every check passed.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2
PRODUCT_ENV="$ROOT/packaging/product.env"
[ -f "$PRODUCT_ENV" ] || { echo "missing product env: $PRODUCT_ENV" >&2; exit 2; }
# shellcheck disable=SC1090
. "$PRODUCT_ENV"

FAIL=0
CHECKS=0

pass() { CHECKS=$((CHECKS + 1)); printf 'OK    %s\n' "$*"; }
fail() { CHECKS=$((CHECKS + 1)); FAIL=1; printf 'FAIL  %s\n' "$*" >&2; }

group() { printf '\n== %s\n' "$*"; }

# has <file> <fixed-string> <description>
has() {
  if [ -f "$1" ] && grep -F -- "$2" "$1" >/dev/null 2>&1; then
    pass "$3"
  else
    fail "$3 (missing \"$2\" in $1)"
  fi
}

# lacks <file> <fixed-string> <description>
lacks() {
  if [ -f "$1" ] && grep -F -- "$2" "$1" >/dev/null 2>&1; then
    fail "$3 (found forbidden \"$2\" in $1)"
  else
    pass "$3"
  fi
}

# has_re <file> <ere> <description>
has_re() {
  if [ -f "$1" ] && grep -E -- "$2" "$1" >/dev/null 2>&1; then
    pass "$3"
  else
    fail "$3 (missing /$2/ in $1)"
  fi
}

# lacks_re <file> <ere> <description>
lacks_re() {
  if [ -f "$1" ] && grep -E -- "$2" "$1" >/dev/null 2>&1; then
    fail "$3 (found /$2/ in $1)"
  else
    pass "$3"
  fi
}

# Git metadata exists for a regular checkout (.git directory) and for a linked
# worktree or submodule (.git file containing a `gitdir:` pointer). A tarball
# extract has neither; treat any .git entry as a git checkout (fail-closed if
# it is unusable).
has_git_metadata() { [ -e "$ROOT/.git" ]; }

# ---------------------------------------------------------------------------
# 1. root LICENSE: MIT text + owner + explicit scope
# ---------------------------------------------------------------------------
group "1 root LICENSE (MIT text + scope)"
has LICENSE "MIT License" "LICENSE opens with the MIT title"
has LICENSE "Copyright (c) 2026 Lionelsy" "root copyright holder is Lionelsy"
has LICENSE "Portions Copyright (c) 2026 Rocky Shi" "upstream MIT attribution kept in LICENSE"
has LICENSE "Permission is hereby granted, free of charge" "MIT grant text present"
has LICENSE "THE SOFTWARE IS PROVIDED" "MIT warranty disclaimer present"
has LICENSE "License scope" "LICENSE states the license scope"
has LICENSE "GPL-3.0-only" "LICENSE scopes blackhole-src as GPL-3.0-only"
has LICENSE "blackhole-src/" "LICENSE names the GPL directory"
has LICENSE "under an OSI-approved open-source license" "LICENSE states all software dependencies use OSI-approved licenses"
has LICENSE "not covered by the MIT or GPL-3.0-only grants" "LICENSE excludes image/brand rights"
has LICENSE "engine/" "LICENSE scopes engine/ under the MIT grant"
has LICENSE "local transcription helper" "LICENSE describes engine/ as the local transcription helper"
has LICENSE "examples/" "LICENSE scopes examples/ under the MIT grant"
has LICENSE "examples/asr-shims/README.md" "LICENSE names the optional ASR examples"
lacks_re LICENSE '<COPYRIGHT[[:space:]]+HOLDER' "no unresolved copyright placeholder"
# Reverse assertions: the dependency tree is all-OSI now, so stale
# FlutterBluePlus / non-commercial wording must be gone. Keep the bare
# "relicens" check off LICENSE (its "not relicensed" clause is legitimate)
# and never match bare "商业许可" (the standard sentence says "非商业许可").
lacks LICENSE "FlutterBluePlus" "LICENSE no longer lists FlutterBluePlus"
lacks LICENSE "flutter_blue_plus" "LICENSE no longer references flutter_blue_plus"
lacks LICENSE "营利使用" "LICENSE has no commercial-use restriction wording"
lacks LICENSE "需商业许可" "LICENSE has no commercial-license requirement wording (需商业许可)"
lacks LICENSE "需要商业许可" "LICENSE has no commercial-license requirement wording (需要商业许可)"
lacks LICENSE "商业授权" "LICENSE has no commercial-authorization wording"
lacks LICENSE "relicensing is prohibited" "LICENSE no longer states relicensing is prohibited"
lacks LICENSE "禁止再许可" "LICENSE no longer prohibits sublicensing"

# ---------------------------------------------------------------------------
# 2. NOTICE: attribution, same-name rule, image rights, OSI statement
# ---------------------------------------------------------------------------
group "2 NOTICE (attribution + identity)"
has NOTICE "同名但不是同一个对象" "NOTICE explains the same-name/different-object rule"
has NOTICE "$DRIVER_NAME" "NOTICE names the driver bundle"
has NOTICE "$DRIVER_BUNDLE_ID" "NOTICE names the driver bundle ID"
has NOTICE "GPL-3.0-only" "NOTICE scopes the driver under GPL-3.0-only"
has NOTICE "**engine/**" "NOTICE lists engine/ ownership and license scope"
has NOTICE "本地转写 helper" "NOTICE describes engine/ as the local transcription helper"
has NOTICE "examples/" "NOTICE includes examples/ in the root license scope"
has NOTICE "blackhole-src/NOTICE" "NOTICE points at the GPL modification notice"
has NOTICE "Rocky Shi" "NOTICE keeps the upstream MIT attribution"
has NOTICE "全部软件依赖均采用 OSI 认可的开源许可" "NOTICE states all software dependencies use OSI-approved licenses"
has NOTICE "图片与品牌素材" "NOTICE has an image/brand-rights section"
has NOTICE "不在本项目的 MIT 或 GPL-3.0-only 授权范围内" "NOTICE excludes image/brand rights"
has NOTICE "$LEGACY_DRIVER_NAME_A" "NOTICE lists the oldest legacy bundle"
has NOTICE "$LEGACY_DRIVER_ID_A" "NOTICE lists the oldest legacy bundle ID"
has NOTICE "$LEGACY_DRIVER_NAME_B" "NOTICE lists the second legacy bundle"
has NOTICE "$LEGACY_DRIVER_ID_B" "NOTICE lists the second legacy bundle ID"
# Reverse assertions: stale FlutterBluePlus / non-commercial wording must be
# gone. Never match bare "商业许可": the required OSI sentence contains
# "非商业许可".
lacks NOTICE "FlutterBluePlus" "NOTICE no longer lists FlutterBluePlus"
lacks NOTICE "flutter_blue_plus" "NOTICE no longer references flutter_blue_plus"
lacks NOTICE "营利使用" "NOTICE has no commercial-use restriction wording"
lacks NOTICE "需商业许可" "NOTICE has no commercial-license requirement wording (需商业许可)"
lacks NOTICE "需要商业许可" "NOTICE has no commercial-license requirement wording (需要商业许可)"
lacks NOTICE "商业授权" "NOTICE has no commercial-authorization wording"
lacks NOTICE "relicens" "NOTICE has no relicense/relicensing wording"
lacks NOTICE "relicensing is prohibited" "NOTICE no longer states relicensing is prohibited"
lacks NOTICE "禁止再许可" "NOTICE no longer prohibits sublicensing"

# ---------------------------------------------------------------------------
# 3. THIRD-PARTY.md: inventory + all-OSI-approved dependency statement
# ---------------------------------------------------------------------------
group "3 THIRD-PARTY.md (third-party inventory)"
for comp in "flutter_opus" "libopus" "pointycastle" "Material Icons" \
  "pcm2text" "transcribe.cpp" "ggml" "miniz" "silero_vad"; do
  has THIRD-PARTY.md "$comp" "THIRD-PARTY.md lists $comp"
done
has THIRD-PARTY.md "全部软件依赖均采用 OSI 认可的开源许可" "THIRD-PARTY.md states all software dependencies use OSI-approved licenses"
has THIRD-PARTY.md "native-dependencies.tsv" "THIRD-PARTY.md references native-dependencies.tsv"
has THIRD-PARTY.md "LICENSES/transcribe.cpp-0.6.0-LICENSE.txt" "THIRD-PARTY.md references the transcribe.cpp license text"
has THIRD-PARTY.md "LICENSES/ggml-LICENSE.txt" "THIRD-PARTY.md references the ggml license text"
has THIRD-PARTY.md "LICENSES/miniz-LICENSE.txt" "THIRD-PARTY.md references the miniz license text"
has THIRD-PARTY.md "LICENSES/silero_vad-LICENSE.txt" "THIRD-PARTY.md references the silero_vad license text"
has THIRD-PARTY.md "未使用任何第三方 HTTP 库" "THIRD-PARTY.md states pcm2text uses no third-party HTTP library"
has THIRD-PARTY.md "模型权重不进入仓库，也不随仓库捆绑" "THIRD-PARTY.md states model weights are not bundled"
has THIRD-PARTY.md "可选下载" "THIRD-PARTY.md marks model weights as optional downloads"
has THIRD-PARTY.md "transcribe-native-0.6.0-macos-arm64-metal.tar.gz" "THIRD-PARTY.md records the pinned upstream release artifacts"
has THIRD-PARTY.md "transcribe-native-0.6.0-macos-x86_64-cpu.tar.gz" "THIRD-PARTY.md records the pinned x86_64 upstream release artifact"
lacks THIRD-PARTY.md "禁止二进制分发" "no false claim that binary distribution is forbidden"
has THIRD-PARTY.md "BSD-3-Clause" "libopus/Flutter licenses inventoried"
has THIRD-PARTY.md "CC BY 4.0" "Material Icons CC BY 4.0 stated"
has THIRD-PARTY.md "GPLv3 §6" "GPL corresponding-source mechanism stated"
has THIRD-PARTY.md "对应源码" "GPL corresponding source requirement stated"
# Reverse assertions: stale FlutterBluePlus / non-commercial wording must be
# gone. Never match bare "商业许可": the required OSI sentence contains
# "非商业许可".
lacks THIRD-PARTY.md "FlutterBluePlus" "THIRD-PARTY.md no longer lists FlutterBluePlus"
lacks THIRD-PARTY.md "flutter_blue_plus" "THIRD-PARTY.md no longer references flutter_blue_plus"
lacks THIRD-PARTY.md "营利使用" "THIRD-PARTY.md has no commercial-use restriction wording"
lacks THIRD-PARTY.md "需商业许可" "THIRD-PARTY.md has no commercial-license requirement wording (需商业许可)"
lacks THIRD-PARTY.md "需要商业许可" "THIRD-PARTY.md has no commercial-license requirement wording (需要商业许可)"
lacks THIRD-PARTY.md "商业授权" "THIRD-PARTY.md has no commercial-authorization wording"
lacks THIRD-PARTY.md "relicens" "THIRD-PARTY.md has no relicense/relicensing wording"
lacks THIRD-PARTY.md "relicensing is prohibited" "THIRD-PARTY.md no longer states relicensing is prohibited"
lacks THIRD-PARTY.md "禁止再许可" "THIRD-PARTY.md no longer prohibits sublicensing"

# ---------------------------------------------------------------------------
# 3b. public docs: no stale FlutterBluePlus / flutter_blue_plus wording
# ---------------------------------------------------------------------------
group "3b public docs (no stale FlutterBluePlus references)"
# CHANGELOG.md is deliberately excluded: it keeps the historical entries that
# document the removal. Missing files pass via lacks(), keeping the tarball
# fixture in verify-license-coverage-test.sh working without every doc.
for f in \
  LICENSE NOTICE THIRD-PARTY.md \
  CONTRIBUTING.md \
  README.md README.en.md \
  INSTALL.md INSTALL.en.md \
  DEPLOYMENT.md SECURITY.md \
  docs/README.md docs/RELEASING.md \
  docs/architecture.md docs/architecture.en.md \
  docs/install-from-source.md docs/install-from-source.en.md \
  docs/contributing/verification.md \
  soundcore-manager/README.md \
  packaging/README.md packaging/install-notes.txt \
  packaging/ci/release-notes-template.md \
  .github/pull_request_template.md; do
  lacks "$f" "FlutterBluePlus" "$f has no stale FlutterBluePlus reference"
  lacks "$f" "flutter_blue_plus" "$f has no stale flutter_blue_plus reference"
done

# ---------------------------------------------------------------------------
# 3c. dependency manifests: FlutterBluePlus must stay out of the tree
# ---------------------------------------------------------------------------
group "3c dependency manifests (no FlutterBluePlus dependency)"
for f in \
  soundcore-manager/pubspec.yaml \
  soundcore-manager/pubspec.lock \
  soundcore-manager/macos/Flutter/GeneratedPluginRegistrant.swift; do
  lacks "$f" "flutter_blue_plus" "$f has no flutter_blue_plus dependency"
  lacks "$f" "FlutterBluePlus" "$f has no FlutterBluePlus dependency"
done

# ---------------------------------------------------------------------------
# 4. upstream notices: soundcore-manager MIT, blackhole-src GPL
# ---------------------------------------------------------------------------
group "4 upstream and driver notices"
has soundcore-manager/LICENSE "MIT License" "upstream soundcore-manager LICENSE is MIT"
has soundcore-manager/LICENSE "Copyright (c) 2026 Rocky Shi" "upstream MIT copyright preserved verbatim"
has soundcore-manager/LICENSE.local "MIT License" "LICENSE.local is MIT"
has soundcore-manager/LICENSE.local "Copyright (c) 2026 Lionelsy" "LICENSE.local names the local copyright"
has soundcore-manager/LICENSE.local "Rocky Shi" "LICENSE.local keeps the upstream notice"
has soundcore-manager/LICENSE.local "replace or modify the upstream notice" "LICENSE.local does not replace the upstream license"
has blackhole-src/LICENSE "GNU GENERAL PUBLIC LICENSE" "blackhole-src LICENSE contains the GPL text"
has blackhole-src/LICENSE "Version 3" "blackhole-src LICENSE is GPLv3"
has blackhole-src/LICENSE "Existential Audio" "blackhole-src LICENSE keeps the upstream reservation"
has blackhole-src/NOTICE "GPL-3.0-only" "blackhole-src NOTICE states GPL-3.0-only"
has blackhole-src/NOTICE "Copyright (C) 2019 Existential Audio Inc." "blackhole-src NOTICE keeps upstream copyright"
has blackhole-src/NOTICE "Copyright (c) 2026 Lionelsy" "blackhole-src NOTICE declares the modification"
has blackhole-src/NOTICE "not relicensed" "blackhole-src NOTICE does not relicense upstream docs/assets"
has blackhole-src/BlackHole/BlackHole.c "GPL-3.0-only" "BlackHole.c header carries the GPL scope"
has blackhole-src/BlackHole/BlackHole.c "Modified 2026-12 by Lionelsy" "BlackHole.c header carries the GPLv3 5(a) modification notice"

# ---------------------------------------------------------------------------
# 4b. installer scripts must keep their executable bit (tarball and git index)
# ---------------------------------------------------------------------------
group "4b installer script permissions"
for s in packaging/driver-scripts/preinstall packaging/driver-scripts/postinstall; do
  if [ -f "$s" ] && [ -x "$s" ]; then
    pass "$s is present and executable"
  else
    fail "$s is missing or not executable (Installer silently skips it)"
  fi
done
if has_git_metadata; then
  if ! command -v git >/dev/null 2>&1; then
    fail "git is unavailable but .git exists; cannot verify driver-scripts mode 100755 in the index"
  else
    git_rc=0
    git_out="$(git -C "$ROOT" ls-files -s -- packaging/driver-scripts/preinstall packaging/driver-scripts/postinstall 2>/dev/null)" || git_rc=$?
    if [ "$git_rc" -ne 0 ]; then
      fail "git ls-files -s for driver-scripts failed (rc=$git_rc)"
    else
      git_bad=0
      git_lines=0
      seen_pre=0
      seen_post=0
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        git_lines=$((git_lines + 1))
        mode="$(printf '%s\n' "$line" | awk '{print $1}')"
        stage="$(printf '%s\n' "$line" | awk '{print $3}')"
        path="$(printf '%s\n' "$line" | cut -f2)"
        case "$path" in
          packaging/driver-scripts/preinstall) seen_pre=$((seen_pre + 1)) ;;
          packaging/driver-scripts/postinstall) seen_post=$((seen_post + 1)) ;;
          *) git_bad=1; printf '      unexpected indexed path: %s\n' "$path" >&2 ;;
        esac
        if [ "$mode" != "100755" ] || [ "$stage" != "0" ]; then
          git_bad=1
          printf '      bad index mode/stage: %s\n' "$line" >&2
        fi
      done <<< "$git_out"
      if [ "$git_bad" -eq 0 ] && [ "$git_lines" -eq 2 ] \
         && [ "$seen_pre" -eq 1 ] && [ "$seen_post" -eq 1 ]; then
        pass "git index records both driver-scripts as mode 100755"
      else
        fail "git index must record exactly two driver-scripts entries at mode 100755 (lines=$git_lines pre=$seen_pre post=$seen_post)"
      fi
    fi
  fi
else
  pass "no .git metadata; driver-scripts permissions verified from filesystem bits"
fi

# ---------------------------------------------------------------------------
# 5. LICENSES/: vendored texts present + SHA256SUMS verifies
# ---------------------------------------------------------------------------
group "5 LICENSES/ inventory + SHA256SUMS"
for f in \
  GPL-3.0.txt \
  GPL-3.0-BlackHole.txt \
  Flutter-SDK-LICENSE.txt \
  MIT-Soundcore-Manager.txt \
  libopus-COPYING.txt \
  flutter_opus-1.0.4-LICENSE.txt \
  MaterialIcons-LICENSE.txt \
  MaterialIcons-ATTRIBUTION.txt \
  pointycastle-4.0.0-LICENSE.txt \
  pointycastle-4.0.0-LICENSE-scrypt.txt \
  transcribe.cpp-0.6.0-LICENSE.txt \
  ggml-LICENSE.txt \
  miniz-LICENSE.txt \
  silero_vad-LICENSE.txt \
  pub-dependencies.tsv \
  native-dependencies.tsv; do
  if [ -s "LICENSES/$f" ]; then
    pass "LICENSES/$f present"
  else
    fail "LICENSES/$f missing or empty"
  fi
done
# Native engine license texts: attribution lines and the MIT grant/disclaimer
# must be intact (miniz uses the MIT-equivalent permission text without the
# "MIT License" title, so check its copyright + grant + disclaimer instead).
has LICENSES/transcribe.cpp-0.6.0-LICENSE.txt "MIT License" "transcribe.cpp license text is MIT"
has LICENSES/transcribe.cpp-0.6.0-LICENSE.txt "Copyright (c) 2026 The transcribe.cpp authors" "transcribe.cpp license keeps upstream copyright"
has LICENSES/transcribe.cpp-0.6.0-LICENSE.txt "Permission is hereby granted, free of charge" "transcribe.cpp license keeps MIT grant"
has LICENSES/transcribe.cpp-0.6.0-LICENSE.txt "THE SOFTWARE IS PROVIDED" "transcribe.cpp license keeps MIT disclaimer"
has LICENSES/ggml-LICENSE.txt "MIT License" "ggml license text is MIT"
has LICENSES/ggml-LICENSE.txt "Copyright (c) 2023-2026 The ggml authors" "ggml license keeps upstream copyright"
has LICENSES/ggml-LICENSE.txt "Permission is hereby granted, free of charge" "ggml license keeps MIT grant"
has LICENSES/ggml-LICENSE.txt "THE SOFTWARE IS PROVIDED" "ggml license keeps MIT disclaimer"
has LICENSES/miniz-LICENSE.txt "Copyright 2013-2014 RAD Game Tools and Valve Software" "miniz license keeps upstream copyright"
has LICENSES/miniz-LICENSE.txt "Permission is hereby granted, free of charge" "miniz license keeps MIT grant"
has LICENSES/miniz-LICENSE.txt "THE SOFTWARE IS PROVIDED" "miniz license keeps MIT disclaimer"
has LICENSES/silero_vad-LICENSE.txt "MIT License" "silero_vad license text is MIT"
has LICENSES/silero_vad-LICENSE.txt "Copyright (c) 2020-present Silero Team" "silero_vad license keeps upstream copyright"
has LICENSES/silero_vad-LICENSE.txt "Permission is hereby granted, free of charge" "silero_vad license keeps MIT grant"
has LICENSES/silero_vad-LICENSE.txt "THE SOFTWARE IS PROVIDED" "silero_vad license keeps MIT disclaimer"

# Native dependency TSV: 7 columns in the pub-TSV shape, explicit fields and
# the four engine components must be present.
if [ -s LICENSES/native-dependencies.tsv ]; then
  if awk -F'\t' '
    $1 == "name" && $2 == "version" && $3 == "direct" && $4 == "license" && $5 == "origin" && $6 == "obligations" && $7 == "notes" { found = 1 }
    END { exit !found }
  ' LICENSES/native-dependencies.tsv; then
    pass "native-dependencies.tsv has the 7-column pub-TSV header"
  else
    fail "native-dependencies.tsv is missing the 7-column pub-TSV header"
  fi
  native_tsv_errors="$(awk -F'\t' '
    /^#/ { next }
    $1 == "name" && $2 == "version" { next }
    NF != 7 { printf "line %d has %d column(s), expected 7; ", NR, NF; bad = 1 }
    $1 == "" || $2 == "" || $3 == "" || $4 == "" || $5 == "" || $6 == "" || $7 == "" {
      printf "line %d has an empty field; ", NR; bad = 1
    }
    END { exit bad }
  ' LICENSES/native-dependencies.tsv 2>/dev/null || true)"
  if [ -z "$native_tsv_errors" ] && [ "$(awk -F'\t' '/^#/ { next } $1 == "name" && $2 == "version" { next } NF == 7 { n++ } END { print n + 0 }' LICENSES/native-dependencies.tsv)" -gt 0 ]; then
    pass "native-dependencies.tsv rows have 7 non-empty columns"
  else
    fail "native-dependencies.tsv has malformed or empty rows (${native_tsv_errors:-no data rows})"
  fi
  for comp in transcribe.cpp ggml miniz silero_vad; do
    lic="$(awk -F'\t' -v c="$comp" '$1 == c { print $4 }' LICENSES/native-dependencies.tsv)"
    if [ -n "$lic" ]; then
      pass "native-dependencies.tsv lists $comp"
    else
      fail "native-dependencies.tsv is missing required component $comp"
    fi
  done
else
  fail "native-dependencies.tsv missing or empty; cannot validate native inventory"
fi
if [ -s LICENSES/SHA256SUMS ]; then
  pass "LICENSES/SHA256SUMS present"
else
  fail "LICENSES/SHA256SUMS missing or empty"
fi
# Every manifest entry must point at a vendored file under LICENSES/, with no
# duplicates and no self-entry. Parse the manifest rather than trusting it.
manifest_bad=0
manifest_seen="$(mktemp "${TMPDIR:-/tmp}/license-sums.XXXXXX")"
while read -r sum path rest; do
  [ -n "${sum:-}" ] || continue
  case "$sum" in \#*) continue ;; esac
  if [ -z "${path:-}" ] || [ -n "${rest:-}" ]; then
    manifest_bad=1
    printf '      malformed line: %s %s %s\n' "$sum" "${path:-}" "${rest:-}" >&2
    continue
  fi
  case "$path" in
    LICENSES/*) ;;
    *) manifest_bad=1; printf '      entry outside LICENSES/: %s\n' "$path" >&2 ;;
  esac
  [ "$path" = "LICENSES/SHA256SUMS" ] && { manifest_bad=1; echo "      manifest lists itself" >&2; }
  if grep -qxF "$path" "$manifest_seen" 2>/dev/null; then
    manifest_bad=1
    printf '      duplicate entry: %s\n' "$path" >&2
  fi
  printf '%s\n' "$path" >> "$manifest_seen"
  if [ ! -s "$path" ]; then
    manifest_bad=1
    printf '      missing file: %s\n' "$path" >&2
  fi
done < LICENSES/SHA256SUMS
rm -f "$manifest_seen"
if [ "$manifest_bad" -eq 0 ]; then
  pass "SHA256SUMS entries are well-formed, unique and point at present files"
else
  fail "SHA256SUMS contains malformed, duplicate or missing entries"
fi
if command -v shasum >/dev/null 2>&1; then
  if (shasum -a 256 -c LICENSES/SHA256SUMS) >/dev/null 2>&1; then
    pass "shasum -a 256 -c LICENSES/SHA256SUMS verifies"
  else
    fail "shasum -a 256 -c LICENSES/SHA256SUMS does not verify"
  fi
else
  fail "shasum not available; cannot verify LICENSES/SHA256SUMS"
fi
# Dynamic closure: every regular file under LICENSES/ except SHA256SUMS must
# have an entry in SHA256SUMS, and every entry must be an existing file.
license_listed="$(mktemp "${TMPDIR:-/tmp}/license-listed.XXXXXX")"
license_actual="$(mktemp "${TMPDIR:-/tmp}/license-actual.XXXXXX")"
while read -r sum path rest; do
  [ -n "${sum:-}" ] || continue
  case "$sum" in \#*) continue ;; esac
  [ -n "${path:-}" ] && printf '%s\n' "$path" >> "$license_listed"
done < LICENSES/SHA256SUMS
LC_ALL=C sort -u "$license_listed" > "$license_listed.sorted"
find LICENSES -type f ! -name SHA256SUMS -print | LC_ALL=C sort > "$license_actual"
if cmp -s "$license_listed.sorted" "$license_actual"; then
  pass "LICENSES/ files and SHA256SUMS entries match exactly"
else
  fail "LICENSES/ files and SHA256SUMS entries differ (unlisted file or missing entry)"
  diff -u "$license_listed.sorted" "$license_actual" 2>/dev/null | sed -n '1,12p' | sed 's/^/      /' >&2 || true
fi
rm -f "$license_listed" "$license_listed.sorted" "$license_actual"
for f in \
  LICENSES/transcribe.cpp-0.6.0-LICENSE.txt \
  LICENSES/ggml-LICENSE.txt \
  LICENSES/miniz-LICENSE.txt \
  LICENSES/silero_vad-LICENSE.txt \
  LICENSES/native-dependencies.tsv; do
  if [ -f LICENSES/SHA256SUMS ] \
     && awk -v p="$f" 'length($1) == 64 && $1 ~ /^[0-9a-f]+$/ && $2 == p { found = 1 } END { exit !found }' LICENSES/SHA256SUMS 2>/dev/null; then
    pass "SHA256SUMS lists $f"
  else
    fail "SHA256SUMS is missing a checksum entry for $f"
  fi
done

# ---------------------------------------------------------------------------
# 6. no draft / candidate / placeholder wording
# ---------------------------------------------------------------------------
group "6 no draft wording in license-facing docs"
DRAFT_PAT='STATUS:[[:space:]]*DRAFT|未定稿|候选稿|候选许可|<COPYRIGHT HOLDER|owner to confirm|owner 尚未'
for f in \
  LICENSE NOTICE THIRD-PARTY.md \
  soundcore-manager/LICENSE.local \
  blackhole-src/NOTICE \
  packaging/README.md packaging/install-notes.txt packaging/driver/DEPRECATED.md; do
  if [ ! -f "$f" ]; then
    fail "$f missing"
    continue
  fi
  if grep -E -- "$DRAFT_PAT" "$f" >/dev/null 2>&1; then
    fail "$f still contains draft/candidate wording: $(grep -nE -- "$DRAFT_PAT" "$f" | head -1)"
  else
    pass "$f has no draft/candidate wording"
  fi
done

# ---------------------------------------------------------------------------
# 7. packaging docs agree with product.env; public tree stays clean
# ---------------------------------------------------------------------------
group "7 packaging identity consistency + public-tree hygiene"

# Public files only: tracked files when .git metadata exists (directory or
# gitdir pointer file), otherwise everything the tarball ships (a git-archive
# extract has no private/untracked material).
public_packaging_files() {
  if has_git_metadata && command -v git >/dev/null 2>&1; then
    git -C "$ROOT" ls-files -- packaging | while IFS= read -r f; do
      [ -f "$ROOT/$f" ] && printf '%s\n' "$f"
    done
  else
    find packaging -type f \( -name '*.sh' -o -name '*.md' -o -name '*.txt' -o -name 'product.env' \) -print | sort
  fi
}

for f in packaging/README.md packaging/install-notes.txt packaging/driver/DEPRECATED.md; do
  has "$f" "$DRIVER_NAME" "$f names the current driver bundle"
  has "$f" "$DRIVER_BUNDLE_ID" "$f names the current driver bundle ID"
done
has packaging/README.md "$APP_NAME" "packaging README names the app bundle"
has packaging/README.md "$APP_DISPLAY_NAME" "packaging README names the display name"
has packaging/README.md "$APP_BUNDLE_ID" "packaging README names the app bundle ID"
has packaging/README.md "$INSTALLER_NAME" "packaging README names the installer"
has packaging/README.md "$DRIVER_PKG_NAME" "packaging README names the driver pkg"
has packaging/install-notes.txt "$APP_BUNDLE_ID" "install notes name the app bundle ID"
has packaging/install-notes.txt "$DEVICE_NAME" "install notes name the virtual microphone"
has packaging/driver/DEPRECATED.md "$LEGACY_DRIVER_NAME_A" "DEPRECATED names the oldest legacy bundle"
has packaging/driver/DEPRECATED.md "$LEGACY_DRIVER_ID_A" "DEPRECATED names the oldest legacy bundle ID"
has packaging/driver/DEPRECATED.md "$LEGACY_DRIVER_NAME_B" "DEPRECATED names the second legacy bundle"
has packaging/driver/DEPRECATED.md "$LEGACY_DRIVER_ID_B" "DEPRECATED names the second legacy bundle ID"

# Build the public file list once.
PUB_FILES="$(public_packaging_files)"
if [ -z "$PUB_FILES" ]; then
  fail "could not enumerate packaging files"
fi

check_public_absent() { # <ere> <description>
  local hits
  hits="$(printf '%s\n' "$PUB_FILES" | while IFS= read -r f; do
    [ -n "$f" ] || continue
    grep -nE -- "$1" "$f" 2>/dev/null | sed "s|^|$f:|"
  done || true)"
  if [ -n "$hits" ]; then
    fail "$2"
    printf '%s\n' "$hits" | head -10 | sed 's/^/      /' >&2
  else
    pass "$2"
  fi
}

# Preview bundle ID must be gone from packaging (it is not a product identity).
check_public_absent 'dev[.]d3200[.]bridge' "packaging has no preview bundle ID"
# Private workflow material must never be referenced by public files.
check_public_absent 'AGENTS[.]md|patche[s]/|[.]work/' "packaging references no private workflow material"
# Scripts legitimately contain an absolute home-path check pattern; only
# documentation and product.env must be free of personal paths and e-mails.
HOME_PATH_ROOT="/Users"
DOC_FILES="$(printf '%s\n' "$PUB_FILES" | grep -E '[.](md|txt)$|product[.]env$' || true)"
check_docs_absent() { # <ere> <description>
  local hits
  hits="$(printf '%s\n' "$DOC_FILES" | while IFS= read -r f; do
    [ -n "$f" ] || continue
    grep -nE -- "$1" "$f" 2>/dev/null | sed "s|^|$f:|"
  done || true)"
  if [ -n "$hits" ]; then
    fail "$2"
    printf '%s\n' "$hits" | head -10 | sed 's/^/      /' >&2
  else
    pass "$2"
  fi
}
check_docs_absent "$HOME_PATH_ROOT/[^/[:space:]]+" "packaging docs have no absolute home path"
check_public_absent '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+[.][A-Za-z]{2,}' "packaging has no e-mail address"

# ---------------------------------------------------------------------------
printf '\n%s\n' "----------------------------------------"
if [ "$FAIL" -eq 0 ]; then
  printf 'LICENSE VERIFY: PASS (%d checks)\n' "$CHECKS"
  exit 0
fi
printf 'LICENSE VERIFY: FAIL (%d checks, failures above)\n' "$CHECKS" >&2
exit 1
