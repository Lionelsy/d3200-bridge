# D3200 Bridge — for soundcore Work (D3200)

This project turns the Feishu edition of the Anker AI voice recorder (advertised over BLE as
**`soundcore Work`**, model **D3200**) into a regular microphone on macOS. The recorder
connects over BLE to a Flutter client, which decodes the live stream into
**48 kHz / 16-bit / mono PCM** and sends it over a loopback TCP socket to a small Swift
bridge. The bridge plays it into a virtual audio device named **`soundcore Work`**, so apps
such as Typeless can use the recorder as an ordinary input device.

[中文 README](README.md) · [Installation](INSTALL.en.md) · [Deployment and acceptance](DEPLOYMENT.md) ·
[Releasing](docs/RELEASING.md) · [Contributing](CONTRIBUTING.md)

> **Release status:** the first public version was **1.1.5**
> (`soundcore-manager/pubspec.yaml` is `1.1.5+7`), published as source only. The current
> version **`1.2.1+13`** is published as tag **`v1.2.1`**: GitHub Releases provides binary
> assets built by GitHub Actions from a frozen tag/SHA — an **unsigned, not notarized**
> macOS universal installer (ad-hoc signed app and driver, no Apple Developer ID). See the
> [v1.2.1 Release](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.2.1) and
> [INSTALL.en.md](INSTALL.en.md) to download and verify; see
> [docs/RELEASING.md](docs/RELEASING.md) for the build, Draft-only upload, verification and
> manual publish process. If Release assets are unavailable, build locally as described in
> [INSTALL.en.md](INSTALL.en.md).
> Repository: <https://github.com/lionelsy/d3200-bridge>.
> License boundary: original code is MIT; the buildable driver code and build files in
> `blackhole-src/` are GPL-3.0-only, while the upstream documentation and brand assets in
> that directory are not relicensed; the upstream `soundcore-manager/` code remains MIT.
> `flutter_blue_plus` 2.3.10 is **not** an OSI open-source license, and this project is
> maintained as a non-commercial project — see below and [THIRD-PARTY.md](THIRD-PARTY.md).

## Unofficial notice

This is a third-party, unofficial project. It is not affiliated with, endorsed by, sponsored
by, or authorized by Anker Innovations, soundcore, or Feishu/Lark. The device protocol comes
from community reverse engineering and the upstream open-source project; a firmware update
may break it. Names such as "soundcore Work" and "Anker" are used only to describe compatible
hardware and software and remain the property of their respective owners. This repository
does not contain vendor firmware, vendor private keys, or code from the vendor's app.

**Image rights:** the App icon, the in-app product images, and the driver icon
(`D3200Mic.icns`) retained in this repository depict Anker / soundcore products and branding;
their rights belong to Anker Innovations / soundcore or their respective owners.
`blackhole-src/Images/` and similar directories contain BlackHole branding and Apple system
screenshots, whose rights belong to Existential Audio Inc. and Apple. These images are kept
only to describe the hardware and UI this project is compatible with, and they are **not
covered by this project's MIT or GPL-3.0-only grant**; this project has no right to
sublicense them. Third-party trademarks and product names remain with their respective
owners; this repository's own documentation and code are MIT-licensed (see below).

## FlutterBluePlus license (non-commercial)

The BLE client depends on **`flutter_blue_plus` 2.3.10**, which uses the **FlutterBluePlus
License 1.5**. It is **not an OSI-approved open-source license**:

- free for personal, non-profit, and accredited educational institutions;
- any for-profit use (including personal commercial use and use inside a for-profit
  organization) requires a commercial license from the licensor, and relicensing is
  prohibited;
- the license does allow personal and non-profit users to distribute source or binaries
  under its conditions, but it is not an open-source license and must not be treated as
  MIT/BSD-style.

**This project is maintained as a non-commercial project and does not grant commercial
rights.** If you want to use, distribute, or republish it in a for-profit setting, obtain a
FlutterBluePlus commercial license first. Full terms and the third-party inventory are in
[THIRD-PARTY.md](THIRD-PARTY.md) and [LICENSES/](LICENSES/).

## What this is

- **A macOS app**: display name **D3200 Bridge**, bundle ID
  **`io.github.lionelsy.d3200bridge`** (`soundcore-manager/`, Flutter). It scans and connects
  to the recorder, controls recording, manages the local recording library, and mirrors live
  audio to a loopback port.
- **A virtual audio driver**: bundle **`D3200Mic.driver`**, bundle ID
  **`io.github.lionelsy.d3200mic.driver`**, executable `D3200Mic`, icon `D3200Mic.icns`;
  the device **display name is `soundcore Work`**. It is a modified, renamed build of
  BlackHole 0.7.1 (GPL-3.0-only) and installs into `/Library/Audio/Plug-Ins/HAL/`.
- **A bridge process**: `pcm2blackhole` (`bridge/`), bundled into the app and started
  automatically. It plays the PCM from port 17890 into the virtual device `soundcore Work`,
  with closed-loop queue control and stalled-engine recovery.

Together they let any app that only understands a plain microphone, such as Typeless, use the
recorder directly.

## Two objects both named soundcore Work

