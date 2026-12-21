# D3200 Bridge {{TAG}} — for soundcore Work (D3200)

Version: `{{VERSION}}+{{BUILD_NUMBER}}` · Tag: `{{TAG}}` · Frozen source commit: `{{SOURCE_SHA}}`

## 中文说明

**未签名、未公证（unsigned / not notarized）。** 本发布由 GitHub Actions 从上述冻结提交（`{{SOURCE_SHA}}`，tag `{{TAG}}`）构建，没有 Apple Developer ID，也不包含签名或公证步骤。App 与驱动为 **ad-hoc 签名**，安装包（`{{INSTALLER}}`、`{{DRIVER_PKG}}`）**未签名、未公证**；首次打开可能被 Gatekeeper 拦截，这是预期状态，不是构建损坏。

**先下载整套资产再校验：** 把本 Release 的全部 14 个资产（`SHA256SUMS.txt` 覆盖的 13 个文件，加上 `SHA256SUMS.txt` 本身）下载到同一目录，并在该目录执行：

```bash
shasum -a 256 -c SHA256SUMS.txt
```

`SHA256SUMS.txt` 精确覆盖除它自身以外的 13 个资产；必须每一行都是 `OK` 才继续安装，任何 `FAIL`（包括缺少文件）都不要安装。只下载了部分文件时，必须改用 `shasum -a 256 -c --ignore-missing SHA256SUMS.txt`，它只证明已下载文件未损坏，不证明资产集或本 Release 完整。校验和只能证明文件与清单一致，不能证明来源可信。

**Gatekeeper 与文档入口：** 如果 Gatekeeper 拦截 pkg，在 Finder 中右键 pkg → **打开**；较新的 macOS 若没有「打开」，到 **系统设置 → 隐私与安全性** 点 **仍要打开**。App 被拦截时同样处理。不要关闭 SIP 或 Gatekeeper。完整安装、升级、迁移与卸载步骤见 [INSTALL.md]({{REPO_URL}}/blob/{{TAG}}/INSTALL.md)、[docs/migrate-from-preview.md]({{REPO_URL}}/blob/{{TAG}}/docs/migrate-from-preview.md) 与随附的 `{{NOTES}}`。

**安装与使用要点：** 一键安装包支持 macOS 12 及以上、Apple Silicon 与 Intel（universal）；用 pkg 安装不需要开发环境，但需要管理员密码。安装后，在系统「声音 → 输入」与 Typeless 麦克风中选择 **`soundcore Work`**（Typeless 选 `Auto-detect (soundcore Work)` 或 `soundcore Work`）；不要选 `BlackHole2ch`，也不要创建聚合设备。

**本地转写 helper 与模型权重：** App 内置本地转写 helper `pcm2text`（`Contents/Resources/pcm2text`，使用预编译 dlopen 后端时随附 `Contents/Resources/pcm2text-libs/` 五个 sidecar），用于本地 ASR；本 Release **不包含任何模型权重**，用户需在设置页自行下载约 0.5–1.3 GB 的 GGUF 模型并核对 SHA-256。本地转写链路尚未完成真机/真实权重验收，模型下载、硬件转写质量与性能以实际部署机为准。

**从源码构建：** 若 Release 资产不可用，可在 macOS 13.5+、Xcode 15+、Flutter 3.50.0 stable（Flutter 3.47–3.49 未在本项目验证）与 CocoaPods（`flutter build macos` 会触发 `pod install`）环境按 [docs/install-from-source.md]({{REPO_URL}}/blob/{{TAG}}/docs/install-from-source.md) 构建；本地转写 helper 需要 `packaging/build-engine.sh`（无 CMake >= 3.19 时使用预编译 dlopen 路径，需联网校验固定 tag 的哈希）。

**两个同名的 `soundcore Work`：** 蓝牙设备（录音豆广播名，App 靠它发现硬件）与虚拟麦克风（`{{DRIVER_BUNDLE}}` 提供的 HAL 设备）显示名相同，但属于两个不同对象；排查时先确认你操作的是系统输入里的音频设备，还是蓝牙列表里的硬件。

### 下载哪个文件

