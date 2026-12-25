#!/bin/bash
# Stage and verify the unsigned macOS release assets.
#
# Usage:
#   bash packaging/ci/release-assets.sh stage  <dist-dir> <out-dir> <source-sha> <release-tag>
#   bash packaging/ci/release-assets.sh verify <assets-dir> <source-sha> <release-tag>
#
# stage:
#   Reads an already verified dist/ (installer, driver pkg, notes, uninstaller,
#   manifest and dist/SHA256SUMS), builds the release directory under <out-dir>
#   from the frozen commit, and verifies the result before returning. It never
#   modifies dist/, never signs, never installs and never needs privileged
#   access. The source archive is `git archive` of <source-sha>, so it contains
#   only committed public files and is the GPL Corresponding Source offered
#   with the driver binary in the same release.
#
# verify:
#   Checks an existing release directory (for example an Actions artifact
#   downloaded by the draft-upload workflow): exact file set, SOURCE-SHA.txt,
#   RELEASE-INFO.txt, SHA256SUMS.txt, archive layout, manifest fields and the
#   mandatory unsigned/license disclosures in RELEASE-NOTES.md.
#
# Both modes require <release-tag> to be vMAJOR.MINOR.PATCH and to equal the
# short version in soundcore-manager/pubspec.yaml. <source-sha> must be a
# lowercase 40-hex commit id. stage also requires HEAD to be that commit with
# a clean working tree; verify also checks that the source archive carries the
# matching git-archive commit id and pubspec version.
#
# Exit codes: 0 = PASS, 1 = failure, 2 = usage.

set -euo pipefail
umask 022

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PRODUCT_ENV="$ROOT/packaging/product.env"
TEMPLATE="$ROOT/packaging/ci/release-notes-template.md"
PUBSPEC="$ROOT/soundcore-manager/pubspec.yaml"
REPO_URL="https://github.com/lionelsy/d3200-bridge"

fail() {
  echo "release-assets: $*" >&2
  exit 1
}

note() {
  printf '==> %s\n' "$*"
}

usage() {
  echo "usage: $0 stage  <dist-dir> <out-dir> <source-sha> <release-tag>" >&2
  echo "       $0 verify <assets-dir> <source-sha> <release-tag>" >&2
  exit 2
}

[ -f "$PRODUCT_ENV" ] || fail "missing required file: $PRODUCT_ENV"
[ -f "$PUBSPEC" ] || fail "missing required file: $PUBSPEC"
[ -f "$TEMPLATE" ] || fail "missing required file: $TEMPLATE"
# shellcheck disable=SC1090
. "$PRODUCT_ENV"

# Template substitution uses sed with | as the delimiter. Refuse values that
# could break out of the replacement or smuggle in extra lines.
for value in "$INSTALLER_NAME" "$DRIVER_PKG_NAME" "$NOTES_NAME" \
  "$APP_DISPLAY_NAME" "$DRIVER_NAME" "$REPO_URL"; do
  case "$value" in
    ""|*'|'*|*'&'*|*'\\'*|*$'\n'*|*$'\r'*)
      fail "unsafe or empty template value in product.env: '$value'"
      ;;
  esac
done

VERSION=""
BUILD_NUMBER=""

parse_pubspec_version() {
  local raw
  raw="$(sed -n 's/^version:[[:space:]]*\(.*\)$/\1/p' "$PUBSPEC" | head -1 | tr -d '[:space:]')"
  grep -Eq '^[0-9][0-9A-Za-z.-]*\+[0-9]+$' <<< "$raw" \
    || fail "soundcore-manager/pubspec.yaml has no parseable MAJOR.MINOR.PATCH+BUILD version: '$raw'"
  VERSION="${raw%%+*}"
  BUILD_NUMBER="${raw#*+}"
  grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' <<< "$VERSION" \
    || fail "release version must be MAJOR.MINOR.PATCH, got '$VERSION'"
  grep -Eq '^[0-9]+$' <<< "$BUILD_NUMBER" \
    || fail "build number must be numeric, got '$BUILD_NUMBER'"
}