After the rename, two different things are both called `soundcore Work`. Documentation and
troubleshooting must distinguish them by context:

| Object | Name | What it is | Where you see it |
|---|---|---|---|
| **Bluetooth device** | `soundcore Work` | the BLE name the recorder advertises; the app uses it to discover and connect to the hardware | app Devices page / Bluetooth scan list |
| **Virtual microphone** | `soundcore Work` | the HAL audio device provided by `D3200Mic.driver`; the bridge plays PCM into it | System **Sound → Input**, Typeless microphone list |

The shared name is intentional, but the two are unrelated: one is hardware, the other is a
local driver. The app failing to reach the recorder says nothing about whether the virtual
microphone exists, and a missing system input says nothing about the Bluetooth connection.

## Product identity

| Item | Value |
|---|---|
| App display name | `D3200 Bridge` |
| App bundle ID | `io.github.lionelsy.d3200bridge` |
| Repository | <https://github.com/lionelsy/d3200-bridge> |
| One-click installer | `D3200Bridge-Installer.pkg` |
| Driver-only package | `D3200Mic-Driver.pkg` |
| Driver bundle | `D3200Mic.driver` |
| Driver bundle ID | `io.github.lionelsy.d3200mic.driver` |
| Driver executable / icon | `D3200Mic` / `D3200Mic.icns` |
| Driver `CFBundleName` | `D3200 Mic` (internal value, not the virtual microphone name) |
| Virtual microphone display name | `soundcore Work` |
| Bluetooth device name | `soundcore Work` (advertised by the device; unchanged) |
| Version | `1.2.1+13` (published as `v1.2.1`); the first public version is recorded as `1.1.5` |
| Copyright | Copyright (c) 2026 Lionelsy |
| Security reports | [GitHub Security Advisories](https://github.com/lionelsy/d3200-bridge/security/advisories/new) |

## Status

- **Release model.** The repository always contains every input required to build
  (`packaging/product.env`, the driver icon, the root license payload, and test fixtures);
  `dist/` is not tracked. The `v1.2.1` GitHub Release binary assets are built by
  `.github/workflows/release-build.yml` from a frozen tag/SHA, uploaded to a
  Draft first, and published only after manual review (see
  [docs/RELEASING.md](docs/RELEASING.md)). They are ad-hoc/unsigned/not notarized and do
  not replace real-device acceptance. Without a Release asset, build locally as described
  in [INSTALL.en.md](INSTALL.en.md).
- The source builds on a Mac **without a physical recorder**; the build needs network access
  for Flutter/Dart packages and CocoaPods.
- Hardware paths (BLE pairing and connection, battery, device-button recording, automatic
  device deletion, Wi-Fi export and resumable export, hotspot auto-join, the 30-minute soak)
  have **not** been re-verified item by item in the release process and must not be treated
  as verified.
- In-app alerts (including the main-window banner and its native main-window visibility
  signal), the menu-bar panel's recent-alerts list, and the Settings switches (the seven alert
  switches, 「同时保留 WAV 副本」 `autoGenerateWav` under Recording retention, the default-input
  guard `autoRestoreDefaultInput`, readback-monitor idle sleep `monitorSleepWhenIdle`, and
  hotspot auto-join `autoJoinSoftAp`), diagnostics export and device-copy recheck entries, plus
  workbench pane dragging with `listPaneWidth` persistence, library search/sort/multi-select and
  list keyboard actions, the Wi-Fi export resume banner, and the hotspot guidance dialog are
  covered by offline tests and code facts only. The Settings switches above exist in Settings
  (hotspot auto-join is shown only when the system supports auto-join), and the pane handle is
  available in the three-pane workbench (window width ≥900 pt). End-to-end behavior on real
  hardware (real Bluetooth-headset switching, alert sounds, hotspot association including the
  automatic one-time restore when a timed-out platform join lands later, readback-monitor
  sleep/wake, real-device Wi-Fi resume and its busy/discard race, the native visibility push
  and banner clear/no-replay when the main window is hidden to the menu bar, reopened from the
  menu bar, started silently, or minimized, and so on) still needs device acceptance.
  `autoGenerateWav`, `autoRestoreDefaultInput`, and `autoJoinSoftAp` are off by default;
  `monitorSleepWhenIdle` and the alert switches default to on; Wi-Fi resume is not a switch, the top
  banner in the library offers continue/discard for an incomplete batch, and the hotspot
  guidance dialog continues the export once automatically after one bounded wait for the device
  hotspot (polling every 1.5 s, up to 2 min, cancellable).
- Offline gates (`packaging/verify-offline.sh`) and unit tests live in the repository for
  contributors. The release commit passed the publication sign-off gate
  `packaging/verify-publish-snapshot.sh --head-only --strict-hygiene` on a clean checkout
  (dependency resolution, static analysis, the full test suite, the debug build, the bridge
  compile, the driver and installer builds); hardware gates are not part of it, see above.
- The local baseline is `d296a1c` of upstream `tacshi/Soundcore`. Upstream's later binding-key
  authentication for firmware 03.56+ is **not** included, and compatibility with such
  firmware is unverified.

## Architecture

