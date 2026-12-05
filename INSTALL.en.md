# Install: D3200 Bridge — for soundcore Work (D3200)

> This is a third-party, unofficial project. It is not affiliated with, endorsed by, or
> authorized by Anker Innovations, soundcore, or Feishu/Lark. The device protocol comes from
> community reverse engineering; a firmware update may break it.

Final path:

```
soundcore Work (D3200, Bluetooth device) --BLE--> D3200 Bridge (bridge bundled)
    --PCM 48 kHz / 16-bit / mono--> 127.0.0.1:17890
    --> pcm2blackhole --> virtual microphone soundcore Work --> Typeless
```

> **Two objects both named `soundcore Work`**: one is the **Bluetooth device** advertised by
> the recorder, which the app uses to find the hardware; the other is the **virtual
> microphone** provided by `D3200Mic.driver`, which appears under System **Sound → Input** and
> in Typeless. They share a name but are unrelated; first check which one you are looking at.

Identity baseline for this document:

| Item | Value |
|---|---|
| App | `D3200 Bridge`, bundle ID `io.github.lionelsy.d3200bridge` |
| Driver bundle | `D3200Mic.driver`, bundle ID `io.github.lionelsy.d3200mic.driver` |
| Driver executable / icon | `D3200Mic` / `D3200Mic.icns` |
| Driver `CFBundleName` | `D3200 Mic` (an internal bundle value, **not** the virtual microphone name) |
| Virtual microphone display name | `soundcore Work` |
| One-click installer | `D3200Bridge-Installer.pkg` |
| Driver-only package | `D3200Mic-Driver.pkg` |
| Version | `1.1.5+7` (the first public version is recorded as `1.1.5`) |

The build, packaging, and uninstall commands below run from the **repository root** (only the
"Debug the app or the bridge alone" section enters a subdirectory). The public tree already
contains every required input: `packaging/product.env`, the driver icon
`blackhole-src/BlackHole/D3200Mic.icns`, the root `LICENSE`/`NOTICE`/`THIRD-PARTY.md`/
`LICENSES/`, and the test fixtures. A clean checkout can be built as described here. The tree
already contains all source changes; you do not need to clone upstream or apply any patch.

---

## Option A: install a pkg you built yourself

The first release **does not** ship a prebuilt installer or Release binary assets. This
section describes the install flow once you have built a pkg locally; a pkg can only be built
with Option B. Files under `dist/` are build output, not a release.

**If you use a pkg built elsewhere**, the target machine needs no Xcode, Flutter, Swift, or
developer tools; the package carries binaries only. A single-Mac user must also install
Xcode 15+, Flutter 3.50.0, and CocoaPods and build the package with Option B.

### 1. Prepare the package

On the build machine (repository root):

```bash
./packaging/build-driver.sh
./packaging/build-installer.sh --build-app
```

- `build-driver.sh` builds the universal `D3200Mic.driver` with `xcodebuild`, ad-hoc signs it,
  and writes `dist/r4/D3200Mic.driver` and `dist/r4/D3200Mic-Driver.pkg`. It only builds; it
  never installs and never needs `sudo`.
- `build-installer.sh --build-app` builds the app, compiles and embeds the universal bridge,
  re-signs the app, and then packages the driver and app. It runs
  `packaging/verify-r4.sh --require-deployable` at the end; on failure it removes
  `dist/build-manifest.txt` and `dist/SHA256SUMS`, and that `dist/` is not installable.

> The app and one-click installer names in `packaging/product.env` are packaging/artifact
> names only. The app bundle's `PRODUCT_NAME`
> (`soundcore-manager/macos/Runner/Configs/AppInfo.xcconfig`) and `CFBundleDisplayName`
> (`soundcore-manager/macos/Runner/Info.plist`) must stay in sync; `build-installer.sh`
> verifies that the staged app's `CFBundleIdentifier` / `CFBundleName` match
> `APP_BUNDLE_ID` / `APP_DISPLAY_NAME` and fails otherwise. After building, use the actual
> names in `dist/`.

### 2. Output

`dist/` should contain:

```
D3200 Bridge.app            # Release app with the bridge embedded
D3200Bridge-Installer.pkg   # one-click installer: driver + app
D3200Mic-Driver.pkg         # driver only (install or repair)
安装说明.txt                # end-user notes
uninstall.sh                # uninstaller (byte-identical to packaging/uninstall.sh)
build-manifest.txt          # build fingerprint; kept only when --require-deployable passes
SHA256SUMS                  # checksum list
r4/D3200Mic.driver          # driver bundle (build output)
```

