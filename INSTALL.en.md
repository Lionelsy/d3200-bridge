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
| Version | `1.2.1+13` (published as `v1.2.1`); the first public version is recorded as `1.1.5` |

The build, packaging, and uninstall commands below run from the **repository root** (only the
"Debug the app or the bridge alone" section enters a subdirectory). The public tree already
contains every required input: `packaging/product.env`, the driver icon
`blackhole-src/BlackHole/D3200Mic.icns`, the root `LICENSE`/`NOTICE`/`THIRD-PARTY.md`/
`LICENSES/`, and the test fixtures. A clean checkout can be built as described here. The tree
already contains all source changes; you do not need to clone upstream or apply any patch.

---

## Option A: install a prebuilt pkg (Release or local build)

From the `v1.2.1` GitHub Release, download
`D3200Bridge-Installer.pkg`, `D3200Mic-Driver.pkg`, `INSTALL-NOTES.txt`, `uninstall.sh` and
`SHA256SUMS.txt` from the same Release and verify them as described in §4. In that build the
app and driver are **ad-hoc signed**, while the pkg is **unsigned and not notarized**; see
the Release notes and [docs/RELEASING.md](docs/RELEASING.md) for the full asset list, license
materials, frozen-tag source archive and unsigned-build notice. If Release assets are
unavailable, build locally with Option B; files under `dist/` are build output, not an
automatic release.