```
soundcore Work (D3200) recorder          ← Bluetooth device
        │  BLE (FlutterBluePlus)
        ▼
D3200 Bridge (macOS app, Flutter)
        │  live Opus decode → PCM 48 kHz / 16-bit / mono
        ▼
127.0.0.1:17890 (loopback TCP only)
        ▼
pcm2blackhole (Swift bridge bundled in the app, started automatically)
        ▼
soundcore Work (virtual microphone, D3200Mic.driver, modified BlackHole 0.7.1)  ← audio device
        ▼
Typeless and other apps
```

Invariants (do not change):

- The whole path is **48 kHz / PCM16 / mono**; the device stream is about 160 B / 20 ms.
- Both the Bluetooth device and the virtual microphone are named **`soundcore Work`**; the
  HAL driver bundle is **`D3200Mic.driver`** (bundle ID
  `io.github.lionelsy.d3200mic.driver`). Same name, different objects.
- No Aggregate Device: the renamed HAL driver is used directly.
- The bridge controls its queue against the player's real playback position: 120 ms target,
  and only after 320 ms of sustained backlog does it drop stale audio to the live edge. A
  readback watchdog detects "engine running but the device is silent".
- Recording-state notifications are throttled to 150 ms with a trailing flush; the menu-bar
  snapshot keeps its 25 top-level keys.

## Features

- **Device connection**: BLE scan, connect, unbind; battery and recording state. When a bound
  device is offline, the primary button reads 「重新连接已绑定设备」 (reconnect the bound
  device): mounting the page does not scan, while tapping opens the scan sheet and starts
  scanning immediately. Connection onboarding, unbind confirmation, and other dialogs scroll
  in short windows.
- **Recording control**: start / pause / resume / stop, plus start, pause, resume, and stop
  from the menu bar.
- **Live microphone**: while recording, decoded PCM is mirrored to `127.0.0.1:17890` for the
  bridge and for an optional ASR client to read independently.
- **Live level and self-test**: while recording, the main window's live hero lights the five
  3×12 level bars at 10 Hz (static when there is no data or Reduce Motion is on). Settings →
  Diagnostics offers a 3-second 「试音自检」 self-test that reports too quiet / clipping and
  shows the measured RMS / peak (dBFS) plus a recommended audio profile with a
  「切换到推荐声场」 button. The level is measured on the device input, before any
  audio-profile processing.
- **Bundled bridge**: the app starts and supervises `pcm2blackhole`, restarts it after a
  crash, and writes logs inside the app container. Bridge health is judged on three axes —
  engine, TCP, and readback; it shows "normal" only when all three are up. An idle readback
  axis shows "normal (idle)" and still counts as end-to-end ready.
- **Stall recovery**: a second input stream reads the virtual device back; when output is
  judged silent, the playback engine is rebuilt. The configuration key
  `monitorSleepWhenIdle` (on by default; toggled by Settings → Diagnostics 「空闲时暂停回读监听」;
  takes effect the next time the helper starts and needs a rebuilt/re-embedded helper), when
  true, appends `--monitor-idle-sleep`; the readback monitor then sleeps after 20 s idle and
  releases its engine (so the menu-bar microphone indicator clears) and wakes/recreates on
  audio; the app then shows "normal (idle)". Wake timing still needs real-device verification.
- **Default-input guard (off by default; switch in Settings)**: the key
  `autoRestoreDefaultInput` attempts to restore the default input when it was `soundcore Work` and
  was switched away by a device change such as a Bluetooth headset connecting or disconnecting.
  A manually chosen input usually stays selected; the actual behavior depends on how the system
  triggers the change. More than 3 restores within 10 s pause the
  guard for 60 s and raise an in-app alert titled 「默认输入守护已暂停」 whose body says
  automatic restore has been paused for 60 s and can be disabled in Settings under
  「自动切回默认输入」. Settings → audio pipeline
  provides the 「防止蓝牙耳机抢走麦克风」 switch and a persistent 「设为默认输入」 button below
  the system-input row (one attempt, then a System Settings fallback). Real headset switching
  still needs device acceptance.
- **Audio profiles**: four presets — `far`, `shirt`, `close`, and `off` (the UI labels are
  Chinese: `远端`, `衣领`, `贴嘴`, `原声`) — switchable from Settings, the menu bar, or the
  bridge's `--profile` without restarting it. The first three apply software DSP (high-pass,
  AGC, noise gate, 2 ms look-ahead limiter); `off` bypasses all of it and outputs the raw
  decoded device audio. They only shape the virtual microphone output, never the recording
  stored on the device.
- **Three-pane workbench and resizable split**: at window widths ≥900 pt the workbench shows
  three panes (navigation, library, detail). The 8 pt handle between the library and detail
  panes drags with a 1:1 live preview and commits on release, or focuses and steps 8 pt per
  ← / → press. The width ranges from 300 to 440 pt with a 320 pt default and clamps to the
  available width on narrow windows (up to 348 pt at a 900 pt window and 432 pt at 1120 pt);
  layout clamping never overwrites the preference. The width persists as `listPaneWidth` and
  is restored on launch. Tabs, search terms, sorting, and selection survive crossing the
  900 pt breakpoint. The Shell's active-recording bar refreshes the elapsed duration once per
  second in a local leaf without resetting on frequent parent rebuilds.