`dist/archive/<timestamp>/` holds quarantined older artifacts; **do not double-click them**.

`dist/` is not tracked by git. `SHA256SUMS` covers the one-click installer, the driver pkg,
the notes, `uninstall.sh`, and `build-manifest.txt` when present. Copy the whole `dist/` or
the pkg files to the target Mac. If you copy only some files, `shasum -a 256 -c` fails on the
missing ones; in that case only a weak "copied files are intact" check is possible.

### 3. Install

1. **Quit the older app running in the menu bar first**; its bridge still targets the old
   device name and would loop on `device not found` after the install.
2. Double-click `D3200Bridge-Installer.pkg` and enter an administrator password. If
   Gatekeeper blocks the pkg, right-click the pkg → **Open** (see §4).
   From a terminal (inside `dist/`):

   ```bash
   sudo installer -pkg "D3200Bridge-Installer.pkg" -target /
   ```

3. The installer will:
   - place `D3200Mic.driver` in `/Library/Audio/Plug-Ins/HAL/`;
   - remove the legacy `soundcoreWork.driver` and `AnkerMic.driver` by bundle filename and
     bundle ID (see "Upgrade and migration"), and **never** remove `BlackHole2ch.driver`;
   - reload CoreAudio (`killall coreaudiod`);
   - install `D3200 Bridge.app` into `/Applications`.
4. Reopen the app so it looks up the device again. The system default input may fall back;
   select `soundcore Work` (the virtual microphone) again, in Typeless too.

### 4. Gatekeeper

The pkg is unsigned and not notarized, and the app/driver are ad-hoc signed (no Developer
ID). Gatekeeper may block both the pkg and the first app launch:

- **pkg**: in Finder, right-click `D3200Bridge-Installer.pkg` → **Open**. If a newer
  macOS has no **Open** entry in the context menu, open **System
  Preferences (macOS 12) → Security & Privacy** or **System Settings (macOS 13+) →
  Privacy & Security**, click **Open Anyway** next to the blocked-item notice, confirm,
  then double-click the pkg again. Terminal alternative: `sudo installer -pkg …`.
- **App**: right-click the app → **Open**, or use **Open Anyway** in
  **Security & Privacy (macOS 12) / Privacy & Security (macOS 13+)**.
- **Verify the build first**: make sure `shasum -a 256 -c SHA256SUMS` is all OK, then check
  the signature status (unsigned/adhoc is expected today, not an error):

  ```bash
  cd "/path/to/dist"
  shasum -a 256 -c SHA256SUMS
  pkgutil --check-signature "D3200Bridge-Installer.pkg"   # expected: Status: no signature
  codesign -dv "/Applications/D3200 Bridge.app"           # expected: Signature=adhoc
  ```

  If the hashes fail or the signature does not match your build record, do not install.

Without a Developer ID the prompt cannot be eliminated; proceeding as above is enough for
this install. Do not disable SIP or Gatekeeper to install this project. `SHA256SUMS` proves
consistency with the list, not the origin.

### Upgrade and migration

The driver has had three generations. **Identify legacy bundles only by bundle filename and
bundle ID, never by display name**, because the earliest generation also displayed
`soundcore Work`, the same name as the new driver.

| Generation | Bundle file | Bundle ID | Display name | Derived UID |
|---|---|---|---|---|
| Earliest | `soundcoreWork.driver` | `com.soundcore.work.driver` | `soundcore Work` | `soundcore Work_UID` |
| Second | `AnkerMic.driver` | `com.anker.ankermic.driver` | `Anker Mic` (different from today) | old UID (derived from the old driver name) |
| Current | `D3200Mic.driver` | `io.github.lionelsy.d3200mic.driver` | `soundcore Work` | `soundcore Work_UID` |

- The installer's preinstall removes `soundcoreWork.driver` and `AnkerMic.driver` by
  filename + bundle ID. `packaging/uninstall.sh` removes only the current driver by default
  and additionally cleans up those two legacy bundles when run with `--legacy`. Neither
  deletes anything by display name.