validate_inputs() { # <source-sha> <release-tag>
  local source_sha="$1" release_tag="$2"
  case "$source_sha$release_tag" in
    *$'\n'*|*$'\r'*) fail "source SHA and release tag must be single-line values" ;;
  esac
  grep -Eq '^[0-9a-f]{40}$' <<< "$source_sha" \
    || fail "source SHA must be a lowercase 40-hex commit id, got '$source_sha'"
  grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$' <<< "$release_tag" \
    || fail "release tag must look like vMAJOR.MINOR.PATCH, got '$release_tag'"
  parse_pubspec_version
  [ "v$VERSION" = "$release_tag" ] \
    || fail "release tag '$release_tag' does not match pubspec version v$VERSION"
  validate_asset_names
}

validate_asset_names() {
  local name
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    LC_ALL=C grep -Eq '^[ -~]+$' <<< "$name" \
      || fail "release asset names must be ASCII for GitHub Releases: '$name'"
  done < <(asset_files)
}

asset_files() {
  printf '%s\n' \
    "$INSTALLER_NAME" \
    "$DRIVER_PKG_NAME" \
    "$NOTES_NAME" \
    "uninstall.sh" \
    "build-manifest.txt" \
    "LICENSE" \
    "NOTICE" \
    "THIRD-PARTY.md" \
    "LICENSES.tar.gz" \
    "D3200Bridge-${VERSION}-source.tar.gz" \
    "SOURCE-SHA.txt" \
    "RELEASE-INFO.txt" \
    "RELEASE-NOTES.md"
}

sha256_output() { # <dir> <file>...
  local dir="$1"
  shift
  if command -v shasum >/dev/null 2>&1; then
    (cd "$dir" && shasum -a 256 "$@")
  elif command -v sha256sum >/dev/null 2>&1; then
    (cd "$dir" && sha256sum "$@")
  else
    fail "neither shasum nor sha256sum is available"
  fi
}

verify_sums_file() { # <dir>
  local dir="$1"
  if command -v shasum >/dev/null 2>&1; then
    (cd "$dir" && shasum -a 256 -c SHA256SUMS.txt >/dev/null) \
      || fail "SHA256SUMS.txt verification failed in $dir"
  elif command -v sha256sum >/dev/null 2>&1; then
    (cd "$dir" && sha256sum -c SHA256SUMS.txt >/dev/null) \
      || fail "SHA256SUMS.txt verification failed in $dir"
  else
    fail "neither shasum nor sha256sum is available"
  fi
}

verify_archive_layout() { # <assets-dir> <source-sha>
  local dir="$1" source_sha="$2" prefix list entry line rel archive_commit archive_pubspec archive_version
  local source_archive="$dir/D3200Bridge-${VERSION}-source.tar.gz"
  local private_agents="AGENTS" private_claude="CLAUDE" private_dot="." private_patches="patches"
  prefix="D3200Bridge-${VERSION}/"

  list="$(tar -tzf "$source_archive")" || fail "cannot list source archive"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      "${prefix}"*) ;;
      *) fail "source archive contains a path outside ${prefix}: $line" ;;
    esac
    rel="${line#"$prefix"}"
    case "$rel" in
      "${private_agents}"|"${private_agents}/"*|"${private_claude}"|"${private_claude}/"*|\
      */"${private_agents}"|*/"${private_agents}/"*|*/"${private_claude}"|*/"${private_claude}/"*|\
      "${private_dot}git/"*|"${private_dot}work/"*|"${private_dot}zcode/"*|\
      "${private_dot}claude/"*|"dist/"*|"asr/"*|"${private_patches}/"*|"workflows/"*|\
      "docs/offline-backlog.md"|"docs/improvement-roadmap.md"|"docs/open-source/"*|\
      "official-docs/"*|"docs/ui/"*audit*|"docs/ui/"*implementation*|"docs/ui/"*实现*|\
      "soundcore-manager/PROTOCOL.md"|"soundcore-manager/android/"*|\
      "soundcore-manager/ios/"*|"soundcore-manager/scripts/install-ios.sh"|\
      "packaging/driver/"*.driver|"packaging/driver/"*.driver/*|\
      "updatelog.html"|"issues.json"|"issue9-comments.json"|"tacshi-"*.md)
        fail "source archive includes a private or build-output path: $line"
        ;;
    esac
    if [ "${rel#*/}" = "$rel" ] && LC_ALL=C grep -q '[^ -~]' <<< "$rel"; then
      fail "source archive includes a non-ASCII root note outside the public tree: $line"
    fi
  done <<< "$list"
  local required
  for required in \
    "packaging/product.env" \
    "soundcore-manager/pubspec.yaml" \
    "LICENSES/SHA256SUMS" \
    "LICENSE" \
    "NOTICE" \
    "THIRD-PARTY.md" \
    "blackhole-src/LICENSE" \
    "blackhole-src/NOTICE" \
    "blackhole-src/BlackHole/BlackHole.c" \
    "packaging/build-driver.sh" \
    "packaging/driver-scripts/preinstall" \
    "packaging/driver-scripts/postinstall"; do
    grep -Fqx -- "${prefix}${required}" <<< "$list" \
      || fail "source archive is missing ${prefix}${required}"
  done

  command -v git >/dev/null 2>&1 || fail "git is required to verify the source archive commit id"
  # Process substitution keeps gzip's early SIGPIPE (git reads only the pax
  # header) out of the pipefail pipeline status.
  archive_commit="$(git get-tar-commit-id < <(gzip -dc "$source_archive"))" \
    || fail "cannot read the source archive commit id"
  [ "$archive_commit" = "$source_sha" ] \
    || fail "source archive commit id '$archive_commit' does not match $source_sha"
  archive_pubspec="$(tar -xOzf "$source_archive" "${prefix}soundcore-manager/pubspec.yaml")" \
    || fail "cannot read pubspec.yaml from the source archive"
  archive_version="$(printf '%s\n' "$archive_pubspec" \
    | sed -n 's/^version:[[:space:]]*\([0-9][0-9A-Za-z.-]*\)+.*/\1/p' | head -1)"
  [ "v$archive_version" = "v$VERSION" ] \
    || fail "source archive pubspec version '$archive_version' does not match v$VERSION"

  list="$(tar -tzf "$dir/LICENSES.tar.gz")" || fail "cannot list LICENSES.tar.gz"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      "LICENSES"|"LICENSES/"*) ;;
      *) fail "LICENSES.tar.gz contains a path outside LICENSES/: $line" ;;
    esac
  done <<< "$list"
  for entry in "LICENSES/SHA256SUMS" "LICENSES/GPL-3.0.txt"; do
    grep -Fqx -- "$entry" <<< "$list" \
      || fail "LICENSES.tar.gz is missing $entry"
  done
}