- **Local library**: browse, play, rename, multi-select, share, and delete; search and sort.
  Switching Local / Device tabs isolates hidden-page focus from keyboard input. The sort button
  shows the current sort status text (e.g. 「按时间 · 新→旧」) at normal text scale when at least
  420 pt is available and collapses to an icon button with a 「排序：…」 tooltip when narrower or
  at large text sizes. The selection-count badge and the 「其中 N 项不在当前搜索结果中（已一并
  选中）」 hint stay readable at different text scales, and the scrolling library header reserves
  its budget from the actual tab and search-row heights (at most 45% of the window height).
  The local list supports Esc to exit selection, ⌘A to select every selectable row under the
  current filter, Delete / Backspace to delete the selection, and row-focused Space
  (play / toggle selection), Enter (rename / toggle selection), ⌘↓ to open detail, and the menu
  key or ⇧F10 for the context menu. Recordings are kept as raw `.opus` by default; Settings →
  Recording retention 「同时保留 WAV 副本」 (key `autoGenerateWav`, off by default) adds a WAV
  copy only for recordings finalized after it is enabled and never back-fills history; playback
  and share create `.ogg` on demand, a single recording can still be exported to WAV from the
  detail page (「更多操作 → 导出为 WAV」, independent of that switch), and historical WAV copies
  can be removed with 「清理 WAV 副本」 (candidate rows are at least 56 pt tall with 8 pt section
  spacing).
- **Recording detail and batch rename**: the detail page supports Space to play/pause and
  ← / → to seek back/forward 5 s (not intercepted while focus is in inputs, buttons, sliders,
  or an active text selection); the More menu offers 「在 Finder 中显示」 and 「删除…」; the
  header meta appends the recording duration, and the live hero's pause / stop buttons are
  32×32 with tooltips while the timer scales down inside a 120 pt minimum title width and
  updates at 1 Hz. Long titles, the device-delete status line, and the local transcription
  label provide tooltips; long dialogs scroll; under Reduce Motion indeterminate progress and
  loading spinners become static, and list refresh / inline loading use static indicators.
  The batch-rename dialog offers template token chips (`{原名称}` / `{序号}` / `{序号:02}` /
  `{日期}` / `{时间}`) and 「重置」; the template field takes initial focus. The template area
  stacks below 320 pt of content width and action buttons below 300 pt, and truncated per-item
  previews show a full tooltip.
- **Wi-Fi export**: join the device SoftAP and pull/decrypt recordings into local `.opus`
  files; if decryption or the integrity checks fail, the export is abandoned rather than
  writing ciphertext to a playable file. The export service keeps a backend resume journal
  (`wifi_export_journal.json`): a later export of the same files to the same target directory
  can skip already-committed files and continue incomplete ones. While an incomplete batch
  exists, the top of the library shows a 「上次导出未完成」 banner (continue / discard; continue
  reopens the device hotspot and transfers the remaining files, discard keeps already exported
  files, and an active transfer can be cancelled). The hotspot guidance dialog performs one
  bounded wait for the device hotspot (polling every 1.5 s, up to 2 min, cancellable) and
  automatically continues the export once when the hotspot appears; on timeout, failure, or an
  exception it falls back to manual credentials (open Wi-Fi settings, copy all credentials, or
  copy SSID / password / endpoint individually). When the system supports auto-join,
  Settings → Transfer shows the 「导出时自动连接设备热点」 switch (key `autoJoinSoftAp`, off by
  default, takes effect on the next export); when true, the code tries to join the hidden
  SoftAP automatically, restores the previous network afterwards, and falls back to manual
  connection on failure; if the join wait times out and the platform association later lands
  as a success while the previous-network record still belongs to that attempt, the service
  automatically attempts to restore the previous network once (a failed restore keeps the
  record for a later retry and does not retry on its own); hotspot association still needs
  real-device verification.
- **Automatic device deletion**: only for live sessions the app itself started and stopped,
  with a complete local copy; recordings started or stopped on the device, paused, or
  interrupted by a disconnect are always kept (fail-closed).
- **Optional live transcription**: the app is a pure client for an OpenAI-compatible ASR
  service that **the user configures or self-hosts** (local or cloud); it is off by default
  and never affects the microphone path. The ASR service itself is not in this repository.
  Saved local recordings can also be transcribed or retranscribed from the detail page's
  More menu or the list context menu (「转写 / 重新转写」); the entry is hidden until an ASR
  base URL is configured, and decoding reads `.opus` directly without needing WAV. The API
  key is hidden by default with a visibility toggle, and an unsaved-changes hint appears when
  the form differs from the saved values.