- A bundle whose filename looks legacy but whose bundle ID does not match is **not** treated
  as legacy; the preinstall script **aborts the install** with a non-zero status (the
  installer uses `require-scripts="true"`, so the payload is not written). Inspect where it
  came from, move the conflicting bundle out of the HAL directory (for example to the Trash
  in Finder, or `sudo mv` it to your own backup directory), then rerun the install. Do not
  `rm -rf` anything under the HAL directory by hand.
- If the HAL directory contains a same-named symlink, the scripts neither follow nor remove
  it; they **abort the install** and warn. Inspect it manually, move the symlink away, then
  rerun the install.

**The UID changes with the driver name.** The UID is derived from the driver's
`kDriver_Name`; the current device UID is `soundcore Work_UID`. Therefore:

- **Upgrading from the second-generation `AnkerMic.driver`**: the UID changes to
  `soundcore Work_UID`. The system default input, the default output (if it was selected),
  and the old Typeless entry stop matching. After installing, reselect `soundcore Work` under
  **Sound → Input**, reselect the system output if needed, and choose
  `Auto-detect (soundcore Work)` or `soundcore Work` in Typeless. A display-name change alone
  does not migrate these selections.
- **Upgrading from the earliest `soundcoreWork.driver`**: the UID remains
  `soundcore Work_UID`, so no reselection is normally needed. The bundle filename and bundle
  ID changed, however, so the installer removes the old bundle and installs the new one;
  still open Sound settings and confirm the default input did not fall back.
- **Rollback** works the same way in reverse. Rolling back to `AnkerMic.driver` changes the
  UID back to the old value, so reselect input/output and the Typeless microphone. Rolling
  back to `soundcoreWork.driver` keeps the UID, but still verify the default input. Never roll
  back only the app or only the driver; the two versions must match.

**The app data container does not migrate automatically.** The sandbox container is tied to
the bundle ID:

| App generation | Bundle ID / container |
|---|---|
| Earliest | `com.anker.ankerRecorder` (old name `安克录音豆`) |
| Preview | `dev.d3200.bridge` (preview `D3200 Bridge`) |
| Current | `io.github.lionelsy.d3200bridge` |

- After upgrading, the new container is
  `~/Library/Containers/io.github.lionelsy.d3200bridge`; the old container is not moved
  automatically.
- To keep old recordings/settings: quit the old app completely, back up
  `Data/Documents/AnkerRecorder` inside the old container (local recordings, settings,
  transcripts), launch the new app once so the system creates its container, then copy the
  backup into the new container's `Data/Documents/AnkerRecorder`. **Do not rename the
  container directory itself**; its metadata is bound to the bundle ID.
- The ASR secret lives in the Keychain. On the first read, the new app checks both retired
  services — `com.anker.ankerRecorder.asr` and `dev.d3200.bridge.asr` — and migrates a found
  secret once into `io.github.lionelsy.d3200bridge.asr`; deleting the secret also removes the
  legacy items. If neither legacy item exists, Settings shows it as unconfigured; re-enter it.
  `AnkerRecorder` inside the container is an internal directory name kept for data
  compatibility; it is not the product name.

**Installer receipts are separate.** The current install writes:

```text
io.github.lionelsy.d3200bridge        # app component
io.github.lionelsy.d3200mic.driver    # driver component
```

Legacy receipts do not disappear automatically. To clean them up, list first and forget only
the ones that exist:

```bash
pkgutil --pkgs | grep -E 'ankerRecorder|d3200|soundcore|ankermic'
sudo pkgutil --forget com.anker.ankermic.driver
sudo pkgutil --forget com.soundcore.work.driver
# Old app receipts (only if present in pkgutil --pkgs):
sudo pkgutil --forget com.anker.ankerRecorder
sudo pkgutil --forget dev.d3200.bridge
```

**Permissions (TCC) and login items are keyed by bundle ID.** After the bundle ID changes,
old Bluetooth, Microphone, and Local Network grants do not carry over:

- Allow **Bluetooth** and **Microphone** again on the first launch of the new app; allow
  **Local Network** on the first Wi-Fi export.
- If "launch at login" was enabled, the old login item points at the old app. On macOS 12,
  remove it under **System Preferences → Users & Groups → Login Items**; on macOS 13+ use
  **System Settings → General → Login Items**. Then re-enable it in the new app's settings.
- If the old app remains in `/Applications`, quit it and move it to the Trash so two apps do
  not compete for port 17890.

After upgrading, check:

```bash
ls -l /Library/Audio/Plug-Ins/HAL/            # only D3200Mic.driver (plus other vendors' drivers)
pkgutil --pkgs | grep -E 'd3200|soundcore|ankermic'
system_profiler SPAudioDataType | grep -A2 'soundcore Work'
```