- `{{INSTALLER}}`：一键安装包，同时安装 `{{APP_NAME}}` 与虚拟声卡驱动 `{{DRIVER_BUNDLE}}`，支持 Apple Silicon 与 Intel（universal）。
- `{{DRIVER_PKG}}`：只安装或修复驱动的独立包。
- `{{NOTES}}`：精简安装说明；`uninstall.sh`：卸载脚本，强制要求 root（未提权会直接退出），用 `sudo bash uninstall.sh` 或 `chmod +x uninstall.sh && sudo ./uninstall.sh` 执行；默认只移除 bundle 文件名与 ID 匹配的 `{{DRIVER_BUNDLE}}`，不删除 App、容器数据或 `BlackHole2ch.driver`。
- `build-manifest.txt`：本次构建的驱动 SHA-256、App/驱动标记与构建指纹。
- `LICENSE`、`NOTICE`、`THIRD-PARTY.md`、`LICENSES.tar.gz`：许可与第三方声明。
- `{{SOURCE_ARCHIVE}}`：从冻结提交 `{{SOURCE_SHA}}` 生成的完整源码归档，也是 GPL Corresponding Source；`SOURCE-SHA.txt` 与 `RELEASE-INFO.txt` 记录源码身份。
- `RELEASE-NOTES.md`：本说明；`SHA256SUMS.txt`：除自身外全部 13 个资产的校验和。

### 验证状态与已知限制

自动化门禁覆盖静态检查、单元测试、快照构建、驱动与安装包校验及发行资产校验；**这不等于真机硬件验证**。真实录音豆的 BLE 配对/连接、设备按键录音、自动删除、Wi-Fi 导出与热点关联、驱动安装/重载、CoreAudio 实际输出与 30 分钟 soak 等 7 项仍须在真实部署机逐项验收；未验收项不得标记为通过。

固件 03.56+ 可能要求的绑定密钥认证未实现，高于基线 04.92 的固件兼容性未验证。本项目是第三方、非官方项目，与 Anker Innovations、soundcore 及字节跳动 / 飞书（Lark）没有隶属、赞助、授权或背书关系。「soundcore Work」「Anker」等名称仅用于说明兼容的设备与软件，权利归各自权利人；设备协议来自社区逆向，固件升级后协议可能变化。

安全问题请通过 GitHub Security Advisories 私下报告：<{{REPO_URL}}/security/advisories/new>。

### 许可、第三方组件与对应源码

- 自有代码与文档：MIT，Copyright (c) 2026 Lionelsy；根 `LICENSE` 为 MIT 全文，`NOTICE` 汇总第三方归因与图片权利，`LICENSES.tar.gz` 收录第三方许可全文与依赖清单。
- `soundcore-manager/` 上游代码：MIT，Copyright (c) 2026 Rocky Shi，原声明保留，见 [soundcore-manager/LICENSE]({{REPO_URL}}/blob/{{TAG}}/soundcore-manager/LICENSE)。
- `blackhole-src/` 中可构建驱动的代码与构建文件：GPL-3.0-only 修改版，见 [blackhole-src/LICENSE]({{REPO_URL}}/blob/{{TAG}}/blackhole-src/LICENSE) 与 [blackhole-src/NOTICE]({{REPO_URL}}/blob/{{TAG}}/blackhole-src/NOTICE)；该目录中的上游文档与品牌素材不由本项目重新许可；`blackhole-src/README.md` 是本项目重写的驱动说明、按 MIT 授权，不属于“上游文档与品牌素材不重新许可”之列。
- 图片与品牌素材（App 图标、App 内产品图、驱动图标、BlackHole/Apple 图片）不在本项目的 MIT 或 GPL-3.0-only 授予范围内，权利归各自权利人。
- **软件依赖：** 当前依赖树中的全部软件依赖均采用 OSI 认可的开源许可，不含自定义许可、非商业许可或来源许可限制的组件。
- 驱动二进制（`{{DRIVER_PKG}}` 与 `{{INSTALLER}}` 内）按 GPL-3.0-only 分发：按 GPLv3 §6，分发者须向接收者提供对应源码或书面 offer；本 Release 在同一渠道随附 `{{SOURCE_ARCHIVE}}`（对应冻结提交 `{{SOURCE_SHA}}`、tag `{{TAG}}`），以及 `LICENSE`、`NOTICE`、`THIRD-PARTY.md`、`LICENSES.tar.gz`。完整条款见 [THIRD-PARTY.md]({{REPO_URL}}/blob/{{TAG}}/THIRD-PARTY.md)；以上为工程与许可事实说明，不构成法律意见。

