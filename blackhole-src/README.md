# BlackHole 0.7.1 — modified for the D3200 Mic driver

This directory is a locally modified copy of the [BlackHole](https://github.com/ExistentialAudio/BlackHole)
macOS virtual audio loopback driver, version 0.7.1 (`VERSION`). BlackHole is
Copyright (C) 2019 Existential Audio Inc. and is licensed under GPL-3.0-only; see
[`LICENSE`](LICENSE) for the full text and the upstream trademark notice.

This is **not** an official BlackHole release and is not supported or endorsed
by Existential Audio. The driver built from this tree is installed as
`D3200Mic.driver` with bundle identifier `io.github.lionelsy.d3200mic.driver`,
and it appears as the `soundcore Work` audio device. That device is the virtual
microphone; the Bluetooth device this project records from broadcasts the same
name, and the two are different objects.

## Local modifications

The source in this directory differs from upstream 0.7.1. The visible changes
are in `BlackHole/BlackHole.c`:

- driver/device name `soundcore Work` (`kDriver_Name`);
- plugin bundle identifier `io.github.lionelsy.d3200mic.driver`
  (`kPlugIn_BundleID`);
- no per-channel device-name suffix (`kHas_Driver_Name_Format` is `false`);
- input capture is independent of the device's output mute/volume controls;
- distribution-visible icon, manufacturer and box names changed to
  `D3200Mic.icns`, `D3200 Mic` and `D3200 Mic Box`.

`packaging/build-driver.sh` additionally, at packaging time:

- renames the built Mach-O from `BlackHole` to `D3200Mic` and sets
  `CFBundleExecutable` to match;
- sets the bundle identifier and `CFBundleName` in the built `Info.plist`;
- keeps the upstream `BlackHole.icns`, `README.md`, `CHANGELOG.md` and
  `VERSION` resources out of the bundle, keeping the GPL `LICENSE` and shipping
  `D3200Mic.icns` instead.

The Xcode target is still named `BlackHole` so the upstream project structure
stays recognizable; the rename happens only in the packaging step.

## Upstream installer tools

`Installer/` and `Uninstaller/` are upstream BlackHole tools, and this project
does not use them. In particular, `Uninstaller/Scripts/postinstall` runs
`sudo rm -R` against the retail `BlackHole256ch.driver` and restarts
`coreaudiod`; do not run it in this project's context. This project installs
the driver built by `packaging/build-driver.sh` through
`packaging/driver-scripts/` (see `packaging/install-notes.txt`).

## Building

From the repository root (build only; nothing is installed and no privileges
are escalated):

```sh
./packaging/build-driver.sh
```

The script runs `xcodebuild` against `blackhole-src/BlackHole.xcodeproj`
target `BlackHole` (Release, `arm64 x86_64`), writes
`dist/r4/D3200Mic.driver` and `dist/r4/D3200Mic-Driver.pkg`, and ad-hoc signs
the bundle. Output is not installed; see `packaging/install-notes.txt` for the
installation path.

## License

License scope is stated in [`LICENSE`](LICENSE) and the repository-root
`NOTICE` / `THIRD-PARTY.md`. The source code and build files in this directory
are GPL-3.0-only; the upstream README, changelog, `Images/`, installer HTML and
icons are material of Existential Audio and are not relicensed by this project.
This file (`blackhole-src/README.md`) is a local rewrite, not the upstream
README, and is MIT-licensed as repository documentation. State no broader
license scope than that.

This is a factual summary, not legal advice; consult a lawyer before public
release.
