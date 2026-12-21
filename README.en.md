# D3200 Bridge — for soundcore Work (D3200)

Turns the Feishu edition of the Anker AI voice recorder (D3200 / soundcore Work) into a microphone that any app on macOS can use.

[中文](README.md) · [Install](INSTALL.en.md) · [Documentation index](docs/README.md) (Chinese) · [Architecture and glossary](docs/architecture.en.md) · [GitHub](https://github.com/lionelsy/d3200-bridge)

[![Release v1.3.0](https://img.shields.io/badge/release-v1.3.0-1A6E76)](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.3.0) [![macOS 12+ universal](https://img.shields.io/badge/macOS-12%2B%20universal-1A6E76)](INSTALL.en.md) [![pkg unsigned | ad-hoc app/driver](https://img.shields.io/badge/pkg-unsigned%20%7C%20ad--hoc%20app%2Fdriver-C43C3F)](INSTALL.en.md) [![License: MIT + GPL-3.0-only · see notices](https://img.shields.io/badge/license-MIT%20%2B%20GPL--3.0--only%20%c2%B7%20see%20notices-555555)](README.en.md#license-and-third-party-notices)

> **Notice:** This is a **third-party, unofficial** project (not affiliated with Anker Innovations, soundcore, or ByteDance / Feishu). The current release **`v1.3.0`** (`1.3.0+14`) provides unsigned macOS universal installers built by GitHub Actions from a frozen tag/SHA (app and driver are ad-hoc signed; pkg is unsigned and not notarized; the initial `1.1.5` release was source-only) and supports a bilingual Simplified Chinese / English interface and menu bar; `v1.2.1` and earlier historical builds follow the license notices published with them (see the corresponding Release and `CHANGELOG.md`). `v1.3.0` and the current source tree have every software dependency in their dependency tree under an OSI-approved open-source license; the tree contains no component under a custom, non-commercial or source-available license. BLE is implemented by the app's native Swift layer directly using the system CoreBluetooth framework, with no third-party BLE component.

## Quick start

1. **Download the installer:** open the [v1.3.0 Release](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.3.0) and download **`D3200Bridge-Installer.pkg`**. We recommend also downloading `SHA256SUMS.txt` and verifying in Terminal (`shasum -a 256 -c --ignore-missing SHA256SUMS.txt` for the pkg alone, or `shasum -a 256 -c SHA256SUMS.txt` if you downloaded all 14 assets); do not install on any `FAIL`.
2. **Quit older versions and install:** before upgrading, quit any running `D3200 Bridge` from the menu bar; double-click `D3200Bridge-Installer.pkg` (or run `sudo installer -pkg "D3200Bridge-Installer.pkg" -target /`) and enter an administrator password. Because the pkg is unsigned and not notarized, if Gatekeeper blocks it, allow only this installation as described in [INSTALL.en.md](INSTALL.en.md) (do not disable SIP or Gatekeeper).
3. **Select the microphone and start recording:** open `D3200 Bridge` and allow Bluetooth and Microphone permissions (on macOS 15+, the first Wi-Fi export also requires Local Network permission); select `soundcore Work` in System Sound → Input and select `Auto-detect (soundcore Work)` or `soundcore Work` in Typeless (or `soundcore Work` in any other app); wake the recorder, connect in the app, and tap record or press the recorder button.

When upgrading from an older app version or an older driver, re-check the system input and Typeless microphone selection after installation; full steps, Gatekeeper handling, uninstall, and FAQ are in [INSTALL.en.md](INSTALL.en.md).

The Release assets also include the standalone driver package `D3200Mic-Driver.pkg`, install notes, the uninstall script, license materials, and the frozen-tag source archive; everyday installation only needs `D3200Bridge-Installer.pkg`.

![D3200 Bridge workbench placeholder schematic (not a real-device screenshot)](docs/images/workbench-placeholder.svg)

Caption: interface placeholder schematic, to be replaced with real-device screenshots; see [docs/images/README.md](docs/images/README.md) (Chinese) for capture requirements and privacy redaction.

## What this is

D3200 Bridge consists of the app, the virtual audio driver, and the bundled bridge; once installed with the installer package, the app starts the bridge automatically, and everyday use needs no terminal, scripts, or developer environment (Terminal is used once for the checksum check after download).

> Recorder (Bluetooth device **`soundcore Work`**, D3200) → **D3200 Bridge** (connects over BLE and decodes to PCM 48 kHz / 16-bit / mono, written to local `127.0.0.1:17890`) → bundled bridge **`pcm2blackhole`** → virtual microphone **`soundcore Work`** → **Typeless** and other apps.

- **D3200 Bridge:** display name `D3200 Bridge`, bundle ID `io.github.lionelsy.d3200bridge`; scans and connects to the recorder, controls recording, manages the local library, and sends live audio to the local loopback port.
- **Virtual audio driver:** bundle `D3200Mic.driver`, bundle ID `io.github.lionelsy.d3200mic.driver`, executable `D3200Mic`, icon `D3200Mic.icns`; once installed it appears in the system as the virtual microphone `soundcore Work`.
- **Bundled bridge:** `pcm2blackhole` writes the PCM from `127.0.0.1:17890` into the virtual microphone and is started and supervised by the app; technical specifications and hard constraints are in [docs/architecture.en.md](docs/architecture.en.md), and UI and interaction specifications are in [docs/ui/design-technical-spec.md](docs/ui/design-technical-spec.md) (Chinese) and [docs/ui/design-visual-spec.md](docs/ui/design-visual-spec.md) (Chinese).
- **Installers:** the one-click installer `D3200Bridge-Installer.pkg` installs both the app and the driver; use `D3200Mic-Driver.pkg` when you only need to repair or reinstall the driver.

## Two objects both named soundcore Work

| Object | Display name | What it is | Where you see it |
|---|---|---|---|
| **Bluetooth device** (recorder D3200) | `soundcore Work` | the BLE name the hardware itself advertises; the app uses it to discover and connect to the recorder | app Devices page, Bluetooth scan list |
| **Virtual microphone** | `soundcore Work` | the local audio device provided by `D3200Mic.driver`; the bundled bridge writes PCM into it | Sound → Input, Typeless microphone list |

The two share a name but are different objects with no dependency on each other: a failed Bluetooth connection says nothing about whether the virtual microphone exists, and a missing system input says nothing about Bluetooth.

- The driver bundle's internal name is `D3200 Mic` (an internal value only, not the virtual microphone's display name); do not identify old drivers by display name — see "Upgrade and migration" in [INSTALL.en.md](INSTALL.en.md) for how legacy drivers are identified and cleaned up.
- **Do not create or use an Aggregate Device:** setting an aggregate device that contains only the virtual sound card as the default input makes the loopback silent; use `soundcore Work` directly and do not mix it with the upstream BlackHole driver or other virtual sound cards.

## Features

- **Live microphone:** while recording, device audio is sent as 48 kHz / 16-bit / mono PCM into the virtual microphone `soundcore Work`, ready for Typeless and other apps; audio only travels over the local loopback.
- **Connection and device-button recording:** scan, connect, and unbind on the app's Devices page and view battery and status; start, pause, resume, and stop recording from the app or menu bar, or start/stop by pressing the recorder's button.
- **Four sound-field modes:** `远端` (Far), `衣领` (Collar), `贴嘴` (Close mic), `原声` (Original — software sound-field processing off, bypass); switch in Settings or the menu bar; they affect only the virtual microphone output and never the original recording stored on the device.
- **Local library:** search, sort, play, rename, multi-select, share, and delete local recordings; the detail page supports playback and exporting a single recording as WAV.
- **Detail playback and shortcuts:** the detail page supports Space to play/pause, ← / → to seek back or forward 5 seconds, playback speed, and 「在 Finder 中显示」 (Show in Finder); batch rename supports template variables with per-item preview and can be reset before confirming.
- **Local sound self-test:** Settings → 诊断 (Diagnostics) → 试音自检 (sound self-test) records 3 seconds and reports whether the level is too quiet or clipping plus a reference sound-field recommendation, with a one-click switch to the recommended mode; the level comes from the device input, before sound-field processing.
- **Delete device recordings after use (on by default):** only deletes a live session that the app itself started and ended normally after the Mac-local copy passes full verification; recordings started or stopped with the device button, paused, or disconnected are always kept; damaged or unreadable settings fall back to off (nothing is deleted on the device).
- **Also keep WAV copy (off by default):** after 「同时保留 WAV 副本」 (also keep WAV copy) is enabled in Settings → 录音保留 (Recording retention), only recordings completed afterwards also get a WAV copy, with no backfill; the single export under 更多操作 → 导出为 WAV (More → Export as WAV) on the detail page is not limited by this switch.
- **Wi-Fi export and resume:** in Library → 「设备端」 (Device) tap 「通过 Wi-Fi 下载全部」 (download all over Wi-Fi), then join the recorder's hotspot as prompted to batch-export recordings stored on the device; for an unfinished batch, the banner at the top of the library offers continue or discard (discard keeps already exported files); on macOS 15+, the first export needs `D3200 Bridge` allowed under System Settings → Privacy & Security → Local Network; 「导出时自动连接设备热点」 (auto-connect device hotspot on export) is off by default and shown only when macOS supports auto-join.
- **Live transcription (off by default):** an optional feature with a multi-service configuration center: add, edit, delete, and switch between multiple transcription services (or turn it off). Built-in local / OpenAI-compatible services, native `/inference` (e.g. whisper.cpp), and cloud adapters for Volcengine Doubao, iFlytek (Dictation / File Transcription / Realtime), Alibaba DashScope (Realtime / Batch), Deepgram, ElevenLabs, and Together Realtime (17 presets in total); cloud adapters have passed only offline contract tests against local fake services and have not been verified end to end with real service accounts or real networks — provider APIs, model availability, quotas, and billing are governed by their official terms; connects only to services you configure or self-host; saved recordings can also be transcribed or retranscribed from the detail page or context menu (「转写 / 重新转写」); the entry is hidden until a service is configured; the repository does not bundle a production ASR service, models, or weights — `examples/asr-shims/` only provides optional examples that are not packaged in the installer.
- **Menu bar and alerts:** the menu-bar icon can start, pause, resume, and stop recording, switch sound field, and show connection and default-input status plus 「最近提醒」 (recent alerts); closing the window only hides it to the menu bar; recording and the bridge keep running. In-app alerts (alert sound, unread badge, recent alerts, main-window banner) are on by default, keep the latest 20 items, show 5 in the menu-bar panel, and opening the panel only clears the unread badge.
- **Default-input guard (off by default):** after enabling 「防止蓝牙耳机抢走麦克风」 (prevent Bluetooth headsets from taking the microphone) in Settings → 音频链路 (Audio pipeline), the app tries to switch the default input back when it was the virtual microphone and a device change such as a Bluetooth headset switches it away; 「设为默认输入」 (set as default input) attempts only once and opens the system sound settings on failure.
- **Background-monitor idle sleep (on by default) and diagnostics:** in Settings → 诊断 (Diagnostics), 「空闲时暂停回读监听」 (pause background monitoring when idle) is on by default and takes effect on the next start; when idle, the background monitor pauses (which usually lets the menu-bar microphone indicator turn off) and wakes automatically when audio arrives — in rare cases the start of a recording may take longer to recover; meanwhile the UI may show 「正常（空闲）」 (normal (idle)); the same page offers local sound self-test, diagnostics bundle export, and 「重新校验并删除设备副本」 (re-verify and delete device copy).
- **Interface language:** Simplified Chinese / English (Settings → 语言 / Language; follow system, 简体中文, or English); app and menu-bar copy switch immediately, while the main menu and permission prompts follow the system language at launch.

## Usage

1. Power on or wake the recorder and make sure your phone is not using it (turn off phone Bluetooth or Feishu); the app cannot scan for a device that is not discoverable.
2. Open `D3200 Bridge` and scan for and connect to the Bluetooth device `soundcore Work` on the Devices page.
3. Tap record in the app or press the button on the recorder to start recording; the live stream is pushed only while the device is recording.
4. Speak into the recorder and confirm the system input level moves and Typeless starts producing text; in other apps, select `soundcore Work` in their microphone settings, and you can verify with the system input level or any recording app; if nothing happens, first check that both the system input and the Typeless microphone select the virtual microphone `soundcore Work`, then confirm Typeless has Microphone permission.
5. Afterwards, play, rename, share, or export the recording in the local library; with 「用完删除设备录音」 (delete device recordings after use) on by default, this session is deleted from the device once the local-copy integrity check passes. For Wi-Fi batch export, go to Library → 「设备端」 (Device) and tap 「通过 Wi-Fi 下载全部」 (download all over Wi-Fi), then join the recorder's hotspot as prompted; on macOS 15+, the first export needs Local Network.

While recording, the timer and input level are shown at the top of the app; if the system input level does not move, first confirm the device is recording and see the troubleshooting steps in [INSTALL.en.md](INSTALL.en.md).

## Requirements

| Item | Requirement |
|---|---|
| macOS | **12 or later** (the settings app is "System Preferences" on macOS 12 and "System Settings" on 13+) |
| Architecture | Apple Silicon and Intel (installer and driver are universal) |
| Permissions | Administrator password to install/uninstall; first run requires Bluetooth and Microphone permission; on macOS 15+, Wi-Fi export also requires Local Network |
| Developer tools | Not needed when installing with the pkg; only building from source needs build tools |

Building from source needs macOS 13.5+, Xcode 15+, Flutter **3.50.0 stable** (Flutter 3.47–3.49 are untested; `pubspec.lock` lower bounds are Dart ≥3.13 / Flutter ≥3.47), CocoaPods (the build runs `pod install`), and network access; full steps and system requirements are in [docs/install-from-source.en.md](docs/install-from-source.en.md). This project only provides a macOS implementation; Windows and Linux are not supported.

- System audio briefly drops out when installing or uninstalling the driver; after an overwrite install, the first bridge start may wait for the system to reload the driver and is usually ready within tens of seconds — do not mistake that for a damaged driver.
- If you denied a permission by mistake, re-enable Bluetooth and Microphone for `D3200 Bridge` under Security & Privacy (macOS 12) or Privacy & Security (macOS 13+); on macOS 15+, you can also allow `D3200 Bridge` under System Settings → Privacy & Security → Local Network.

## Build from source

If Release binary assets are available, regular users need no developer environment at all. Only if Release assets are unavailable, if you need a local build, or if you want to contribute, prepare the build machine and follow [docs/install-from-source.en.md](docs/install-from-source.en.md) (or [docs/install-from-source.md](docs/install-from-source.md) (Chinese)); the build itself does not need `sudo`, local build outputs are not uploaded or published automatically, and the release process is in [docs/RELEASING.md](docs/RELEASING.md) (Chinese).

The public tree contains every build input (driver icon, license materials, and test fixtures), so a clean checkout builds without patches or extra copies of the upstream repository; entry points for the bridge, packaging, tests, and contribution workflow are [docs/README.md](docs/README.md) (Chinese) and [CONTRIBUTING.md](CONTRIBUTING.md) (Chinese).

## Optional live transcription

Live transcription is optional, off by default, and never affects recording or the virtual microphone path:

- **Multi-service configuration center:** Settings → 「实时转写」 (Live transcription) manages multiple transcription service profiles (stored in `asr_profiles.json`); each service can be named and configured with provider, URL, model, language, transport mode, and so on, and the list selects the active service or 「不使用」 (Off). Every service has its own credential reference: API keys and similar secrets are never written to `asr_profiles.json`. The legacy `asr_settings.json` is migrated read-only once on first load and is never deleted or rewritten; if the migrated result cannot be written to disk, it is shown read-only for the session and migration is retried on the next launch without losing the original configuration.
- **Supported local and generic protocols:** OpenAI-compatible (batch `/v1/audio/transcriptions`; the OpenAI adapter can also use streaming `/v1/stream`) and native `/inference` (such as whisper.cpp server; batch only, no API key required). Built-in presets cover OpenAI, Groq, SiliconFlow, Together, Mistral, a custom OpenAI-compatible service, a local keyless service (`http://127.0.0.1:8390`), and whisper.cpp (`/inference`, `http://127.0.0.1:8080`); provider-specific field differences (such as `languages[]`, field profiles, and whether `response_format` is sent) are handled by preset options.
- **Supported cloud services:** Volcengine Doubao streaming, iFlytek Dictation / File Transcription / Realtime Transcription, Alibaba DashScope Realtime / Batch, Deepgram, ElevenLabs, and Together Realtime. Each service uses streaming or batch according to its own capability, and services with a default endpoint use the official default when the URL field is left empty.
- **Testing and transcription entry points:** Built-in presets and custom services fill the form in one click and every field remains editable; 「发送测试音频」 (send test audio) uploads one 1.5 s synthetic tone using the current service configuration and only proves the service accepts the request and returns a response; each saved service can be tested individually, and the editor shows a link to the provider's privacy policy when one is available; saved recordings can be transcribed or retranscribed from the detail page's More menu or the list context menu, and the entry is absent until a service is configured.
- **Network on demand, no background outbound:** The app works only as a client and does not install models, start a local ASR runtime, or download weights. With live transcription off and no test, transcription, or manual recheck action, the app sends no requests to any ASR service — there is no background polling or automatic upload. Audio is sent to a configured service only when you send test audio, click 「重新检查服务」 (Recheck service), transcribe a saved recording, turn on live transcription (which probes once), switch the active service while it is on, or record with live transcription enabled. With a cloud service, audio leaves the machine and is subject to the provider's terms; with a local service, audio does not leave the machine.
- **Credential storage:** Each service's credentials are isolated per profile and stored first in the system Keychain (service `io.github.lionelsy.d3200bridge.asr`, account `profile.<profileId>`), falling back to a 0600 file in the app container or memory when the Keychain is unavailable; deleting a service removes only that service's own credentials and leaves read-only legacy migration references untouched. See [docs/migrate-from-preview.en.md](docs/migrate-from-preview.en.md) for the one-time legacy Keychain migration rules.
- **No bundled service:** This repository does not bundle a production ASR service, models, or weights; `examples/asr-shims/` only provides optional examples that are not packaged in the installer (see [examples/asr-shims/README.md](examples/asr-shims/README.md) (Chinese)).

## Data and privacy

- Recordings, settings, and binding information are stored locally in the app container (`~/Library/Containers/io.github.lionelsy.d3200bridge`) and are not uploaded automatically.
- Only when you actively send test audio, click 「重新检查服务」 (Recheck service), transcribe a saved recording, turn on live transcription (which probes once), or record with live transcription enabled is audio or a recording sent to the service you configured; with live transcription off and none of those actions, the app makes no ASR outbound request. With a local service, audio does not leave the machine.
- The ASR multi-service configuration is stored in `asr_profiles.json`; sensitive credentials are isolated per profile in the system Keychain or a 0600 file in the app container / memory and are not written to the configuration file.
- The local loopback port `127.0.0.1:17890` has no authentication and the app listens on it at startup; PCM data exists only while the device is recording, but other processes on the same Mac can connect and read the audio during a recording.
- Bridge and app logs and local recordings live in the app container; log locations and troubleshooting are in [INSTALL.en.md](INSTALL.en.md), and the threat model, known design limits, and vulnerability reporting are in [SECURITY.md](SECURITY.md) (Chinese).
- The uninstall script removes only the driver and does not delete the app, local recordings, or logs; see [INSTALL.en.md](INSTALL.en.md) for removing the app, container, login item, and installer receipts completely.

## Known limitations and verification status

- **End-to-end latency:** about 1–1.5 seconds of inherent latency from the device to the app (including device clock error and firmware/BLE buffering); the bridge can only optimize its own segment. Pause briefly before stopping, or record on the device and transcribe afterwards.
- **macOS only:** no Windows or Linux implementation; the driver is a macOS audio plug-in and the bridge depends on macOS audio frameworks.
- **Firmware boundary:** the protocol baseline is **04.92**, and firmware newer than the 04.92 baseline is untested; a firmware update may change the protocol. Binding-key authentication for firmware 03.56+ is **not implemented**; the app shows a firmware hint but does not change binding or recording behavior.
- **Do not use an Aggregate Device or mix with other virtual audio devices:** an aggregate device silences the loopback; select `soundcore Work` directly in the system input and Typeless.
- **Real-hardware status:** offline tests cover only hardware-independent logic and cannot replace item-by-item checks on a real recorder and Mac; these still need confirmation on real hardware: BLE pairing and connection, device-button recording, automatic device recording deletion, Wi-Fi export and hotspot, driver installation and reload, real CoreAudio output, and the 30-minute soak. The default-input guard when a Bluetooth headset switches, in-app alert sounds, hotspot auto-join and automatic switch-back after a timeout, waking from background-monitor idle sleep, and alert banners when the main window is hidden or restored also need real-hardware confirmation.
- **Alerts are shown in-app only:** no macOS Notification Center; alerts appear as alert sounds, the unread badge, menu-bar panel recent alerts, and the main-window banner, and no system notification pops up when the app is hidden to the menu bar.
- **Unsigned and not notarized:** the app and driver are ad-hoc signed, the pkg is unsigned and not notarized, and there is no Apple Developer ID; the first installation and launch need Gatekeeper approval as described in [INSTALL.en.md](INSTALL.en.md), and do not disable SIP or Gatekeeper.
- **Cloud ASR adapters:** every cloud adapter has passed offline contract tests against local fake services and has not been verified end to end with real service accounts or real networks; provider APIs, model availability, quotas, and billing are governed by their official terms — verify with 「发送测试音频」 and read the provider's privacy policy before enabling.

## FAQ

- **Typeless or another app has no sound or produces no text:** confirm Sound → Input selects `soundcore Work` (the virtual microphone); in Typeless select `Auto-detect (soundcore Work)` or `soundcore Work` and confirm it has Microphone permission, and in other apps select `soundcore Work` in their microphone settings and verify with the system input level or any recording app; when the device is not recording there is no live audio, which does not mean the bridge is broken.
- **`soundcore Work` is missing from Sound → Input:** confirm the full `D3200Bridge-Installer.pkg` was installed (it includes the `D3200Mic.driver` driver) and follow the Gatekeeper and post-install checks in [INSTALL.en.md](INSTALL.en.md); do not create an Aggregate Device, and if it is still missing follow the troubleshooting steps in INSTALL.
- **The app cannot find the recorder:** confirm the recorder is powered on or awake and not in use by your phone (turn off phone Bluetooth or Feishu); put it back in the charging case and take it out again if needed, or unbind it in the phone app and retry.
- **System input has no level while recording:** first confirm the recorder is actually recording (no live stream when idle), then confirm the system input selects the virtual microphone `soundcore Work` rather than the Bluetooth device; if it still does not respond, check the logs and troubleshooting in [INSTALL.en.md](INSTALL.en.md).
- **Installation says the pkg is damaged or cannot be opened:** first confirm that all 14 assets passed verification and every line is `OK`; if it is still blocked after a clean verification, it is usually Gatekeeper warning about an unsigned, not-notarized package — allow only this installation as described in the Gatekeeper section of [INSTALL.en.md](INSTALL.en.md), and do not disable SIP or Gatekeeper.
- **Input or microphone selection fails after upgrading:** after upgrading from an older driver or app version, the system input, output, and Typeless microphone selection may need to be chosen again; the app data container does not migrate automatically — see the "Upgrade and migration" section of [INSTALL.en.md](INSTALL.en.md) and [docs/migrate-from-preview.en.md](docs/migrate-from-preview.en.md).
- **More questions:** installation, uninstall (requires administrator privileges), and troubleshooting are in the FAQ of [INSTALL.en.md](INSTALL.en.md).

## Glossary

The glossary (Bluetooth device, virtual microphone, PcmTap, bridge / helper, SoftAP, and more) and architecture invariants moved to the [Glossary section of docs/architecture.en.md](docs/architecture.en.md#glossary); this heading is kept for compatibility with older links.

## Documentation

- [docs/README.md](docs/README.md) (Chinese): full index of all public docs with language and purpose for each entry.
- [INSTALL.en.md](INSTALL.en.md): install, Gatekeeper handling, first-time setup, upgrade and migration, uninstall, FAQ; Chinese edition: [INSTALL.md](INSTALL.md) (Chinese).
- [docs/install-from-source.en.md](docs/install-from-source.en.md): source-build prerequisites, steps, and outputs; Chinese edition: [docs/install-from-source.md](docs/install-from-source.md) (Chinese).
- [examples/asr-shims/README.md](examples/asr-shims/README.md) (Chinese): optional local ASR examples (whisper.cpp server direct native `/inference` and an OpenAI-compatible shim for mlx-whisper); not packaged in the installer, and no models, weights, or runtime are bundled.
- [docs/migrate-from-preview.en.md](docs/migrate-from-preview.en.md): migrate local data and keys from the old preview build; Chinese edition: [docs/migrate-from-preview.md](docs/migrate-from-preview.md) (Chinese).
- [docs/architecture.en.md](docs/architecture.en.md): audio chain, technical specifications, glossary, and hard constraints; Chinese edition: [docs/architecture.md](docs/architecture.md) (Chinese).
- Maintenance, release, and licenses: [DEPLOYMENT.md](DEPLOYMENT.md) (Chinese), [docs/RELEASING.md](docs/RELEASING.md) (Chinese), [CONTRIBUTING.md](CONTRIBUTING.md) (Chinese), [SECURITY.md](SECURITY.md) (Chinese), [THIRD-PARTY.md](THIRD-PARTY.md) (Chinese).
- Development and subdirectory docs: [bridge/README.md](bridge/README.md) (Chinese), [packaging/README.md](packaging/README.md) (Chinese), [soundcore-manager/README.md](soundcore-manager/README.md) (Chinese).

## Contributing and security

- Issues and pull requests are welcome; before submitting, read [CONTRIBUTING.md](CONTRIBUTING.md) (Chinese) and [docs/contributing/verification.md](docs/contributing/verification.md) (Chinese), keep the audio path at 48 kHz / PCM16 / mono, and keep the device and driver identities unchanged.
- Please do not post keys, device serial numbers, real recordings, or unredacted logs in public issues or PRs.
- Report security issues privately through [GitHub Security Advisories](https://github.com/lionelsy/d3200-bridge/security/advisories/new), not a public issue first; the threat model and known risks are in [SECURITY.md](SECURITY.md) (Chinese).
- The code of conduct is [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) (Chinese introduction, then English Contributor Covenant text); when submitting a PR, describe how you verified the change and whether it was verified on real hardware.

## Unofficial notice

This is a third-party, unofficial project, not affiliated with, sponsored by, authorized by, or endorsed by Anker Innovations, soundcore, or ByteDance / Feishu (Lark).

The device protocol comes from community reverse engineering and the upstream open-source project, and a firmware update may break the protocol. Names such as "soundcore Work" and "Anker" are used only to describe compatible hardware and software, and the rights remain with their respective owners. This repository contains no vendor firmware, vendor private keys, or code from the official app.

## License and third-party notices

- **Original code and documentation are MIT:** `bridge/`, `packaging/`, `examples/`, repository documentation, and the local modifications and additions in `soundcore-manager/` are **Copyright (c) 2026 Lionelsy**; the root [LICENSE](LICENSE) is the MIT text plus a scope statement, and attribution and exclusions are in [NOTICE](NOTICE) (Chinese).
- **Upstream `soundcore-manager/` remains MIT:** based on [tacshi/Soundcore](https://github.com/tacshi/Soundcore), the upstream MIT notice (**Copyright (c) 2026 Rocky Shi**) is preserved verbatim in [soundcore-manager/LICENSE](soundcore-manager/LICENSE); the local modification notice is in [soundcore-manager/LICENSE.local](soundcore-manager/LICENSE.local).
- **Buildable driver code and build files in `blackhole-src/` are GPL-3.0-only:** it is a modified version of BlackHole 0.7.1 (with a GPLv3 §5(a) modification notice); the full license is in [blackhole-src/LICENSE](blackhole-src/LICENSE), and the modification notice is in [blackhole-src/NOTICE](blackhole-src/NOTICE).
- **Upstream documentation and brand assets in `blackhole-src/` are not relicensed by this project:** for example `CHANGELOG.md`, `VERSION`, `Installer/*.html`, `Images/`, and `BlackHole.icns` remain with Existential Audio Inc. or their respective owners and are outside this project's GPL-3.0-only grant.
- **`blackhole-src/README.md` is licensed MIT:** it is this project's rewritten driver guide, not the upstream README, and is explicitly not part of the "upstream documentation and brand assets not relicensed" group; the upstream copyright and trademark notices it repeats remain with Existential Audio Inc.
- **Images and brand assets are outside the MIT or GPL-3.0-only grant:** rights to the App icon, in-app product images, driver icon `D3200Mic.icns`, BlackHole brand assets, and Apple system screenshots remain with their respective owners; all 26 existing third-party/brand image files in the repository are retained (see [NOTICE](NOTICE) (Chinese)); `docs/images/workbench-placeholder.svg` is an original schematic by this project, licensed under MIT, is not one of those 26 files, and does not change that statement.
- **When distributing the driver binary:** you must provide the GPLv3 §6 Corresponding Source or a written offer with the driver binary; the same Release ships the frozen-tag source archive `D3200Bridge-<version>-source.tar.gz`, `LICENSE`, `NOTICE`, `THIRD-PARTY.md`, and `LICENSES.tar.gz`; see [THIRD-PARTY.md](THIRD-PARTY.md) (Chinese) and [docs/RELEASING.md](docs/RELEASING.md) (Chinese).
- **Every software dependency is under an OSI-approved open-source license (100% OSI):** Every software dependency in the current dependency tree is under an OSI-approved open-source license; the tree contains no component under a custom, non-commercial or source-available license. This statement covers the software dependency tree only (`soundcore-manager/pubspec.lock`, `LICENSES/pub-dependencies.tsv`, and native components); BLE is implemented by the app's native Swift layer directly using the system CoreBluetooth framework, with no third-party BLE component; Material Icons (CC BY 4.0 font asset), images and brand assets, and the upstream documentation and assets retained under `blackhole-src/` are outside its scope.
- **Other third-party components:** complete lists, versions, and license texts for libopus (BSD-3-Clause), Flutter / Dart (BSD-3-Clause), Material Icons (Google, CC BY 4.0; attribution in [NOTICE](NOTICE) (Chinese)), pointycastle / scrypt, and other components are in [THIRD-PARTY.md](THIRD-PARTY.md) (Chinese) and [LICENSES/](LICENSES/).
- **Historical driver bundles:** the public tree does not include old driver bundles; install and uninstall scripts identify and clean up historical drivers only by bundle filename and bundle ID, never by display name — see "Upgrade and migration" in [INSTALL.en.md](INSTALL.en.md).

The above describes facts and license scope; it is not legal advice. Consult a lawyer before distributing.

## Upstream and credits

- [tacshi/Soundcore](https://github.com/tacshi/Soundcore): the upstream Flutter client and protocol notes (MIT; Copyright (c) 2026 Rocky Shi); `soundcore-manager/` in this repository is a derivative work.
- [ExistentialAudio/BlackHole](https://github.com/ExistentialAudio/BlackHole): the HAL virtual audio driver source base (GPL-3.0-only; upstream documentation and brand assets are not relicensed).
- And the authors of Flutter, Dart, libopus, and other third-party dependencies; all upstream copyright and license notices remain in force and are not weakened or changed by this project.
