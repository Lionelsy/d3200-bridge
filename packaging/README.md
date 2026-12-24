# 打包与安装包

本目录负责构建、校验、安装与卸载 macOS 产物。使用已构建 pkg 的目标机器不需要 Xcode、Flutter 或 Swift；所有二进制在打包时生成。未签名、未公证的 Release 资产由 `.github/workflows/release-build.yml` 从冻结 tag/SHA 构建并由 `.github/workflows/release-upload.yml` 只写入 Draft 后人工发布，完整流程见 [../docs/RELEASING.md](../docs/RELEASING.md)。从源码构建见 [../docs/install-from-source.md](../docs/install-from-source.md)，安装与卸载见 [../INSTALL.md](../INSTALL.md)，公开文档索引见 [../docs/README.md](../docs/README.md)。

**构建机器**：Apple Silicon（arm64）、macOS 26.2+、Xcode ≥ 26.4（Swift ≥ 6.3）、Flutter 3.50.0 stable、CocoaPods，以及 `git`/`curl`/`tar`/`unzip`/`shasum`/`lipo`/`codesign`/`strip`；首次构建需联网准备固定版本输入。当前工作树（`1.5.0+16`，准备中的 tag `v1.5.0` 尚未创建、尚未发布）产物只面向 **arm64 与 macOS 14.0+**：App、驱动、桥接与 `pcm2text` 均为 arm64-only（minos 14.0），安装包 Distribution 限定 `hostArchitectures="arm64"` 与 `<os-version min="14.0"/>`；既有 `v1.4.0` tag 的发布资产为 arm64-only、macOS 14.0+，legacy `v1.3.0` tag 的发布资产按其冻结源码为 universal、macOS 12.0+。构建不需要 `sudo`，只有安装/卸载驱动需要提权。

## 产品身份

| 项 | 值 |
|---|---|
| App 显示名 / bundle | `D3200 Bridge` / `D3200 Bridge.app` / `io.github.lionelsy.d3200bridge` |
| 一键安装包 | `D3200Bridge-Installer.pkg` |
| 驱动 bundle / bundle ID | `D3200Mic.driver` / `io.github.lionelsy.d3200mic.driver` |
| 驱动可执行文件 / 图标 | `D3200Mic` / `D3200Mic.icns` |
| 独立驱动包 | `D3200Mic-Driver.pkg` |
| 虚拟麦克风显示名 | `soundcore Work`（与蓝牙设备同名，但不是同一个东西） |

驱动 `CFBundleName` 是内部值 `D3200 Mic`，不是虚拟麦克风显示名。历史遗留驱动只按 **bundle 文件名 + `CFBundleIdentifier`** 判断：`soundcoreWork.driver` / `com.soundcore.work.driver` 与 `AnkerMic.driver` / `com.anker.ankermic.driver`；显示名、`CFBundleName` 与 UID 都不能作判据（当前驱动与最早一代显示名和 UID 相同）。公开树不含旧驱动 bundle，只保留 [driver/DEPRECATED.md](driver/DEPRECATED.md) 说明。

打包名与旧驱动清单统一来自 `packaging/product.env`；版本号从 `soundcore-manager/pubspec.yaml` 读取（可用 `VERSION` / `BUILD_NUMBER` 覆盖）。`dist/r4/`、`uninstall.sh`、`build-manifest.txt`、`SHA256SUMS` 是固定结构名。

## 构建

在仓库根目录执行，顺序固定为先驱动、再安装包：

```bash
./packaging/build-driver.sh              # dist/r4/D3200Mic.driver + dist/r4/D3200Mic-Driver.pkg
./packaging/build-installer.sh --build-app   # 重编 Flutter Release、重编/重嵌 helper 并打包
./packaging/build-engine.sh              # 仅构建/校验 Swift MLX pcm2text
```