There should be exactly **one** `soundcore Work` audio device in `system_profiler`. If an old
driver is still present, quit the app, confirm the bundle filename and ID, and rerun the
install/uninstall. Do not decide which driver is old by its display name.

---

## Option B: build from source

### Prerequisites

**Build machine**

- macOS **13.5 or later** (minimum host for Xcode 15; use Apple's requirement for a
  newer Xcode).
- **Xcode 15 or later** (with `xcodebuild`) and Command Line Tools (`swiftc`,
  `pkgbuild`, `productbuild`, `codesign`, and so on). Flutter 3.50's tool check
  requires Xcode 15.
- **Flutter 3.50.0** (stable). `pubspec.lock` requires Flutter ≥ 3.47.0 and Dart ≥
  3.13.0, but **3.47–3.49 are untested here**. Install from
  <https://docs.flutter.dev/get-started/install/macos> and check `flutter --version`.
- CocoaPods: `flutter build macos` runs `pod install`, which needs network access the first
  time.
- Optional: `ffmpeg` for bridge self-tests.

**Required input files (all tracked in the public tree)**

The packaging scripts fail closed if any of these is missing:

| Path | Purpose | Behavior when missing |
|---|---|---|
| `packaging/product.env` | artifact names, bundle id, driver name | packaging and verification scripts exit immediately |
| `blackhole-src/BlackHole/D3200Mic.icns` | driver icon | the driver build fails |
| `LICENSE`, `NOTICE`, `THIRD-PARTY.md`, `LICENSES/` | license payload shipped with the app/dist | the packaging script checks before signing and refuses to build |

All of these inputs are tracked in the public tree. A clean checkout needs no extra files
and no extra patches. If a build still reports a missing input, verify the checkout is complete
instead of filling it from a private archive.

### Build steps

From the repository root, in order:

```bash
./packaging/build-driver.sh
./packaging/build-installer.sh --build-app
```

- Do **not** `cd soundcore-manager` and then call the scripts under `packaging/`; both steps
  run from the repository root.
- Do **not** run `cd soundcore-manager && flutter build macos --release` first and then call
  `build-installer.sh`. `--build-app` performs its own release build; building twice wastes
  time, and a manual `flutter build` does not rebuild or re-embed the helper, so it can leave
  an old `pcm2blackhole` in place.

### Why `--build-app`

`build-installer.sh` does **not** call Flutter by default: it reuses an existing Release app
and checks whether that app's Dart AOT image carries the `helper args parent-pid` and
`--parent-pid` markers. Without a Release app, or with an older app that lacks them, the
script refuses to package and tells you to use `--build-app`.

`--build-app` is the only path that runs Flutter: it always builds the Release app at the
default location, then embeds the universal bridge and re-signs. Use it for the first build
and for deployment builds.

### Output

Same as Option A; artifacts go to `dist/`. See [packaging/README.md](packaging/README.md) for
verification and installer layout. Deployment acceptance, the 30-minute soak, and rollback are
in [DEPLOYMENT.md](DEPLOYMENT.md).

### Debug the app or the bridge alone

App only (no installer):

```bash
cd soundcore-manager
flutter pub get
flutter build macos --debug
```

> A standalone `flutter build` does **not** rebuild or re-embed
> `Contents/Resources/pcm2blackhole`; it keeps whatever binary was embedded last time,
> possibly an older one. Release and acceptance must go through
> `build-installer.sh --build-app`.

Bridge only (install the driver first; the app does not need to run):

```bash
cd bridge
swiftc -swift-version 5 -o pcm2blackhole main.swift AudioProcessor.swift DriftResampler.swift \
  -framework AVFoundation -framework CoreAudio
ffmpeg -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=2" \
  -ac 1 -ar 48000 -f s16le ./tone48k.raw
ffmpeg -re -f s16le -ar 48000 -ac 1 -i ./tone48k.raw -f s16le - | ./pcm2blackhole
```

`pcm2blackhole --tcp 127.0.0.1:17890` is a TCP **client**; port 17890 is listened on by
the app's PcmTap, and the app also starts its own bundled helper writing to the same
`soundcore Work` device. Do not start a second helper for debugging. Use `--tcp` only when
you have an **independent** source on 17890 and the app's built-in helper is not writing to
the same device; otherwise use the stdin form above. Installing the driver alone does not
produce data on 17890. See "Self-test (no recorder)" in [bridge/README.md](bridge/README.md)
for how to generate the test tone.

