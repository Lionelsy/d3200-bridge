# Installation Guide: D3200 Bridge (soundcore Work)

[中文](INSTALL.md) · [Overview](README.en.md) · [Docs Index](docs/README.md) · [Build from Source](docs/install-from-source.en.md)

> **Unofficial & unsigned:** Community third-party tool (not affiliated with Anker, soundcore, or Feishu/Lark). Release `.pkg` installers are built by GitHub Actions from frozen source tags and are **unsigned / not notarized** (the app and driver are ad-hoc signed). Use the Gatekeeper steps below on first launch — **never disable SIP or Gatekeeper**.

---

## 1. Before You Install

- **System requirements:**
  - Latest **`v1.10.0`** (recommended): **Apple Silicon + macOS 14.0+**
  - Intel Mac or macOS 12/13: use the legacy universal [`v1.3.0`](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.3.0) release (no local MLX engine)
- **No developer tools needed:** Installing from `.pkg` does not require Xcode, Flutter, or Swift — only an admin password for the virtual audio driver.
- **Quit any older version first:** Quit `D3200 Bridge` from the menu bar (or run `osascript -e 'quit app "D3200 Bridge"'`).
- **Brief audio pause:** Installing or uninstalling the audio driver reloads CoreAudio, briefly interrupting system audio for a few seconds.

---

## 2. Download & Install (`v1.10.0`)

Download from [v1.10.0 Release](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.10.0):

- **`D3200Bridge-Installer.pkg`** — all-in-one installer (`D3200 Bridge.app` + `D3200Mic.driver`, recommended)
- **`D3200Mic-Driver.pkg`** — standalone driver installer (for repairing/reinstalling the virtual mic only)
- **`SHA256SUMS.txt`** (recommended) — SHA-256 checksums for verification

### Verify Checksums (Recommended)
Run in your download folder:

```bash
# If you downloaded only the pkg + SHA256SUMS.txt:
shasum -a 256 -c --ignore-missing SHA256SUMS.txt

# If you downloaded all 14 Release assets:
shasum -a 256 -c SHA256SUMS.txt
```

Proceed only if every checked file reports `OK`. Do not install on any `FAIL`.

### Run the Installer
- **GUI:** Double-click `D3200Bridge-Installer.pkg` and enter your administrator password (see Gatekeeper steps below if blocked).
- **Terminal:**
  ```bash
  sudo installer -pkg "D3200Bridge-Installer.pkg" -target /
  ```

This installs `D3200 Bridge.app` into `/Applications`, installs `D3200Mic.driver` into `/Library/Audio/Plug-Ins/HAL/`, cleans up legacy driver bundles (never touching upstream `BlackHole2ch.driver`), and reloads CoreAudio.

---

## 3. Gatekeeper

Because the `.pkg` is unsigned/not notarized and the app/driver are ad-hoc signed, macOS Gatekeeper may block the first launch:

- **Installer `.pkg`:** Right-click `D3200Bridge-Installer.pkg` → **Open**. On newer macOS versions where "Open" is absent, double-click once, then go to **System Settings → Privacy & Security** and click **Open Anyway** (or install with `sudo installer` above).
- **App:** Right-click `/Applications/D3200 Bridge.app` → **Open**, or click **Open Anyway** in **Privacy & Security**.
- Never disable SIP or turn off Gatekeeper globally.

---

## 4. First-Time Setup

1. **Grant permissions:** Launch `/Applications/D3200 Bridge.app` and allow **Bluetooth** and **Microphone**. On macOS 15+, also allow **Local Network** in **System Settings → Privacy & Security → Local Network** when first using Wi-Fi export.
2. **Select system input:** Go to **System Settings → Sound → Input** and choose **`soundcore Work`** (or click **Set as Default Input** inside **Settings → Audio & Device**).
3. **Configure Typeless / other apps:** Choose **`Auto-detect (soundcore Work)`** or **`soundcore Work`** in Typeless and confirm it has Microphone permission. Do not pick `BlackHole2ch`, and **do not create an Aggregate Device**.
4. **Connect & test:** Disconnect your recorder from your phone's Bluetooth / Feishu, wake it, connect on the **Device** tab, and start recording — live level bars confirm audio is flowing.

> **Two devices named `soundcore Work`:** The one in Bluetooth scan lists is the D3200 hardware; the one in Sound Input is the local virtual microphone. They share a name but are completely separate.

---

## 5. Settings Overview (4 Groups)

Open **Settings** from the bottom-left sidebar:

- **General & Appearance:** Linen Cobalt Light / Dark theme (**System / Light / Dark**), language (**System / Simplified Chinese / English**), launch at login, in-app alerts.
- **Audio & Device:** Four sound profiles (`Off` / `Close` / `Collar` / `Far`), 3-second mic check, default-input guard (stops Bluetooth headsets from hijacking your mic), one-click Wi-Fi hotspot join & auto-transfer.
- **Speech & Hotwords:**
  - Switch between **Off / Local model / Cloud & custom** and independently toggle **Auto-transcribe while recording** (turning it off preserves mid-take text and keeps manual/batch offline transcription available).
  - **Local models:** Download Qwen3-ASR-0.6B (recommended), Qwen3-ASR-1.7B, or Whisper large-v3 from ModelScope or Hugging Face, with an optional dedicated offline transcription model; all local audio stays on-device.
  - **Hotword dictionary:** Add/edit/toggle/batch-paste terms, track the live 2,048-byte UTF-8 budget bar, export a sample CSV template, and import/export UTF-8 BOM CSV (used by Qwen3-ASR).
- **Storage & Diagnostics:** **Recording storage and retention** (Clean up device recordings after use — on by default, only removes verified app-started sessions and never deletes hardware-button takes; Save an extra WAV copy — off by default; local & quarantine folders; Clean up device copies) and **Audio bridge and diagnostics** (Pause audio monitoring when idle, Bridge log, Diagnostics bundle).

---

## 6. Upgrade, Migration & Uninstall

### Upgrade & Migration
- Quit the running app from the menu bar, then run the new `D3200Bridge-Installer.pkg` over your existing install.
- If upgrading from an earlier preview bundle ID or the legacy `AnkerMic.driver`:
  - The installer automatically removes legacy driver bundles by exact filename + bundle ID; re-verify `soundcore Work` is selected in System Input and Typeless afterward.
  - Re-grant Bluetooth / Microphone / Local Network permissions and re-enable Launch at Login if needed.
  - Older preview sandbox containers do not migrate automatically; copy `Data/Documents/AnkerRecorder` into `~/Library/Containers/io.github.lionelsy.d3200bridge/Data/Documents/AnkerRecorder` manually if you want to carry over old recordings (legacy Keychain ASR keys migrate read-only automatically on first launch).

### Uninstall
1. Quit `D3200 Bridge` from the menu bar.
2. Remove the virtual microphone driver (from your Release download folder, or `sudo ./packaging/uninstall.sh` in the repo root):
   ```bash
   sudo bash uninstall.sh           # remove D3200Mic.driver
   sudo bash uninstall.sh --legacy  # also remove legacy driver bundles
   ```
   The script lists exact paths and asks for `yes` confirmation; it never touches upstream `BlackHole2ch.driver`.
3. Move `/Applications/D3200 Bridge.app` to the Trash.
4. *(Optional)* Remove local app data and installer receipts:
   - Back up any recordings you want to keep, then remove `~/Library/Containers/io.github.lionelsy.d3200bridge`.
   - Remove `D3200 Bridge` from **System Settings → General → Login Items**.
   - Forget package receipts:
     ```bash
     sudo pkgutil --forget io.github.lionelsy.d3200bridge
     sudo pkgutil --forget io.github.lionelsy.d3200mic.driver
     ```

---

## 7. Troubleshooting

| Symptom | Fix |
|---|---|
| `soundcore Work` missing in Sound Input | Check `/Library/Audio/Plug-Ins/HAL/D3200Mic.driver`; wait a moment after an upgrade or reinstall `D3200Mic-Driver.pkg`; log out and back in if needed; never use an Aggregate Device |
| Typeless stutters every 2–4 seconds | Usually missing Microphone permission on `D3200 Bridge` (readback watchdog restarts when silent). Re-enable in **Privacy & Security → Microphone** and restart the app |
| No text in Typeless / flat input meter | Make sure the recorder is actively recording and both System Input and Typeless use the `soundcore Work` virtual microphone |
| Recorder not found in scan | Wake the recorder and turn off phone Bluetooth / Feishu; with multiple units nearby, check the last 4 MAC digits in the scan list |
| Wi-Fi export fails to join hotspot | Allow **Local Network** permission on macOS 15+, ensure your phone is disconnected, or switch to manual hotspot join in **Settings → Audio & Device** |
| Cannot select `soundcore Work` as Sound Output | Expected — the virtual mic is input-only so system alert sounds never leak into recordings |
| Where are logs? | `~/Library/Containers/io.github.lionelsy.d3200bridge/Data/Library/Logs/soundcore-bridge.log` (and `.log.1`), or export a sanitized diagnostics zip from **Settings → Storage & Diagnostics** |

---

## 8. Limits & Licensing

- **Boundaries:** `v1.10.0` passes full offline unit tests and cloud CI, which does not replace hardware verification on every macOS 14/15 machine or a 30-minute soak test. Protocol baseline is firmware 04.92; 03.56+ bind-key auth is not implemented.
- **License summary:** Original code & docs are MIT; upstream `soundcore-manager/` remains MIT; buildable driver code & build files in `blackhole-src/` are **GPL-3.0-only** (upstream docs and brand assets are not relicensed), and each Release ships the matching frozen source archive (`D3200Bridge-1.10.0-source.tar.gz`) plus full license texts. All software dependencies use OSI-approved open-source licenses; icons and brand images belong to their respective owners. See [LICENSE](LICENSE), [NOTICE](NOTICE), and [THIRD-PARTY.md](THIRD-PARTY.md).
