# Install: D3200 Bridge — for soundcore Work (D3200)

[中文](INSTALL.md) · [Documentation index](docs/README.md) (Chinese) · [Install](#install) · [Uninstall](#uninstall) · [Build from source](docs/install-from-source.en.md) · [Upgrade and migration](#upgrade-and-migration)

> **Unofficial notice:** This is a third-party, unofficial project. It is not affiliated with, sponsored by, authorized by, or endorsed by Anker Innovations, soundcore, or ByteDance / Feishu (Lark).
>
> **Unsigned / not notarized:** The Release binary assets of the current release `1.5.0+16` (tag `v1.5.0` points at commit `dfade6b`, published 2026-12-24 as Latest; `macOS CI` Run `51542066046`, candidate build Run `51545978606` (13m26s), and Draft upload Run `51548520184` all passed, 14/14 assets, `D3200Bridge-Installer.pkg` 23,724,180 bytes) are built by GitHub Actions from that tag's frozen source, uploaded to a Draft first and then published manually by the maintainer; the app and driver are ad-hoc signed, and the installer packages (pkg) are unsigned and not notarized, with no Apple Developer ID. The first launch may be blocked by Gatekeeper; do not disable SIP or Gatekeeper. The first public version `1.1.5` was a source-only release. **Platform distinction:** the `v1.5.0` installers support Apple Silicon (arm64) only on macOS 14.0+ (Intel Macs and macOS 12/13 are not supported) and include the local transcription engine `pcm2text` (a single Swift MLX implementation) with 3-model multi-file model management, local VAD streaming transcription and device-button live transcription, Speech-to-text settings with three modes (Off / Local model / Cloud & Custom), OpenAI-compatible and cloud adapters (13 presets in total), and one-click Wi-Fi export; the legacy release for Intel Macs and macOS 12/13 users is [`v1.3.0`](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.3.0) (`1.3.0+14`, commit `f3fab08`, universal, macOS 12.0+, without the local helper or model weights). The current `main` source version is `1.6.0+17`; the prepared release tag `v1.6.0` has not been created, pushed, or published yet; the download links on this page point to the published `v1.5.0`.

This guide is for regular users who are about to install, upgrade, or uninstall D3200 Bridge: the target machine only needs macOS and an administrator password, not a developer environment such as Xcode or Flutter. For building, testing, or development see [Build from source](docs/install-from-source.en.md); see [Upgrade and migration](#upgrade-and-migration) for older versions.

| Item | Value |
|---|---|
| App | display name `D3200 Bridge`, bundle ID `io.github.lionelsy.d3200bridge` |
| Driver | bundle `D3200Mic.driver`, bundle ID `io.github.lionelsy.d3200mic.driver`, executable `D3200Mic`, icon `D3200Mic.icns` |
| Driver `CFBundleName` | `D3200 Mic` (internal bundle value, not the virtual microphone display name) |
| Bluetooth device and virtual microphone display name | both `soundcore Work` (two different objects with the same name, see below) |
| Packages | one-click `D3200Bridge-Installer.pkg`; driver-only `D3200Mic-Driver.pkg` |
| Version / copyright | `1.6.0+17` (prepared release tag `v1.6.0`, not created, pushed, or published yet; currently published tag `v1.5.0` corresponds to source `1.5.0+16`, commit `dfade6b`, published 2026-12-24 as Latest; released `v1.4.0` corresponds to source `1.4.0+15`, commit `a30abf7`; legacy `v1.3.0` points at commit `f3fab08`, Release is universal, macOS 12.0+); `Copyright (c) 2026 Lionelsy` |

---

## Before you install

- **System and hardware**: the current `v1.5.0` Release installer requires **macOS 14 or later** and **Apple Silicon (arm64) only** (the app, driver, bridge, and local transcription helper are all arm64-only) — Intel Macs and macOS 12/13 are not supported; Intel Mac or macOS 12/13 users should use the legacy `v1.3.0` Release installer (universal, **macOS 12 or later**). Installing from the pkg needs no developer environment such as Xcode or Flutter, but installing or uninstalling the driver requires an administrator password.
- **Quit the old app first**: click the menu-bar icon → Quit (退出), or run `osascript -e 'quit app "D3200 Bridge"'`, so an old process does not hold the bridge or still target the old device name.
- **Brief audio interruption**: installing or uninstalling the driver reloads CoreAudio, so a brief system audio interruption is normal; after an overwrite install, the first bridge start may wait tens of seconds before it is ready — wait a moment or restart the app.
- **Do not operate on HAL by hand**: do not manually copy the driver into `/Library/Audio/Plug-Ins/HAL/`, do not remove the ad-hoc signature, and do not create an Aggregate Device; install with the installer package and uninstall with `uninstall.sh`.
- **Two packages**: `D3200Bridge-Installer.pkg` installs the app and driver in one step; `D3200Mic-Driver.pkg` only installs or repairs the virtual microphone driver. Download only from [GitHub Releases](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.5.0), or build it yourself following [Build from source](docs/install-from-source.en.md).
- **Scope**: this guide only covers an already-built pkg; build-machine requirements for the current `main` (`1.6.0+17`) source (macOS 26.2 or later on an Apple Silicon Mac (arm64) (the host requirement of Xcode 26.4; follow Apple's requirement), Xcode ≥ 26.4 (Swift ≥ 6.3), Flutter 3.50.0 stable (3.47–3.49 untested), CocoaPods; the local transcription helper's pinned SwiftPM dependencies and official prebuilt `Cmlx.xcframework` need network access on the first build, with no CMake or Metal Toolchain) and build steps are in [Build from source](docs/install-from-source.en.md).

---

## Install

**Install from GitHub Release (recommended).** Open the [v1.5.0 Release](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.5.0) and download **all 14 assets** of that Release into one directory (for example your Downloads folder; do not pick only the pkg and the checksum file):

```text
D3200Bridge-Installer.pkg  D3200Mic-Driver.pkg  INSTALL-NOTES.txt
uninstall.sh  build-manifest.txt  LICENSE  NOTICE  THIRD-PARTY.md
LICENSES.tar.gz  D3200Bridge-1.5.0-source.tar.gz  SOURCE-SHA.txt
RELEASE-INFO.txt  RELEASE-NOTES.md  SHA256SUMS.txt
```

`SHA256SUMS.txt` covers exactly the 13 assets other than itself; put all 14 files (the 13 checked files + `SHA256SUMS.txt` itself) in the same directory. Open Terminal and enter that directory (for example, run `cd ~/Downloads` if you downloaded to the Downloads folder, or type `cd ` (with a trailing space), drag the folder holding these assets into the Terminal window, and press Return), then run:

```bash
shasum -a 256 -c SHA256SUMS.txt
```

Every line should print `OK`, and installation should continue only if every line passes; do not install on any `FAIL` (including a missing file). If you are only verifying a subset of downloaded files, you must use `shasum -a 256 -c --ignore-missing SHA256SUMS.txt` instead; it only proves the downloaded files are intact, **not that the asset set or the Release is complete**.

1. Double-click `D3200Bridge-Installer.pkg` and enter an administrator password when prompted; if Gatekeeper blocks it, see the next section.
2. Or run `sudo installer -pkg "D3200Bridge-Installer.pkg" -target /` in the directory containing the pkg.
3. The installer installs `D3200 Bridge.app` into `/Applications` and `D3200Mic.driver` into `/Library/Audio/Plug-Ins/HAL/`, cleans the two generations of legacy driver bundles by bundle filename and bundle ID (it does not delete the upstream BlackHole `BlackHole2ch.driver`), and reloads CoreAudio.
4. To install or repair the driver only, double-click `D3200Mic-Driver.pkg` (or run `sudo installer -pkg "D3200Mic-Driver.pkg" -target /`).
5. Reopen the app after installation; if the app reports that the device cannot be found, first confirm the app was restarted and reselect the system input.

After installation, check the driver identity and system recognition in a terminal:

```bash
ls -ld /Library/Audio/Plug-Ins/HAL/D3200Mic.driver
/usr/bin/plutil -extract CFBundleIdentifier raw -o - \
  /Library/Audio/Plug-Ins/HAL/D3200Mic.driver/Contents/Info.plist   # io.github.lionelsy.d3200mic.driver
system_profiler SPAudioDataType | grep -A 12 -B 2 'soundcore Work'
```

`system_profiler` should show **one** `soundcore Work` audio device; if an old driver is still present, cleanup did not finish: quit the app, verify the bundle filename and ID, and rerun the install or uninstall. Do not use the display name to decide which driver is old.

---

## Gatekeeper

`D3200Bridge-Installer.pkg` and `D3200Mic-Driver.pkg` are **unsigned and not notarized**, and the app and driver are **ad-hoc signed**, with no Apple Developer ID; therefore Gatekeeper may block both the pkg and the first launch of the app. This is the expected state, not a broken build; an ad-hoc signature only ensures bundle integrity on this Mac and does not mean Apple certification or notarization.

First verify the checksums (run `shasum -a 256 -c SHA256SUMS.txt` in the download directory containing all 14 files; continue only if every line is `OK`), then check the signature status as needed (unsigned / adhoc is the current expectation, not an error):

```bash
shasum -a 256 -c SHA256SUMS.txt
pkgutil --check-signature "D3200Bridge-Installer.pkg"   # expected: Status: no signature
codesign -dv "/Applications/D3200 Bridge.app"           # after install expected: Signature=adhoc, TeamIdentifier=not set
```

- **Allow the pkg**: in Finder, right-click `D3200Bridge-Installer.pkg` → **Open**. Newer macOS may have no **Open** in the context menu: go to **System Preferences → Security & Privacy** (macOS 12) or **System Settings → Privacy & Security** (macOS 13+), click **Open Anyway** next to the “blocked…” notice, confirm, then double-click the pkg; you can also run `sudo installer -pkg "D3200Bridge-Installer.pkg" -target /` in a terminal.
- **Allow the app**: in Finder, right-click `/Applications/D3200 Bridge.app` → **Open**; or click **Open Anyway** on the **System Preferences → Security & Privacy** (macOS 12) / **System Settings → Privacy & Security** (macOS 13+) page mentioned above.
- **If the package cannot be opened or is reported as damaged**: Gatekeeper may show this when it blocks an unsigned, not-notarized pkg; first confirm that all 14 files have been verified and every line is `OK`, then allow it with right-click → **Open** / **Open Anyway** as above. Do not install if verification shows any `FAIL`, and do not trust installers forwarded by unofficial sources.
- **Do not install on a mismatch**: if a hash does not match or the signature status does not match the expectations above, do not install (if you built it yourself, compare against your own build record); `SHA256SUMS.txt` only proves the files match the list, not that the source is trustworthy.
- **Do not disable SIP or Gatekeeper**: allow only this installation as described above; do not globally disable security settings, remove signatures, or skip verification.

---

## First-time setup

1. Open `/Applications/D3200 Bridge.app`. On first launch, allow **Bluetooth** and **Microphone** when macOS prompts; on macOS 15+, the first Wi-Fi export also needs `D3200 Bridge` allowed under **System Settings → Privacy & Security → Local Network**. If you accidentally denied a permission, re-enable `D3200 Bridge` under **System Preferences → Security & Privacy** (macOS 12) or **System Settings → Privacy & Security** (macOS 13+) → Bluetooth / Microphone (on macOS 15+, allow Local Network under **System Settings → Privacy & Security → Local Network**), then quit the app completely and open it again.
2. Select `soundcore Work` (the virtual microphone) in **System Preferences → Sound → Input** (macOS 12) or **System Settings → Sound → Input** (macOS 13+); you can also click 「设为默认输入」 (set as default input) in Settings → 音频链路 (Audio pipeline); it tries once and opens System Settings → Sound → Input on failure, and the Home page and menu-bar panel also prompt with this button when needed.
3. In Typeless's microphone settings choose **`Auto-detect (soundcore Work)`** or **`soundcore Work`**, and confirm Typeless has microphone permission in its own permission settings (some versions also need Accessibility); in other apps, select `soundcore Work` in their microphone settings; do not select `BlackHole2ch`.
4. Wake the recorder and turn off phone Bluetooth or Feishu so they do not hold it; connect `soundcore Work` (the Bluetooth device) on the app's Devices page, then click start recording; if the device cannot be found by scanning, put the recorder back in the case and take it out again, or unbind it in the phone app and retry.
5. Speak into the recorder and confirm the input level at the top of the app moves and Typeless starts producing text; you can also verify with the system input level or any recording app.

## Default behavior and optional settings

The following behavior is on by default or optional; you do not need to go through it during first-time setup:

- **Distinguish the two objects named `soundcore Work`**: they share a name but are not the same object; before troubleshooting, confirm which one you are looking at.

| Object | Name | What it is | Where you see it |
|---|---|---|---|
| Bluetooth device | `soundcore Work` | the BLE name the D3200 recorder broadcasts itself; the app uses it to discover and connect to the device | app Devices page / Bluetooth scan list |
| Virtual microphone | `soundcore Work` | the HAL audio device provided by `D3200Mic.driver`; the bridge writes PCM into it | System **Sound → Input**, Typeless microphone list |

- **Bridge starts automatically**: the bridge is started automatically by the app and writes into the virtual microphone; no terminal or script is needed, and live audio exists only while the device is recording. **Do not use an Aggregate Device (聚合设备)**: it makes the virtual microphone silent.
- **Background-monitor idle sleep (on by default)**: Settings → Diagnostics (诊断) → 「空闲时暂停回读监听」 (pause readback monitor when idle) is on by default; it pauses idle readback monitoring to release microphone use, wakes automatically when audio arrives, may show 「正常（空闲）」 (normal (idle)) while asleep, and in rare cases the start of a recording may take longer to recover. Changes take effect on the next app launch, and the switch can be turned off on the same page. Wake-up timing still needs real-hardware confirmation.
- **Recording retention**: Settings → Recording retention (录音保留) → 「用完删除设备录音」 (delete device recordings after use) is on by default: it only deletes live recordings that the app itself started and finished normally, with a complete local copy; recordings started/stopped with the device button, paused, or interrupted by a disconnect are kept. 「同时保留 WAV 副本」 (also keep a WAV copy) is off by default, so only `.opus` is kept by default.
- **Sound-field modes and speech-to-text**: sound-field modes (switchable in Settings or the menu bar): `远端` / `衣领` / `贴嘴` / `原声` (Far / Collar / Close mic / Original); `原声` turns off software sound-field processing and outputs the decoded device audio directly. Live transcription is off by default; Settings → 「语音转文字」 (Speech-to-text) provides three mutually exclusive modes Off / Local model / Cloud / Custom (Off clears the active profile and safely turns off automatic transcription), with an auto-transcribe while recording switch shown while not off. It supports the built-in local engine (separate Swift MLX `pcm2text` helper + 3 OSI model directories downloaded on demand), OpenAI-compatible services (OpenAI, Groq, SiliconFlow, Together, Mistral, Alibaba Bailian, and more), native `/inference`, and cloud adapters for Volcengine Doubao and iFlytek (Dictation / File Transcription / Realtime) with 13 presets in total. Add / edit runs in a separate dialog whose form shows only required fields by default with a collapsible Advanced section; removed provider ids in old configurations are shown as an unsupported legacy service (deletable) and fail closed. Cloud adapters have passed only offline contract tests against local fake services and have not been verified end to end with real service accounts or real networks — provider APIs, model availability, quotas, and billing are governed by their official terms; apart from the bundled loopback-only local helper `pcm2text`, the repository and installer do not bundle a cloud ASR service or model weights — `examples/asr-shims/` only provides optional examples that are not packaged in the installer.
- **Built-in local engine (off by default; included since `v1.4.0`, not in the legacy `v1.3.0` release)**: Settings → 「语音转文字」 → 「本地模型」 (Speech-to-text → Local model) lets you download one of 3 OSI-licensed MLX model directories on demand (`mlx-community/` safetensors multi-file directories pinned file by file by byte size and SHA-256, about 0.87–2.47 GB; Apache-2.0 / MIT) into the app container at `Library/Application Support/AnkerRecorder/transcription-models/<modelId>/model/<relative path>`: Qwen3-ASR-0.6B 8-bit (about 1.01 GB, default/recommended, supports context/hotwords), Qwen3-ASR-1.7B 8-bit (about 2.47 GB, flagship), and Whisper large-v3-turbo 8-bit (about 0.87 GB, multilingual); the default model is Qwen3-ASR-0.6B 8-bit. Free space ≥1.2× is checked before download; each file is first written as `.part` (resume supported), then verified against the pinned byte size and per-file SHA-256 with directory structure validation (`config.json` `model_type`, `model.safetensors` or its shard index, family-required files); only then is the directory committed atomically and `manifest.json` written, with deletion supported. Cancellation or failure keeps any previously committed model directory; a byte size / SHA-256 / structure mismatch discards this attempt's `.part`; legacy single-file model directories are migrated away and Settings prompts for a new download. No weights are downloaded by default and the helper does not start unless enabled; the helper is a single Swift MLX engine (shipped with `Cmlx.framework` and `libswiftCompatibilitySpan.dylib`), binds only a loopback `127.0.0.1` dynamic port, generates a random 256-bit token per start (passed only through a stdin pipe via `--token-stdin`, command-line token options are rejected, never present in process arguments; every request including `/health` requires `X-D3200-Token`; missing or wrong token returns 401), the helper's own source makes no outbound network calls (transitive SwiftPM dependencies still link the Hub client; the three curated model directories are restricted to local-folder loading by static inspection and offline preflight, pending an offline real-weight test), runs a 1-second-silence warmup after model load before becoming ready, exits after 120 seconds idle (configurable 30–1800 seconds, or release immediately from Settings), and local transcription audio travels only over the local loopback and is not uploaded to the internet. Passing offline tests does not mean model download in the real app, helper startup inside the app sandbox, real D3200 audio, or running on macOS 14/15 has been verified.
- **Audio self-test**: Settings → Diagnostics (诊断) provides 「试音自检」 (audio self-test): it records 3 seconds and reports a too-quiet / clipping verdict, measured RMS and peak, and can switch to the recommended sound-field mode in one click; the live level shown while recording is the device's raw input and does not include sound-field processing.
- **In-app alerts**: in-app alerts are on by default, including the alert sound, status-item badge, menu-bar 「最近提醒」 (recent alerts), and a banner at the top of the main window; adjust the master switch, categories, and sound under Settings → Alerts (提醒).
- **Menu-bar app**: the app runs as a menu-bar app: closing the window only hides it, and Bluetooth connection, recording, and bridging continue in the background; the menu-bar icon provides show main window, start / pause / resume / stop recording, switch sound field, and quit.

---

## Uninstall

First quit the app (menu-bar icon → Quit, or run `osascript -e 'quit app "D3200 Bridge"'`).

Run the following in the download directory (`uninstall.sh` is one of the 14 Release assets); the script requires root and exits immediately when not elevated:

```bash
sudo bash uninstall.sh
# or
chmod +x uninstall.sh && sudo ./uninstall.sh
```

In the repository root, use `sudo ./packaging/uninstall.sh`. The script lists the paths it will remove and asks you to type `yes` to confirm; by default it removes only the current driver `D3200Mic.driver` by exact bundle filename and bundle ID, and with `--legacy` it also cleans the two generations of legacy drivers (download directory: `sudo bash uninstall.sh --legacy`; repository: `sudo ./packaging/uninstall.sh --legacy`). Bundles whose bundle ID does not match and symlinks are skipped with a warning, the upstream BlackHole `BlackHole2ch.driver` is never deleted, and CoreAudio is reloaded only when a driver was actually removed.

`uninstall.sh` does **not** delete `/Applications/D3200 Bridge.app`, the app container, local recordings, or logs. To remove the app, drag `/Applications/D3200 Bridge.app` (and an old-name app, if present) to the **Trash**; do not delete it permanently — an app in the Trash can still be recovered.

If you only want to stop the virtual microphone and keep your recordings, back up the local recordings in the container first, then uninstall the driver with the commands above; whether to delete the app and container is your choice.

**Complete removal (optional, item by item as needed):**

1. Quit the app, and remove `D3200 Bridge` under **System Preferences → Users & Groups → Login Items** (macOS 12) or **System Settings → General → Login Items** (macOS 13+).
2. Run the uninstall command with `--legacy` to remove the driver in HAL (including the two generations of legacy drivers).
3. Move `/Applications/D3200 Bridge.app` to the Trash.
4. Delete the app container: `~/Library/Containers/io.github.lionelsy.d3200bridge` (it contains local recordings, logs, settings, on-demand local models, and a possibly saved ASR secret). Confirm there are no recordings you want to keep first; moving the folder to the Trash in Finder is recommended.
5. Optionally clean up the current installer receipts:

```bash
sudo pkgutil --forget io.github.lionelsy.d3200bridge
sudo pkgutil --forget io.github.lionelsy.d3200mic.driver
```

These steps only affect this Mac and do not touch recordings on the device. Old containers, old apps, old drivers, old Keychain items, and legacy receipts require manual checks or cleanup as described in "Upgrade and migration" below.

---

## Upgrade and migration

- **Quit the old app before upgrading**, and update both the app and the driver together with the installer from the same Release; if you may need to roll back later, back up the old driver bundle before upgrading (for example `D3200Mic.driver`, `AnkerMic.driver`, or `soundcoreWork.driver`). Rolling back may also change the driver UID; the app and driver must match, so do not roll back or upgrade only one of them.
- **Upgrading from the second-generation `AnkerMic.driver`**: the driver UID changes, so after installing you must reselect the system input, the system output (if you used it), and the Typeless microphone (`Auto-detect (soundcore Work)` or `soundcore Work`); when upgrading from the earliest `soundcoreWork.driver`, the UID does not change, but still confirm the system default input did not fall back.
- **The app container does not migrate automatically**: the new container is `~/Library/Containers/io.github.lionelsy.d3200bridge`; do not rename the old container directly. If you need to keep old recordings, settings, and the in-container ASR secret fallback file (if present), copy them manually as described in the migration guide, or choose not to migrate and start with an empty library. The two old Keychain items (old ASR secret) are migrated automatically by the new app on its first read (the first legacy item wins, at most one), with no manual copy needed. Permissions (Bluetooth, Microphone; plus Local Network on macOS 15+) and login items are also keyed by bundle ID, so you need to re-authorize and re-enable them after switching to the current app.
- **Legacy drivers are judged only by bundle filename + bundle ID**: do not judge by display name, `CFBundleName`, or UID — the earliest driver and the current driver both display `soundcore Work` and share the same UID. Both the installer and `uninstall.sh --legacy` only accept filename and bundle ID; if the HAL directory contains a same-named bundle with a different bundle ID or a same-named symlink, the install aborts to avoid deleting the wrong thing — confirm it by hand and move it away before retrying.

- **Upgrading from the old preview build**: the old container does not migrate automatically and must not be renamed; to keep data, quit the old app and copy `Data/Documents/AnkerRecorder`, `Data/Library/Application Support/<old bundle ID>/AnkerRecorder`, and `Data/Library/Application Support/AnkerRecorder` from the old container into the same paths in the new container (or start from an empty library).
- **Legacy ASR key**: legacy Keychain entries are migrated read-only on first read by the new app; old entries and the old `asr_settings.json` are never deleted or rewritten, so no manual key copy is needed.
- **Old drivers and receipts**: identify old drivers only by bundle filename + bundle ID (see [packaging/driver/DEPRECATED.md](packaging/driver/DEPRECATED.md)); the installer removes the two legacy drivers. Move old apps in `/Applications` to the Trash, re-grant Bluetooth/Microphone/Local Network permissions and login item, and `pkgutil --forget` historical receipts only if `pkgutil --pkgs` lists them.

---

## FAQ

| Symptom | What to do |
|---|---|
| Installer or app blocked by Gatekeeper | Right-click the pkg or app → **Open**; if newer macOS has no **Open**, go to **System Preferences → Security & Privacy** (macOS 12) or **System Settings → Privacy & Security** (macOS 13+) and click **Open Anyway**; handle a blocked app the same way. Do not disable SIP or Gatekeeper |
| No `soundcore Work` (virtual microphone) in Sound settings | Confirm `/Library/Audio/Plug-Ins/HAL/D3200Mic.driver` exists; reinstall `D3200Mic-Driver.pkg`; log out and back in. If it is still missing, check whether the driver is loaded by the system. Note this is the audio device, not the same-named hardware in the Bluetooth list; do not create an Aggregate Device |
| Typeless stutters every 2–4 seconds | A common cause is that the app lacks Microphone permission; re-enable `D3200 Bridge` under **System Preferences → Security & Privacy → Microphone** (macOS 12) or **System Settings → Privacy & Security → Microphone** (macOS 13+), then quit the app completely and open it again |
| Typeless produces no text | Both the system input and the Typeless microphone must be `soundcore Work` (the virtual microphone); confirm the device is recording; confirm Typeless has its own Microphone permission (some versions also need Accessibility) |
| The app cannot find or connect to the recorder | Confirm the recorder is powered on / awake, close phone Bluetooth or Feishu so they do not hold it, and check Bluetooth permission; if it still fails, restart the recorder or unbind it in the phone app and retry |
| Wi-Fi export fails or cannot join the device hotspot | Start the export from Library → 「设备端」 (Device) → 「通过 Wi-Fi 下载全部」 (download all over Wi-Fi); on macOS 15+, allow the app's **Local Network** permission under System Settings → Privacy & Security → Local Network on the first export; confirm the phone is not holding the device; confirm the device hotspot is off after export |
| `soundcore Work` cannot be selected as the default output in Sound settings | Expected behavior: the virtual microphone is an input-only device and will not become the default output or system alert-sound device; choose the built-in speakers or another output device for playback |
| Where are the logs? | The bridge log is inside the app container: `~/Library/Containers/io.github.lionelsy.d3200bridge/Data/Library/Logs/soundcore-bridge.log`; when the file exceeds 1 MB it rotates to `soundcore-bridge.log.1`, so check both files when troubleshooting. App Settings → Diagnostics (诊断) can export a diagnostic bundle with 「导出诊断包…」 (export diagnostic bundle, redacted automatically) |

More troubleshooting entry points:

- **Default input/output changed after upgrade, or the Typeless microphone is missing**: see [Upgrade and migration](#upgrade-and-migration).
- **A Bluetooth headset takes over the system input as soon as it connects**: Settings → audio pipeline → 「防止蓝牙耳机抢走麦克风」 (prevent Bluetooth headsets from taking over the microphone; off by default); for how it works see [docs/architecture.en.md](docs/architecture.en.md).
- **Data flows but there is no sound**: confirm the device is still recording and that both the system input and Typeless use `soundcore Work` (the virtual microphone), check the app container log and the troubleshooting in [bridge/README.md](bridge/README.md) (Chinese); if it still fails, quit the app completely and open it again.
- **No input level in the system input while recording**: confirm the recorder is actually recording (there is no live audio while it is not recording), and confirm the system input is the virtual microphone `soundcore Work` rather than the Bluetooth device; if there is still no response, check the log and the troubleshooting in [bridge/README.md](bridge/README.md) (Chinese).
- **The log repeatedly reports that the device cannot be found after installation**: confirm the app was restarted and the driver is at `/Library/Audio/Plug-Ins/HAL/D3200Mic.driver` with the correct bundle ID; handle a leftover old driver as described in [Upgrade and migration](#upgrade-and-migration).
- **Typeless drops the last word or two**: there is about 1–1.5 s of fixed end-to-end latency (including device and BLE buffering); pause briefly before stopping, or record with the device and transcribe afterwards.
- **The recording is still on the device**: confirm 「用完删除设备录音」 is on; recordings started/stopped with the device button, paused, disconnected, or with an incomplete local copy are not deleted automatically.
- **The upstream BlackHole is installed**: this project uses only `soundcore Work` (the virtual microphone); do not select `BlackHole2ch` and do not create an Aggregate Device.
- **The uninstall script exits immediately**: `uninstall.sh` requires root; follow [Uninstall](#uninstall) and use `sudo bash uninstall.sh` or `chmod +x uninstall.sh && sudo ./uninstall.sh`; in a repository checkout use `sudo ./packaging/uninstall.sh`.

---

## Verification status and known limitations

The current `v1.5.0` Release is arm64-only and macOS 14.0+; the legacy `v1.3.0` Release is universal and macOS 12.0+ per its frozen tag. The current development and offline verification environment is macOS 27.2 (Apple Silicon). Offline automated tests cover only software logic that does not depend on hardware, and **passing them does not mean running on macOS 14/15 or real D3200 audio has been verified**; they cannot replace hardware verification on a real recorder and deployment machine. The following items still need item-by-item confirmation on real hardware and must not be treated as verified: running the app and helper on real macOS 14 / 15 machines, BLE pairing and connection with the recorder, device-button recording, automatic device-side recording deletion, Wi-Fi export and hotspot association, driver installation and reload, real CoreAudio output, local transcription with real D3200 audio (real-weight model download and verification, helper startup inside the sandbox, transcription quality / speed / memory, long audio), and 30-minute long-running stability (soak).

Firmware boundary: binding-key authentication for firmware 03.56+ is not implemented; firmware newer than the 04.92 baseline is untested. Behavior not confirmed on real hardware is not treated as verified or fixed.

---

## License and third-party notices

- **Original code and documentation (MIT)**: `bridge/`, `packaging/`, `examples/`, `engine/` (the Swift MLX sources, manifest and lockfile, upstream patches, build script, and offline tests of the local transcription helper `pcm2text`), the documentation, and the local modifications and additions in `soundcore-manager/` are **Copyright (c) 2026 Lionelsy**, licensed under the MIT terms of the root [LICENSE](LICENSE); the root [LICENSE](LICENSE) is the MIT text plus a scope statement, and [NOTICE](NOTICE) (Chinese) records attribution and exclusions.
- **Upstream `soundcore-manager/` (MIT)**: from [tacshi/Soundcore](https://github.com/tacshi/Soundcore), **Copyright (c) 2026 Rocky Shi**; the MIT notice is preserved verbatim in [soundcore-manager/LICENSE](soundcore-manager/LICENSE).
- **Buildable driver code and build files in `blackhole-src/` (GPL-3.0-only)**: the C sources and plist under `BlackHole/`, the Xcode project with its workspace/scheme, the tests, and the install/uninstall scripts are licensed GPL-3.0-only with a GPLv3 §5(a) modification notice; the full license is in [blackhole-src/LICENSE](blackhole-src/LICENSE) and the modification notice in [blackhole-src/NOTICE](blackhole-src/NOTICE). Upstream documentation and brand assets in that directory are not relicensed by this project.
- **[blackhole-src/README.md](blackhole-src/README.md) (MIT)**: this is a driver description rewritten by this project, not the upstream README; it is licensed MIT as repository documentation and is not part of “upstream documentation and brand assets that are not relicensed”.
- **Images and brand assets are outside the license grant**: the App icon, in-app product images, driver icon, and BlackHole and Apple images are not covered by this project's MIT or GPL-3.0-only grant and remain with their respective owners; all 26 existing image files are retained (see [NOTICE](NOTICE) (Chinese) and [THIRD-PARTY.md](THIRD-PARTY.md) (Chinese)).
- **Corresponding Source for the driver binaries (GPLv3 §6)**: when distributing the driver binary (`D3200Mic-Driver.pkg` or the driver inside `D3200Bridge-Installer.pkg`), you must provide the Corresponding Source with the binary or a written offer permitted by GPLv3 §6. This repository's Release includes in the same Release the frozen-tag source archive `D3200Bridge-<version>-source.tar.gz` (`D3200Bridge-1.5.0-source.tar.gz` for `v1.5.0`; `D3200Bridge-1.3.0-source.tar.gz` for the legacy `v1.3.0`), `LICENSE`, `NOTICE`, `THIRD-PARTY.md`, and `LICENSES.tar.gz`.
- **Every software dependency is under an OSI-approved open-source license**: Every software dependency in the current dependency tree is under an OSI-approved open-source license; the tree contains no component under a custom, non-commercial or source-available license. This statement covers the software dependency tree only (`soundcore-manager/pubspec.lock`, `engine/Package.resolved`, `LICENSES/pub-dependencies.tsv`, and `LICENSES/native-dependencies.tsv`); BLE is implemented by the app's native Swift layer directly using the system CoreBluetooth framework, with no third-party BLE component; the local transcription helper is a single Swift MLX implementation whose third-party SwiftPM dependencies (`mlx-swift`, `mlx-audio-swift`, `swift-transformers`, `swift-huggingface`, `swift-jinja`, `swift-crypto`, `swift-asn1`, `swift-collections`, `swift-numerics`, `EventSource`, `yyjson`, `zstd`) are MIT / Apache-2.0 / BSD-3-Clause, the official prebuilt `Cmlx.xcframework` contains MIT / Apache-2.0 components, and the shipped `libswiftCompatibilitySpan.dylib` comes from the Swift toolchain; XKCP (CC0 / public domain, not an OSI-approved license) vendored inside `swift-crypto` is not linked, and the build verifies that the helper and sidecar symbol tables contain no XKCP / Keccak / Kangaroo / FIPS202 symbols; Material Icons (CC BY 4.0 font asset), images and brand assets, and the upstream documentation and assets retained under `blackhole-src/` are outside its scope. Optional downloadable model weights (3 `mlx-community` directories, Apache-2.0 / MIT, see [THIRD-PARTY.md](THIRD-PARTY.md) (Chinese)) are not committed to the repository, not bundled with it, and not counted in the dependency tree.
- Complete notices for other dependencies are in [THIRD-PARTY.md](THIRD-PARTY.md) (Chinese) and [LICENSES/](LICENSES/). The above describes facts and license scope and is not legal advice.

---

## Related documentation

- [docs/README.md](docs/README.md) (Chinese): public documentation index and language labels
- [docs/install-from-source.en.md](docs/install-from-source.en.md): build from source (build-machine requirements, packaging, and debugging)
- [docs/architecture.en.md](docs/architecture.en.md): architecture, glossary, defaults, and technical details
- [bridge/README.md](bridge/README.md) (Chinese): bridge behavior, self-tests, and troubleshooting
- [engine/README.md](engine/README.md): interface, lifecycle markers, and build/test notes for the local transcription helper `pcm2text`
- [docs/RELEASING.md](docs/RELEASING.md) (Chinese) and [packaging/README.md](packaging/README.md) (Chinese): build, release, deployment acceptance, 30-minute soak, and rollback
- [docs/RELEASING.md](docs/RELEASING.md) (Chinese): Release process and asset verification
- [README.en.md](README.en.md) · [packaging/README.md](packaging/README.md) (Chinese) · [THIRD-PARTY.md](THIRD-PARTY.md) (Chinese)