`--self-test` runs the pure logic checks on a machine without audio hardware. See
[bridge/README.md](bridge/README.md) for the other options.

---

## First-time setup

1. Open `/Applications/D3200 Bridge.app`.
2. Allow **Bluetooth** and **Microphone** when macOS asks. The first Wi-Fi export
   also asks for **Local Network** permission.
3. **System Preferences (macOS 12) / System Settings (macOS 13+) → Sound → Input**:
   select **`soundcore Work`** (the virtual microphone, not the Bluetooth device).
4. In Typeless, select **`Auto-detect (soundcore Work)`** or **`soundcore Work`**; also
   confirm Typeless has its own Microphone permission (some versions also need
   Accessibility).
5. Power on / wake the recorder, turn off phone Bluetooth (or at least close Feishu),
   connect `soundcore Work` (the Bluetooth device) in the app, and start recording. The app
   cannot find a device that is not discoverable; put it back in the case and take it out
   again, or unbind it in the phone app and retry.
6. Let the app start the bundled bridge; no terminal, `nc`, or script is needed.
   The app binds `127.0.0.1:17890` at startup, but only carries PCM while the
   device is recording; connecting while idle yields no audio.

### Optional: live transcription

Live transcription is off by default and only talks to an OpenAI-compatible ASR service
**the user configures or self-hosts** (local or cloud):

- The app does not install models, start a local ASR runtime, or download weights. If the
  service is unavailable, only transcription is affected; recording and the virtual
  microphone keep working.
- **The ASR service implementation and deployment material are not in this repository.**
  The app-side feature code is kept, but it is optional and not part of the microphone path.
- In Settings, enter the service root URL (without `/v1`), model, and language, save, then
  enable transcription when needed.
- With a cloud ASR service, audio leaves the machine and is subject to that provider's terms.

---

## Menu bar and background behavior

The app runs as a menu-bar app: no Dock icon, just a status item on the right side.
**The app UI, menu items, and installer UI are currently in Chinese**; the Chinese
labels are shown in parentheses below so you can match them.

- The menu contains: show main window, start / pause / resume / stop recording
  (`开始录音` / `暂停录音` / `继续录音` / `结束录音`), audio profile (`声场模式`),
  connect device, and quit.
- **Stop recording** (`结束录音`) really finalizes the current device file (it is not
  a pause), then the "delete device recordings after use" decision runs.
- Audio profiles: `far` / `shirt` / `close`, shown as `远端` / `衣领` / `贴嘴`; also
  available in Settings. They only shape the virtual microphone output.
- Settings (`设置`) → Recording retention (`录音保留`) → **delete device recordings
  after use** (`用完删除设备录音`, on by default): only live sessions the app started
  and stopped with a complete local copy are deleted; recordings started/stopped on
  the device, paused, or interrupted by a disconnect are kept.
- Closing the window only hides it; BLE, recording, and the bridge keep running.

## Logs and diagnostics

The bridge log lives inside the app container (bundle ID
`io.github.lionelsy.d3200bridge`):

```
~/Library/Containers/io.github.lionelsy.d3200bridge/Data/Library/Logs/soundcore-bridge.log
```

Local recordings default to `Data/Documents/AnkerRecorder/exports` in the same container.
`AnkerRecorder` is an internal directory name kept for data compatibility; it is not the
product name.

Open `~/Library/Containers/` in Finder and enter the app's container. A normal startup
contains lines such as:

```
[Bridge] helper args parent-pid=<pid>
pcm2blackhole ready: soundcore Work id=… out=48000.0Hz/2ch
[Bridge] connected to 127.0.0.1:17890
[Bridge] monitor listening on soundcore Work 48000.0Hz/2ch
```

A missing `parent-pid` line means an old app is still running; a missing `connected` /
`ready` line means the helper or driver is not ready.