- **In-app alerts**: no system Notification Center; the app uses in-app sound, an unread dot
  on the status item, a recent-alerts list in the menu-bar panel, and an alert banner at the
  top of the main window (unexpected recording disconnect, low battery, unhealthy bridge,
  background transcription done, default-input guard paused). The main window shows one alert
  at a time, queues up to 8 additional alerts FIFO (dropping the oldest), auto-dismisses after
  5 s, and can be closed manually; titles wrap to 2 lines and bodies to 3 lines with full
  tooltips. Main-window visibility combines the native main-window visibility signal (false
  when the window is closed into the menu bar, on a silent start, or minimized) with
  `AppLifecycleState`: native visibility false or entering the background/paused/detached state
  clears the current alert and queue and ignores new events without replaying them on resume;
  when native visibility is unknown (channel unavailable) the app falls back to lifecycle state.
  The banner is a top overlay that does not change header/list geometry and only renders inside
  the main window content, never showing or activating the window. The read-only broadcast
  stream `SystemNotifications.events` emits only after delivery succeeds, and the banner
  subscribes locally without a global rebuild. The recent list keeps at most the latest
  20 items for the current run and is marked read when the popover opens. Settings → Alerts
  provides a master switch (「启用提醒」), five category switches, and the 「提示音」 switch, all
  on by default; turning the master off greys the sub-switches and keeps their values.
  Settings → Diagnostics provides 「导出诊断包…」 (redacted, excludes the app version),
  「打开隔离目录」, and 「重新校验并删除设备副本」 (only kept/unknown recordings; deletion is
  requested only after re-verification passes).
- **Menu-bar mode**: the app runs as `LSUIElement`; closing the window only hides it while
  recording and bridging continue. Clicking the status item opens a scrollable panel with
  connection/battery, an error row, recording controls, the four audio profiles, default-input
  tri-state with 「设为默认输入」, recent alerts, 「更多…」, and 「打开工作台」.

## Requirements

**Run (target machine)**

| Item | Requirement |
|---|---|
| macOS | **12 or later** (app, driver, and bridge all target 12.0; on macOS 12 the settings app is "System Preferences", on 13+ it is "System Settings") |
| Architecture | Apple Silicon and Intel (driver and bridge are universal) |
| Permissions | Administrator password to install/remove the driver; Bluetooth, Microphone, and (for Wi-Fi export) Local Network permissions at runtime |
| Developer tools | None **if you have a pkg built elsewhere (GitHub Release or local build)**; a user building from source must install Xcode and Flutter below |

**Build (build machine)**