verify_release_dir() { # <assets-dir> <source-sha> <release-tag>
  local dir="$1" source_sha="$2" release_tag="$3"
  local expected_names actual_names sums_names name line required expected_info actual_info
  local source_archive="D3200Bridge-${VERSION}-source.tar.gz"
  local manifest="$dir/build-manifest.txt" built_at driver_sha pcm2text_sha

  [ -d "$dir" ] || fail "assets directory not found: $dir"

  while IFS= read -r name; do
    [ -n "$name" ] || continue
    [ -f "$dir/$name" ] && [ ! -L "$dir/$name" ] \
      || fail "missing regular file in assets directory: $name"
    [ -s "$dir/$name" ] || fail "empty release asset: $name"
  done < <(asset_files)
  [ -f "$dir/SHA256SUMS.txt" ] && [ ! -L "$dir/SHA256SUMS.txt" ] \
    || fail "missing regular file: SHA256SUMS.txt"
  [ -s "$dir/SHA256SUMS.txt" ] || fail "empty release asset: SHA256SUMS.txt"

  expected_names="$( (asset_files; printf '%s\n' SHA256SUMS.txt) | LC_ALL=C sort )"
  actual_names="$(find "$dir" -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort)"
  [ "$actual_names" = "$expected_names" ] \
    || fail "assets directory does not match the expected release file set"

  [ "$(cat "$dir/SOURCE-SHA.txt")" = "$source_sha" ] \
    || fail "SOURCE-SHA.txt does not match $source_sha"

  expected_info="$(printf 'release_tag=%s\nversion=%s\nbuild_number=%s\nsource_sha=%s' \
    "$release_tag" "$VERSION" "$BUILD_NUMBER" "$source_sha")"
  actual_info="$(cat "$dir/RELEASE-INFO.txt")"
  [ "$actual_info" = "$expected_info" ] \
    || fail "RELEASE-INFO.txt does not match the frozen source/tag"

  local expected_count actual_count
  expected_count="$(asset_files | wc -l | tr -d ' ')"
  actual_count="$(wc -l < "$dir/SHA256SUMS.txt" | tr -d ' ')"
  [ "$expected_count" -eq "$actual_count" ] \
    || fail "SHA256SUMS.txt has $actual_count line(s), expected $expected_count"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    grep -Eq '^[0-9a-f]{64}  [^/]+$' <<< "$line" \
      || fail "malformed line in SHA256SUMS.txt"
  done < "$dir/SHA256SUMS.txt"
  sums_names="$(sed 's/^[0-9a-f]\{64\}  //' "$dir/SHA256SUMS.txt" | LC_ALL=C sort)"
  [ "$sums_names" = "$(asset_files | LC_ALL=C sort)" ] \
    || fail "SHA256SUMS.txt does not list exactly the expected release files"
  verify_sums_file "$dir"

  verify_archive_layout "$dir" "$source_sha"

  built_at="$(sed -n 's/^built_at=//p' "$manifest" | head -1)"
  grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' <<< "$built_at" \
    || fail "build-manifest.txt has an invalid or missing built_at timestamp"
  driver_sha="$(sed -n 's/^driver_sha256=//p' "$manifest" | head -1)"
  grep -Eq '^[0-9a-f]{64}$' <<< "$driver_sha" \
    || fail "build-manifest.txt has an invalid or missing driver_sha256"
  pcm2text_sha="$(sed -n 's/^pcm2text_sha256=//p' "$manifest" | head -1)"
  grep -Eq '^[0-9a-f]{64}$' <<< "$pcm2text_sha" \
    || fail "build-manifest.txt has an invalid or missing pcm2text_sha256"
  if grep -Eq '^pcm2text_backend_mode=' "$manifest"; then
    fail "build-manifest.txt still contains the removed pcm2text_backend_mode field"
  fi
  for required in \
    "driver_source=dist/r4/$DRIVER_NAME" \
    "app_aot_marker=helper args parent-pid" \
    "app_name=$APP_NAME" \
    "pcm2text_source=mlx-swift" \
    "pcm2text_mlx=mlx-swift 0.33.1 / mlx-audio-swift v0.2.2"; do
    grep -Fqx -- "$required" "$manifest" \
      || fail "build-manifest.txt is missing the exact line: $required"
  done

  for required in \
    "未签名" \
    "未公证" \
    "SHA256SUMS.txt" \
    "SOURCE-SHA.txt" \
    "GPL-3.0-only" \
    "Corresponding Source" \
    "全部软件依赖均采用 OSI 认可的开源许可" \
    "pcm2text" \
    "MLX" \
    "safetensors" \
    "1.01–2.47 GB" \
    "arm64" \
    "macOS 14" \
    "模型权重" \
    "真机" \
    "$source_archive" \
    "$release_tag" \
    "$source_sha" \
    "$VERSION+$BUILD_NUMBER"; do
    grep -Fq -- "$required" "$dir/RELEASE-NOTES.md" \
      || fail "RELEASE-NOTES.md is missing the required disclosure or value: $required"
  done
  if grep -Fq '{{' "$dir/RELEASE-NOTES.md"; then
    fail "RELEASE-NOTES.md still contains an unreplaced template placeholder"
  fi
  return 0
}

