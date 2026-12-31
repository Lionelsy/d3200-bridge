# D3200 Bridge — for soundcore Work (D3200)

Turn the Feishu/Lark edition Anker AI recorder (**D3200 / soundcore Work**) into a native macOS microphone for Typeless and any other app — with optional local Apple Silicon transcription, timestamped paragraphs, custom hotword dictionaries, and one-click Wi-Fi export.

[中文](README.md) · [Install Guide](INSTALL.en.md) · [Docs Index](docs/README.md) · [Build from Source](docs/install-from-source.en.md) · [Changelog](CHANGELOG.md)

[![Release v1.10.0 · macOS 14+ Apple Silicon](https://img.shields.io/badge/release-v1.10.0%20%C2%B7%20macOS%2014%2B%20Apple%20Silicon-2E5AD8)](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.10.0) [![legacy v1.3.0 · macOS 12+ universal](https://img.shields.io/badge/legacy-v1.3.0%20%C2%B7%20macOS%2012%2B%20universal-555555)](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.3.0) [![pkg unsigned | ad-hoc app/driver](https://img.shields.io/badge/pkg-unsigned%20%7C%20ad--hoc%20app%2Fdriver-C43C3F)](INSTALL.en.md#gatekeeper) [![License: MIT + GPL-3.0-only](https://img.shields.io/badge/license-MIT%20%2B%20GPL--3.0--only-555555)](#licensing-and-notices)

> **Unofficial project:** Community-built third-party tool. Not affiliated with, endorsed by, or sponsored by Anker Innovations, soundcore, or ByteDance / Feishu (Lark).
>
> **Platform & signing:** Latest **`v1.10.0`** requires **Apple Silicon + macOS 14.0+**. Intel Macs and macOS 12/13 users can use the legacy universal [`v1.3.0`](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.3.0) release (without the local MLX engine). Packages are built by GitHub Actions and are **unsigned / not notarized**; see [INSTALL.en.md](INSTALL.en.md#gatekeeper) for one-time Gatekeeper approval (never disable SIP or Gatekeeper).

---

## Quick Start

1. **Download:** Open [v1.10.0 Release](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.10.0) and download **`D3200Bridge-Installer.pkg`** (installs both the app and the virtual microphone driver). Optionally verify with `SHA256SUMS.txt`:
   ```bash
   shasum -a 256 -c --ignore-missing SHA256SUMS.txt
   ```
2. **Install:** Quit any running `D3200 Bridge` from the menu bar, double-click `D3200Bridge-Installer.pkg`, and enter your admin password. If Gatekeeper prompts, right-click → Open or click **Open Anyway** in **System Settings → Privacy & Security**.
3. **Select Mic & Record:**
   - Launch `D3200 Bridge` and allow **Bluetooth** and **Microphone** permissions (plus **Local Network** on macOS 15+ for Wi-Fi export).
   - Select **`soundcore Work`** in **System Settings → Sound → Input**, and **`Auto-detect (soundcore Work)`** or **`soundcore Work`** in Typeless.
   - Wake your recorder (disconnect from your phone/Feishu), connect in the app, and start recording from the app, menu bar, or hardware button.

See [INSTALL.en.md](INSTALL.en.md) for full setup, upgrades, uninstallation, and troubleshooting.

![D3200 Bridge workbench illustration](docs/images/workbench-placeholder.svg)

---

## Key Features

### Real-Time Virtual Microphone
- **48 kHz PCM16 mono loopback chain:** Decodes live BLE audio and streams it through the bundled Swift bridge (`pcm2blackhole`) into the `soundcore Work` virtual microphone for Typeless, conferencing, or any audio app.
- **Four sound profiles & 3-second mic check:** Switch live between `Off` (raw pass-through), `Close`, `Collar`, and `Far`; run a quick self-test for volume/clipping advice; optional default-input guard prevents Bluetooth headsets from stealing your mic.
- **Menu bar app:** Closing the window hides it to the menu bar while keeping Bluetooth, recording, and the audio bridge running.

### Local Offline & Cloud Transcription (Optional, Off by Default)
- **Built-in Apple Silicon MLX engine (`pcm2text`):** Keeps audio completely on-device. Idle and unloaded until enabled; download any of 3 curated open-source models on demand via **ModelScope or Hugging Face** (with automatic fallback or custom mirror) in **Settings → Speech & Hotwords**:
  - **Qwen3-ASR-0.6B (8-bit)** — recommended default (~1.01 GB, supports hotwords)
  - **Qwen3-ASR-1.7B (8-bit)** — flagship accuracy (~2.47 GB, supports hotwords)
  - **Whisper large-v3 (6-bit)** — multilingual offline accuracy (~1.27 GB)
  - Optionally assign a dedicated **offline transcription model** for saved recordings while keeping a lighter model for live streaming.
- **Live streaming + whole-file, batch & device offline transcription:** Works for both app-started and hardware-button recordings; toggling **Auto-transcribe** off never clears your configured service or loses mid-take text; transcribe saved recordings from the detail screen, batch-transcribe multi-selected library items, or run **Download & transcribe** directly on recorder files.
- **Cloud & custom providers:** Built-in presets for Volcengine Doubao, iFlytek, generic OpenAI-compatible APIs (OpenAI, Groq, SiliconFlow, Together, Mistral, Alibaba Bailian, etc.), and `whisper.cpp` (`/inference`), with per-profile Keychain secret storage.

### Timestamped Paragraphs & Custom Hotword Dictionary
- **Structured timeline transcripts:** Both live streaming and offline local transcription segment speech at natural pauses with millisecond timestamps. Legacy plain-text transcripts are automatically split into readable paragraphs on screen.
- **Click-to-seek & per-segment copy:** Click any timestamp to jump audio playback straight to that moment with active-segment highlighting; hover or focus any segment to copy its plain text in one click, or copy the full transcript with or without timestamps.
- **Hotword dictionary & CSV:** Search, add, edit, toggle, batch-paste, monitor the live UTF-8 2,048-byte budget bar, and import/export **UTF-8 BOM CSV** (including one-click template export) wired directly into Qwen3-ASR.

### Linen Cobalt Desktop Polish & Multi-Device Safety
- **Linen Cobalt Light & Dark design system:** Warm linen light and warm charcoal dark palettes with cobalt accents, a unified transparent titlebar, macOS Source List sidebar, 8-second live input-level recording hero, two-column macOS Settings forms, and a unified inline batch-task progress strip; instant **System / Light / Dark** switching, English & Simplified Chinese UI, and 4 Settings groups (**General & Appearance / Audio & Device / Speech & Hotwords / Storage & Diagnostics**).
- **Safe multi-device BLE binding:** Scan results sort by RSSI and display MAC suffixes plus **Paired / Unpaired / Bound to another device** badges; hardware MAC canonical ownership survives macOS BLE UUID rotation, never auto-claims nearby strangers' recorders, requires explicit confirmation for foreign bound units, and verifies serial numbers on reconnect.
- **One-click Wi-Fi export & smart retention:** Automatically joins the recorder's SoftAP to pull recordings in bulk, verifies files before closing the hotspot, and restores your original Wi-Fi network afterward. Auto-cleanup removes only app-started sessions verified on disk and never touches independent hardware-button recordings (which stay strictly read-only in the app and menu bar).

---

## How It Works & the Two `soundcore Work` Devices

```text
soundcore Work (Bluetooth recorder)
  ──BLE──▶ D3200 Bridge (48 kHz PCM16 → 127.0.0.1:17890)
             ├──▶ pcm2blackhole bridge ──▶ soundcore Work (virtual mic) ──▶ Typeless / apps
             └──▶ (optional) local MLX pcm2text / cloud ASR ──▶ timestamped transcript
```

Two different devices share the name **`soundcore Work`**:

| Device | What it is | Where you see it |
|---|---|---|
| **Bluetooth device** | The D3200 recorder's BLE advertising name | App **Device** tab & scan list |
| **Virtual microphone** | macOS HAL audio device provided by `D3200Mic.driver` | **System Settings → Sound → Input**, Typeless mic list |

> **Do not create an Aggregate Device:** Putting the virtual driver in an Aggregate Device causes silent loopback audio. Select `soundcore Work` directly.

---

## Requirements

| Release | Supported Macs | Notes |
|---|---|---|
| **`v1.10.0` (Latest)** | Apple Silicon + **macOS 14.0+** | Linen Cobalt menu bar popover redesign & desktop polish, refactored Settings cards, read-only device-button takes & live WAV strip fix |
| **[`v1.3.0`](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.3.0) (Legacy)** | Intel Mac or **macOS 12 / 13** (universal) | Bluetooth + virtual mic only (no `pcm2text` local engine) |

Installing via `.pkg` requires no Xcode or Flutter (only an admin password for the audio driver). For source builds, see [Build from Source](docs/install-from-source.en.md). macOS only.

---

## Quick Troubleshooting

- **No audio or text in Typeless:** Verify `soundcore Work` is selected in both System Input and Typeless, the recorder is actively **recording**, and both apps have Microphone permission.
- **`soundcore Work` missing in Sound Input:** Make sure you installed `D3200Bridge-Installer.pkg` (or `D3200Mic-Driver.pkg`) and allow a few dozen seconds after an upgrade for macOS CoreAudio to reload.
- **Recorder not found during scan:** Wake the recorder and disconnect it from your phone's Bluetooth / Feishu app.
- **"Damaged" or blocked installer prompt:** Verify checksums with `SHA256SUMS.txt`, then use right-click → Open or **System Settings → Privacy & Security → Open Anyway**.
- **Last word occasionally clipped:** BLE + firmware introduces ~1–1.5 s latency; pause briefly before stopping.

Full troubleshooting, migration, and clean uninstallation steps live in [INSTALL.en.md](INSTALL.en.md).

---

## Privacy, Limits & Security

- **Local by default:** Recordings, settings, hotwords, and transcripts stay inside your Mac's sandbox container (`~/Library/Containers/io.github.lionelsy.d3200bridge`) with zero background uploads.
- **On-demand networking:** Model weights download only when clicked; cloud ASR sends audio only when configured and triggered.
- **Firmware boundary:** Tested against firmware **04.92**; newer firmware may change protocol behavior, and 03.56+ bind-key authentication is not implemented.
- **Verification & security:** Automated CI verifies 4,313 Flutter tests (0 skipped), 63 engine offline tests, bridge & driver host tests, and packaging gates; hardware-dependent behavior still requires real-device checks. Report security issues privately via [GitHub Security Advisories](https://github.com/lionelsy/d3200-bridge/security/advisories/new) (see [SECURITY.md](SECURITY.md)).

---

## Documentation

- **Users:** [Install, Gatekeeper & Uninstall](INSTALL.en.md) · [中文安装指南](INSTALL.md) · [Changelog](CHANGELOG.md)
- **Developers & Maintainers:** [Documentation Index](docs/README.md) · [Build from Source](docs/install-from-source.en.md) · [Architecture](docs/architecture.en.md) · [Contributing](CONTRIBUTING.md) · [Release Process](docs/RELEASING.md)

---

## Licensing and Notices

- **Original code & docs (MIT):** `bridge/`, `packaging/`, `engine/`, `examples/`, documentation, and local additions in `soundcore-manager/` are licensed under MIT (`Copyright (c) 2026 Lionelsy`). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
- **Upstream client (MIT):** `soundcore-manager/` derives from [tacshi/Soundcore](https://github.com/tacshi/Soundcore) (`Copyright (c) 2026 Rocky Shi`), preserving [soundcore-manager/LICENSE](soundcore-manager/LICENSE).
- **Virtual audio driver (GPL-3.0-only):** Buildable driver code and build files in `blackhole-src/` derive from [BlackHole 0.7.1](https://github.com/ExistentialAudio/BlackHole) under **GPL-3.0-only** ([LICENSE](blackhole-src/LICENSE) / [NOTICE](blackhole-src/NOTICE)). Upstream docs and brand assets in that directory are not relicensed; `blackhole-src/README.md` is our rewritten driver documentation under MIT. Every Release ships the matching frozen source archive (GPLv3 §6).
- **Assets & dependencies:** App icons, product photos, driver icons, and third-party brand assets belong to their respective owners and are outside the MIT/GPL grant. All software dependencies in the dependency tree use OSI-approved open-source licenses (BLE uses Apple's CoreBluetooth directly). Full details live in [THIRD-PARTY.md](THIRD-PARTY.md) and [LICENSES/](LICENSES/).

Thanks to [tacshi/Soundcore](https://github.com/tacshi/Soundcore), [ExistentialAudio/BlackHole](https://github.com/ExistentialAudio/BlackHole), [ml-explore/mlx-swift](https://github.com/ml-explore/mlx-swift), and [Neywa-Labs/mlx-audio-swift](https://github.com/Neywa-Labs/mlx-audio-swift).
