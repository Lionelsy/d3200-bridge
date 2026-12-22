#!/bin/bash
# Behaviour tests for packaging/embed-debug-helper.sh.
#
# Builds minimal fake Debug app bundles in a throwaway directory (Info.plist
# CFBundleIdentifier from packaging/product.env, a compiled dummy executable,
# extra resources) and runs the real helper script against them. The embedded
# bridge is compiled for arm64 / macOS 14.0 and is checked with lipo/vtool.
# No real Debug build product, dist/, /Applications, HAL driver or running app
# is touched.
#
# Final line: EMBED-DEBUG-HELPER TESTS: ALL PASS | FAILURES PRESENT

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
REAL="$ROOT/packaging/embed-debug-helper.sh"
PRODUCT_ENV="$ROOT/packaging/product.env"
[ -f "$REAL" ] || { echo "missing script: $REAL" >&2; exit 2; }
[ -f "$PRODUCT_ENV" ] || { echo "missing product env: $PRODUCT_ENV" >&2; exit 2; }
# shellcheck disable=SC1090
. "$PRODUCT_ENV"

need() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "missing required command: $1" >&2
    exit 2
  }
}
for tool in clang swiftc codesign plutil shasum stat lipo vtool; do
  need "$tool"
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/embed-debug-helper-tests.XXXXXX")"
trap 'rm -rf "${WORK:?}"' EXIT

FAIL=0
CASES=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }

cat > "$WORK/stub.c" <<'C'
int main(void) { return 0; }
C
clang -o "$WORK/dummy-exe" "$WORK/stub.c" || { echo "dummy compile failed" >&2; exit 2; }

make_app() { # <dest> <bundle-id>
  local dest="$1" bundle_id="$2"
  mkdir -p "$dest/Contents/MacOS" "$dest/Contents/Resources"
  cp "$WORK/dummy-exe" "$dest/Contents/MacOS/D3200 Bridge"
  cat > "$dest/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$bundle_id</string>
  <key>CFBundleExecutable</key><string>D3200 Bridge</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleName</key><string>D3200 Bridge</string>
</dict>
</plist>
PLIST
  printf 'extra resource must stay untouched\n' > "$dest/Contents/Resources/extra.txt"
}

snapshot_tree() { # <dir>
  (
    cd "$1" || exit 1
    find . -print | LC_ALL=C sort
    find . -type f | LC_ALL=C sort | while IFS= read -r f; do
      shasum -a 256 "$f"
    done
  )
}

file_sig() { # <file> -> sha256 + mtime + size
  printf '%s %s\n' "$(shasum -a 256 "$1" | awk '{print $1}')" "$(stat -f '%m %z' "$1")"
}

run_script() { # <arg>...
  OUT="$(bash "$REAL" "$@" 2>&1)"
  RC=$?
}

expect_usage() { # <desc> <args...>
  local desc="$1"; shift
  CASES=$((CASES + 1))
  run_script "$@"
  if [ "$RC" -eq 0 ] && grep -qF 'Usage:' <<< "$OUT" \
    && grep -qF -- '--check' <<< "$OUT" \
    && grep -qF -- '--app' <<< "$OUT"; then
    ok "$desc"
  else
    bad "$desc (rc=$RC)"
    printf '%s\n' "$OUT" | sed 's/^/      /'
  fi
}

echo "==> CLI surface"
expect_usage "--help exits 0 and prints usage" --help
CASES=$((CASES + 1))
run_script --no-such-option
if [ "$RC" -eq 2 ]; then
  ok "unknown option exits 2"
else
  bad "unknown option exits 2 (rc=$RC)"
  printf '%s\n' "$OUT" | sed 's/^/      /'
fi

echo "==> missing app and wrong bundle ID"
CASES=$((CASES + 1))
run_script --app "$WORK/no-such-app"
if [ "$RC" -eq 1 ] && grep -qF 'not found' <<< "$OUT"; then
  ok "missing app bundle exits 1"
else
  bad "missing app bundle (rc=$RC, expected 1)"
  printf '%s\n' "$OUT" | sed 's/^/      /'
fi

WRONG="$WORK/wrong-id.app"
make_app "$WRONG" "dev.example.wrong"
before="$(snapshot_tree "$WRONG")"
CASES=$((CASES + 1))
run_script --app "$WRONG"
after="$(snapshot_tree "$WRONG")"
if [ "$RC" -eq 1 ] \
  && grep -qF 'refusing to sign' <<< "$OUT" \
  && grep -qF 'CFBundleIdentifier' <<< "$OUT" \
  && [ "$before" = "$after" ] \
  && [ ! -e "$WRONG/Contents/Resources/pcm2blackhole" ]; then
  ok "wrong CFBundleIdentifier exits 1 without modifying the bundle"
else
  bad "wrong CFBundleIdentifier case (rc=$RC)"
  printf '%s\n' "$OUT" | sed 's/^/      /'
fi

