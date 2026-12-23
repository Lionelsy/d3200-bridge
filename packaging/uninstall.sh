#!/bin/bash
# Removes the "soundcore Work" virtual audio driver.
#
#   sudo ./uninstall.sh            # D3200Mic.driver only
#   sudo ./uninstall.sh --legacy   # + soundcoreWork.driver and AnkerMic.driver
#
# Only removes the named driver bundles, and only when their
# CFBundleIdentifier matches the expected value. Historical bundles are
# identified by file name + bundle ID, never by display name: the current
# driver and the oldest historical bundle are both called "soundcore Work".
# A foreign bundle at one of those paths is skipped with a warning, never
# deleted. Symlinks and non-directories are skipped with a warning too.
# Never touches the upstream BlackHole 2ch driver and never deletes
# /Applications/D3200 Bridge.app.
set -euo pipefail

HAL="/Library/Audio/Plug-Ins/HAL"
LEGACY=0

usage() {
  # Unquoted heredoc so the usage line names the real script instead of
  # printing a literal "$0".
  cat <<USAGE
Usage: sudo ${0##*/} [--legacy]

  --legacy   also remove the historical drivers
             (soundcoreWork.driver / com.soundcore.work.driver,
              AnkerMic.driver / com.anker.ankermic.driver)
  --help     show this help

Must run as root (the HAL plug-in directory is root-owned).
The app is not deleted; remove /Applications/D3200 Bridge.app manually.
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --legacy) LEGACY=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [ "$(id -u)" -ne 0 ]; then
  echo "this script must run as root; run: sudo $0" >&2
  exit 1
fi

# <file name>|<expected bundle id>. The ID is the only thing that decides
# whether a directory is ours; the bundle display name is never consulted.
TARGETS=("D3200Mic.driver|io.github.lionelsy.d3200mic.driver")
if [ "$LEGACY" -eq 1 ]; then
  TARGETS+=("soundcoreWork.driver|com.soundcore.work.driver")
  TARGETS+=("AnkerMic.driver|com.anker.ankermic.driver")
fi

echo "Will remove (only when the bundle ID matches):"
for spec in "${TARGETS[@]}"; do
  echo "  $HAL/${spec%%|*}  (${spec#*|})"
done
echo "Will NOT remove:"
echo "  the original BlackHole 2ch driver bundle (if present)"
echo "  foreign bundles at the paths above (ID mismatch: skipped with a warning)"
echo "  /Applications/D3200 Bridge.app"
printf 'Type "yes" to continue: '
if ! read -r answer; then
  echo "aborted (no input)" >&2
  exit 1
fi
if [ "$answer" != "yes" ]; then
  echo "aborted" >&2
  exit 1
fi

REMOVED=0
FAILED=0
for spec in "${TARGETS[@]}"; do
  name="${spec%%|*}"
  want="${spec#*|}"
  b="$HAL/$name"
  if [ -L "$b" ]; then
    echo "WARN: $b is a symlink; skipping (not deleting)" >&2
    continue
  fi
  if [ ! -e "$b" ]; then
    echo "not installed: $b"
    continue
  fi
  if [ ! -d "$b" ]; then
    echo "WARN: $b is not a directory; skipping (not deleting)" >&2
    continue
  fi
  if [ ! -f "$b/Contents/Info.plist" ]; then
    echo "WARN: $b has no Contents/Info.plist; cannot verify $want; skipping" >&2
    continue
  fi
  # Only a zero plutil exit yields an ID: macOS 14/15 print a missing-key
  # error to STDOUT, which `|| true` would report as the bundle ID.
  id="$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$b/Contents/Info.plist" 2>/dev/null)" || id=""
  if [ "$id" != "$want" ]; then
    echo "WARN: $b has CFBundleIdentifier='${id:-unknown}', expected $want; skipping" >&2
    continue
  fi
  if /bin/rm -R "$b"; then
    echo "removed $b"
    REMOVED=$((REMOVED + 1))
  else
    echo "FAILED to remove $b" >&2
    FAILED=1
  fi
done

# Only reload when something was actually removed: a no-op uninstall must not
# interrupt the system audio.
if [ "$REMOVED" -gt 0 ]; then
  # killall lives in /usr/bin on macOS (there is no copy in /bin).
  if /usr/bin/killall coreaudiod 2>/dev/null; then
    echo "CoreAudio reloaded."
  else
    echo "WARN: could not restart coreaudiod; the removed device may linger until you log out or reboot." >&2
  fi
else
  echo "Nothing was removed; CoreAudio was not reloaded."
fi
echo "The app was NOT deleted: remove /Applications/D3200 Bridge.app manually."
echo "Optional: forget installer receipts you no longer need (run as root):"
echo "  sudo pkgutil --forget io.github.lionelsy.d3200mic.driver"
echo "  sudo pkgutil --forget com.soundcore.work.driver    # historical driver"
echo "  sudo pkgutil --forget com.anker.ankermic.driver    # historical driver"
echo "App receipts:"
echo "  sudo pkgutil --forget io.github.lionelsy.d3200bridge"
echo "  sudo pkgutil --forget com.anker.ankerRecorder      # earliest app"
echo "  # list any older receipts first: pkgutil --pkgs | grep -i d3200"
[ "$FAILED" -eq 0 ] || exit 1