- `build-driver.sh`：归档 `dist/` 旧产物，以 `xcodebuild` 构建 arm64-only、macOS 14.0 驱动，改名并写 `D3200Mic` 身份、复制 GPL `LICENSE` 与 `NOTICE`、ad-hoc 重签、校验架构/minos/名称，再 `pkgbuild` 出驱动包。
- `build-installer.sh`：预检驱动身份；`--build-app` 才执行一次 `flutter build macos --release`，否则复用已有 Release App（`APP_SRC` 可覆盖）。编译 arm64 桥接 `pcm2blackhole`，运行 `build-engine.sh` 并校验 `pcm2text` 与 `pcm2text-libs/{Cmlx.framework,libswiftCompatibilitySpan.dylib}` 的封闭 sidecar 契约（缺/多/旧标记一律 fail-closed），嵌入 helper 与 sidecar 并逐项 ad-hoc 签名，再用显式 `Release.entitlements` 重签 App，写入 manifest、安装说明、许可材料、`uninstall.sh` 与 `SHA256SUMS`，最后合成 pkg 并自检 payload，末尾自动跑 `verify-r4.sh --require-deployable`。任一步失败会移除 manifest/SHA256SUMS。
- 构建不下载模型权重；3 档 `mlx-community` safetensors 模型由用户按需下载，不进入仓库或安装包。App 与 helper/驱动必须同一次构建（父子绑定、`--parent-pid`、entitlements、顶层与一键包驱动二进制一致）。

## 产物

| 文件 | 说明 |
|---|---|
| `dist/D3200 Bridge.app` | Release App（arm64，内嵌 `pcm2blackhole`、`pcm2text` 与 `pcm2text-libs/`） |
| `dist/D3200Bridge-Installer.pkg` | 一键安装：驱动 + App（arm64-only、macOS 14.0+，pkg 未签名/未公证） |
| `dist/D3200Mic-Driver.pkg` | 只安装/修复驱动 |
| `dist/r4/D3200Mic.driver` | arm64 驱动 bundle（含 `Contents/Resources/LICENSE` 与 `NOTICE`） |
| `dist/r4/pcm2text` + `pcm2text-libs/` | 本地转写 helper 与固定两个 sidecar |
| `dist/uninstall.sh` / `INSTALL-NOTES.txt` | 卸载脚本（与 `packaging/uninstall.sh` 逐字节一致）/ 安装说明 |
| `dist/build-manifest.txt` / `SHA256SUMS` | 构建指纹与校验和（`checksums.sh write` 生成，不含自身） |

`dist/archive/<YYYYmmdd-HHMMSS>/` 是旧产物存档，不要双击。

## 校验与脚本

```bash
./packaging/verify-license.sh                  # 许可、声明与公开身份
./packaging/verify-r4.sh                       # 静态；缺产物 SKIP
./packaging/verify-r4.sh --require-artifacts   # dist/r4 驱动产物必须存在
./packaging/verify-r4.sh --check-present       # 存在的 dist 必须干净
./packaging/verify-r4.sh --require-deployable  # 完整 dist 可部署（安装前必跑）
./packaging/ci/check-deps-license.sh
./packaging/ci/run-packaging-tests.sh
./packaging/ci/run-shellcheck.sh [--require]
```

`--require-deployable` 校验 arm64-only / minos 14.0、`pcm2text` rpath/依赖/无 XKCP 符号、两个 sidecar、App entitlements 无 `get-task-allow`、安装包 Distribution 仅 arm64 与 macOS 14、顶层与一键驱动二进制一致、manifest 字段、`uninstall.sh` 一致与 `SHA256SUMS` 全部通过。`verify-r4.sh` 与脚本只读，不安装、不 sudo、不跑 Flutter。读取 plist 时只用 `plutil -extract` 的退出状态判定可读性。

核心脚本：`build-driver.sh`、`build-engine.sh`、`build-installer.sh`、`embed-debug-helper.sh`、`check-embedded-helper.sh`、`uninstall.sh`、`checksums.sh`、`verify-license.sh`、`verify-r4.sh`、`verify-publish-snapshot.sh`、`verify-offline.sh`、`product.env`、`driver-scripts/*`、`ci/check-deps-license.sh`、`ci/check-helper-arch.sh`、`ci/release-assets.sh`、`ci/run-packaging-tests.sh`、`ci/run-shellcheck.sh`。核心契约测试在 `packaging/tests/`（驱动身份、安装包 Distribution、版本一致性、许可覆盖、发布快照卫生）与 `packaging/ci/tests/`（发布工作流、依赖许可、helper 架构）。

