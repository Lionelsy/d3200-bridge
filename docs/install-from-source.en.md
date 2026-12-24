# Building D3200 Bridge from source

[中文](install-from-source.md) · [Back to install guide](../INSTALL.en.md) · [Project overview](../README.en.md) · [Documentation index](README.md) (Chinese)

> This is a third-party, unofficial project. It is not affiliated with, sponsored by, authorized by, or endorsed by Anker Innovations, soundcore, or ByteDance / Feishu (Lark). This document only explains how to build and debug from source; to install a prebuilt pkg and configure Typeless, see [INSTALL.en.md](../INSTALL.en.md); the Chinese version is [INSTALL.md](../INSTALL.md) (Chinese).

## Scope

- If you already use or plan to use `D3200Bridge-Installer.pkg` / `D3200Mic-Driver.pkg`, read [INSTALL.en.md](../INSTALL.en.md) instead; the target machine needs no Xcode, Flutter, CocoaPods, or any developer environment: the current `v1.5.0` Release and a pkg built from the current `main` source require macOS 14.0 or later and Apple Silicon (arm64) only, while the legacy `v1.3.0` Release pkg supports macOS 12 or later on both Apple Silicon and Intel Macs (universal); both require an administrator password.
- This guide is for developers who need to build or debug locally: it builds the driver, app, helper, and installer from a clean checkout without installing anything, running `sudo`, or modifying `/Applications` or the HAL directory.
- Product identity follows the packaging configuration: the app is `D3200 Bridge` (bundle ID `io.github.lionelsy.d3200bridge`); the driver is `D3200Mic.driver` (bundle ID `io.github.lionelsy.d3200mic.driver`, executable `D3200Mic`, icon `D3200Mic.icns`, internal `CFBundleName` `D3200 Mic`); the virtual microphone and the Bluetooth device both display as `soundcore Work`, sharing a name while being two different objects.
- Installation, first-time setup, upgrade and migration, Gatekeeper handling, and uninstall follow [INSTALL.en.md](../INSTALL.en.md); deployment-machine acceptance, the 30-minute soak, and rollback are in [packaging/README.md](../packaging/README.md#部署机验收soak-与回滚) (Chinese).

## Prerequisites

**Build host**

| Item | Requirement |
|---|---|
| macOS | **26.2 or later** (minimum host for Xcode 26.4; follow Apple's requirement for your Xcode) on **Apple Silicon (arm64)**; this project's GitHub Actions CI and Release Build run on the numbered `macos-26` runner (image default Xcode 26.6) |
| Xcode | **26.4 or later** (corresponding to **Swift ≥ 6.3**: Swift 6.3 first ships in Xcode 26.4; `engine/Package.swift` and upstream SwiftPM packages use `swift-tools-version: 6.3`), including Command Line Tools (providing `xcodebuild`, `swiftc`, `pkgbuild`, `productbuild`, `codesign`, and so on); every CI and Release Build step uses the `macos-26` image's default Xcode (no `DEVELOPER_DIR` override), and the Swift MLX helper build and engine test steps start with a read-only guard that checks Xcode ≥ 26.4 and Swift ≥ 6.3 |
| Flutter | **3.50.0 stable**; the lower bounds in `soundcore-manager/pubspec.lock` are Dart ≥3.13.0 / Flutter ≥3.47.0, and **Flutter 3.47–3.49 are untested in this project**; check with `flutter --version`; installation instructions are at <https://docs.flutter.dev/get-started/install/macos> |
| CocoaPods | Must be installed; `flutter build macos` triggers `pod install`, and a missing CocoaPods makes the build fail |
| Swift MLX helper build inputs | `engine/build-helper.sh` (called by `packaging/build-engine.sh`) needs git, curl, tar, unzip, shasum, lipo, and codesign; it checks out pinned `mlx-swift` 0.33.1 (`4838dd67…`) and `mlx-audio-swift` v0.2.2 (`ea001a10…`), applies the two patches in `engine/patches/`, fetches and verifies the official prebuilt `Cmlx.xcframework` (SHA-256 `096f91a34e760cf1b255a9c9bcad4131f9a6b856bb2ea0b460ce353d4610531d`) into the local `engine/.build/` cache, then builds with `--force-resolved-versions` from `engine/Package.resolved`. **No CMake is needed, and no `xcrun metal` / Metal Toolchain is used** |
| Network | The first build needs network access to pub.dev, the CocoaPods sources, and GitHub for the pinned SwiftPM dependencies and `Cmlx.xcframework` inputs (no model weights are downloaded) |
| Optional ffmpeg | Only for generating 48 kHz test tones for bridge self-tests; not part of the formal build |
| Runtime target | The `v1.5.0` Release and build products from the current `main` target **macOS 14.0 or later** and **Apple Silicon (arm64) only**; the app, driver, bridge, and `pcm2text` helper are all arm64-only (`vtool -show-build` minos 14.0); no x86_64 slice is produced and Intel Macs are not supported. The legacy `v1.3.0` tag release binaries are built from its frozen source and are universal, macOS 12.0+ |
| Signing | No Apple Developer account, certificate, or Team ID is required; the app and driver are ad-hoc signed, and the pkg is unsigned and not notarized |
| Platform | macOS only; Windows and Linux are not supported (the bridge depends on AVFoundation / CoreAudio, and the driver is a macOS HAL plug-in) |

**Required inputs (already in the public tree)**

The public tree already contains every build input: `packaging/product.env`, the driver icon `blackhole-src/BlackHole/D3200Mic.icns`, the root `LICENSE` / `NOTICE` / `THIRD-PARTY.md` / `LICENSES/`, and the test fixtures; a clean checkout builds as-is, with no extra source changes, no upstream clone, and no unpublished files. The following inputs are mandatory, and the packaging scripts fail closed:

| Path | Purpose | Behavior when missing |
|---|---|---|
| `packaging/product.env` | artifact names, bundle ID, driver name, and display name | build and verification scripts exit immediately |
| `blackhole-src/BlackHole/D3200Mic.icns` | driver icon | the driver build fails immediately |
| `LICENSE`, `NOTICE`, `THIRD-PARTY.md`, `LICENSES/` | license and notice materials shipped with the app and `dist/` | packaging checks before signing and refuses to produce a package when missing |

If the build reports a missing file, first confirm the checkout is complete (a full clone or the source archive), and do not patch it temporarily with empty files or files from another source.

## Build steps

Run the following commands from the **repository root**; the scripts only build and generate files—they do not install, do not need `sudo`, do not write to `/Applications` or `/Library/Audio/Plug-Ins/HAL/`, and do not reload CoreAudio.

```bash
# Run in order from the repository root
./packaging/build-driver.sh
./packaging/build-installer.sh --build-app
```

- `build-driver.sh`: builds the **arm64-only, macOS 14.0 deployment target** driver with `xcodebuild` (`ARCHS=arm64`, `MACOSX_DEPLOYMENT_TARGET=14.0`), renames the bundle and executable, writes `Info.plist`, ad-hoc re-signs and verifies it (`lipo -archs` must be arm64 only, `vtool` minos 14.0), and produces `dist/r4/D3200Mic.driver` and `dist/r4/D3200Mic-Driver.pkg`; it reuses the cache when inputs and toolchain are unchanged and rebuilds fully whenever anything differs.
- `build-installer.sh --build-app`: runs `flutter build macos --release` first, then compiles the arm64 bridge with `swiftc -O -swift-version 5 -target arm64-apple-macos14.0` and embeds it in `D3200 Bridge.app`; on every run it first invokes `packaging/build-engine.sh` (which calls `engine/build-helper.sh` to build the Swift MLX helper from pinned `mlx-swift` 0.33.1 / `mlx-audio-swift` v0.2.2 and the official prebuilt `Cmlx.xcframework`, with no CMake or Metal Toolchain), producing `dist/r4/pcm2text` and the two arm64-only sidecars `dist/r4/pcm2text-libs/Cmlx.framework` and `dist/r4/pcm2text-libs/libswiftCompatibilitySpan.dylib` (thinned from the universal toolchain dylib with `lipo -thin arm64`), stripping debug paths from `pcm2text` (`strip -x`), cleaning rpaths, and ad-hoc signing; it then embeds `pcm2text` and `pcm2text-libs/` under `Contents/Resources/`, ad-hoc signs the helper and sidecars individually, re-signs the app with explicit `Release.entitlements`, and finally generates the one-click installer (driver + App; Distribution pinned to `hostArchitectures="arm64"` and `<os-version min="14.0"/>`) and writes the top-level `dist/D3200Mic-Driver.pkg`.
- Do not run either command from a subdirectory such as `soundcore-manager/`, and do not run `cd soundcore-manager && flutter build macos --release` manually before them.
- The version defaults to parsing `version` in `soundcore-manager/pubspec.yaml` (currently `1.6.0+17` yields short version `1.6.0` and build number `17`), so you do not need to edit the version manually; `VERSION` and `BUILD_NUMBER` are for one-off overrides only, and malformed values make the script fail immediately.
- Before building, `build-driver.sh` moves old apps or installers in `dist/` that do not match the current product names to `dist/archive/<timestamp>/`; do not double-click packages in the archive directory.
- At the end, `build-installer.sh` automatically runs `./packaging/verify.sh --deployable`; on failure it deletes `dist/build-manifest.txt` and `dist/SHA256SUMS` and returns non-zero, and that `dist/` must not be used for installation or acceptance.
- The first build needs network access to download Flutter and CocoaPods dependencies, plus the pinned SwiftPM dependencies and official prebuilt `Cmlx.xcframework` used by `build-engine.sh` / `engine/build-helper.sh` (no model weights are downloaded); building does not require launching the app, connecting a recorder, or having the driver installed in advance.

## Why --build-app

- `build-installer.sh` does **not** call Flutter by default: it reuses an existing Release app (default `soundcore-manager/build/macos/Build/Products/Release/D3200 Bridge.app`) and, before packaging, checks whether that app's `App.framework` Dart AOT image contains the `helper args parent-pid` and `--parent-pid` markers; when they are missing (an old app product), it refuses to package and tells you to use `--build-app`.
- `--build-app` is the only path that runs Flutter, and it is the argument to use for first builds and deployment builds: it always rebuilds the Release app at the default location, then recompiles and embeds the arm64 `pcm2blackhole` and Swift MLX `pcm2text` helpers (with `pcm2text-libs/{Cmlx.framework,libswiftCompatibilitySpan.dylib}`), re-signs the app, and packages it.
- `APP_SRC` and `--build-app` are mutually exclusive: you cannot add `--build-app` when `APP_SRC` is explicitly set; `--build-app` does not use a custom app path.
- Running `flutter build macos --release` on its own and then using its product directly keeps the old helpers (`flutter build` does not recompile or re-embed `Contents/Resources/pcm2blackhole` or `Contents/Resources/pcm2text`), so do not use that product directly for packaging or acceptance; for Release, follow "Build steps" and run `./packaging/build-installer.sh --build-app` to rebuild, compile, embed the arm64 helpers, and repackage; do not run a manual `flutter build` first and then add `--build-app` (that is the real duplicate build; the default `build-installer.sh` recompiles the arm64 bridge at packaging time, embeds it, verifies and embeds `pcm2text` with its sidecars, and re-signs the app). `embed-debug-helper.sh` applies only to Debug products and refuses to modify Release or `dist/` products.
- Mixing new and old artifacts fails or shows up as no microphone: the app starts the bridge helper with 9 arguments by default (including `--monitor-idle-sleep`), and an old helper does not recognize that argument and exits at startup; an old app lacks the parent-pid supervision binding. The packaging script checks the AOT markers, the bridge helper's `--parent-pid` and `engine restart succeeded`, the plug-in ID `io.github.lionelsy.d3200mic.driver`, the device name `soundcore Work`, and the absence of the old name `Anker Mic`, and checks that the embedded `pcm2text` and both sidecars are arm64-only, `pcm2text` has minos 14.0, is ad-hoc signed, has an rpath of only `@executable_path/pcm2text-libs`, links only system libraries plus `Cmlx.framework`/`libswiftCompatibilitySpan.dylib`, has no build-host STAB paths, carries the required lifecycle markers, and contains no XKCP symbols; any mismatch fails the build.
- Therefore deployment builds always run the two commands in "Build steps"; do not manually combine an old app, old helper, or old driver.

## Output

After a successful build and verification, `dist/` should contain:

```text
dist/D3200 Bridge.app            # Release App (arm64; arm64 pcm2blackhole and pcm2text helpers embedded)
dist/D3200Bridge-Installer.pkg   # one-click install: driver + App (arm64-only, macOS 14.0+)
dist/D3200Mic-Driver.pkg         # virtual microphone driver only (arm64-only, macOS 14.0+)
dist/INSTALL-NOTES.txt           # installation notes for end users
dist/uninstall.sh                # uninstaller (byte-identical to packaging/uninstall.sh)
dist/build-manifest.txt          # build fingerprint; kept only when self-checks and --deployable pass
dist/SHA256SUMS                  # checksum list for this local dist build
dist/r4/D3200Mic.driver          # arm64 driver bundle (macOS 14.0+)
dist/r4/D3200Mic-Driver.pkg      # driver package (content-equivalent to the top-level package)
dist/r4/pcm2text                 # arm64 Swift MLX local transcription helper (build-engine.sh output, not tracked)
dist/r4/pcm2text-libs/           # exactly two sidecars: Cmlx.framework and libswiftCompatibilitySpan.dylib (not tracked)
```

- `dist/archive/<YYYYmmdd-HHMMSS>/` holds old artifacts quarantined before a build; do not double-click them.
- A local build is not a release asset: Release assets are built by GitHub Actions from a frozen tag/SHA, uploaded to a Draft first, and then published manually by the maintainer; do not upload local `dist/` by hand. The current `pubspec.yaml` version is `1.6.0+17` (prepared release tag `v1.6.0`, not created, pushed, or published yet; the currently published tag `v1.5.0` corresponds to source `1.5.0+16`, commit `dfade6b`, published 2026-12-24 as Latest; `macOS CI` Run `51542066046`, candidate build Run `51545978606` (13m26s), and Draft upload Run `51548520184` all passed, 14/14 assets); the released tag `v1.4.0` (`1.4.0+15`, commit `a30abf7`) and legacy release tag `v1.3.0` (commit `f3fab08`) both exist and are not moved, with the legacy release binaries being universal, macOS 12.0+; the first public version `1.1.5` was a source-only release. See [RELEASING.md](RELEASING.md) (Chinese) for the release process and asset list.
- `SHA256SUMS` is only for a local `dist/` build and covers the one-click package, the driver package, the installation notes, `uninstall.sh`, and `build-manifest.txt` when present; do not mix it up with the Release's `SHA256SUMS.txt`. `--deployable` remains the final gate for the whole `dist/` before installation; see [packaging/README.md](../packaging/README.md) (Chinese) for script details.
- At build time the app and `dist/` receive `LICENSE`, `NOTICE`, `THIRD-PARTY.md`, and `LICENSES/` copied from the repository root; if these materials are missing, the packaging script refuses to produce a package before signing.

## Bundled helper startup arguments

The app starts `Contents/Resources/pcm2blackhole` with 8 arguments in a fixed order and, by default, appends a 9th value-less `--monitor-idle-sleep` argument:

```text
--tcp 127.0.0.1:17890 --profile <far|shirt|close|off> \
  --profile-file <audio_profile.json path> --parent-pid <app process pid> \
  --monitor-idle-sleep
```

- `--tcp 127.0.0.1:17890`: connects to the app PcmTap's local loopback port and transfers 48 kHz / 16-bit / mono PCM; live stream data exists only while the device is recording.
- `--profile <far|shirt|close|off>`: the starting value of the audio profile (`far` 远端, `shirt` 衣领, `close` 贴嘴, `off` 原声直通); switching at runtime does not restart the helper and is driven by file events in the directory of the app container's `audio_profile.json` pointed to by `--profile-file` (about 50 ms coalescing, with a ≤15 s fallback poll).
- `--profile-file <path>`: path to the audio-profile JSON; the writer must replace the file atomically with a same-directory temporary file plus rename.
- `--parent-pid <pid>`: the app process PID; the helper exits automatically when the parent process exits, so it does not keep holding the virtual device.
- `--monitor-idle-sleep`: a value-less boolean argument for Settings → Diagnostics 「空闲时暂停回读监听」 (backend key `monitorSleepWhenIdle`, on by default, effective on the next helper start); when true the 9th argument is appended, and when off only the first 8 are passed. When enabled, the readback monitor sleeps after 20 s idle and releases the monitor engine, waking and recreating it when audio arrives; a failed wake disables sleep for the rest of this helper process. Standalone bridge runs do not pass this argument by default (the readback monitor stays always on).
- An old helper does not recognize `--monitor-idle-sleep` and exits immediately upon receiving it, so after changing the bridge or the argument contract you must go through `--build-app` again (or `embed-debug-helper.sh` for Debug). For argument details, logs, and readback-monitor notes, see [bridge/README.md](../bridge/README.md) (Chinese) and [architecture.en.md](architecture.en.md).

### Local transcription helper (`pcm2text`)

The app starts `Contents/Resources/pcm2text` only when the local engine profile is enabled and its model is ready; this is an arm64, macOS 14.0+ Swift MLX helper shipping with arm64-only `Contents/Resources/pcm2text-libs/Cmlx.framework` and `libswiftCompatibilitySpan.dylib`. `TranscriptionEngineService` builds the arguments in a fixed order (`--parent-pid`, `--host 127.0.0.1`, `--port 0`, `--token-stdin`, `--model <model directory>`, `--language`, `--idle-timeout`, plus optional `--max-seconds`); hot words / context are sent only for Qwen3-ASR as a per-request multipart `context` field (capped at 2048 UTF-8 bytes) and never enter launch arguments, so editing them does not restart the helper; the removed `--threads`, `--lib-dir`, and command-line token options are rejected by the helper. The helper is off by default and no model weights are downloaded automatically; models are downloaded on demand from Settings as 5 tiers of `mlx-community` MLX safetensors model directories into the app container at `Library/Application Support/AnkerRecorder/transcription-models/<modelId>/model/` and verified per file by pinned byte size and SHA-256. The per-start random token is kept only in memory and written through a stdin pipe to `--token-stdin` (never present in process arguments, never written to disk or logs); every request including `/health` must carry `X-D3200-Token`. After loading a model the helper runs a 1-second silence warmup before reporting `ready`; `/health` returns 503 during loading and warmup. Do not launch a second instance manually or reuse an old token. See [engine/README.md](../engine/README.md) for the interface, model families, lifecycle markers, and offline tests.

## Optional: live transcription settings

Live transcription is off by default and is optional; **apart from the bundled loopback-only local helper `pcm2text`, this repository and installer do not bundle a cloud ASR service or model weights** (`*.safetensors` weight files are not committed and are not distributed in the source archive or installer). Cloud/external services remain a pure client path: the ASR client itself does not directly spawn a child process, install models, or download weights; the optional local engine starts the bundled `pcm2text` helper on demand through a separate supervisor when that profile is used and its model is ready, is off by default and downloads no weights, and only downloads model weights into the app sandbox container on explicit user action. When unconfigured or unreachable, only transcription is affected; recording, the virtual microphone, and Typeless are unaffected.

- In the app's Settings page 「语音转文字」 (Speech-to-text), pick the first-layer mode Off / Local model / Cloud / Custom; Off clears the active profile and safely turns off automatic transcription, and while not off a second layer shows the "auto-transcribe while recording" switch (disabled with an explanation when the service is not ready). Cloud / Custom shows only the saved service list (single active selection, status, test, edit, delete) and Add service.
- Add / Edit runs in a separate dialog: choose and edit one of 13 provider presets (OpenAI, Groq, SiliconFlow, Together, Mistral, custom OpenAI-compatible, local service, whisper.cpp, Alibaba Bailian, Volcengine Doubao, iFlytek Dictation / File / Realtime). The form shows only required fields (name, credential, model / address) by default; Base URL, language, chunk seconds, timeout, and protocol / field options live under a collapsible Advanced section. The footer has one Send test audio and one Save button, and test results appear inside the dialog.
- Built-in local engine (Settings → 「语音转文字」 → 「本地模型」; included since `v1.4.0`, not in the legacy `v1.3.0` release): download one of 3 OSI-licensed `mlx-community` MLX safetensors model directories on demand into the app container at `Library/Application Support/AnkerRecorder/transcription-models/<modelId>/model/` — `qwen3-asr-0.6b-8bit` (default recommended, Apache-2.0, 9 files, about 1.01 GB), `qwen3-asr-1.7b-8bit` (flagship, Apache-2.0, 9 files, about 2.47 GB), and `whisper-large-v3-turbo-asr-8bit` (multilingual, MIT, 12 files, about 868 MB); per-tier size ranges about 0.87–2.47 GB, each tier with a pinned full revision and per-file byte size / SHA-256. Free space ≥1.2× is checked first; downloads go to deterministic `.staging/<relative path>.part` files (preserved across cancellation or transient failures for resume, with up to 3 per-file retries; `refresh()` reports staged bytes; partials are discarded only on a byte-size / SHA-256 / Content-Length / invalid 206 range mismatch), are verified per file, and are then atomically committed as `model/` with `manifest.json` (schema 2 / `catalogVersion=2`); deletion, `.trash` crash recovery, and migration/cleanup of legacy single-file manifests are supported, and a custom mirror is still verified against the pinned per-file SHA-256. The helper (Swift MLX, arm64 / macOS 14.0+, shipping with arm64-only `Cmlx.framework` and `libswiftCompatibilitySpan.dylib`) binds only a loopback `127.0.0.1` dynamic port (`--port 0`), authenticates with a per-start random token (every request including `/health` requires `X-D3200-Token`; missing or wrong token returns 401), the helper's own source makes no outbound network calls (transitive SwiftPM dependencies still link the Hub client; the three curated model directories are restricted to local-folder loading by static inspection and offline preflight, pending an offline real-weight test), and warms up after model load before becoming ready; hot words / context are sent per request as a multipart `context` field for Qwen3-ASR only (2048 UTF-8 byte cap); it exits after 120 seconds idle (configurable 30–1800 seconds, or release immediately) and exits with its parent; local transcription audio travels only over the local loopback. Model download in the real app, helper startup inside the sandbox, real D3200 audio transcription quality / long-running stability, and running on real macOS 14 / 15 machines still need real-device confirmation.
- 「发送测试音频」 uploads one 1.5 s tone synthesized in code to the address currently in the dialog using the selected protocol; it only proves that the service accepts an upload and returns a response—it does not turn on the switch and does not prove the recording path or streaming mode.
- The API Key is hidden by default with a visibility toggle; when the macOS Keychain is unavailable it falls back to a 0600 file inside the app container, and if that is also unavailable it is kept only in process memory and must be re-entered after restarting the app.
- Saved local recordings can also be transcribed or retranscribed from the detail page's 「更多操作」 or the list context menu 「转写 / 重新转写」, using the same ASR configuration (including the local engine profile; when the model is not downloaded the app asks you to download it first); without a configured service the entry is absent.
- For a self-hosted local ASR service, see [examples/asr-shims/README.md](../examples/asr-shims/README.md) (Chinese): whisper.cpp server can connect directly over native `/inference`, and `examples/asr-shims/mlx_whisper_shim.py` exposes an OpenAI-compatible endpoint for mlx-whisper (Apple Silicon). The examples are not packaged in the installer and bundle no models, weights, or runtime.
- With the built-in local engine, local transcription talks only to the helper over loopback and audio does not leave the machine; with a cloud ASR service, audio leaves the machine and is subject to the provider's terms. The local example binds loopback `127.0.0.1` only—do not expose it publicly.

## Debugging the app or bridge separately

**App only (Debug build, no installer)**

```bash
cd soundcore-manager
flutter pub get
flutter build macos --debug
```

- A standalone `flutter build` does **not** recompile or re-embed `Contents/Resources/pcm2blackhole` or `Contents/Resources/pcm2text` (and its `pcm2text-libs/`); it keeps the last embedded binaries (possibly old versions).
- After a Debug build, if you need the embedded bridge helper to match the `bridge/` sources, run `./packaging/embed-debug-helper.sh` from the repository root: the script compiles the arm64 bridge helper for the target (`-target arm64-apple-macos14.0`), embeds it in the Debug product, re-signs the app with `DebugProfile.entitlements`, and runs `packaging/check-embedded-helper.sh` to verify; it does not rebuild the local transcription helper.
- `./packaging/embed-debug-helper.sh --check` only compiles and verifies without modifying the app; `--app <path>` selects a Debug bundle; `--help` shows usage. The script refuses to modify `dist/`, Release products, or apps under `/Applications`; quit the running Debug app before re-embedding. It is for local debugging only and cannot replace Release packaging and acceptance.

**Bridge only (no need to launch the app)**

```bash
cd bridge
swiftc -swift-version 5 -target arm64-apple-macos14.0 -o pcm2blackhole main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift \
  -framework AVFoundation -framework CoreAudio
./pcm2blackhole --self-test              # pure-logic self-test, no audio device required
```

**Local transcription helper only (build / test)**

```bash
# Build Swift MLX pcm2text + pcm2text-libs/{Cmlx.framework,libswiftCompatibilitySpan.dylib}
bash packaging/build-engine.sh
# Offline Swift tests (weight-free FakeBackend; no model weights, MLX libraries, or network needed;
# every child process binds only 127.0.0.1:0)
bash engine/tests/run.sh
```

Running the bridge to write to the sound card requires the virtual microphone driver to be installed; see [INSTALL.en.md](../INSTALL.en.md) for installation steps—this document does not install the driver or reload CoreAudio. When you need a test tone, first generate 2 seconds of 440 Hz / 48 kHz / mono PCM16 (`*.raw` is not tracked):

```bash
ffmpeg -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=2" \
  -ac 1 -ar 48000 -f s16le ./tone48k.raw
ffmpeg -re -f s16le -ar 48000 -ac 1 -i ./tone48k.raw -f s16le - | ./pcm2blackhole
```

- `pcm2blackhole --tcp 127.0.0.1:17890` is a TCP **client**: port 17890 is listened on by the app's PcmTap; when the app is running it also starts its bundled helper automatically and writes to the same `soundcore Work` device, so do not start a second helper while the app's bundled helper is active.
- `--tcp` is only for scenarios with an independent 17890 data source where the app's bundled helper is not writing to the same device; otherwise use the stdin form above. Installing the driver alone does not produce data on 17890.
- Do not manually run `bridge/start-bridge.sh` (an early `nc`-based approach): it competes with the app's bundled bridge for port 17890 and the same output device and is kept only as a compatibility/debugging reference.
- For more options, logs, and the readback watchdog, see [bridge/README.md](../bridge/README.md) (Chinese); for deployment acceptance, the 30-minute soak, and rollback, see [packaging/README.md](../packaging/README.md#部署机验收soak-与回滚) (Chinese).

## Common failures and troubleshooting

| Symptom | Cause and fix |
|---|---|
| Reports missing `packaging/product.env`, `D3200Mic.icns`, or `LICENSE`/`NOTICE`/`THIRD-PARTY.md`/`LICENSES/` | The checkout or working tree is incomplete; the scripts fail closed and refuse to continue. Obtain a complete checkout again; do not patch in empty files by hand. |
| `release app not found`, or an error that the AOT image lacks `helper args parent-pid` / `--parent-pid` | The Release app has not been built, or the existing app is an old app product; use `./packaging/build-installer.sh --build-app`. |
| `--build-app` and an explicit `APP_SRC` are rejected together | They are mutually exclusive; remove `APP_SRC`, or drop `--build-app` to reuse that Release app. |
| `driver bundle not found`, or a message to run `build-driver.sh` first | The driver has not been built; run `./packaging/build-driver.sh` first, then `build-installer.sh --build-app`. |
| `verify.sh --deployable` fails | The script has deleted `dist/build-manifest.txt` and `dist/SHA256SUMS`, and this `dist/` is not installable; fix the reported issue and rerun the two build commands from the repository root. |
| Xcode / Swift version too old, or `build-helper.sh` reports pinned dependency / checksum failures | Building the helper needs Xcode ≥ 26.4 (Swift ≥ 6.3; Swift 6.3 first ships in Xcode 26.4, so the build host needs macOS 26.2 or later); `Cmlx.xcframework` must match the pinned 0.33.1 SHA-256, and `mlx-swift` / `mlx-audio-swift` must be at the pinned tag commits. Check `xcodebuild -version`, `swift --version`, and network access (the first build fetches the pinned inputs; CMake is not needed, and no Metal Toolchain is required). |
| `flutter build macos` fails at the `pod install` stage | Check that CocoaPods is installed and that the first build has network access, and confirm with `flutter --version` that it is 3.50.0 stable. |
| The Debug app's embedded helper still shows old behavior (for example, it does not recognize `--monitor-idle-sleep`) | `flutter build` does not re-embed the helper; run `./packaging/embed-debug-helper.sh` from the repository root, and use `--build-app` for Release. |
| The bridge log shows `device not found` | The driver is not installed, or installation per INSTALL was not completed; this document does not install the driver or reload CoreAudio—check the driver and installation steps in [INSTALL.en.md](../INSTALL.en.md). |

For the fuller set of verification gates, the rule that environments without a GUI are recorded as blocked, what each script covers, and manual checks, see [contributing/verification.md](contributing/verification.md) (Chinese).

## Build safety and boundaries

- Build scripts only produce files: they do not install the driver or app, do not write to `/Applications` or `/Library/Audio/Plug-Ins/HAL/`, do not reload CoreAudio, and do not need `sudo`. Installation, upgrades, uninstall, and Gatekeeper handling are performed on your own machine only as described in [INSTALL.en.md](../INSTALL.en.md) or [packaging/README.md](../packaging/README.md) (Chinese).
- Deployment-machine hardware acceptance, the 30-minute soak, and rollback steps are in [packaging/README.md](../packaging/README.md#部署机验收soak-与回滚) (Chinese); offline builds, static checks, and unit tests are not hardware acceptance, and BLE pairing/connection, device-button recording, automatic deletion, Wi-Fi export/hotspot, driver installation/reload, real CoreAudio output, and the 30-minute soak are not verified by the build process. The current `v1.5.0` Release and `main` source build arm64-only with a macOS 14.0+ deployment target (the legacy `v1.3.0` Release is universal, macOS 12.0+ per its frozen tag); running on real macOS 14 / 15 machines (the app, driver, bridge, `pcm2text`, and the distributed form of `Cmlx.framework`/`libswiftCompatibilitySpan.dylib`), real D3200 audio, and transcription with real weights are likewise unverified.
- Firmware boundary: binding-key authentication for 03.56+ is not implemented, and anything newer than the 04.92 baseline is untested; a successful build does not mean the device protocol works on every firmware version.
- Release boundary: release assets are built by GitHub Actions from a frozen tag/SHA, uploaded to a Draft first, and published manually by the maintainer; the app and driver are ad-hoc signed, the pkg is unsigned and not notarized, and there is no Apple Developer ID. Do not disable SIP or Gatekeeper for installation or debugging, and do not manually upload local `dist/` as a Release.
- License boundary: this project's own code and documentation are MIT (`Copyright (c) 2026 Lionelsy`); upstream `soundcore-manager/` remains MIT (retaining `Copyright (c) 2026 Rocky Shi`); the buildable driver code and build files in `blackhole-src/` are licensed under GPL-3.0-only, while the upstream documentation and brand assets in that directory are not relicensed by this project, and `blackhole-src/README.md` is a driver description rewritten by this project under MIT and is not part of "upstream documentation and brand assets not relicensed"; the App icon, in-app product images, driver icon, and BlackHole/Apple images are outside the scope of this project's MIT or GPL-3.0-only grant, and rights remain with their respective owners.
- When distributing the driver binary, you must provide the Corresponding Source or a written offer under GPLv3 §6; the project's binary Releases include the frozen-tag source archive, `LICENSE`, `NOTICE`, `THIRD-PARTY.md`, and `LICENSES.tar.gz` in the same Release. Direct license links: [soundcore-manager/LICENSE](../soundcore-manager/LICENSE), [blackhole-src/LICENSE](../blackhole-src/LICENSE), [blackhole-src/NOTICE](../blackhole-src/NOTICE).
- **Every software dependency is under an OSI-approved open-source license**: Every software dependency in the current dependency tree is under an OSI-approved open-source license; the tree contains no component under a custom, non-commercial or source-available license. This statement covers the software dependency tree only (`soundcore-manager/pubspec.lock`, `LICENSES/pub-dependencies.tsv`, and the native dependencies recorded in `LICENSES/native-dependencies.tsv` for the `engine/Package.resolved` SwiftPM dependencies, plus components inside the official prebuilt `Cmlx.xcframework`); BLE is implemented by the app's native Swift layer directly using the system CoreBluetooth framework, with no third-party BLE component; the XKCP vendored inside `swift-crypto` (CC0, public domain) is not linked into the helper (symbol count 0); Material Icons (CC BY 4.0 font asset), images and brand assets, and the upstream documentation and assets retained under `blackhole-src/` are outside its scope. For the complete third-party inventory, see [THIRD-PARTY.md](../THIRD-PARTY.md) (Chinese) and [NOTICE](../NOTICE) (Chinese).

## Related documentation

- [INSTALL.en.md](../INSTALL.en.md): installation, first-time setup, upgrade and migration, Gatekeeper handling, and uninstall.
- [Project overview](../README.en.md) and [README.md](../README.md) (Chinese), plus the [documentation index](README.md) (Chinese): quick start and the full public documentation index.
- [architecture.en.md](architecture.en.md): audio chain, bundled helper, bridge health, and state-machine details.
- [INSTALL.en.md](../INSTALL.en.md): install, upgrade, and old-preview migration notes.
- [CONTRIBUTING.md](../CONTRIBUTING.md) (Chinese): contribution workflow, development environment, and hard constraints.
- [contributing/verification.md](contributing/verification.md) (Chinese): verification gates, offline checks, and hardware-check definitions.
- [packaging/README.md](../packaging/README.md) (Chinese) and [docs/RELEASING.md](RELEASING.md) (Chinese): packaging scripts, artifact layout, deployment acceptance, release, and rollback.
- [bridge/README.md](../bridge/README.md) (Chinese): bridge arguments, self-test, readback watchdog, and the 30-minute soak.
- [examples/asr-shims/README.md](../examples/asr-shims/README.md) (Chinese): optional local ASR examples (whisper.cpp direct native `/inference` and an mlx-whisper shim); not packaged in the installer.
- [RELEASING.md](RELEASING.md) (Chinese): unsigned binary Release build, Draft upload, and manual publishing process.
