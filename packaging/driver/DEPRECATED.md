# Deprecated: historical `soundcore Work` driver bundles

This page documents the two historical HAL driver bundles. This source tree
ships **no prebuilt driver bundle at all** (release assets are built by GitHub
Actions from a frozen tag and never committed here); the only supported build
is `./packaging/build-driver.sh`, which produces `D3200Mic.driver` and
`D3200Mic-Driver.pkg` under `dist/r4/`. Nothing in packaging reads this
directory.

| Bundle file name | Bundle ID | Display name at the time |
|---|---|---|
| `soundcoreWork.driver` | `com.soundcore.work.driver` | `soundcore Work` |
| `AnkerMic.driver` | `com.anker.ankermic.driver` | `Anker Mic` |

- Current driver: `D3200Mic.driver` / `io.github.lionelsy.d3200mic.driver`,
  display name `soundcore Work`.
- The current virtual microphone and the oldest historical bundle are both
  called `soundcore Work`, and the device UID is derived from that name.
  Identify a historical bundle **only** by its bundle file name plus
  `CFBundleIdentifier`; never by display name, `CFBundleName` or UID.
- Do **not** install a historical bundle, do **not** copy one into
  `/Library/Audio/Plug-Ins/HAL/`, and do **not** point `DRIVER_SRC` or
  `build-installer.sh` at one. `build-installer.sh` refuses a driver whose
  identifier, `CFBundleName` or executable name does not match
  `packaging/product.env`.

If a machine still has a historical bundle installed:

- `sudo ./packaging/uninstall.sh --legacy` removes both, one exact path at a
  time, and only when the bundle ID matches; a foreign bundle, symlink or
  non-bundle at that path is skipped with a warning.
- The driver pkg `preinstall` performs the same check during installation.
  An ID mismatch aborts the install instead of deleting anything, so the
  machine never silently ends up with two virtual inputs.

The upstream two-channel driver from a retail BlackHole install
(`BlackHole2ch.driver`) is a different product and is never touched by this
project.