stage_assets() { # <dist-dir> <out-dir> <source-sha> <release-tag>
  local dist="$1" out="$2" source_sha="$3" release_tag="$4"
  local name files=()

  case "$dist" in /*) ;; *) dist="$PWD/$dist" ;; esac
  case "$out" in /*) ;; *) out="$PWD/$out" ;; esac

  validate_inputs "$source_sha" "$release_tag"
  command -v git >/dev/null 2>&1 || fail "git is required for stage"
  git -C "$ROOT" rev-parse --verify "${source_sha}^{commit}" >/dev/null 2>&1 \
    || fail "source commit not found in this repository: $source_sha"
  [ "$(git -C "$ROOT" rev-parse HEAD)" = "$source_sha" ] \
    || fail "HEAD does not equal the frozen source SHA $source_sha (checkout the commit/tag first)"
  [ -z "$(git -C "$ROOT" status --porcelain --untracked-files=normal)" ] \
    || fail "working tree is not clean at the frozen source SHA $source_sha; commit or remove changes before staging"

  [ -d "$dist" ] || fail "dist directory not found: $dist"
  command -v bash >/dev/null 2>&1 || fail "bash is required"
  bash "$ROOT/packaging/checksums.sh" verify "$dist" >/dev/null \
    || fail "dist/SHA256SUMS did not verify for $dist"
  for name in "LICENSE" "NOTICE" "THIRD-PARTY.md"; do
    [ -s "$ROOT/$name" ] || fail "missing required root license file: $name"
  done
  [ -d "$ROOT/LICENSES" ] || fail "missing required root directory: LICENSES"

  if [ -e "$out" ]; then
    [ -d "$out" ] || fail "output path exists and is not a directory: $out"
    [ -z "$(ls -A "$out")" ] || fail "output directory is not empty: $out"
  else
    mkdir -p "$out" || fail "cannot create output directory: $out"
  fi

  while IFS= read -r name; do
    [ -n "$name" ] || continue
    case "$name" in
      "build-manifest.txt")
        cp "$dist/$name" "$out/$name" || fail "cannot copy dist/$name"
        ;;
      "uninstall.sh")
        cp "$dist/$name" "$out/$name" || fail "cannot copy dist/$name"
        ;;
      "$INSTALLER_NAME"|"$DRIVER_PKG_NAME"|"$NOTES_NAME")
        cp "$dist/$name" "$out/$name" || fail "cannot copy dist/$name"
        ;;
    esac
  done < <(asset_files)

  cp "$ROOT/LICENSE" "$out/LICENSE" || fail "cannot copy LICENSE"
  cp "$ROOT/NOTICE" "$out/NOTICE" || fail "cannot copy NOTICE"
  cp "$ROOT/THIRD-PARTY.md" "$out/THIRD-PARTY.md" || fail "cannot copy THIRD-PARTY.md"

  (
    cd "$ROOT" || exit 1
    COPYFILE_DISABLE=1 tar --exclude='.DS_Store' --exclude='._*' -czf "$out/LICENSES.tar.gz" LICENSES
  ) || fail "cannot create LICENSES.tar.gz"

  git -C "$ROOT" archive --format=tar.gz --prefix="D3200Bridge-${VERSION}/" \
    -o "$out/D3200Bridge-${VERSION}-source.tar.gz" "$source_sha" \
    || fail "cannot create the frozen source archive"

  printf '%s\n' "$source_sha" > "$out/SOURCE-SHA.txt"
  {
    printf 'release_tag=%s\n' "$release_tag"
    printf 'version=%s\n' "$VERSION"
    printf 'build_number=%s\n' "$BUILD_NUMBER"
    printf 'source_sha=%s\n' "$source_sha"
  } > "$out/RELEASE-INFO.txt"

  # Values below were validated above and contain no sed metacharacters.
  sed \
    -e "s|{{TAG}}|$release_tag|g" \
    -e "s|{{VERSION}}|$VERSION|g" \
    -e "s|{{BUILD_NUMBER}}|$BUILD_NUMBER|g" \
    -e "s|{{SOURCE_SHA}}|$source_sha|g" \
    -e "s|{{INSTALLER}}|$INSTALLER_NAME|g" \
    -e "s|{{DRIVER_PKG}}|$DRIVER_PKG_NAME|g" \
    -e "s|{{NOTES}}|$NOTES_NAME|g" \
    -e "s|{{APP_NAME}}|$APP_DISPLAY_NAME|g" \
    -e "s|{{DRIVER_BUNDLE}}|$DRIVER_NAME|g" \
    -e "s|{{SOURCE_ARCHIVE}}|D3200Bridge-${VERSION}-source.tar.gz|g" \
    -e "s|{{REPO_URL}}|$REPO_URL|g" \
    "$TEMPLATE" > "$out/RELEASE-NOTES.md" \
    || fail "cannot render RELEASE-NOTES.md"

  while IFS= read -r name; do
    [ -n "$name" ] || continue
    files+=("$name")
  done < <(asset_files)
  sha256_output "$out" "${files[@]}" > "$out/SHA256SUMS.txt" \
    || fail "cannot write SHA256SUMS.txt"

  verify_release_dir "$out" "$source_sha" "$release_tag"
  note "staged release assets in $out ($(wc -l < "$out/SHA256SUMS.txt" | tr -d ' ') checksummed files)"
}

[ "$#" -ge 1 ] || usage
mode="$1"
shift
case "$mode" in
  stage)
    [ "$#" -eq 4 ] || usage
    stage_assets "$1" "$2" "$3" "$4"
    ;;
  verify)
    [ "$#" -eq 3 ] || usage
    validate_inputs "$2" "$3"
    verify_release_dir "$1" "$2" "$3"
    note "verified release assets in $1"
    ;;
  -h|--help)
    usage
    ;;
  *)
    usage
    ;;
esac
printf 'RELEASE ASSETS: PASS (%s %s)\n' "$mode" "${1:-}"
exit 0