`verify-offline.sh` 是无硬件全量离线门禁：许可、engine 测试、gen-l10n 新鲜度、analyze、全量 Flutter 测试（独立 `TMPDIR`/`HOME`）、debug 构建、RunnerTests、桥接编译与嵌入校验；详见 [../docs/contributing/verification.md](../docs/contributing/verification.md)。

## 部署机验收、soak 与回滚

- 部署只由操作者按 [../INSTALL.md](../INSTALL.md) 使用 pkg 安装，不要手工 `cp` 到 HAL 或跳过签名；安装/卸载脚本会按需重载 CoreAudio。驱动 UID 由设备名派生：从 `AnkerMic.driver` 升级会变 UID，必须重选系统输入/输出与 Typeless 麦克风；从 `soundcoreWork.driver` 升级 UID 不变但仍要确认默认输入。驱动三代表与判定规则见 [driver/DEPRECATED.md](driver/DEPRECATED.md)。
- 30 分钟 soak 是部署机手动步骤（`cd bridge && ./soak-30m.sh`）：先退出 App、确认终端有麦克风权限与 ffmpeg 速率选项，`--check` 通过后运行；只有 `RESULT: ACCEPTED` 算验收，`--duration < 1800` 是 smoke，`--force` 是 bench。参数、判定与故障排查见 [../bridge/README.md](../bridge/README.md)。
- 看门狗人工验收：按 [../bridge/README.md](../bridge/README.md) 的 readback watchdog 说明确认父进程退出后 2–4 s 内无残留 helper，并如实记录 `EPERM` 等受限环境结果；终端运行只证明代码路径。
- 回滚：重装上一版完整安装包，App 与内置 helper 必须配套；不要只回滚其中一半。默认输入失败时按 INSTALL 重新选择 `soundcore Work`，不要创建聚合设备。App 不随卸载删除；旧容器、旧 App 与旧收据需手动处理，见 INSTALL 的「升级与迁移」。

## 安装与卸载

安装：先退出旧 App，再用 pkg 安装；装完打开 `/Applications/D3200 Bridge.app`，授予蓝牙/麦克风（Wi-Fi 导出还需本地网络），系统输入与 Typeless 选择 `soundcore Work`。完整步骤与 Gatekeeper 放行见 [../INSTALL.md](../INSTALL.md)。

卸载驱动（仓库根目录；`dist/uninstall.sh` 内容与源码一致）：

```bash
sudo ./packaging/uninstall.sh            # 只删当前 D3200Mic.driver
sudo ./packaging/uninstall.sh --legacy   # 另删两个历史驱动（文件名 + bundle ID 精确匹配）
```

脚本先列出待删路径并要求输入 `yes`，ID 匹配才删；不删 `BlackHole2ch.driver` 与 App，只有实际删除才重载 CoreAudio。完全移除时再手动删除 App 容器与收据（见 INSTALL）。

## 署名与许可

App 与驱动 ad-hoc 签名（`codesign -dv` 为 `Signature=adhoc`），pkg 未签名、未公证，没有 Developer ID；首次打开被 Gatekeeper 拦截时按 INSTALL 放行，不要关闭 SIP/Gatekeeper。许可范围与 `THIRD-PARTY.md` / `LICENSES/` 一致：自有代码 MIT，上游 `soundcore-manager/` MIT，`blackhole-src/` 可构建代码与构建文件 GPL-3.0-only（上游文档与品牌素材不重新许可），图片与品牌素材不在本项目授权范围。详细合规声明以根 [../LICENSE](../LICENSE)、[../NOTICE](../NOTICE)、[../THIRD-PARTY.md](../THIRD-PARTY.md) 为准。