echo "==> --check is read-only and fails on missing/bad helpers"
CHECK_MISSING="$WORK/missing-helper.app"
make_app "$CHECK_MISSING" "$APP_BUNDLE_ID"
before="$(snapshot_tree "$CHECK_MISSING")"
CASES=$((CASES + 1))
run_script --check --app "$CHECK_MISSING"
after="$(snapshot_tree "$CHECK_MISSING")"
if [ "$RC" -ne 0 ] \
  && grep -qF 'helper not found' <<< "$OUT" \
  && grep -qF 'RESULT: FAIL' <<< "$OUT" \
  && [ "$before" = "$after" ]; then
  ok "--check fails on a missing embedded helper and leaves the app untouched"
else
  bad "--check missing helper case (rc=$RC)"
  printf '%s\n' "$OUT" | sed 's/^/      /'
fi

CHECK_BAD="$WORK/bad-helper.app"
make_app "$CHECK_BAD" "$APP_BUNDLE_ID"
printf 'stale helper placeholder\n' > "$CHECK_BAD/Contents/Resources/pcm2blackhole"
chmod 755 "$CHECK_BAD/Contents/Resources/pcm2blackhole"
before="$(snapshot_tree "$CHECK_BAD")"
CASES=$((CASES + 1))
run_script --check --app "$CHECK_BAD"
after="$(snapshot_tree "$CHECK_BAD")"
if [ "$RC" -ne 0 ] \
  && grep -qF 'RESULT: FAIL' <<< "$OUT" \
  && [ "$before" = "$after" ]; then
  ok "--check fails on a bad embedded helper and leaves the app untouched"
else
  bad "--check bad helper case (rc=$RC)"
  printf '%s\n' "$OUT" | sed 's/^/      /'
fi

echo "==> default mode embeds and re-signs"
GOOD="$WORK/good.app"
make_app "$GOOD" "$APP_BUNDLE_ID"
printf 'stale helper placeholder\n' > "$GOOD/Contents/Resources/pcm2blackhole"
chmod 755 "$GOOD/Contents/Resources/pcm2blackhole"
extra_before="$(file_sig "$GOOD/Contents/Resources/extra.txt")"
CASES=$((CASES + 1))
run_script --app "$GOOD"
HELPER="$GOOD/Contents/Resources/pcm2blackhole"
embed_ok=1
[ "$RC" -eq 0 ] || embed_ok=0
grep -qxF 'EMBED-DEBUG-HELPER: OK' <<< "$(tail -n 1 <<< "$OUT")" || embed_ok=0
[ -x "$HELPER" ] || embed_ok=0
codesign --verify --strict "$HELPER" >/dev/null 2>&1 || embed_ok=0
codesign --verify --strict "$GOOD" >/dev/null 2>&1 || embed_ok=0
[ "$extra_before" = "$(file_sig "$GOOD/Contents/Resources/extra.txt")" ] || embed_ok=0
ents="$(codesign -d --entitlements - --xml "$GOOD" 2>/dev/null || true)"
for key in \
  com.apple.security.app-sandbox \
  com.apple.security.cs.allow-jit \
  com.apple.security.network.server \
  com.apple.security.device.audio-input \
  com.apple.security.device.bluetooth; do
  grep -qF -- "$key" <<< "$ents" || embed_ok=0
done
if [ "$embed_ok" -eq 1 ]; then
  ok "default mode embeds the helper, re-signs helper+app with Debug entitlements, keeps resources"
else
  bad "default embed case (rc=$RC)"
  printf '%s\n' "$OUT" | sed 's/^/      /'
fi

CASES=$((CASES + 1))
helper_archs=""
helper_minos=""
if [ -x "$HELPER" ]; then
  helper_archs="$(lipo -archs "$HELPER" 2>/dev/null | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')"
  helper_minos="$(vtool -show-build "$HELPER" 2>/dev/null | awk '
    $1 == "platform" { in_macos = ($2 == "MACOS"); next }
    $1 == "minos" && in_macos { print $2; exit }
  ')"
fi
if [ "$helper_archs" = "arm64" ] && [ "$helper_minos" = "14.0" ]; then
  ok "embedded bridge helper is arm64-only with minos 14.0"
else
  bad "embedded bridge helper target (archs='$helper_archs', minos='$helper_minos', expected arm64 / 14.0)"
fi

echo "==> --check passes and does not modify a freshly embedded helper"
helper_before="$(file_sig "$HELPER")"
tree_before="$(snapshot_tree "$GOOD")"
CASES=$((CASES + 1))
run_script --check --app "$GOOD"
helper_after="$(file_sig "$HELPER")"
tree_after="$(snapshot_tree "$GOOD")"
if [ "$RC" -eq 0 ] \
  && grep -qxF 'RESULT: OK' <<< "$(tail -n 1 <<< "$OUT")" \
  && [ "$helper_before" = "$helper_after" ] \
  && [ "$tree_before" = "$tree_after" ]; then
  ok "--check succeeds with unchanged helper bytes/mtime and unchanged bundle"
else
  bad "--check after embed case (rc=$RC)"
  printf '%s\n' "$OUT" | sed 's/^/      /'
fi

echo
if [ "$FAIL" -ne 0 ]; then
  echo "EMBED-DEBUG-HELPER TESTS: FAILURES PRESENT"
  exit 1
fi
echo "EMBED-DEBUG-HELPER TESTS: ALL PASS ($CASES cases)"
exit 0