- The app shows "normal" only when all three axes (engine / TCP / readback) are up;
  these terms are defined in [README.en.md](README.en.md#glossary).
- `device not found`, `engine start failed`, and `helper exited` are failures;
  `monitor start failed` means degraded operation.
- `no-hear` means the bridge detected silent output and recovered; first confirm the device is
  still recording, then check that both the system input and Typeless use `soundcore Work`
  (the virtual microphone), and that the app has Microphone permission.
- **Typeless stutters every 2–4 seconds**: a common cause is the app missing
  Microphone permission; the readback monitor's input tap is muted, the watchdog
  periodically misjudges "silent output", and restarts the engine. Re-enable
  `D3200 Bridge` under **Security & Privacy (macOS 12) / Privacy & Security
  (macOS 13+) → Microphone**, then quit and reopen the app.
- If port 17890 is busy: `lsof -nP -iTCP:17890`. Note that the app listens on this
  port from startup (with no PCM while idle); a LISTEN entry is not an error.

## Uninstall

**From the source tree** (recommended; does not depend on having built an installer):
[`packaging/uninstall.sh`](packaging/uninstall.sh)

```bash
sudo ./packaging/uninstall.sh
```

The script prints the paths it will remove and asks you to type `yes`. By default it removes
only the current `D3200Mic.driver` (matched by bundle filename and bundle ID); with `--legacy`
it also cleans up the historical `soundcoreWork.driver` and `AnkerMic.driver`. A bundle whose
ID does not match is not treated as legacy. It removes only the HAL driver and reloads
CoreAudio:

- It does **not** delete the app. Move `/Applications/D3200 Bridge.app` to the
  **Trash** (do not use `rm -rf`; verify the path first, the Trash is recoverable).
  An old `/Applications/安克录音豆.app` may also exist; move that to the Trash too.
- It does **not** delete `BlackHole2ch.driver` (if you installed the official BlackHole).
- It does **not** delete the app container, local recordings, or logs.

`dist/uninstall.sh` is copied by `build-installer.sh` from `packaging/uninstall.sh`; its
content is byte-identical. `dist/` itself is not tracked by git.

### Driver-only vs complete removal

**Driver only**: run `packaging/uninstall.sh`. The app, container data, local recordings, and
logs remain; reinstall the driver to keep using them.

**Complete removal (optional, step by step)**:

1. Quit the app: `osascript -e 'quit app "D3200 Bridge"'` (use `安克录音豆` for the old app).
2. If "launch at login" was enabled, remove `D3200 Bridge` under
   **System Preferences (macOS 12) → Users & Groups → Login Items**, or
   **System Settings (macOS 13+) → General → Login Items**.
3. Run `sudo ./packaging/uninstall.sh --legacy` to remove the HAL driver (including legacy
   bundles).
4. Move `/Applications/D3200 Bridge.app` (and the old `安克录音豆.app`, if present) to
   the Trash.
5. Delete the app container (**contains local recordings, logs, settings, and possibly
   a saved ASR secret**):

   ```
   ~/Library/Containers/io.github.lionelsy.d3200bridge
   ```

   Check for recordings you want to keep first. Older app generations use the
   `com.anker.ankerRecorder` (old name `安克录音豆`) and `dev.d3200.bridge` (preview)
   containers; they are not used by the current app — handle them separately and do not
   delete old data by mistake.
6. Optionally forget the installer receipts:

   ```bash
   sudo pkgutil --forget io.github.lionelsy.d3200bridge
   sudo pkgutil --forget io.github.lionelsy.d3200mic.driver
   # Legacy receipts (only if present in pkgutil --pkgs):
   sudo pkgutil --forget com.anker.ankermic.driver
   sudo pkgutil --forget com.soundcore.work.driver
   sudo pkgutil --forget com.anker.ankerRecorder
   sudo pkgutil --forget dev.d3200.bridge
   ```

The app container, recordings, and logs are not removed by `uninstall.sh`; `pkgutil`
receipts also remain until you forget them. These steps are local only and do not touch
recordings on the device.

## FAQ

| Symptom | Fix |
|---|---|
| No soundcore Work (virtual microphone) in Sound settings | Try in order: ① `sudo killall coreaudiod` and wait a few seconds; ② reinstall `dist/D3200Mic-Driver.pkg`; ③ log out and back in. If it still fails, inspect `system_profiler SPAudioDataType` and the driver signature. This is the audio device, not the same-named Bluetooth hardware |
| Log repeats `device not found: soundcore Work` | The app was not restarted after install (the old process still targets the old name), or the driver is missing; a stale `soundcoreWork.driver` can also be the cause — check bundle filename and ID as described in "Upgrade and migration" |
| The app cannot find the recorder | Check that it is powered on/awake and not held by the phone app; turn off phone Bluetooth/Feishu; power-cycle it or put it back in the case and take it out; unbind it in the phone app and retry; check Bluetooth permission |
| The app cannot connect to the recorder | Turn off phone Bluetooth/Feishu; check Bluetooth permission; restart the recorder |
| Typeless produces no text | Both the system input and the Typeless microphone must be `soundcore Work` (the virtual microphone); make sure the device is recording; confirm Typeless has its own Microphone permission (some versions also need Accessibility) |
| Typeless stutters every 2–4 seconds | A common cause is the app missing Microphone permission, so the readback watchdog restarts periodically; enable `D3200 Bridge` under Security & Privacy (macOS 12) / Privacy & Security (macOS 13+) → Microphone, then quit and reopen |
| After upgrading, the default input/output changed or the Typeless microphone disappeared | The driver UID changed; reselect `soundcore Work` and `Auto-detect (soundcore Work)` as described in "Upgrade and migration" |
| Wi-Fi export fails / cannot join the device hotspot | Allow the app's Local Network permission on first export; make sure the phone is not holding the device; confirm the hotspot is off after export |
| Data flows but there is no sound | Check the bridge log for `no-hear`; confirm the device is still recording and the system **input** is `soundcore Work`; if needed, quit and reopen the app |
| Typeless drops the last word or two | About 1–1.5 s of fixed end-to-end latency (device firmware/BLE buffering); pause briefly before stopping, or record on the device and transcribe later |
| The recording is still on the device | Check that "delete device recordings after use" is on; recordings the app did not own or that fail the integrity checks are never deleted automatically |
| Gatekeeper blocks the installer | Right-click the pkg → Open; if a newer macOS has no Open entry, use "Open Anyway" in Security & Privacy (macOS 12) / Privacy & Security (macOS 13+); do the same for the app |
| Another BlackHole install causes confusion | This project uses only `soundcore Work` (the virtual microphone); do not use an Aggregate Device and do not select `BlackHole2ch` |

## License

- **Original code is MIT**: `bridge/`, `packaging/`, the documentation, and the local
  modifications and additions in `soundcore-manager/` are **Copyright (c) 2026 Lionelsy**
  under the MIT License. The root [LICENSE](LICENSE) is the MIT text plus a scope statement;
  [NOTICE](NOTICE) records attribution and exclusions.
- **The buildable driver code and build files in `blackhole-src/` are GPL-3.0-only**: a
  modified BlackHole 0.7.1; the GPL scope covers the C sources and plist under `BlackHole/`,
  the Xcode project with its workspace and scheme, `BlackHoleTests/`, and the
  install/uninstall scripts under `Installer/` and `Uninstaller/`, with a modification
  notice. The full license is in [blackhole-src/LICENSE](blackhole-src/LICENSE). Upstream
  documentation and brand assets in that directory (for example `CHANGELOG.md`, `VERSION`,
  `Images/`, and `BlackHole.icns`) are not relicensed by this project.
- **`blackhole-src/README.md`** is a local rewrite that documents the modifications, not
  the upstream README; it is MIT-licensed as repository documentation.
- **Upstream `soundcore-manager/` code remains MIT**: derived from
  [tacshi/Soundcore](https://github.com/tacshi/Soundcore)
  (Copyright (c) 2026 Rocky Shi); the upstream notice is preserved verbatim in
  [soundcore-manager/LICENSE](soundcore-manager/LICENSE).
- **Images are outside this project's license grant**: the App icon, in-app product images,
  and driver icon depict Anker / soundcore products and branding; `blackhole-src/Images/`
  contains BlackHole branding and Apple system screenshots. Rights remain with their
  respective owners.
- **FlutterBluePlus 2.3.10**: FlutterBluePlus License 1.5 (non-OSI), free for personal,
  non-profit, and accredited educational institutions; any for-profit use (including
  personal commercial use) requires a commercial license, and relicensing is prohibited.
  This project is maintained as a non-commercial project.
- Full notices for libopus, Flutter/Dart, Material Icons, pointycastle/scrypt, and other
  dependencies are in [THIRD-PARTY.md](THIRD-PARTY.md) and [LICENSES/](LICENSES/).
- Distributing the driver binary requires the GPL Corresponding Source or a written offer;
  see the GPL section of [THIRD-PARTY.md](THIRD-PARTY.md). The first release is source-only
  and does not distribute driver binaries.

The above describes facts and license scope; it is not legal advice. Consult a lawyer before
distributing.