## English summary

**Unsigned and not notarized.** This release is built by GitHub Actions from the frozen commit above (`{{SOURCE_SHA}}`, tag `{{TAG}}`) with no Apple Developer ID and no signing or notarization step. The app and driver use **ad-hoc signatures**, and the installer packages (`{{INSTALLER}}`, `{{DRIVER_PKG}}`) are **unsigned and not notarized**; Gatekeeper may block the first launch. This is the expected state, not a broken build.

**Download the full asset set before verifying:** download all 14 assets of this Release (the 13 files covered by `SHA256SUMS.txt` plus `SHA256SUMS.txt` itself) into the same directory, then run in that directory:

```bash
shasum -a 256 -c SHA256SUMS.txt
```

`SHA256SUMS.txt` covers exactly the 13 assets other than itself; every line must be `OK` before you continue, and any `FAIL` (including a missing file) means do not install. If you downloaded only a subset, you must use `shasum -a 256 -c --ignore-missing SHA256SUMS.txt` instead; it only proves the downloaded files are intact, not that the asset set or this Release is complete. Checksums only prove that files match the manifest, not that the source is trustworthy.

**Gatekeeper and documentation:** if Gatekeeper blocks the pkg, right-click it in Finder → **Open**; on newer macOS versions without **Open**, go to **System Settings → Privacy & Security** and click **Open Anyway**. Handle a blocked app the same way. Do not disable SIP or Gatekeeper. Full installation, upgrade, migration and uninstall steps are in [INSTALL.en.md]({{REPO_URL}}/blob/{{TAG}}/INSTALL.en.md), [docs/migrate-from-preview.en.md]({{REPO_URL}}/blob/{{TAG}}/docs/migrate-from-preview.en.md) and the included `{{NOTES}}`.

**Installation and usage highlights:** the one-click installer supports macOS 12 or later on Apple Silicon and Intel (universal); installing from the pkg needs no development environment, only an administrator password. After installation, select **`soundcore Work`** in System Settings (System Preferences on macOS 12) → Sound → Input and as the Typeless microphone (choose `Auto-detect (soundcore Work)` or `soundcore Work` in Typeless); do not select `BlackHole2ch` and do not create an Aggregate Device.

**Local transcription helper and model weights:** the app bundles the local transcription helper `pcm2text` (`Contents/Resources/pcm2text`, plus the five `Contents/Resources/pcm2text-libs/` sidecars when built with the precompiled dlopen backend) for local ASR; this Release **does not include any model weights**. Users download the approximately 0.5–1.3 GB GGUF model themselves in Settings with SHA-256 verification. The local transcription path has not yet completed real-device / real-weight acceptance; model download, transcription quality and performance depend on the actual deployment machine.

**Building from source:** if the Release assets are unavailable, build from source with [docs/install-from-source.en.md]({{REPO_URL}}/blob/{{TAG}}/docs/install-from-source.en.md) on macOS 13.5+, Xcode 15+, Flutter 3.50.0 stable (Flutter 3.47–3.49 is not tested by this project) and CocoaPods (`flutter build macos` runs `pod install`); the local transcription helper needs `packaging/build-engine.sh` (without CMake >= 3.19 it uses the pinned precompiled dlopen path, which needs network access to verify fixed-tag hashes).