**If you use a pkg built elsewhere** (a GitHub Release or someone else's Option B build),
the target machine needs no Xcode, Flutter, Swift, or developer tools; the package carries
binaries only. Only a single-Mac user without a Release or prebuilt pkg must also install
Xcode 15+, Flutter 3.50.0, and CocoaPods and build the package with Option B.

### 1. Prepare the package (local build)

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
INSTALL-NOTES.txt                # end-user notes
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

**When downloading from a GitHub Release**, you also get the root `LICENSE`, `NOTICE`,
`THIRD-PARTY.md`, `LICENSES.tar.gz`, the frozen-tag `D3200Bridge-<version>-source.tar.gz`,
`SOURCE-SHA.txt`, `RELEASE-INFO.txt`, `RELEASE-NOTES.md` and `SHA256SUMS.txt`. A Release
uses `SHA256SUMS.txt` for every asset (except itself); run
`shasum -a 256 -c SHA256SUMS.txt` in the download directory. The unnumbered `SHA256SUMS`
belongs to the local `dist/` build only; do not mix the two files.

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
   select `soundcore Work` (the virtual microphone) again, in Typeless too. The app's Home
   page (showing its banner when the bridge is end-to-end ready and the app is connected or
   recording) and the menu-bar popover also detect the system default input and offer to
   switch it: 「设为默认输入」 tries exactly once and falls back to System Settings → Sound →
   Input on failure. The Settings → audio pipeline section also offers a 「设为默认输入」
   button below the Bluetooth device / driver / system input rows (one attempt, then a manual
   path hint on failure).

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
- **Verify the build first**: for a GitHub Release run
  `shasum -a 256 -c SHA256SUMS.txt`; for a local `dist/` build run
  `shasum -a 256 -c SHA256SUMS`. Both must be all OK, then check the signature status
  (unsigned/adhoc is expected today, not an error):

  ```bash
  # In the Release download directory (local dist/: use SHA256SUMS instead)
  shasum -a 256 -c SHA256SUMS.txt
  pkgutil --check-signature "D3200Bridge-Installer.pkg"   # expected: Status: no signature
  codesign -dv "/Applications/D3200 Bridge.app"           # expected: Signature=adhoc
  ```

  If the hashes fail or the signature does not match your build record, do not install.

Without a Developer ID the prompt cannot be eliminated; proceeding as above is enough for
this install. Do not disable SIP or Gatekeeper to install this project. `SHA256SUMS` /
`SHA256SUMS.txt` proves consistency with the list, not the origin.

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
  still open Sound settings and confirm the default input did not fall back. The app also
  flags a system default input that is not the virtual microphone on Home (when the bridge is
  end-to-end ready) and in the menu-bar popover, with a one-shot switch prompt that falls
  back to System Settings → Sound → Input; the Settings → audio pipeline rows display the
  status and provide a 「设为默认输入」 button.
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
- To keep old data: quit the old app completely, then back up the three paths below inside
  the old container (all are required; they hold different data; `<old bundle ID>` is the
  bundle ID from the table above):

  | Path inside the old container | Contents |
  |---|---|
  | `Data/Documents/AnkerRecorder` | local recordings (`.opus`/`.wav` under `exports/`), settings, the bound device, transcripts |
  | `Data/Library/Application Support/<old bundle ID>/AnkerRecorder` | realtime file keys (`realtime_file_keys.json`), recording-identity records (`take_identity.json` and its `.bak`), the ASR-secret write marker, and the in-container copy of the ASR secret (`asr_api_key`) used when the Keychain is unavailable |
  | `Data/Library/Application Support/AnkerRecorder` | the sound-field profile (`audio_profile.json`); this level carries no bundle ID |

  The bundle-ID level under Application Support is named after the app's own bundle ID, so
  the copy destination is the new container's
  `Data/Library/Application Support/io.github.lionelsy.d3200bridge/AnkerRecorder`; copying
  only the `Application Support/AnkerRecorder` level without a bundle ID misses the file
  keys and the recording-identity records. Launch the new app once so the system creates its
  container, then copy the backups as follows (create the matching directory by hand where
  it does not exist yet):

  | Backup source (old container) | Copy to (new container) |
  |---|---|
  | `Data/Documents/AnkerRecorder` | `Data/Documents/AnkerRecorder` |
  | `Data/Library/Application Support/<old bundle ID>/AnkerRecorder` | `Data/Library/Application Support/io.github.lionelsy.d3200bridge/AnkerRecorder` |
  | `Data/Library/Application Support/AnkerRecorder` | `Data/Library/Application Support/AnkerRecorder` |

  **Do not rename the container directory itself**; its metadata is bound to the bundle ID.
- The ASR secret lives in the Keychain. On the first read, the new app checks both retired
  services, preview first — `dev.d3200.bridge.asr`, then `com.anker.ankerRecorder.asr` — and
  migrates a found secret once into `io.github.lionelsy.d3200bridge.asr`; deleting the secret
  also removes the legacy items. If neither legacy item exists, Settings shows it as
  unconfigured; re-enter it. `AnkerRecorder` inside the container is an internal directory
  name kept for data compatibility; it is not the product name.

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
>
> After a Debug build, run `./packaging/embed-debug-helper.sh` from the repository root to
> refresh the embedded helper from the current `bridge/` sources (it only touches the Debug
> product, re-signs it, and has a `--check` mode that verifies without modifying the app; see
> [CONTRIBUTING.md](CONTRIBUTING.md) §4.1).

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
   device is recording; connecting while idle yields no audio. `autoGenerateWav`
   (「同时保留 WAV 副本」 under Recording retention), `autoRestoreDefaultInput`
   (default-input guard), and `autoJoinSoftAp` (hotspot auto-join) are off by default;
   `monitorSleepWhenIdle` (readback-monitor idle sleep) is on by default. The Settings
   screen provides switches for them. See "New configuration keys and effect timing" below
   for their defaults and effect timing.

### Bundled helper startup arguments

The app starts `Contents/Resources/pcm2blackhole` with a fixed argument order; the first
eight arguments are fixed and it appends a ninth, value-less argument
`--monitor-idle-sleep` by default:

```text
--tcp 127.0.0.1:17890 --profile <far|shirt|close|off> \
  --profile-file <audio_profile.json path> --parent-pid <app process pid> \
  --monitor-idle-sleep
```

- `--profile` is the current audio-profile ID. `--profile-file` points to
  `audio_profile.json` in the app container; the helper watches that file's directory for
  events to switch profiles live (about 50 ms coalescing, with a ≤15 s fallback poll)
  instead of the old fixed 0.5 s polling.
- The backend configuration key `monitorSleepWhenIdle` is on by default (Settings →
  Diagnostics 「空闲时暂停回读监听」): when true the app appends a ninth, value-less argument
  `--monitor-idle-sleep`; the first eight arguments stay identical. Only an explicit false
  keeps the eight-argument form. The app reads that key once after confirming the bundled
  helper exists and before actually spawning it; a read failure falls back to off (readback
  monitor always on).
- The key does not hot-change a running helper: it takes effect **the next time the helper
  starts** (reopening the app or after a helper restart). An older helper does not recognize
  `--monitor-idle-sleep` and exits immediately; before enabling it, rebuild and re-embed the
  helper with `packaging/build-installer.sh --build-app` (a standalone `flutter build` does
  not re-embed the helper).
- To roll back, set the key back to false and restart the helper; without the argument,
  behavior and new log lines are unchanged.

### Optional: live transcription

Live transcription is off by default and only talks to an OpenAI-compatible ASR service
**the user configures or self-hosts** (local or cloud):

- The app does not install models, start a local ASR runtime, or download weights. If the
  service is unavailable, only transcription is affected; recording and the virtual
  microphone keep working.
- **The ASR service implementation and deployment material are not in this repository.**
  The app-side feature code is kept, but it is optional and not part of the microphone path.
- In Settings, enter the service root URL (without `/v1`), model, and language, save, then
  enable transcription when needed. Settings ships three OpenAI-compatible quick presets
  (OpenAI / Groq / local service; URLs never carry `/v1`); picking one fills the URL, model,
  and recommended transport mode, and every field stays editable. The API key is hidden by
  default with a visibility toggle, and an unsaved-changes hint appears when the form differs
  from the saved values.
- 「发送测试音频」 (send test audio) uploads one 1.5 s synthetic tone, generated in code, to
  the address currently in the form. It only proves the service accepts an upload and
  returns a response; it does not prove the recording path or streaming mode. Local servers
  such as whisper.cpp / mlx-whisper need an OpenAI-compatible shim first; this repository
  does not ship one.
- Saved local recordings can also be transcribed or retranscribed (「转写 / 重新转写」) from
  the detail More menu or the list context menu, using the same ASR configuration. The entry
  is hidden until a base URL is configured. It works with the live toggle off (it uploads
  that recording to the configured service), and decoding reads `.opus` directly.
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
- Audio profiles: `far` / `shirt` / `close` / `off`, shown as `远端` / `衣领` / `贴嘴` /
  `原声`; also available in Settings and via the bridge's `--profile`. They only shape the
  virtual microphone output. `off` (`原声`) bypasses the software DSP and outputs the raw
  decoded device audio.
- Settings (`设置`) → Recording retention (`录音保留`) → **delete device recordings
  after use** (`用完删除设备录音`, on by default): only live sessions the app started
  and stopped with a complete local copy are deleted; recordings started/stopped on
  the device, paused, or interrupted by a disconnect are kept.
- Closing the window only hides it; BLE, recording, and the bridge keep running.
- Besides the alert sound, the unread dot, and the menu-bar 「最近提醒」 list, in-app alerts
  also appear as a banner overlaid at the top of the main window: one at a time, up to 8
  additional alerts queued FIFO (dropping the oldest), auto-dismissed after 5 s, and closable
  manually. Main-window visibility follows the native main-window visibility signal (false when
  the window is closed into the menu bar, on a silent start, or minimized; native changes are
  pushed over `soundcore/window`): native visibility false or entering the
  background/paused/detached state clears the current alert and queue and ignores new events
  without replaying them on resume; when native visibility is unknown (channel unavailable) it
  falls back to app lifecycle only (`resumed` / `inactive` visible, `paused` / `hidden` /
  `detached` not visible). The banner only renders inside the main window content, does not
  change header/list geometry, and never shows or activates the main window.

### New configuration keys and effect timing

Settings are stored in `app_settings.json` inside the app container. The new keys and
defaults are listed below (only non-default values are written to the file; missing keys
read as defaults; a damaged settings file fails closed and does not re-enable
「用完删除设备录音」). The seven alert switches live in Settings → Alerts; 「同时保留 WAV 副本」
lives in Settings → Recording retention; the default-input guard is in Settings → audio pipeline
(「防止蓝牙耳机抢走麦克风」); readback-monitor idle sleep is in Settings → Diagnostics
(「空闲时暂停回读监听」); hotspot auto-join is in Settings → Transfer (「导出时自动连接设备热点」,
shown only when the system supports auto-join). Each switch writes only its own key and rolls
back with a message if saving fails. The library pane
width `listPaneWidth` is adjusted in the three-pane workbench at window widths ≥900 pt via an
8 pt handle (range 300–440 pt, default 320 pt) or by focusing the handle and pressing ← / → in
8 pt steps; releasing a drag (only when the width changed) or a keyboard step writes that
single key.

| Configuration key / backend capability | Key | Default | Effect timing and behavior |
|---|---|---|---|
| In-app alerts master switch (Settings → Alerts 「启用提醒」) | `systemNotificationsEnabled` | on | Read when each alert fires; when off, no alert is shown and no sound preference is pushed; turning it off greys the category/sound sub-switches and keeps their values |
| Five alert category switches (录音意外中断 / 设备电量低 / 桥接未就绪 / 后台转写完成 / 自动切回暂停) | `notifyRecordingDisconnected`, `notifyLowBattery`, `notifyBridgeUnhealthy`, `notifyTranscriptionDone`, `notifyInputGuardPaused` | all on | Read when each alert fires; background local-transcription completion alerts only when the app is not in the foreground and elapsed time is >30 s; failure neither alerts nor affects the transcript result |
| Alert sound switch (Settings → Alerts 「提示音」) | `alertSoundEnabled` | on | Takes effect on the next alert; two sounds are at least 2 s apart |
| Keep a WAV copy as well (Settings → Recording retention 「同时保留 WAV 副本」) | `autoGenerateWav` | off | Takes effect for recordings finalized afterwards (finalize / automatic pull / Wi-Fi paths) and never back-fills history; `.opus` is kept by default and playback/share create `.ogg` on demand; 「导出为 WAV」 on the detail page is not limited by this switch |
| Default-input guard (Settings → audio pipeline 「防止蓝牙耳机抢走麦克风」; its in-app pause alert title is 「默认输入守护已暂停」, and the body says automatic restore is paused for 60 s and can be disabled in Settings under 「自动切回默认输入」) | `autoRestoreDefaultInput` | off | The backend setter updates the local cache, pushes to the native side, and persists only that key immediately; loaded from settings at startup. Attempts to restore only when the previous stable default input was `soundcore Work` and a recent device-list change/new default device caused the switch; a manually chosen input usually does not switch back automatically, with actual behavior depending on how the system triggers the change; a fourth restore within 10 s pauses the guard for 60 s and raises an in-app alert with that title/body |
| Readback-monitor idle sleep (Settings → Diagnostics 「空闲时暂停回读监听」) | `monitorSleepWhenIdle` | on | Takes effect the next time the helper starts (requires a rebuilt/re-embedded helper); when true, the helper appends `--monitor-idle-sleep`, sleeps after 20 s idle and releases its monitor engine (so the menu-bar microphone indicator clears), and wakes/recreates on audio; the app shows "normal (idle)"; a failed wake returns to always-on and disables sleep for that helper |
| Wi-Fi hotspot auto-join (Settings → Transfer 「导出时自动连接设备热点」) | `autoJoinSoftAp` | off | Read on the next Wi-Fi export start or resume; when supported by macOS and true, tries to join the hidden SoftAP automatically, restores the previous network afterwards, and falls back to manual connection on failure; if the join wait times out and the platform association later lands as a success while the previous-network record still belongs to that attempt, the service automatically attempts to restore the previous network once (a failed restore keeps the record for a later retry and does not retry on its own) |
| Library pane width (three-pane workbench handle, window width ≥900 pt) | `listPaneWidth` | unset (null) | Restored asynchronously at startup, ignoring non-finite/non-positive values and clamping to 300–440 pt; a drag release (only when the width changed) or a keyboard/semantic step (8 pt each) writes this single key; layout-only clamping on narrow windows (up to 348 pt at a 900 pt window and 432 pt at 1120 pt) never overwrites the key |

Offline tests cover these backend capabilities (in-app alerts, default-input guard,
readback-monitor idle sleep, and Wi-Fi hotspot auto-join) as well as the WAV-copy switch, but
end-to-end behavior on real hardware (real headset switching, alert sounds, hotspot
association including the automatic one-time restore when a timed-out platform join lands
later, sleep/wake) still needs device acceptance. Off by default are `autoGenerateWav`,
`autoRestoreDefaultInput`, and `autoJoinSoftAp`; `monitorSleepWhenIdle` and the alert-related
switches default to on; Wi-Fi export resume is backend
batch-journal behavior, not a switch: when an incomplete batch exists, a 「上次导出未完成」
banner at the top of the library offers continue / discard (plus cancel during a transfer),
and the hotspot guidance dialog performs one bounded wait for the device hotspot (polling
every 1.5 s, up to 2 min, cancellable), continues the export once automatically when the
hotspot appears, and falls back to manual credentials on timeout, failure, or an exception.
Offline tests cover these UI entry points; real-device Wi-Fi resume still needs acceptance.
Settings → Diagnostics provides 「导出诊断包…」 (redacted), 「打开隔离目录」, and 「重新校验并删除设备副本」
entries.

## Logs and diagnostics

The bridge log lives inside the app container (bundle ID
`io.github.lionelsy.d3200bridge`):

```
~/Library/Containers/io.github.lionelsy.d3200bridge/Data/Library/Logs/soundcore-bridge.log
```

Local recordings default to `Data/Documents/AnkerRecorder/exports` in the same container.
`AnkerRecorder` is an internal directory name kept for data compatibility; it is not the
product name. Bridge and app logs share one serialised writer: once the file exceeds 1 MB its
old content is atomically renamed to `soundcore-bridge.log.1` (no truncation), so check both
files when diagnosing.

Open `~/Library/Containers/` in Finder and enter the app's container. A normal startup
contains lines such as:

```
[Bridge] helper args parent-pid=<pid>
pcm2blackhole ready: soundcore Work id=… out=48000.0Hz/2ch
[Bridge] connected to 127.0.0.1:17890
[Bridge] monitor listening on soundcore Work 48000.0Hz/2ch
```

A missing `parent-pid` line means an old app is still running; a missing `connected` /
`ready` line means the helper or driver is not ready. Engine-restart result lines append the
elapsed time after the existing prefix so multi-second restart stalls can be located:
`[Bridge] engine restart succeeded (elapsed=<n>ms)` and
`[Bridge] engine restart failed (stage=… domain=… code=…) elapsed=<n>ms`; health matching is
by prefix, and the soak FAIL substring matches still hold.

- The app shows "normal" only when all three axes (engine / TCP / readback) are up. When the
  backend configuration key `monitorSleepWhenIdle` (on by default; toggled by Settings →
  Diagnostics 「空闲时暂停回读监听」) is enabled and sleeping, readback is idle and the app shows
  "normal (idle)" (not a fault); it returns to all three up after the monitor wakes and logs
  `[Bridge] monitor listening on …`. These terms are defined in
  [README.en.md](README.en.md#glossary).
- `device not found`, `engine start failed`, and `helper exited` are failures;
  `monitor start failed` means degraded operation. With that key enabled, each sleep round
  logs `[Bridge] monitor sleeping`, and a successful wake logs the existing
  `monitor listening on` line; `monitor pre-roll …`, `monitor wake …`, and
  `monitor idle self-check …` lines are diagnostic only and do not affect health.
  `monitor wake failed` is usually preceded by `monitor start failed` (when starting the
  monitor failed); a 2 s audio-queue pre-roll timeout can write `monitor wake timed out`
  directly, with no guaranteed `monitor start failed` line before it.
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
| After upgrading, the default input/output changed or the Typeless microphone disappeared | The driver UID changed; reselect `soundcore Work` and `Auto-detect (soundcore Work)` as described in "Upgrade and migration". The Home page (banner when end-to-end ready and connected/recording) and menu-bar popover flag a default input that is not the virtual microphone and offer 「设为默认输入」 (one attempt, then a System Settings → Sound → Input fallback); Settings → audio pipeline also has a 「设为默认输入」 button with a manual path hint on failure |
| Wi-Fi export fails / cannot join the device hotspot | Allow the app's Local Network permission on first export; make sure the phone is not holding the device; confirm the hotspot is off after export. A later export of the same files to the same target directory can skip committed files and resume incomplete ones. When an incomplete batch exists, a 「上次导出未完成」 banner at the top of the library offers continue or discard (discard keeps already exported files); the hotspot guidance dialog performs one bounded wait for the device hotspot (polling every 1.5 s, up to 2 min, cancellable) and automatically continues the export once when the hotspot appears, and on timeout or failure you can open Wi-Fi settings or copy the SSID / password / endpoint to continue manually; hotspot auto-join can be enabled with the Settings → Transfer 「导出时自动连接设备热点」 switch (shown only when the system supports auto-join, off by default) and falls back to manual connection on failure; if the join wait times out and the platform association later lands as a success while the previous-network record still belongs to that attempt, the service automatically attempts to restore the previous network once (a failed restore keeps the record for a later retry and does not retry on its own) |
| A Bluetooth headset takes over the system default input | Settings → audio pipeline provides the 「防止蓝牙耳机抢走麦克风」 switch (off by default); when enabled, it attempts to restore only switches that took a default input away from `soundcore Work` due to a device change; a manually chosen input usually does not switch back automatically (actual behavior depends on how the system triggers the change); more than 3 restores within 10 s pause it for 60 s and raise an in-app alert titled 「默认输入守护已暂停」 (body says automatic restore is paused for 60 s and can be disabled in Settings under 「自动切回默认输入」) |
| Data flows but there is no sound | Check the bridge log for `no-hear`; confirm the device is still recording and the system **input** is `soundcore Work`; if needed, quit and reopen the app |
| `soundcore Work` cannot be selected as the default output | Expected: the virtual microphone is an input-only loopback, and the driver does not offer it as a default output or alert-sound device. Choose the built-in speakers or another output device |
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
  see the GPL section of [THIRD-PARTY.md](THIRD-PARTY.md). The GitHub Release workflow puts
  the frozen tag's source archive (`D3200Bridge-<version>-source.tar.gz`), `LICENSE`,
  `NOTICE`, `THIRD-PARTY.md` and `LICENSES.tar.gz` in the same Release as the driver
  binaries; see [docs/RELEASING.md](docs/RELEASING.md).

The above describes facts and license scope; it is not legal advice. Consult a lawyer before
distributing.
