# Build D3200 Bridge from Source

[中文](install-from-source.md) · [Install Guide](../INSTALL.en.md) · [Overview](../README.en.md) · [Docs Index](README.md)

> End users should download the prebuilt `.pkg` from [GitHub Releases](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.10.0) — no developer tools required. This guide is for contributors building or debugging locally. All build scripts **only produce files, never install, and never require `sudo`**.

---

## 1. Prerequisites

| Requirement | Details |
|---|---|
| Build host | Apple Silicon (`arm64`) + **macOS 26.2+** (for Xcode 26.4) |
| Xcode / Swift | **Xcode ≥ 26.4** (**Swift ≥ 6.3**, with Command Line Tools) |
| Flutter | **3.50.0 stable** + CocoaPods (first build runs `pod install`) |
| Network | First build fetches pub.dev, CocoaPods, pinned `mlx-swift` 0.33.1 / `mlx-audio-swift` v0.2.2, and official prebuilt `Cmlx.xcframework` (SHA-256 pinned; **no CMake or Metal Toolchain needed**; no model weights downloaded) |
| Runtime target | Apple Silicon (`arm64`) + **macOS 14.0+** (no Intel support; legacy `v1.3.0` covers Intel & macOS 12+) |
| Signing | No Apple Developer account required; app & driver are ad-hoc signed, packages are unsigned / not notarized |

A clean checkout contains everything needed — no manual patches or private files.

---

## 2. Build the Installer

Run both commands in order from the **repository root**:

```bash
./packaging/build-driver.sh
./packaging/build-installer.sh --build-app
```

- `build-driver.sh`: builds the `arm64` / macOS 14.0 `D3200Mic.driver`, applies bundle identity & license files, ad-hoc signs it, and packages `dist/r4/D3200Mic-Driver.pkg`.
- `build-installer.sh --build-app`: builds the Flutter Release app, compiles and embeds `pcm2blackhole` and Swift MLX `pcm2text` (with `pcm2text-libs/` sidecars), re-signs with `Release.entitlements`, packages `dist/D3200Bridge-Installer.pkg` and `dist/D3200Mic-Driver.pkg`, and runs `./packaging/verify.sh --deployable`.

> **Why `--build-app` matters:** Running `flutter build macos --release` alone does **not** recompile or re-embed `pcm2blackhole` / `pcm2text`, which can leave stale helpers inside the app bundle. Always use `--build-app` for fresh builds and release verification.

### Build Outputs (`dist/`)

```text
dist/D3200 Bridge.app            # Release app with embedded pcm2blackhole + pcm2text
dist/D3200Bridge-Installer.pkg   # One-click installer (driver + app)
dist/D3200Mic-Driver.pkg         # Driver-only package
dist/INSTALL-NOTES.txt           # Bundled install notes
dist/uninstall.sh                # Driver uninstaller
dist/build-manifest.txt          # Build fingerprint
dist/SHA256SUMS                  # Local dist checksums
```

> Local `dist/` builds are for testing only. Official Release assets are built by GitHub Actions (`.github/workflows/release.yml`) from frozen tags; see [RELEASING.md](RELEASING.md).

---

## 3. Component Debugging & Tests

### Flutter App (Debug)
```bash
cd soundcore-manager
flutter pub get
flutter gen-l10n          # run after editing lib/l10n/*.arb
flutter analyze
flutter test --concurrency=3
flutter build macos --debug
```
To sync an updated `bridge/` helper into the Debug app bundle, run from the repo root:
```bash
./packaging/embed-debug-helper.sh
```

### Audio Bridge (`pcm2blackhole`)
```bash
cd bridge
swiftc -swift-version 5 -target arm64-apple-macos14.0 -o pcm2blackhole \
  main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift \
  -framework AVFoundation -framework CoreAudio
./pcm2blackhole --self-test
```
See [bridge/README.md](../bridge/README.md) for CLI flags and the 30-minute soak test.

### Local Transcription Helper (`pcm2text`)
```bash
bash packaging/build-engine.sh   # builds dist/r4/pcm2text + pcm2text-libs/
bash engine/tests/run.sh         # weight-free, offline Swift tests
```
See [engine/README.md](../engine/README.md) for HTTP API, priority scheduling, `timestamps=1`, and lifecycle markers.

### Local Verification Gates
```bash
bash packaging/verify.sh --require-shellcheck   # static gate (<5 s)
bash packaging/verify.sh --deployable           # verifies built dist/ packages
```

---

## 4. Troubleshooting Builds

| Issue | Fix |
|---|---|
| Driver missing or stale | Run `./packaging/build-driver.sh` from the repository root first |
| `release app not found` or missing parent-pid marker | Run `./packaging/build-installer.sh --build-app` |
| Xcode / Swift version too old | Verify `xcodebuild -version` ≥ 26.4 and `swift --version` ≥ 6.3 |
| `pod install` failure | Check CocoaPods, network access, and `flutter --version` (3.50.0 stable) |
| Bridge logs `device not found` | Driver is not installed on the machine; build scripts never install — follow [INSTALL.en.md](../INSTALL.en.md) |

---

## Related Docs

- [INSTALL.en.md](../INSTALL.en.md) — installation, Gatekeeper, setup, and uninstallation
- [architecture.en.md](architecture.en.md) — audio pipeline, BLE, bridge queue, and core invariants
- [contributing/verification.md](contributing/verification.md) — CI and manual verification gates
- [RELEASING.md](RELEASING.md) · [packaging/README.md](../packaging/README.md) — release & packaging guides
- [LICENSE](../LICENSE) · [NOTICE](../NOTICE) · [THIRD-PARTY.md](../THIRD-PARTY.md) — MIT / GPL-3.0-only boundaries and OSI dependency list