| Item | Requirement |
|---|---|
| macOS | **13.5 or later** (minimum host for Xcode 15; use Apple's requirement for newer Xcode versions) |
| Xcode | **15 or later** (with `xcodebuild` and Command Line Tools; Flutter 3.50's tool check requires Xcode 15) |
| Flutter | **3.50.0 stable**; `pubspec.lock` only requires Flutter ≥3.47.0 / Dart ≥3.13.0, and **3.47–3.49 are untested here**. Install from <https://docs.flutter.dev/get-started/install/macos> and check `flutter --version` |
| Other | CocoaPods (`flutter build macos` runs `pod install`); `swiftc`, `pkgbuild`, `productbuild`, `codesign`; optional `ffmpeg` for bridge self-tests |
| Network | pub.dev and CocoaPods sources on the first build |

Running requires macOS 12+ and administrator rights to install the driver. **If you have a
pkg built elsewhere**, the target machine needs no developer tools; when a GitHub Release
for the matching tag has published binary assets, download the unsigned/not-notarized
universal installer and verify it as described in [INSTALL.en.md](INSTALL.en.md). If only
source is available (or you prefer to build), install Xcode 15+, Flutter 3.50.0, and
CocoaPods and follow the source-build path. The build also needs network access to pub.dev
and the CocoaPods sources. **Windows and Linux are not supported**; this project only
provides a macOS implementation.

## Installation

If the matching tag's GitHub Release has published assets, download
`D3200Bridge-Installer.pkg` and `SHA256SUMS.txt` from the same Release, verify
`shasum -a 256 -c SHA256SUMS.txt` is all `OK`, and install it as described in
[INSTALL.en.md](INSTALL.en.md) "Option A" (unsigned/not notarized; Gatekeeper handling is in
INSTALL). If no Release asset exists yet, build the installer locally as described in the
next section; files under `dist/` are local build output, and the Release workflow creates
its assets separately instead of uploading a local `dist/`.

`D3200Bridge-Installer.pkg` installs both the app and the driver. The full steps,
Gatekeeper handling, uninstall, and migration are in [INSTALL.en.md](INSTALL.en.md). In
short:

1. Quit any older version running in the menu bar first (the old process may hold port
   17890 or target the old device name).
2. Run `sudo installer -pkg "D3200Bridge-Installer.pkg" -target /`, or double-click the pkg
   and enter an administrator password. The unsigned, non-notarized package is blocked by
   Gatekeeper until you allow it as described in INSTALL.
3. Open `D3200 Bridge` and allow **Bluetooth** and **Microphone**; Wi-Fi export needs the
   **Local Network** permission on first use.
4. **System Settings (System Preferences on macOS 12) → Sound → Input**: select
   **`soundcore Work`** (the virtual microphone).
5. In Typeless, select **`Auto-detect (soundcore Work)`** or **`soundcore Work`**. Typeless
   also needs its own Microphone permission (and, in some versions, Accessibility) before it
   produces text.

Users upgrading from the second-generation `AnkerMic.driver` must reselect the input, output,
and Typeless microphone; see [INSTALL.en.md "Upgrade and migration"](INSTALL.en.md#upgrade-and-migration).

## Build from source

From the repository root (the build itself does not need `sudo`):

```bash
./packaging/build-driver.sh
./packaging/build-installer.sh --build-app
```

The public tree contains every required input: `packaging/product.env`, the driver icon
`blackhole-src/BlackHole/D3200Mic.icns`, and the root `LICENSE`, `NOTICE`,
`THIRD-PARTY.md`, and `LICENSES/`. The packaging scripts fail closed without them. The tree
already contains all source changes; no patches and no unpublished historical files are
needed.

- The first command builds the universal driver into `dist/r4/` (`D3200Mic.driver` and
  `D3200Mic-Driver.pkg`).
- The second one uses `--build-app` to run a Flutter release build, compile the universal
  bridge, embed and re-sign it, then package the driver and app into `dist/`.
- Do **not** run `cd soundcore-manager && flutter build macos --release` first and then call
  `build-installer.sh`: `--build-app` rebuilds the app, while a manual `flutter build` does
  not re-embed the helper, so you can end up with a stale helper or a double build.
- The script runs `packaging/verify-r4.sh --require-deployable` at the end; if it fails, that
  `dist/` is not installable.

See [INSTALL.en.md](INSTALL.en.md) for details and uninstall steps, and
[packaging/README.md](packaging/README.md) for the packaging scripts.

## Usage

1. Power on / wake the recorder and make sure it is not connected to your phone.
   Turn off phone Bluetooth (or at least close Feishu) so the recorder is not taken.
   The app cannot find a device that is not discoverable.
2. Open the app, go to the Devices page, scan for and connect to `soundcore Work` (the
   Bluetooth device).
3. Start recording in the app or press the recorder's button. The live stream only exists
   while the device is recording.
4. Speak into the recorder; Typeless should start producing text. If Typeless does
   nothing, confirm both the system input and the Typeless microphone are `soundcore Work`
   (the virtual microphone), then check Typeless' own Microphone permission.
5. Afterwards you can play, rename, or share the local copy in the app. With "delete device
   recordings after use" enabled (the default; the Chinese UI label is
   `设置 → 录音保留 → 用完删除设备录音`), a session that passes the integrity checks is
   removed from the device. Wi-Fi batch export also needs the macOS **Local Network**
   permission; allow it on the first export.

## Known limitations

- **About 1–1.5 s of end-to-end latency** comes from the device firmware / BLE pipeline and
  cannot be removed by the bridge. Pause briefly before stopping, or record on the device and
  transcribe afterwards.
- **No Aggregate Device**: pointing the default input at an aggregate that only contains the
  virtual device makes the loopback silent; use `soundcore Work` (the virtual microphone)
  directly.
- **The virtual microphone and the Bluetooth device share a name**: both are
  `soundcore Work`. When troubleshooting, first check whether you are looking at the audio
  device under System Input or at the hardware in the Bluetooth scan list.
- **The loopback port has no authentication**: the app binds `127.0.0.1:17890` at
  startup regardless of whether a device is connected, but only carries PCM while
  recording; connecting while idle yields no audio. Any local process can connect
  and read the PCM during a recording. This is part of the local threat model; see
  [SECURITY.md](SECURITY.md).
- **The pkg is unsigned and not notarized**: app and driver use ad-hoc signatures, so the
  first launch hits a Gatekeeper prompt. Without a Developer ID the prompt cannot be
  eliminated, but you can right-click the pkg/app → **Open** (or use **Open Anyway** in
  Security & Privacy (macOS 12) / Privacy & Security (macOS 13+)) to proceed for that download.
- **The live stream exists only while recording**: no data on port 17890 when the device is
  idle does not mean the bridge is broken.
- **Do not mix with the official BlackHole**: `BlackHole2ch.driver` can coexist with this
  project's driver, but do not select the wrong device in System Input or Typeless, and do
  not create an Aggregate Device.
- **Firmware support is not exhaustive**: the protocol may change with firmware updates, and
  the current baseline does not include the binding-key authentication added for firmware
  03.56+. The app surfaces a firmware-compatibility hint on the Device tab, in the first-run
  onboarding, and on failed connect/bind (03.56+ may require binding-key auth; firmware newer
  than the verified baseline 04.92 is untested). It is a hint only and changes no bind or
  recording behavior.
- **Dependency license limit**: `flutter_blue_plus` 2.3.10 requires a commercial license for
  for-profit use and prohibits relicensing; this project does not change that and grants no
  commercial rights.
- **macOS only**: there is no Windows or Linux implementation; the bridge depends on CoreAudio
  / AVFoundation and the driver is a macOS HAL plug-in.
- **New capabilities: device and UI status**: offline tests cover in-app alerts (including the
  main-window banner and its native visibility signal), the default-input guard, bridge
  readback-monitor idle sleep, Wi-Fi export resume, hotspot auto-join, and the WAV-copy switch;
  Settings provides the seven alert switches, 「同时保留 WAV 副本」, 「防止蓝牙耳机抢走麦克风」,
  「空闲时暂停回读监听」, 「导出时自动连接设备热点」, and the diagnostics actions. The library's
  pending-export banner, the Wi-Fi hotspot guidance dialog, workbench pane dragging with
  `listPaneWidth` persistence, the main-window alert banner, and library list keyboard actions
  now have UI entry points. Real Bluetooth-headset switching, alert sounds, hotspot
  association (including the automatic one-time restore when a timed-out platform join lands
  later), real-device Wi-Fi resume/auto-continue (including the busy/preparing refusal and
  cancel/discard invalidation), readback-monitor sleep/wake, and the native visibility push
  plus banner clear/no-replay when the main window is hidden to the menu bar, reopened from
  the menu bar, started silently, or minimized still need item-by-item device acceptance. Off by default are `autoGenerateWav` (keep a WAV copy), `autoRestoreDefaultInput`
  (default-input guard), and `autoJoinSoftAp` (hotspot auto-join); `monitorSleepWhenIdle`
  (readback-monitor idle sleep) and the alert-related switches default to on, and Wi-Fi
  resume is not a switch.

## Glossary

| Term | Meaning in this document |
|---|---|
| **PCM** | Uncompressed audio samples. This project fixes 48 kHz, 16-bit, mono, little-endian. |
| **helper / bridge** | The `pcm2blackhole` process that plays PCM from port 17890 into the virtual microphone `soundcore Work`; the app starts and supervises it. |
| **engine / TCP / readback axes** | Three independent health signals: the playback engine is running, the helper is connected to 17890, and a second input stream can read audio back from the device. The app shows "normal" only when all three are up; when the configuration key `monitorSleepWhenIdle` is enabled (the default) and active, readback is idle and the app shows "normal (idle)" (not a fault). |
| **readback watchdog** | A second input stream that reads the virtual device back and rebuilds the playback engine when it detects "engine running but silent". |
| **fail-closed** | When ownership or integrity cannot be proven, choose "do not delete / do not continue / do not output" instead of guessing. For example, automatic device deletion only removes takes whose ownership and local copy are proven. |
| **take** | One recording file on the device plus its ownership/integrity metadata; the same `fileId` may map to more than one take. |
| **SoftAP** | The recorder's own Wi-Fi hotspot. The app joins it for Wi-Fi batch export; the SSID/password are derived from a device timestamp. |
| **HAL / virtual device** | macOS' audio driver layer. The installed `D3200Mic.driver` appears as `soundcore Work`. |
| **Aggregate Device** | A macOS logical device that combines several audio devices. This project deliberately does not use one; it makes the loopback silent. |
| **AGC / noise gate / 2 ms look-ahead limiter** | The bridge's software DSP: automatic gain, noise suppression below a threshold, and a 2 ms look-ahead to prevent clipping. It only shapes the virtual microphone output. |

## Optional: live transcription

Live transcription is optional and off by default:

- The app is only a client for an OpenAI-compatible ASR service **the user configures or
  self-hosts** (local or cloud). It does not install models, start a local ASR runtime, or
  download weights.
- **The ASR service implementation and deployment material are not in this repository.**
  Only the app-side client code is kept. It is an optional feature, not part of the
  microphone path.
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
  is hidden until a base URL is configured. It works even when the live toggle is off (it
  uploads that recording to the configured service), and decoding reads `.opus` directly.
- With a cloud ASR service, audio leaves the machine and is subject to that provider's terms.
  With only the `soundcore Work` virtual microphone + Typeless, audio stays inside the local
  loopback.

## Repository layout

| Path | Purpose |
|---|---|
| `soundcore-manager/` | Flutter macOS app: BLE, recording, PCM mirror, local library, optional ASR client |
| `bridge/` | Swift bridge `pcm2blackhole` (bundled in the app; also runs standalone for debugging) |
| `blackhole-src/` | Virtual audio driver source (modified BlackHole 0.7.1; buildable driver code and build files licensed GPL-3.0-only) |
| `packaging/` | Driver/app/installer build scripts, verification, uninstall, offline gates |
| `docs/` | Supplementary notes, design specs, and verification gates |

`dist/` is a local build-output directory; it is not tracked by git. Release assets are
generated by the release workflow on GitHub Actions from the frozen tag, never taken from a
local `dist/`.

## Documentation

- [INSTALL.en.md](INSTALL.en.md): install (unsigned Release pkg or local build), first-run setup, upgrade and migration, uninstall, FAQ.
- [docs/RELEASING.md](docs/RELEASING.md): unsigned binary release build, Draft upload, verification, manual publish and license/acceptance checklist (Chinese; command names are universal).
- [DEPLOYMENT.md](DEPLOYMENT.md): deployment-machine acceptance, 30-minute soak, watchdog
  acceptance, rollback.
- [bridge/README.md](bridge/README.md): bridge design, debugging, self-tests.
- [packaging/README.md](packaging/README.md): packaging, verification, installer layout.
- [soundcore-manager/README.md](soundcore-manager/README.md): app structure, build, tests.
- [docs/audio-input-independence.md](docs/audio-input-independence.md): root cause and
  verification status of the virtual driver's input/output mute and volume decoupling.
- [docs/contributing/verification.md](docs/contributing/verification.md): which gate covers
  what, what counts as passing, and what must be recorded as blocked.
- [docs/ui/design-technical-spec.md](docs/ui/design-technical-spec.md): interaction and
  technical spec for the menu bar, multi-select, and phased implementation.
- [docs/ui/design-visual-spec.md](docs/ui/design-visual-spec.md): visual design spec for the
  audio workbench.
- [CONTRIBUTING.md](CONTRIBUTING.md): development conventions, hard technical invariants, and
  verification requirements.
- [SECURITY.md](SECURITY.md): threat model, vulnerability reporting, and known risks.

## Contributing

Issues and pull requests are welcome. Before submitting:

1. Read [CONTRIBUTING.md](CONTRIBUTING.md) and
   [docs/contributing/verification.md](docs/contributing/verification.md).
2. Keep the audio path at 48 kHz / PCM16 / mono; keep both the Bluetooth device and the
   virtual microphone named `soundcore Work`, and identify driver generations only by bundle
   filename and bundle ID.
3. Run the relevant `flutter analyze` and targeted `flutter test`; describe how you verified
   bridge changes.
4. Do not commit build output, real recordings, keys, or vendor firmware.

## Security

Report vulnerabilities and privacy issues as described in [SECURITY.md](SECURITY.md), using
[GitHub Security Advisories](https://github.com/lionelsy/d3200-bridge/security/advisories/new);
please do not open a public issue first. The threat model and known risks (the local 17890
loopback, optional cloud ASR, SoftAP export) are documented there.

## License and third-party notices

- **Original code is MIT**: `bridge/`, `packaging/`, the documentation, and the local
  modifications and additions in `soundcore-manager/` are **Copyright (c) 2026 Lionelsy**
  under the MIT License. The root [LICENSE](LICENSE) is the MIT text plus a scope statement;
  [NOTICE](NOTICE) records attribution, image rights, and exclusions.
- **The buildable driver code and build files in `blackhole-src/` are GPL-3.0-only**: this
  is a modified BlackHole 0.7.1; the GPL scope covers the C sources and plist under
  `BlackHole/`, the Xcode project with its workspace and scheme, `BlackHoleTests/`, and the
  install/uninstall scripts under `Installer/` and `Uninstaller/`, with a modification
  notice. The full license is in [blackhole-src/LICENSE](blackhole-src/LICENSE). Upstream
  documentation and brand assets in that directory (for example `CHANGELOG.md`, `VERSION`,
  `Images/`, and `BlackHole.icns`) are not relicensed by this project and remain with their
  respective owners.
- **`blackhole-src/README.md`** is a local rewrite that documents the modifications, not
  the upstream README; it is MIT-licensed as repository documentation.
- **Upstream `soundcore-manager/` code remains MIT**: derived from
  [tacshi/Soundcore](https://github.com/tacshi/Soundcore)
  (Copyright (c) 2026 Rocky Shi). The upstream copyright and license text are preserved
  verbatim in [soundcore-manager/LICENSE](soundcore-manager/LICENSE).
- **Images are outside this project's license grant**: the App icon, in-app product images,
  and driver icon depict Anker / soundcore products and branding; `blackhole-src/Images/`
  contains BlackHole branding and Apple system screenshots. Rights remain with their
  respective owners; this project has no right to sublicense them.
- **FlutterBluePlus 2.3.10**: FlutterBluePlus License 1.5 (non-OSI). Free for personal,
  non-profit, and accredited educational institutions; any for-profit use (including
  personal commercial use) requires a commercial license, and relicensing is prohibited.
  This project is maintained as a non-commercial project.
- **Other third-party components**: complete notices for libopus (BSD-3-Clause),
  Flutter/Dart (BSD-3-Clause), Material Icons (Google, CC BY 4.0; attribution and license
  link are in [NOTICE](NOTICE)), pointycastle/scrypt (MIT + Apache-2.0), and other
  dependencies are in [THIRD-PARTY.md](THIRD-PARTY.md) and [LICENSES/](LICENSES/).
- **Distributing the driver binary**: provide the GPL Corresponding Source or a written
  offer with the binary; see the GPL section of [THIRD-PARTY.md](THIRD-PARTY.md). The
  GitHub Release workflow puts the frozen tag's source archive, `LICENSE`, `NOTICE`,
  `THIRD-PARTY.md` and `LICENSES.tar.gz` in the same Release as the driver binaries; see
  [docs/RELEASING.md](docs/RELEASING.md).

The above describes facts and license scope; it is not legal advice. Consult a lawyer before
distributing.

## Upstream and credits

- [tacshi/Soundcore](https://github.com/tacshi/Soundcore): the upstream Flutter client and
  protocol notes (MIT). `soundcore-manager/` here is a derivative work.
- [ExistentialAudio/BlackHole](https://github.com/ExistentialAudio/BlackHole): HAL virtual
  audio driver (GPL-3.0-only).
- The authors of Flutter, Dart, FlutterBluePlus, just_audio, flutter_opus, and the other
  third-party dependencies.
