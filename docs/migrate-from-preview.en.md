# Upgrading and migrating from older versions

[中文](migrate-from-preview.md) · [Back to install guide](../INSTALL.en.md) · [Project overview](../README.en.md) · [Documentation index](README.md) (Chinese)

This guide explains how to upgrade from the old preview app (bundle ID `dev.d3200.bridge`), the earliest generation `安克录音豆` (`com.anker.ankerRecorder`), and two generations of legacy drivers to the current **D3200 Bridge**. The current app is `D3200 Bridge` (bundle ID `io.github.lionelsy.d3200bridge`, version `1.4.0+15`, prepared release tag `v1.4.0` not created yet), and the current driver is `D3200Mic.driver` (bundle ID `io.github.lionelsy.d3200mic.driver`).

Recommended order: first follow the install guide [INSTALL.en.md](../INSTALL.en.md) — Chinese edition: [INSTALL.md](../INSTALL.md) (Chinese) — to verify the download and read the Gatekeeper and uninstall notes → quit the old app, back up the old container, and back up the legacy driver if needed → install the current `D3200Bridge-Installer.pkg` → launch the new app once to create its container → copy data as described in "App container migration" → grant permissions again and handle login items and installer receipts → check as described in "Post-upgrade checks". Not migrating old data is also a valid choice.

Migration has no automatic script: upgrading does not automatically move the old container, old receipts, TCC permissions, or login items; apart from the old ASR key, which the new app migrates automatically on its first read, the remaining steps in this guide require manual confirmation.

The first public version `1.1.5` was source-only; Release assets for the current released version `1.3.0+14` (release tag `v1.3.0` at commit `f3fab08`) are built by GitHub Actions from that tag's frozen source (that tag's binaries are universal, macOS 12.0+), uploaded to a Draft first and then published manually by the maintainer; the current `main` source version is `1.4.0+15` (prepared release tag `v1.4.0`, not created or released yet), whose arm64-only / macOS 14.0+ target is released only after creating and pushing a new tag per [RELEASING.md](RELEASING.md). The app and driver are ad-hoc signed, the pkg is unsigned and not notarized, and there is no Apple Developer ID. Download verification, Gatekeeper handling, and installation steps follow [INSTALL.en.md](../INSTALL.en.md); do not disable SIP or Gatekeeper for the upgrade.

## Scope and identification

The current target identity is as follows; installer names are easy to confuse with older versions, so check them before upgrading:

| Item | Current value |
|---|---|
| App | `D3200 Bridge` / `io.github.lionelsy.d3200bridge` / version `1.4.0+15` (prepared tag `v1.4.0`, not created yet) |
| One-click installer | `D3200Bridge-Installer.pkg` |
| Driver-only package | `D3200Mic-Driver.pkg` |
| Driver bundle / bundle ID | `D3200Mic.driver` / `io.github.lionelsy.d3200mic.driver` |
| Driver executable / icon | `D3200Mic` / `D3200Mic.icns` |
| Driver `CFBundleName` | `D3200 Mic` (internal value, not the virtual microphone display name) |
| Display names | Bluetooth device and virtual microphone are both named `soundcore Work` (same name, different objects) |

The driver has had three generations; identify a legacy bundle only by bundle filename and bundle ID, never by display name, `CFBundleName`, or UID:

| Generation | Bundle file | Bundle ID | Display name | Derived UID |
|---|---|---|---|---|
| Earliest | `soundcoreWork.driver` | `com.soundcore.work.driver` | `soundcore Work` | `soundcore Work_UID` |
| Second | `AnkerMic.driver` | `com.anker.ankermic.driver` | `Anker Mic` (different from today) | old UID (derived from the old driver name) |
| Current | `D3200Mic.driver` | `io.github.lionelsy.d3200mic.driver` | `soundcore Work` | `soundcore Work_UID` |