**Two different objects named `soundcore Work`:** the Bluetooth device (the recorder's advertised name, which the app uses to discover the hardware) and the virtual microphone (the HAL device provided by `{{DRIVER_BUNDLE}}`) share the same display name but are two different objects; when troubleshooting, first confirm whether you are looking at an audio device under system input or hardware in the Bluetooth list.

### Which file to download

- `{{INSTALLER}}`: one-click installer that installs both `{{APP_NAME}}` and the virtual audio driver `{{DRIVER_BUNDLE}}`; supports Apple Silicon and Intel (universal).
- `{{DRIVER_PKG}}`: standalone package to install or repair the driver only.
- `{{NOTES}}`: concise install notes; `uninstall.sh`: uninstall script that requires root (it exits when not elevated), run with `sudo bash uninstall.sh` or `chmod +x uninstall.sh && sudo ./uninstall.sh`; by default it removes only `{{DRIVER_BUNDLE}}` whose bundle file name and ID match, and does not delete the app, container data or `BlackHole2ch.driver`.
- `build-manifest.txt`: driver SHA-256, app/driver markers and build fingerprint for this build.
- `LICENSE`, `NOTICE`, `THIRD-PARTY.md`, `LICENSES.tar.gz`: license and third-party notices.
- `{{SOURCE_ARCHIVE}}`: full source archive generated from frozen commit `{{SOURCE_SHA}}`, also the GPL Corresponding Source; `SOURCE-SHA.txt` and `RELEASE-INFO.txt` record the source identity.
- `RELEASE-NOTES.md`: these notes; `SHA256SUMS.txt`: checksums of all 13 assets other than itself.

### Verification status and known limitations

Automated gates cover static checks, unit tests, snapshot builds, driver and installer validation, and release-asset verification; **they are not real-device hardware acceptance**. BLE pairing/connection with the recorder, device-button recording, automatic device deletion, Wi-Fi export and hotspot association, driver installation/reload, real CoreAudio output and the 30-minute soak are 7 items that must still be accepted one by one on a real deployment machine; items not yet accepted must not be reported as passing.

Binding-key authentication possibly required by firmware 03.56+ is not implemented, and firmware newer than the 04.92 baseline is untested. This is an unofficial third-party project with no affiliation, sponsorship, authorization or endorsement by Anker Innovations, soundcore, or ByteDance / Feishu (Lark). Names such as "soundcore Work" and "Anker" are used only to describe compatible devices and software and remain the property of their respective owners; the device protocol comes from community reverse engineering and may change after firmware updates.

Report security issues privately through GitHub Security Advisories: <{{REPO_URL}}/security/advisories/new>.

### Licensing, third-party components and Corresponding Source

- Original code and documentation: MIT, Copyright (c) 2026 Lionelsy; the root `LICENSE` is the MIT text, `NOTICE` collects third-party attribution and image rights, and `LICENSES.tar.gz` bundles third-party license texts and the dependency index.
- Upstream code in `soundcore-manager/`: MIT, Copyright (c) 2026 Rocky Shi, original notice retained; see [soundcore-manager/LICENSE]({{REPO_URL}}/blob/{{TAG}}/soundcore-manager/LICENSE).
- Buildable driver code and build files in `blackhole-src/`: GPL-3.0-only modified version; see [blackhole-src/LICENSE]({{REPO_URL}}/blob/{{TAG}}/blackhole-src/LICENSE) and [blackhole-src/NOTICE]({{REPO_URL}}/blob/{{TAG}}/blackhole-src/NOTICE). Upstream documentation and brand assets in that directory are not relicensed by this project; `blackhole-src/README.md` is this project's rewritten driver documentation under MIT and is not part of the "upstream documentation and brand assets not relicensed" category.
- Images and brand assets (app icon, in-app product images, driver icon, BlackHole/Apple images) are outside this project's MIT or GPL-3.0-only grant; rights remain with their respective owners.
- **Software dependencies:** Every software dependency in the current dependency tree is under an OSI-approved open-source license; the tree contains no component under a custom, non-commercial or source-available license.
- Driver binaries (`{{DRIVER_PKG}}` and inside `{{INSTALLER}}`) are distributed under GPL-3.0-only: under GPLv3 §6, distributors must provide the Corresponding Source or a written offer to recipients; this Release provides `{{SOURCE_ARCHIVE}}` (matching frozen commit `{{SOURCE_SHA}}` and tag `{{TAG}}`) together with `LICENSE`, `NOTICE`, `THIRD-PARTY.md` and `LICENSES.tar.gz` in the same channel. Full notices are in [THIRD-PARTY.md]({{REPO_URL}}/blob/{{TAG}}/THIRD-PARTY.md) (Chinese); the above is an engineering and licensing summary, not legal advice.
