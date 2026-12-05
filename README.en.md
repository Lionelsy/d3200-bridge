# D3200 Bridge — for soundcore Work (D3200)

This project turns the Feishu edition of the Anker AI voice recorder (advertised over BLE as
**`soundcore Work`**, model **D3200**) into a regular microphone on macOS. The recorder
connects over BLE to a Flutter client, which decodes the live stream into
**48 kHz / 16-bit / mono PCM** and sends it over a loopback TCP socket to a small Swift
bridge. The bridge plays it into a virtual audio device named **`soundcore Work`**, so apps
such as Typeless can use the recorder as an ordinary input device.

[中文 README](README.md) · [Installation](INSTALL.en.md) · [Deployment and acceptance](DEPLOYMENT.md) ·
[Contributing](CONTRIBUTING.md)

> **First release (2026-12-05):** the first public version is **1.1.5**
> (`soundcore-manager/pubspec.yaml` is `1.1.5+7`). **The first release is source-only: no
> prebuilt installer and no Release binary assets.** Build the installer locally as
> described in [INSTALL.en.md](INSTALL.en.md).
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
| Version | `1.1.5+7`; the first public version is recorded as `1.1.5` |
| Copyright | Copyright (c) 2026 Lionelsy |
| Security reports | [GitHub Security Advisories](https://github.com/lionelsy/d3200-bridge/security/advisories/new) |

## Status

- **Source-only first release.** The repository contains every input required to build
  (`packaging/product.env`, the driver icon, the root license payload, and test fixtures);
  there is no prebuilt installer, `dist/` artifact, or Release asset. Build and gates are run
  on a macOS build machine as described in [INSTALL.en.md](INSTALL.en.md).
- The source builds on a Mac **without a physical recorder**; the build needs network access
  for Flutter/Dart packages and CocoaPods.
- Hardware paths (BLE pairing and connection, battery, device-button recording, automatic
  device deletion, Wi-Fi export, the 30-minute soak) have **not** been re-verified item by
  item in the release process and must not be treated as verified.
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

- **Device connection**: BLE scan, connect, unbind; battery and recording state.
- **Recording control**: start / pause / resume / stop, plus start, pause, resume, and stop
  from the menu bar.
- **Live microphone**: while recording, decoded PCM is mirrored to `127.0.0.1:17890` for the
  bridge and for an optional ASR client to read independently.
- **Bundled bridge**: the app starts and supervises `pcm2blackhole`, restarts it after a
  crash, and writes logs inside the app container.
- **Stall recovery**: a second input stream reads the virtual device back; when output is
  judged silent, the playback engine is rebuilt.
- **Audio profiles**: `far`, `shirt`, and `close` software DSP presets (the UI labels are
  Chinese: `远端`, `衣领`, `贴嘴`; high-pass, AGC, noise gate, 2 ms look-ahead limiter),
  switchable from Settings or the menu bar without restarting the bridge.
- **Local library**: browse, play, rename, multi-select, share, and delete; search and sort.
- **Wi-Fi export**: join the device SoftAP and pull/decrypt recordings into local `.opus`
  files; if decryption or the integrity checks fail, the export is abandoned rather than
  writing ciphertext to a playable file.
- **Automatic device deletion**: only for live sessions the app itself started and stopped,
  with a complete local copy; recordings started or stopped on the device, paused, or
  interrupted by a disconnect are always kept (fail-closed).
- **Optional live transcription**: the app is a pure client for an OpenAI-compatible ASR
  service that **the user configures or self-hosts** (local or cloud); it is off by default
  and never affects the microphone path. The ASR service itself is not in this repository.
- **Menu-bar mode**: the app runs as `LSUIElement`; closing the window only hides it while
  recording and bridging continue.

## Requirements

**Run (target machine)**

| Item | Requirement |
|---|---|
| macOS | **12 or later** (app, driver, and bridge all target 12.0; on macOS 12 the settings app is "System Preferences", on 13+ it is "System Settings") |
| Architecture | Apple Silicon and Intel (driver and bridge are universal) |
| Permissions | Administrator password to install/remove the driver; Bluetooth, Microphone, and (for Wi-Fi export) Local Network permissions at runtime |
| Developer tools | None **if you have a pkg built elsewhere**; the first release has **no public prebuilt package**, so a single-Mac user must also be the build machine and install Xcode and Flutter |

**Build (build machine)**

| Item | Requirement |
|---|---|
| macOS | **13.5 or later** (minimum host for Xcode 15; use Apple's requirement for newer Xcode versions) |
| Xcode | **15 or later** (with `xcodebuild` and Command Line Tools; Flutter 3.50's tool check requires Xcode 15) |
| Flutter | **3.50.0 stable**; `pubspec.lock` only requires Flutter ≥3.47.0 / Dart ≥3.13.0, and **3.47–3.49 are untested here**. Install from <https://docs.flutter.dev/get-started/install/macos> and check `flutter --version` |
| Other | CocoaPods (`flutter build macos` runs `pod install`); `swiftc`, `pkgbuild`, `productbuild`, `codesign`; optional `ffmpeg` for bridge self-tests |
| Network | pub.dev and CocoaPods sources on the first build |

Running requires macOS 12+ and administrator rights to install the driver. **If you have a
pkg built elsewhere**, the target machine needs no developer tools; the first release does
not publish a prebuilt pkg, so a single-Mac user must install Xcode 15+, Flutter 3.50.0, and
CocoaPods and follow the source-build path. The build also needs network access to pub.dev
and the CocoaPods sources. **Windows and Linux are not supported**; this project only
provides a macOS implementation.

## Installation

The first release **does not** ship a downloadable `.pkg` or Release asset. The install path
is: build the installer locally as described in the next section, then install it as
described in [INSTALL.en.md](INSTALL.en.md) "Option A". Files under `dist/`, if you built
them locally, are build output, not a release.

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
  03.56+.
- **Dependency license limit**: `flutter_blue_plus` 2.3.10 requires a commercial license for
  for-profit use and prohibits relicensing; this project does not change that and grants no
  commercial rights.
- **macOS only**: there is no Windows or Linux implementation; the bridge depends on CoreAudio
  / AVFoundation and the driver is a macOS HAL plug-in.

## Glossary

| Term | Meaning in this document |
|---|---|
| **PCM** | Uncompressed audio samples. This project fixes 48 kHz, 16-bit, mono, little-endian. |
| **helper / bridge** | The `pcm2blackhole` process that plays PCM from port 17890 into the virtual microphone `soundcore Work`; the app starts and supervises it. |
| **engine / TCP / readback axes** | Three independent health signals: the playback engine is running, the helper is connected to 17890, and a second input stream can read audio back from the device. The app shows "normal" only when all three are up. |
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
  enable transcription when needed.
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

`dist/` is a local build-output directory; it is not tracked by git and the first release
ships none of its binaries.

## Documentation

- [INSTALL.en.md](INSTALL.en.md): install, build from source, first-run setup, upgrade and
  migration, uninstall, FAQ.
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
  offer with the binary; see the GPL section of [THIRD-PARTY.md](THIRD-PARTY.md). The first
  release is source-only and does not distribute driver binaries.

The above describes facts and license scope; it is not legal advice. Consult a lawyer before
distributing.

## Upstream and credits

- [tacshi/Soundcore](https://github.com/tacshi/Soundcore): the upstream Flutter client and
  protocol notes (MIT). `soundcore-manager/` here is a derivative work.
- [ExistentialAudio/BlackHole](https://github.com/ExistentialAudio/BlackHole): HAL virtual
  audio driver (GPL-3.0-only).
- The authors of Flutter, Dart, FlutterBluePlus, just_audio, flutter_opus, and the other
  third-party dependencies.