- Identify a legacy driver only by the two pairs **(bundle filename, `CFBundleIdentifier`)**: `soundcoreWork.driver` + `com.soundcore.work.driver`, and `AnkerMic.driver` + `com.anker.ankermic.driver`; display name, `CFBundleName`, and UID can never be used as criteria.
- The current driver and the earliest generation have the same display name `soundcore Work` and the same derived UID `soundcore Work_UID`; only the bundle filename and bundle ID differ, so never distinguish old and new drivers by display name or UID.
- The `CFBundleName` of `D3200Mic.driver` is the internal value `D3200 Mic`, not the virtual microphone display name; the virtual microphone display name is `soundcore Work`, which shares a name with the Bluetooth recorder's advertised name but is not the same object.
- The installer's preinstall automatically removes `soundcoreWork.driver` and `AnkerMic.driver` by the two pairs above (it handles only exact paths under `/Library/Audio/Plug-Ins/HAL/`, does not glob, and never touches `BlackHole2ch.driver`).
- If a same-named path is a symlink, is not a bundle directory, is missing or has an unreadable `Contents/Info.plist`, has a mismatched bundle ID, or cannot be removed, preinstall aborts the install with a non-zero status; the installer sets `require-scripts="true"`, so the payload is not written on abort.
- When a conflicting path needs manual handling, first confirm its origin: for a bundle, move it to the Trash in Finder or use `sudo mv` to move it out of the HAL directory into your own backup directory; for a symlink, move the link away; then rerun the install. Do not run `rm -rf` on the HAL directory, and do not manually `cp` a driver into the HAL directory.
- The installer only handles the driver in `/Library/Audio/Plug-Ins/HAL/` and installs the current app to `/Applications/D3200 Bridge.app`; it does not delete old app files at other paths, and it does not clean up old containers, local recordings, or logs—those old data require manual handling as described in this guide.
- Old drivers do not need to be uninstalled manually first: preinstall of `D3200Bridge-Installer.pkg` cleans up old drivers by the two pairs above and installs the current driver; run `uninstall.sh` separately only to clean up residue or to uninstall the driver only.
- Install and uninstall only through the pkg or `packaging/uninstall.sh`; this is a third-party, unofficial project. It is not affiliated with, sponsored by, authorized by, or endorsed by Anker Innovations, soundcore, or ByteDance / Feishu (Lark).

## Driver upgrade and UID

The driver device UID is derived from `kDriver_Name` (the driver name); the current driver name is `soundcore Work`, so the device UID is `soundcore Work_UID`. Confirm upgrades and rollbacks by generation:

| Upgrade from | UID change | Required after install |
|---|---|---|
| Earliest `soundcoreWork.driver` (`com.soundcore.work.driver`) | unchanged (still `soundcore Work_UID`) | Open Sound settings and confirm the default input did not fall back; confirm Typeless still selects `soundcore Work` |
| Second-generation `AnkerMic.driver` (`com.anker.ankermic.driver`) | old UID → `soundcore Work_UID` | **Must reselect** the system "Sound → Input", reselect the system output if it had been selected, and the Typeless microphone; old selections stop matching |
| Fresh install | `soundcore Work_UID` appears for the first time | Select the system input and the Typeless microphone |

- **Upgrading from the second-generation `AnkerMic.driver`**: the UID changes from the old value to `soundcore Work_UID`. After installing, open the system "Sound → Input", select `soundcore Work`, reselect the system output if needed, and choose `Auto-detect (soundcore Work)` or `soundcore Work` in Typeless. Changing only the display name does not migrate these selections.
- **Upgrading from the earliest `soundcoreWork.driver`**: the UID remains `soundcore Work_UID`, so no reselection is normally needed; however, the bundle filename and bundle ID changed, and the installer removes the old bundle and places the new bundle. After upgrading, still open Sound settings to confirm the default input did not fall back, and confirm Typeless selects `soundcore Work`.
- When upgrading from the old preview app, first determine which driver generation is actually installed using the two "bundle filename + bundle ID" pairs, then handle the corresponding row in the table; do not guess by display name.
- **System input or Typeless entry stops matching after upgrade**: if it came from `AnkerMic.driver`, reselect `soundcore Work` per the table above first; if the `soundcore Work` virtual microphone is completely absent from the system, follow the FAQ in [INSTALL.en.md](../INSTALL.en.md) to troubleshoot the driver and system audio, and do not create an Aggregate Device (an Aggregate Device makes the loopback silent).
- The app detects the system default input: Home (showing a banner when the bridge is end-to-end ready and connected/recording) and the menu-bar popover prompt and guide a switch when the default input is not `soundcore Work`; Settings → 「音频链路」 shows the three status rows 「蓝牙设备 / 驱动 / 系统输入」 and provides a 「设为默认输入」 button. The button tries only once; on failure it opens System Settings → Sound → Input. This is detection and guidance, not a guarantee that one-click switching always succeeds.
- **Rollback**: the reverse direction works the same way. Rolling back to `AnkerMic.driver` changes the UID back to the old value, so you must reselect the input/output and the Typeless microphone; rolling back to `soundcoreWork.driver` keeps the UID, but you must still confirm the system default input. Whether rollback changes or preserves the UID depends on the target generation; do not use the display name to decide which generation the device is after rollback.
- **Versions must match**: the app bundles the bridge helper; for rollback, reinstall the previous installer package and never roll back only the app or only the driver; a version mismatch causes startup and device-recognition problems (for example a `device not found` loop).
- **Back up the legacy driver before upgrading**: the installer deletes `soundcoreWork.driver` and `AnkerMic.driver`. If you still need to roll back or run the old versions, first back up whichever legacy driver is actually installed on this Mac to a location outside the HAL directory:

```bash
ditto /Library/Audio/Plug-Ins/HAL/soundcoreWork.driver \
  ~/Desktop/soundcoreWork.driver.backup
# If the second-generation driver is installed, back it up as well:
ditto /Library/Audio/Plug-Ins/HAL/AnkerMic.driver \
  ~/Desktop/AnkerMic.driver.backup
```

- Legacy receipts can be cleaned up separately: `sudo pkgutil --forget com.soundcore.work.driver` (only when it actually exists in `pkgutil --pkgs`).
- Uninstalling the driver only uses a root command; the script first lists the paths to remove and asks you to type `yes`, removes only ID-matching drivers in HAL, reloads CoreAudio when something was removed, and does not delete the app, `BlackHole2ch.driver`, containers, or recordings:

```bash
# Repository root: remove only the current D3200Mic.driver
sudo ./packaging/uninstall.sh
# Repository root: also clean up both historical drivers (remove only on exact filename and bundle ID match; ID mismatches are skipped with a warning)
sudo ./packaging/uninstall.sh --legacy
```

- The `uninstall.sh` downloaded with a Release also requires root; use `chmod +x uninstall.sh && sudo ./uninstall.sh --legacy` or `sudo bash uninstall.sh --legacy`; without elevation it exits immediately.

## App container migration

The app sandbox container is determined by bundle ID, at the path `~/Library/Containers/<bundle ID>`. After the bundle ID change, the system **does not automatically migrate** the old container, and permissions (TCC), login items, and installer receipts are also keyed by bundle ID and are not inherited automatically.

| App generation | Bundle ID / container | Old name and old app |
|---|---|---|
| Earliest | `com.anker.ankerRecorder` | old name `安克录音豆`, old app file `/Applications/安克录音豆.app` |
| Old preview | `dev.d3200.bridge` | preview `D3200 Bridge` (historical identity, migration notes only) |
| Current | `io.github.lionelsy.d3200bridge` | current `D3200 Bridge` (`1.4.0+15`) |

1. **Quit the old app completely**: click 「退出」 in the old app's menu-bar icon menu (for the earliest `安克录音豆` you can also run `osascript -e 'quit app "安克录音豆"'`), and confirm the process has exited; then back up the following three paths inside the old container to a safe location outside the old container (the three hold different data; missing one loses that content).

| Path inside the old container | Contents |
|---|---|
| `Data/Documents/AnkerRecorder` | local recordings (`.opus` / `.wav` under `exports/`), settings, the bound device, transcripts |
| `Data/Library/Application Support/<old bundle ID>/AnkerRecorder` | realtime file keys (`realtime_file_keys.json`), recording-identity records (`take_identity.json` and its `.bak`), the ASR-secret write marker (`asr_secret_save.json`), and the ASR-secret copy used when the Keychain is unavailable (`asr_api_key`) |
| `Data/Library/Application Support/AnkerRecorder` | sound-field profile settings (`audio_profile.json`); this level carries no bundle ID |

`<old bundle ID>` is `dev.d3200.bridge` for the old preview app and `com.anker.ankerRecorder` for the earliest generation; `AnkerRecorder` is an internal directory name kept unchanged for data compatibility and does not represent the product name.

2. **Launch the new app once to create the new container**: launch the current `D3200 Bridge` once so the system creates `~/Library/Containers/io.github.lionelsy.d3200bridge`; do not run the new app to write data during copying; start using it only after the copy is complete.

3. **Copy to the corresponding locations in the new container**: if a target directory does not exist, create a directory with the same name by hand first (including the `Data/Library/Application Support/io.github.lionelsy.d3200bridge/AnkerRecorder` level); all three locations must be copied:

| Backup source (old container) | Copy to (new container) |
|---|---|
| `Data/Documents/AnkerRecorder` | `Data/Documents/AnkerRecorder` |
| `Data/Library/Application Support/<old bundle ID>/AnkerRecorder` | `Data/Library/Application Support/io.github.lionelsy.d3200bridge/AnkerRecorder` |
| `Data/Library/Application Support/AnkerRecorder` | `Data/Library/Application Support/AnkerRecorder` |

The directory name with the bundle ID under Application Support is determined by the app's own bundle ID, so the old `.../Application Support/<old bundle ID>/AnkerRecorder` must be copied to the new `.../Application Support/io.github.lionelsy.d3200bridge/AnkerRecorder`; copying only `Application Support/AnkerRecorder` without a bundle ID misses the file keys and recording-identity records, and copying only Documents misses all recordings and settings.

4. **Do not rename the container directory directly**: container metadata is bound to the bundle ID, so a direct rename does not complete migration; also do not accidentally delete the old container when cleaning up for the new app.

5. **Not migrating is an explicit choice**: if you do not need old recordings and settings, you can skip copying; the new app starts with an empty library and does not read the old container. The old container remains in place; clean it up separately after confirming you no longer need it—it contains local recordings, logs, settings, and possibly a saved ASR secret.

- The old container directory name is the old bundle ID; in Finder you can go to `~/Library/Containers/` and confirm by modification time.
- Preserve the original directory structure and file names when copying; do not rename `AnkerRecorder`, `realtime_file_keys.json`, `take_identity.json` or its `.bak`, `asr_api_key`, or `audio_profile.json`; the new app reads these data by fixed names.
- Before copying, confirm the new container does not already contain new recordings from you; if you have already produced new data in the new app, back up the new container before copying old data to avoid overwriting new content.
- Migration covers only the three data and settings locations in the table above; logs, caches, and temporary files in the old container are not in the migration list and usually do not need to be copied.
- After copying, reopen the new app and check whether the local recording library lists old recordings and whether settings and sound-field modes match expectations; if old recordings are missing, focus on whether `Data/Documents/AnkerRecorder/exports` was copied completely.

## Keychain migration

In the current multi-service configuration (`asr_profiles.json`), each service's credentials are isolated per profile in the macOS Keychain: service `io.github.lionelsy.d3200bridge.asr`, account `profile.<profileId>`; when the Keychain is unavailable (for example, Keychain probing fails under an ad-hoc signed sandbox build), the app falls back to the 0600 file `Library/Application Support/AnkerRecorder/asr_secrets/<profileId>.json` inside the container or memory only (re-enter after restart).

The legacy single-service default credential (account `api-key`) and its two historical services are migrated read-only: the old preview app's `dev.d3200.bridge.asr` and the earliest generation's `com.anker.ankerRecorder.asr`. No manual export or modification of Keychain items is required:

- On the first read of the legacy default key, if the current service `io.github.lionelsy.d3200bridge.asr` already has an item for the `api-key` account, it is used directly; if not, the app checks the legacy services in "preview first" order: first `dev.d3200.bridge.asr`, then `com.anker.ankerRecorder.asr`; it reads only the first legacy item found and migrates it to the `api-key` account of the current service, and does not continue reading the other legacy item.
- If the user upgraded across multiple generations and changed the key in between, the preview item wins, avoiding retrieval of an older-generation key.
- Reading a legacy item does not delete it; the migrated configuration references the default credential through a read-only legacy reference (`legacy-keychain` / `legacy-file0600`), and the legacy `asr_settings.json` is never rewritten or deleted.
- Deleting a transcription service or clearing its credentials in Settings removes only that service's own profile credentials (`profile.<profileId>` or the matching 0600 file); it does not delete the default `api-key` item of the current service or the two legacy service items, and the read-only legacy references remain in place.
- When neither legacy item nor the default `api-key` item exists, the legacy configuration shows unconfigured; re-enter the key. Migration does not and should not show the real key in any terminal command, log, or screenshot.
- When the Keychain is unavailable for the legacy path (for example, Keychain probing fails under an ad-hoc signed sandbox build), the app stores the legacy ASR key in the 0600 file `asr_api_key` inside the container; that file is already copied as the second path in app container migration and needs no separate handling. Profile credentials use the `asr_secrets/<profileId>.json` files above in the same `AnkerRecorder` directory and are copied with the container as described.
- Migration targets only the fixed service and account for the legacy default ASR key; it does not read, migrate, or delete other applications' Keychain items or other profiles' items.

## Install receipts and permissions

The current install writes the following two receipts; legacy receipts do not disappear automatically. To clean them up, list them first, then run `pkgutil --forget` one by one only for receipts that actually exist:

| Receipt ID | Source | Handling during migration |
|---|---|---|
| `io.github.lionelsy.d3200bridge` | Current app | keep; forget only on complete uninstall |
| `io.github.lionelsy.d3200mic.driver` | Current driver | keep; forget only on complete uninstall |
| `com.anker.ankermic.driver` | Second-generation driver | legacy receipt, may be cleaned up as needed |
| `com.soundcore.work.driver` | Earliest driver | legacy receipt, may be cleaned up as needed |
| `com.anker.ankerRecorder` | Earliest-generation app (`安克录音豆`) | clean up only when `pkgutil --pkgs` lists that ID |
| `dev.d3200.bridge` | Old preview app | clean up only when `pkgutil --pkgs` lists that ID |

```bash
pkgutil --pkgs | grep -E 'ankerRecorder|d3200|soundcore|ankermic'

# Historical receipts (run each only if it appears in the output above):
sudo pkgutil --forget com.anker.ankermic.driver
sudo pkgutil --forget com.soundcore.work.driver
sudo pkgutil --forget com.anker.ankerRecorder
sudo pkgutil --forget dev.d3200.bridge
```

- Keep the current receipts `io.github.lionelsy.d3200bridge` and `io.github.lionelsy.d3200mic.driver` during migration and do not run forget on them; handle them only on complete uninstall as described in the uninstall section of [INSTALL.en.md](../INSTALL.en.md).
- **Permissions (TCC) are keyed by bundle ID and are not inherited automatically**: allow **Bluetooth** and **Microphone** again on the first launch of the new app; on macOS 15+, allow **Local Network** on the first Wi-Fi export. If you denied them before, open macOS 12 "Security & Privacy" / macOS 13+ "Privacy & Security" → Bluetooth / Microphone and re-enable `D3200 Bridge` (on macOS 15+, allow Local Network under System Settings → Privacy & Security → Local Network), and quit and reopen the app.
- **Login items**: if 「登录时自动启动」 was enabled, the old login item still points to the old app; on macOS 12 open **System Preferences → Users & Groups → Login Items**, and on macOS 13+ open **System Settings → General → Login Items**, remove the old entry, then enable it again in the new app's Settings.
- **Old app remaining in `/Applications`**: quit it and move it to the Trash to avoid two apps competing for port 17890. The earliest-generation old app file is `/Applications/安克录音豆.app`; the preview app has the same display name `D3200 Bridge`, so do not confuse it with the current app; the current app is installed at `/Applications/D3200 Bridge.app`.
- **Clean up old containers separately**: `~/Library/Containers/com.anker.ankerRecorder` and `~/Library/Containers/dev.d3200.bridge` are not used by the current app; after confirming you do not need to keep them, move the corresponding old containers to the Trash; do not rename old containers directly, and do not accidentally delete old data while cleaning up for the new app. Old containers and old app files do not disappear when receipts are cleaned up and must be handled separately.
- **You do not need to uninstall the old app first to upgrade**: installing the current pkg installs `D3200 Bridge` to `/Applications/D3200 Bridge.app`; however, if `/Applications/安克录音豆.app` or another old preview app remains on the machine, you still need to quit it and move it to the Trash to avoid two apps competing for port 17890.
- **Receipts and files are separate**: `sudo pkgutil --forget <id>` deletes only the specified installer receipt record; it does not delete the app in `/Applications`, the driver in `/Library/Audio/Plug-Ins/HAL/`, or container data; moving an app or deleting a container also does not automatically clean up receipts.
- **`pkgutil --forget` reports that the receipt cannot be found**: this means the ID does not currently exist (an old version may never have been installed via pkg); simply skip it, and run forget only for IDs listed by `pkgutil --pkgs`.

## Post-upgrade checks

```bash
ls -l /Library/Audio/Plug-Ins/HAL/
ls -ld /Library/Audio/Plug-Ins/HAL/D3200Mic.driver
/usr/bin/plutil -extract CFBundleIdentifier raw -o - \
  /Library/Audio/Plug-Ins/HAL/D3200Mic.driver/Contents/Info.plist
codesign --verify --deep --strict /Library/Audio/Plug-Ins/HAL/D3200Mic.driver
/usr/bin/plutil -extract CFBundleIdentifier raw -o - \
  "/Applications/D3200 Bridge.app/Contents/Info.plist"
pkgutil --pkgs | grep -E 'ankerRecorder|d3200|soundcore|ankermic'
system_profiler SPAudioDataType | grep -A2 'soundcore Work'
```

- `ls -l /Library/Audio/Plug-Ins/HAL/`: only `D3200Mic.driver` should be present for this project (plus other vendors' drivers, such as `BlackHole2ch.driver` if you installed it); `soundcoreWork.driver` or `AnkerMic.driver` should no longer be present.
- The driver `plutil` output should be `io.github.lionelsy.d3200mic.driver`, and `ls -ld` confirms the current driver path exists; `codesign --verify --deep --strict` should pass (ad-hoc signing is the current expectation, not an error).
- The app `plutil` output should be `io.github.lionelsy.d3200bridge`; if it outputs `dev.d3200.bridge`, `com.anker.ankerRecorder`, or another value, `/Applications/D3200 Bridge.app` is not the current app; quit the old app, move it to the Trash, and reinstall the current pkg.
- `pkgutil --pkgs`: should list the current app and driver receipts; cleaned legacy receipts no longer appear, and uncleaned legacy receipts do not affect the current version and can be forgotten as needed.
- `system_profiler`: there should be exactly **one** `soundcore Work` audio device; if two appear, an old driver remains—quit the app, confirm the residual bundle by "bundle filename + bundle ID", then rerun the install or `sudo ./packaging/uninstall.sh --legacy`. Do not use the display name to judge which is the old driver.
- This checks the audio device; `soundcore Work` in the Bluetooth list and system settings is the recorder itself, not the virtual microphone. Also confirm Typeless's microphone is set to `Auto-detect (soundcore Work)` or `soundcore Work`; if the virtual microphone does not appear in Sound settings, follow the FAQ in [INSTALL.en.md](../INSTALL.en.md).
- App Settings check: open 「音频链路」 in Settings and confirm the three status rows 「蓝牙设备 / 驱动 / 系统输入」; click 「设为默认输入」 when needed; on failure, follow the prompt to open System Settings → Sound → Input and choose manually.
- All commands above are read-only checks; do not manually delete other vendors' drivers in `/Library/Audio/Plug-Ins/HAL/`, and do not copy drivers into HAL.
- If you still cannot tell which generation a legacy bundle is, use the same `plutil` command to read `CFBundleIdentifier` from its `Contents/Info.plist`, then compare with the two pairs in "Scope and identification"; do not guess by display name or `CFBundleName`.

Verification boundary: this document describes file locations, migration rules, and verification commands; offline gates and unit tests are not hardware acceptance. BLE pairing/connection, device-button recording, automatic deletion, Wi-Fi export/hotspot, driver installation/reload, actual CoreAudio output, and the 30-minute soak are still unverified on hardware; the existing `v1.3.0` Release is universal, macOS 12.0+ per its frozen tag, while the current `main` / next-release source targets Apple Silicon (arm64) and macOS 14.0+ and has not yet been run on real macOS 14 / 15 machines (including the local transcription helper and the bundled `Cmlx.framework` / `libswiftCompatibilitySpan.dylib`); real D3200 audio and transcription with real model weights are likewise unverified; firmware 03.56+ binding-key authentication is not implemented, and firmware newer than the 04.92 baseline is untested.

## Related documentation

- [INSTALL.en.md](../INSTALL.en.md): installation, verification, Gatekeeper handling, upgrade and migration summary, uninstall, and FAQ.
- [architecture.en.md](architecture.en.md): audio chain, components and data storage, and Keychain migration rules.
- [Documentation index](README.md) (Chinese): the full public documentation index and language labels.
- [DEPLOYMENT.md](../DEPLOYMENT.md) (Chinese): deployment, uninstall and rollback, driver UID changes, and acceptance boundaries.
- [install-from-source.en.md](install-from-source.en.md): building from source and installation prerequisites.
- [SECURITY.md](../SECURITY.md) (Chinese): security issue reporting entry point and supported scope.
- [THIRD-PARTY.md](../THIRD-PARTY.md) (Chinese): third-party component inventory and license attribution.
- [README.en.md](../README.en.md): project overview and quick start; Chinese edition: [README.md](../README.md) (Chinese).
