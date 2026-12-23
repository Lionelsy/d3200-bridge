# THIRD-PARTY.md

本文件是仓库与 macOS 产物（App + 虚拟声卡驱动）的第三方组件许可索引。它记录组件、
版本、许可证、来源路径变量与修改状态，并说明 `NOTICES.Z` 的覆盖范围与已知例外。

- 生成日期：2026-12-22
- 适用基线：当前源码版本 `1.4.0+15`（准备中的发布 tag `v1.4.0`，尚未创建、尚未发布）对应
  本文件所述的 102 包全 OSI 依赖清单与 Swift MLX 本地转写引擎 `engine/`（其 SwiftPM 传递
  依赖与 vendored 组件见第 6.1 节）；既有已发布版本 `v1.3.0`（`1.3.0+14`，提交 `f3fab08`）
  的发布资产不含 `engine/` 或这些组件。更早的 `v1.2.1` tag（提交 `7488b42`）的安装包与
  源码归档仍按当时的依赖清单与许可说明（含历史旧依赖），不适用本文件当前清单。公开历史为
  单一根提交；
  首个公开版本记为 `1.1.5`。公开仓库：<https://github.com/lionelsy/d3200-bridge>（以实际
  发布 tag 为准）；Flutter 3.50.0 / Dart 3.14.0；引擎构建工具链 Xcode >= 26.4 / Swift >= 6.3
- 许可状态：已定稿。根 `LICENSE` 是 MIT 全文加适用范围说明，自有代码
  Copyright (c) 2026 Lionelsy；`soundcore-manager/` 上游代码为 MIT（Copyright (c)
  2026 Rocky Shi）；`blackhole-src/` 中可构建驱动的代码与构建文件为 GPL-3.0-only；
  图片与品牌素材不在本项目授权范围内。逐项说明见 `NOTICE`。
- 本文件不构成法律意见；正式发布前建议咨询律师。
- 本文件的原创编排与说明文字按根 `LICENSE` 的 MIT 条款授权；转载的第三方许可文本
  保留其原许可，不因收录而改变。

## 1. 来源路径变量与版本

本文件不记录本机绝对路径。可移植的来源变量如下：

| 变量 | 解析方式 | 本次解析结果 |
|---|---|---|
| `FLUTTER_ROOT` | `flutter --version --machine` 的 `flutterRoot` 字段 | Flutter 3.50.0 / Dart 3.14.0 |
| `PUB_CACHE` | `${PUB_CACHE:-$HOME/.pub-cache}` | pub.dev 包缓存根目录 |
| `OPUS_COPYING` | libopus 1.4 的 `COPYING` 文本；本仓库副本见 `LICENSES/libopus-COPYING.txt` | 已收录为 `LICENSES/libopus-COPYING.txt` |
| `ENGINE_BUILD` | `engine/.build`（`engine/build-helper.sh` 的本地缓存目录，不提交入库） | SwiftPM checkouts 与解压后的 `Cmlx.xcframework` |
| `XCODE_DEV_DIR` | `xcode-select -p` | Xcode 27.3（本机）；`libswiftCompatibilitySpan.dylib` 来源 |

依赖版本以 `soundcore-manager/pubspec.lock` 为准。完整 102 项依赖索引见
`LICENSES/pub-dependencies.tsv`（17 个直接依赖 + 85 个传递依赖，102 个唯一包名；
文件共 104 行 = 1 行注释 + 1 行表头 + 102 行数据）；该 TSV 逐项给出组件、版本、
直接/传递、许可证、来源、义务与备注。

原生引擎依赖索引见 `LICENSES/native-dependencies.tsv`（22 个组件：13 个 SwiftPM / 二进制
artifact 组件与 9 个 vendored 组件；文件共 24 行 = 1 行注释 + 1 行表头 + 22 行数据），
列格式与 `pub-dependencies.tsv` 相同，逐项给出组件、版本或类型、直接/传递、许可证、来源、
义务与备注；与第 6.1 节两个表格一致。

## 2. 组件总表

| 组件 | 版本 | 许可证 | 来源 | 是否修改 | 说明 |
|---|---|---|---|---|---|
| soundcore-manager（Flutter App） | 基于上游 `d296a1c` 的本地分支 | MIT（上游）+ 本地修改与新增的 MIT 声明（`LICENSE.local`，与根 MIT 一致） | 上游 `tacshi/Soundcore`；本地 `soundcore-manager/` | 是 | 上游全文见 `soundcore-manager/LICENSE`；本地修改声明见 `soundcore-manager/LICENSE.local` |
| BlackHole（虚拟声卡驱动源码） | 0.7.1（上游 `6008d29`） | GPL-3.0-only（`blackhole-src/` 中可构建驱动的代码与构建文件） | 上游 `ExistentialAudio/BlackHole`；本地 `blackhole-src/` | 是 | 修改声明见 `blackhole-src/BlackHole/BlackHole.c` 文件头与 `blackhole-src/NOTICE`；上游文档与图片不由本项目重新许可，不在本项目授权范围内 |
| flutter_opus | 1.0.4 | MIT | `$PUB_CACHE/hosted/pub.dev/flutter_opus-1.0.4/` | 否 | macOS 插件；链接预编译 `libopus.a` |
| libopus | 1.4 | BSD-3-Clause | Xiph.Org；经 flutter_opus 静态链接 | 否 | 完整 `COPYING`（含专利声明）见 `LICENSES/libopus-COPYING.txt` |
| Flutter SDK / Dart SDK | Flutter 3.50.0 / Dart 3.14.0 | BSD-3-Clause | `$FLUTTER_ROOT/LICENSE` | 否 | 见 `LICENSES/Flutter-SDK-LICENSE.txt`；`NOTICES.Z` 另有引擎聚合声明 |
| Material Icons（Google） | Flutter SDK 3.50.0 内置字体 | CC BY 4.0 | `$FLUTTER_ROOT/bin/cache/artifacts/material_fonts/MaterialIcons_LICENSE.txt` | 否 | 见 `LICENSES/MaterialIcons-LICENSE.txt` 与 `LICENSES/MaterialIcons-ATTRIBUTION.txt`；署名与许可链接见 `NOTICE` |
| Dart / Flutter pub 依赖（其余） | 按 `pubspec.lock` | BSD-3-Clause / MIT / Apache-2.0 等 | pub.dev（逐项见 TSV） | 否 | 102 项完整索引见 `LICENSES/pub-dependencies.tsv` |
| pcm2text（本地转写 helper） | Swift MLX 实现（仓库 `engine/` 源码；依赖锁定见 `engine/Package.resolved`） | MIT（根 `LICENSE`） | 本地 `engine/`；构建脚本 `engine/build-helper.sh` / `packaging/build-engine.sh` | 是（本项目自有） | 本地转写引擎 helper；自写 Swift HTTP/1.1 回环服务（`engine/Sources/pcm2text/HTTP.swift`），未使用第三方 HTTP 库；第三方依赖见下一行与第 6.1 节 |
| Swift MLX 引擎依赖（SwiftPM + vendored） | 12 个 SwiftPM 包（10 远程 + 2 本地）+ 1 个二进制 artifact（`Cmlx.xcframework` 0.33.1）+ 9 个 vendored 组件 | MIT / Apache-2.0 / BSD-3-Clause；XKCP 源码为 CC0/公有领域（非 OSI，未链接，符号数 0） | GitHub、mlx-community / Hugging Face、Apple Xcode 工具链；逐项见第 6.1 节 | 否（依赖按上游原文使用；本项目仅对 mlx-swift 应用构建补丁） | 逐项索引见 `LICENSES/native-dependencies.tsv`；许可文本见 `LICENSES/MIT-LICENSE.txt`、`LICENSES/Apache-2.0-LICENSE.txt`、`LICENSES/BSD-3-Clause-LICENSE.txt`、`LICENSES/Swift-Runtime-LICENSE.txt` 与各 NOTICE；模型权重不在此表 |
| Anker / soundcore 产品图、App 图标、驱动图标、BlackHole 素材与 Apple 截图 | — | 第三方版权/商标 | 上游导入 / 上游 BlackHole 素材 | 否 | 保留并注明权利；不在本项目的 MIT 或 GPL-3.0-only 授权范围内；见第 8 节 |

App 内原生 Swift 层直接使用系统框架 CoreBluetooth，不引入第三方 BLE 组件；实现位于
`macos/Runner/Ble/`。CoreBluetooth 是 macOS 系统框架，不属于第三方组件。

## 3. soundcore-manager（Flutter App）

- 上游：`tacshi/Soundcore`，Copyright (c) 2026 Rocky Shi，MIT License。
  `soundcore-manager/LICENSE` 是上游 MIT 全文，保持逐字节不变；副本见
  `LICENSES/MIT-Soundcore-Manager.txt`。
- 本地修改与新增：Copyright (c) 2026 Lionelsy，按 MIT 授权；
  `soundcore-manager/LICENSE.local` 是独立的 MIT 声明，与根 `LICENSE` 的 MIT 条款
  一致。该文件不替换、不修改上游 MIT 声明。
- 依赖：见第 5 节与 `LICENSES/pub-dependencies.tsv`。构建时 Flutter 会生成
  `NOTICES.Z`，但它不能覆盖 `bridge/`、`packaging/` 与驱动。

## 4. 虚拟声卡驱动（BlackHole 修改版）

- 上游：`ExistentialAudio/BlackHole` 0.7.1（上游快照 `6008d29`），
  Copyright (C) 2019 Existential Audio Inc.
- 许可：`blackhole-src/LICENSE` 第 1–9 行是 Existential Audio 的版权、官方二进制保留
  与名称/logo/包装设计/美术/商标保留声明；第 12 行起是 GPL-3.0-only 全文。
  `blackhole-src/` 中可构建驱动的代码与构建文件（`BlackHole/BlackHole.c`、`BlackHole/BlackHole.plist`、
  `BlackHole.xcodeproj` 工程与 workspace/scheme、`BlackHoleTests/main.c`、
  `Installer/` 与 `Uninstaller/` 下的脚本）按 GPL-3.0-only 授权；上游
  `CHANGELOG.md`、`VERSION`、`Installer/*.html`、`Images/*`、`BlackHole.icns`
  等文档、美术、截图与品牌素材不由本项目重新许可，按该 LICENSE 的保留声明与一般版权
  保留处理。`blackhole-src/README.md` 是本项目重写的驱动说明，不是上游 README，作为
  仓库文档按 MIT 授权。
- 修改：本地相对上游有多处修改，包括虚拟麦克风显示名 `soundcore Work`（与蓝牙设备同名
  但两者是不同对象）、plug-in bundle ID `io.github.lionelsy.d3200mic.driver`、关闭
  通道数名称格式、输入路径与输出 mute/volume 解耦，以及分布可见的图标、厂商名、Box 名
  常量替换为 `D3200Mic.icns`、`D3200 Mic` 与 `D3200 Mic Box`。修改人与日期声明见
  `blackhole-src/BlackHole/BlackHole.c` 文件头（`Modified 2026-12`，Copyright (c)
  2026 Lionelsy）；目录级修改声明见 `blackhole-src/NOTICE`。
- 构建与产物：`./packaging/build-driver.sh` 用 `xcodebuild`（Release，`ARCHS=arm64`、
  `MACOSX_DEPLOYMENT_TARGET=14.0`，仅 arm64、minos 14.0）构建 `blackhole-src/BlackHole.xcodeproj`
  的 `BlackHole` target，输出 `dist/r4/D3200Mic.driver` 与独立驱动包
  `dist/r4/D3200Mic-Driver.pkg`，ad-hoc 签名（`codesign --force --deep -s -`）。
  脚本只构建：不安装、不用 `sudo`、不写 `/Library/Audio/Plug-Ins/HAL/`、不重载
  `coreaudiod`。
- 驱动 bundle 内容：`Contents/MacOS/D3200Mic`、`Contents/Resources/D3200Mic.icns`、
  GPL 全文 `Contents/Resources/LICENSE` 与本修改声明 `Contents/Resources/NOTICE`；
  不含 `BlackHole.icns`、`README.md`、`CHANGELOG.md` 或 `VERSION`。对外分发驱动二进制
  时 `LICENSE` 与 `NOTICE` 缺一不可。
- 安装脚本：`packaging/driver-scripts/preinstall` 在安装前按 **bundle 文件名 + bundle
  ID** 清理历史遗留的 `soundcoreWork.driver`（`com.soundcore.work.driver`）与
  `AnkerMic.driver`（`com.anker.ankermic.driver`）；`postinstall` 让 `coreaudiod`
  重新加载。判断依据不是设备显示名——新的虚拟麦克风显示名与最早那代驱动同为
  `soundcore Work`。公开树只有 `packaging/driver/DEPRECATED.md` 说明这段历史，旧
  bundle 本身不随源码发布。
- 对应源码：`blackhole-src/` 含完整 C 源码与 Xcode 工程；驱动构建使用
  `packaging/build-driver.sh`，安装脚本为 `packaging/driver-scripts/preinstall` 与
  `postinstall`。以源码形式分发本仓库时，这些文件就是 GPLv3 §6 的 Corresponding
  Source。对外分发**驱动二进制**时，发布者必须在同一渠道提供上述源码与构建/安装脚本，
  或提供 GPLv3 §6 允许的书面 offer；并在 Release notes 中指向固定 tag。本仓库的
  GitHub Release 流程（`docs/RELEASING.md`）会在同一 Release 中提供固定 tag 的源码归档
  `D3200Bridge-<version>-source.tar.gz`、`LICENSE`、`NOTICE`、`THIRD-PARTY.md` 与
  `LICENSES.tar.gz`；源码分发本身不随附二进制。安装后核对步骤见
  `packaging/install-notes.txt` 第七节。

## 5. Dart / Flutter 依赖

### 5.1 直接依赖

以下 17 个直接依赖均有明确许可证；完整行（含版本、来源、义务与备注）见
`LICENSES/pub-dependencies.tsv`。

| 包 | 版本 | 许可证 |
|---|---|---|
| file_selector | 1.1.0 | BSD-3-Clause |
| flutter | 0.0.0（SDK） | BSD-3-Clause（Flutter SDK） |
| flutter_lints | 6.0.0 | BSD-3-Clause |
| flutter_localizations | 0.0.0（SDK） | BSD-3-Clause（Flutter SDK） |
| flutter_opus | 1.0.4 | MIT（wrapper）+ BSD-3-Clause（libopus 1.4） |
| flutter_test | 0.0.0（SDK） | BSD-3-Clause（Flutter SDK） |
| intl | 0.20.3 | BSD-3-Clause |
| just_audio | 0.10.6 | MIT（Android 端另含 Apache-2.0 ExoPlayer，不随 macOS 分发） |
| material_ui | 1.14.0 | BSD-3-Clause |
| path | 1.9.1 | BSD-3-Clause |
| path_provider | 2.1.6 | BSD-3-Clause |
| permission_handler | 13.1.1 | MIT |
| pointycastle | 4.0.0 | MIT（包级全文见 `LICENSES/pointycastle-4.0.0-LICENSE.txt`；scrypt 子组件另含 Apache-2.0） |
| provider | 6.1.6 | MIT |
| share_plus | 13.3.1 | BSD-3-Clause |
| url_launcher | 6.3.3 | BSD-3-Clause |
| web_socket_channel | 3.0.3 | BSD-3-Clause |

### 5.2 传递依赖与许可族

`LICENSES/pub-dependencies.tsv` 的 102 个唯一包名按许可证族统计：

| 许可证族 | 数量 |
|---|---|
| BSD-3-Clause | 79 |
| MIT | 17 |
| Apache-2.0 | 4 |
| BSD-3-Clause + Apache-2.0（file_selector_android 的 aFileChooser） | 1 |
| 聚合许可（引擎第三方声明） | 1 |

当前依赖树中的全部软件依赖均采用 OSI 认可的开源许可，不含自定义许可、非商业许可或来源许可限制的组件。
该句只陈述当前软件依赖树（`soundcore-manager/pubspec.lock`、`LICENSES/pub-dependencies.tsv`、
`LICENSES/native-dependencies.tsv` 与原生组件）；XKCP 是 swift-crypto 源码树内 vendored 的
CC0/公有领域组件，不在 OSI 名单，未链接进分发的 helper（符号数 0），不作为分发产物的软件
依赖；Material Icons 为 CC BY 4.0 字体素材，图片与品牌素材以及 `blackhole-src/` 中保留的
上游文档与素材不在该句范围内。依赖的许可族白名单由 `packaging/ci/check-deps-license.sh` 校验。

- **无 unknown / 空 license 行**：102 行全部有明确许可证值。以下多许可或例外行单独
  说明：
  - `file_selector_android`：BSD-3-Clause + Apache-2.0（内嵌 aFileChooser）；Android
    专用，不随 macOS 产物分发。
  - `flutter_opus`：MIT wrapper + BSD-3-Clause（libopus 1.4）；libopus 文本单独收录。
  - `pointycastle`：包级 MIT；`licenses/LICENSE-scrypt.txt` 为 Apache-2.0
    （Copyright Will Glozer），已收录为
    `LICENSES/pointycastle-4.0.0-LICENSE-scrypt.txt`，并在 `NOTICE` 与
    `LICENSES/pub-dependencies.tsv` 中署名；随包分发时一并保留。
  - `sky_engine`：Flutter 引擎聚合声明（含 Skia、zlib、ICU 等组件），不是单一包级
    LICENSE；以 Flutter SDK 根许可与 `NOTICES.Z` 为准。
- 仅 dev/test 的依赖（如 `fake_async`、`flutter_lints`、`test_api`、`leak_tracker*`
  等）不进入发布产物，但仍列入 TSV 以便完整索引。
- Android / iOS / Linux / Web / Windows 专用实现不随 macOS 产物分发；如果将来发布
  对应平台构建，需按 TSV 与各包 LICENSE 重新核对。

### 5.3 NOTICES.Z 的覆盖与例外

Flutter 构建在 App bundle 的 `flutter_assets` 下生成 `NOTICES.Z`，解压后是编译进 App
的 Dart/Flutter 包许可汇总。对 `NOTICES.Z` 的解压文本逐名核对：102 个依赖中 97 个有
独立包名行；以下 5 个没有独立包名行，但内容以其他方式覆盖：

| 包 | NOTICES.Z 中的覆盖方式 |
|---|---|
| `file_selector_android` | 以 “Copyright 2013 The Flutter Authors” + “aFileChooser” 多组件块出现 |
| `flutter_localizations` | Flutter SDK 包，无独立 LICENSE，按 SDK 根 LICENSE（BSD-3）处理 |
| `flutter_test` | Flutter SDK 包，无独立 LICENSE，按 SDK 根 LICENSE（BSD-3）处理 |
| `flutter_web_plugins` | Flutter SDK 包，无独立 LICENSE，按 SDK 根 LICENSE（BSD-3）处理 |
| `sky_engine` | 以组件名展开的引擎聚合许可（Skia/zlib/ICU 等），不是包名行 |

`NOTICES.Z` 不包含 `bridge/`、`packaging/`、驱动与 libopus 等非 Dart 组件，因此不能
作为本仓库的唯一 notices 文件。发布 App 时必须保留 `NOTICES.Z`，同时随包提供根
`LICENSE`、`NOTICE`、`THIRD-PARTY.md` 与 `LICENSES/`。

## 6. 原生 macOS 组件

以下组件通过 CocoaPods 或 Swift Package Manager 静态链接/嵌入 macOS App。
BLE 由 App 内原生 Swift 层直接使用系统框架 CoreBluetooth，不引入第三方 BLE 组件（实现位于
`macos/Runner/Ble/`；CoreBluetooth 为系统框架，不在本节表格内）：

| 组件 | 版本 | 许可证 | 来源 | 说明 |
|---|---|---|---|---|
| flutter_opus | 1.0.4 | MIT + BSD-3-Clause（libopus） | `$PUB_CACHE/.../flutter_opus-1.0.4/` | CocoaPods；链接 `macos/lib/libopus.a` |
| just_audio | 0.10.6 | MIT | `$PUB_CACHE/.../just_audio-0.10.6/` | macOS Swift/AVFoundation |
| audio_session | 0.2.4 | MIT | `$PUB_CACHE/.../audio_session-0.2.4/` | macOS 原生插件 |
| share_plus | 13.3.1 | BSD-3-Clause | `$PUB_CACHE/.../share_plus-13.3.1/` | macOS 原生插件 |
| url_launcher_macos | 3.2.5 | BSD-3-Clause | `$PUB_CACHE/.../url_launcher_macos-3.2.5/` | macOS 原生插件 |
| file_selector_macos | 0.9.5 | BSD-3-Clause | `$PUB_CACHE/.../file_selector_macos-0.9.5/` | macOS 原生插件 |
| path_provider_foundation | 2.6.0 | BSD-3-Clause | `$PUB_CACHE/.../path_provider_foundation-2.6.0/` | Dart FFI，经 objective_c |
| objective_c | 9.4.1 | BSD-3-Clause | `$PUB_CACHE/.../objective_c-9.4.1/` | NativeAssets 生成并内嵌 framework |
| FlutterMacOS | Flutter 3.50.0 | BSD-3-Clause | Flutter SDK `Flutter/ephemeral` | CocoaPods 本地 pod；按 SDK 根 LICENSE |

`bridge/` 下的 Swift 代码与本项目原创的 `macos/Runner/Ble/` 原生 Swift BLE 层按根
`LICENSE` 的 MIT 条款授权，不在本节第三方组件之列。

### 6.1 Swift MLX 本地转写引擎组件（SwiftPM 传递依赖与 vendored 组件）

`engine/` 下的 `pcm2text` 本地转写 helper 是本项目自有 Swift 代码，按根 `LICENSE` 的 MIT
条款授权，不属于第三方组件。其 HTTP/1.1 解析、回环监听与路由在
`engine/Sources/pcm2text/HTTP.swift`、`Server.swift` 等自写，**未使用任何第三方 HTTP 库**
（没有 cpp-httplib 等第三方 HTTP 组件），因此没有额外的 HTTP 许可条目。`pcm2text` 只监听
`127.0.0.1`，每次启动使用随机 token；二进制仅由 `engine/build-helper.sh`（由
`packaging/build-engine.sh` 调用）构建，不提交入库；不使用 CMake，也不调用 MetalToolchain。

引擎的第三方组件由 `engine/Package.resolved`（10 个远程 SwiftPM 包）、`engine/Package.swift`
的 2 个本地路径包与 `mlx-swift` 的 1 个二进制 artifact（`Cmlx.xcframework`，官方预编译）固定，
并包含随这些包 vendored 的第三方代码。全部组件（13 个 SwiftPM / artifact 组件 + 9 个
vendored 组件，共 22 项）的版本、提交/校验、来源、许可证、义务与备注见
`LICENSES/native-dependencies.tsv`（7 列），并与本节两个表格精确同步。
`packaging/ci/check-deps-license.sh` 解析 `engine/Package.resolved`、
`engine/Package.swift` 与 `engine/build-helper.sh` 的固定版本、提交与 SHA-256，校验本表与
TSV 的集合、版本、提交/位置与许可证一致；`--force-resolved-versions` 由
`engine/build-helper.sh` 强制使用入库的锁文件，避免浮动范围解析到新版本。

#### 6.1.1 SwiftPM 依赖（远程 pin、本地路径包与二进制 artifact）

| 组件 | 版本 | 提交 / 校验 | 仓库 / 来源 | 许可 | OSI |
|---|---|---|---|---|---|
| mlx-swift | 0.33.1 | 4838dd67987ffb10bfa75005cdf5f8766171d3e8 | https://github.com/ml-explore/mlx-swift.git（本地路径 `.build/mlx-swift`） | MIT | ✔ |
| mlx-audio-swift | v0.2.2 | ea001a1087a813abd1d73d7267fb9f807bddb319 | https://github.com/Neywa-Labs/mlx-audio-swift.git（本地路径 `.build/mlx-audio-swift`） | MIT | ✔ |
| swift-transformers | 1.4.0 | 402a8a1105f52038b0949d9596981fc9e32bed17 | https://github.com/huggingface/swift-transformers.git | Apache-2.0 | ✔ |
| swift-huggingface | 1.0.2 | 4937896c2202083ddeb7af4396ab6be909c5b572 | https://github.com/huggingface/swift-huggingface.git | Apache-2.0 | ✔ |
| swift-jinja | 3.4.0 | 6221a38fbf4719ef1b5cfe406eedf38d035edfde | https://github.com/huggingface/swift-jinja.git | Apache-2.0 | ✔ |
| swift-crypto | 4.5.2 | da9d28d69ebe3894b18376c8f2395c2f37b8448f | https://github.com/apple/swift-crypto.git | Apache-2.0 | ✔ |
| swift-asn1 | 1.8.1 | 298eca20ac3bff311aea140d21ee221f1cc04460 | https://github.com/apple/swift-asn1.git | Apache-2.0 | ✔ |
| swift-collections | 1.7.8 | c423e344e9d88520855da70b8e51c38624895e8b | https://github.com/apple/swift-collections.git | Apache-2.0 | ✔ |
| swift-numerics | 1.1.1 | 0c0290ff6b24942dadb83a929ffaaa1481df04a2 | https://github.com/apple/swift-numerics | Apache-2.0 | ✔ |
| EventSource | 1.6.1 | c3c9534a38895f13a6fd929ea18619c97f889631 | https://github.com/mattt/EventSource.git | MIT | ✔ |
| yyjson | 0.13.0 | 6447536015f3d600f3d65323b10976103b337ca7 | https://github.com/ibireme/yyjson.git | MIT | ✔ |
| zstd | 1.6.0 | 916e8e70b33317d469a41ee837e47317807815c8 | https://github.com/facebook/zstd.git | BSD-3-Clause | ✔ |
| Cmlx.xcframework | 0.33.1 | SHA-256 096f91a34e760cf1b255a9c9bcad4131f9a6b856bb2ea0b460ce353d4610531d | https://github.com/ml-explore/mlx-swift/releases/download/0.33.1/Cmlx.xcframework.zip（官方预编译 binaryTarget，本地缓存 `.build/Cmlx.xcframework`） | MIT + Apache-2.0 + BSD-3-Clause | ✔ |

#### 6.1.2 vendored 组件（源码内嵌或随工具链分发）

| 组件 | 版本 | 提交 / 校验 | 仓库 / 来源 | 许可 | OSI |
|---|---|---|---|---|---|
| MLX | 0.32.5 | v0.32.5 | https://github.com/ml-explore/mlx（编入 Cmlx.xcframework 0.33.1；Cmlx 头文件 `mlx-version.h` 记录 0.32.5） | MIT | ✔ |
| mlx-c | 663004b70284a9b0dae055bd7e6391224446d7d9 | 663004b70284a9b0dae055bd7e6391224446d7d9 | https://github.com/ml-explore/mlx-c（随 mlx-swift 0.33.1 编入 Cmlx.xcframework） | MIT | ✔ |
| fmt | 12.1.0 | tag 12.1.0 | 随 mlx-swift 0.33.1 vendored（Source/Cmlx/fmt，https://github.com/fmtlib/fmt） | MIT | ✔ |
| nlohmann/json | 3.11.3 | v3.11.3 | 随 mlx-swift 0.33.1 vendored（Source/Cmlx/json，https://github.com/nlohmann/json） | MIT | ✔ |
| metal-cpp | macOS15_iOS18-beta | metal-cpp_macOS15_iOS18-beta.zip | https://developer.apple.com/metal/cpp/（随 mlx-swift 0.33.1 vendored 于 Source/Cmlx/metal-cpp） | Apache-2.0 | ✔ |
| PocketFFT | vendored | vendored（mlx-swift ACKNOWLEDGMENTS.md） | 随 MLX / mlx-swift 编入 Cmlx.xcframework（mlx-swift ACKNOWLEDGMENTS.md；Copyright (C) 2010-2018 Max-Planck-Society） | BSD-3-Clause | ✔ |
| BoringSSL | 0226f30467f540a3f62ef48d453f93927da199b6 | 0226f30467f540a3f62ef48d453f93927da199b6 | https://boringssl.googlesource.com/boringssl（vendored 于 swift-crypto 4.5.2 Sources/CCryptoBoringSSL） | Apache-2.0 | ✔ |
| XKCP | 11297f5 | 11297f5 | https://github.com/XKCP/XKCP（vendored 于 swift-crypto 4.5.2 Sources/CXKCP/FIPS202-opt64） | CC0-1.0 | ✘（CC0 非 OSI；未链接；符号数 = 0） |
| libswiftCompatibilitySpan | Xcode toolchain | Swift 6.4.4（Xcode 27.3；构建时取活动工具链） | Xcode 工具链 usr/lib/swift-*/macosx/libswiftCompatibilitySpan.dylib（`engine/build-helper.sh` 复制并随包分发） | Apache-2.0 | ✔（含 Swift Runtime Library Exception） |

- 许可文本与 NOTICE：MIT 文本见 `LICENSES/MIT-LICENSE.txt`（合并列出 mlx-swift、
  mlx-audio-swift、MLX、mlx-c、{fmt}、nlohmann/json、EventSource、yyjson 的版权声明与标准
  MIT 许可，并附 {fmt} 可选例外）；Apache-2.0 文本与组件归属见
  `LICENSES/Apache-2.0-LICENSE.txt`；zstd 的 BSD-3-Clause 文本见
  `LICENSES/BSD-3-Clause-LICENSE.txt`；`swift-crypto` 与 `swift-asn1` 的 NOTICE 分别为
  `LICENSES/swift-crypto-NOTICE.txt`、`LICENSES/swift-asn1-NOTICE.txt`；mlx-swift 的第三方
  声明全文见 `LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt`。
- `PocketFFT` 实际编入 `Cmlx.xcframework`（符号可见 `pocketfft`），其 BSD-3-Clause 声明与
  版权信息收录在 `LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt`，并登记为附加 vendored 组件；
  `LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt` 同时保留 mlx-swift 上游 ACKNOWLEDGMENTS 的完整
  内容（包括本构建未编入的可选上游声明），其中 `metal-cpp`（Apache-2.0）与 `nlohmann json`
  （MIT）已在 vendored 表列出。
- BoringSSL：`swift-crypto` 4.5.2 在 `Sources/CCryptoBoringSSL` 内 vendored BoringSSL commit
  `0226f30467f540a3f62ef48d453f93927da199b6`；文件头为 Apache-2.0（Copyright 1995-2016
  The OpenSSL Project Authors），上游 `LICENSE` 另含 support code 的 Go 许可（不随
  libcrypto/libssl 编译）。在 Apple 平台 SwiftPM 构建中 `Crypto` 目标走 `CryptoKit` 路径，
  `CCryptoBoringSSL`/`CXKCP` 目标仅在非 Apple 平台启用；本 helper 未编入 BoringSSL C
  目标（swift-crypto 的 Crypto Swift 模块仍含源码级 `openSSLSafeCompare` 函数），不链接
  libcrypto/libssl。
- XKCP（`CXKCP`）：`swift-crypto` 4.5.2 在 `Sources/CXKCP/vendored-sources.txt` 内 vendored
  XKCP commit `11297f5`；多数文件为 CC0/公有领域（Keccak 团队放弃版权），`brg_endian.h`
  为 Brian Gladman 许可；CC0 不属于 OSI 批准名单（`opensource.org/api/license/cc0` → 404）。
  XKCP **未链接**进分发 helper 或 sidecar：`dist/r4/pcm2text` 的 `nm`/`strings` 中
  `XKCP|Keccak|Kangaroo|FIPS202` 符号/字符串数为 0；详见 `LICENSES/XKCP-NOTICE.txt` 与
  `packaging/ci/check-deps-license.sh` 的 XKCP 符号门禁（有 helper 产物时直接检查二进制；
  干净检出/CI 无产物时验证 `engine/build-helper.sh` 与 `packaging/verify-r4.sh` 的构建期
  符号断言和 `engine/Sources/pcm2text` 源码，不做静默跳过）。
- `libswiftCompatibilitySpan.dylib`：由 `engine/build-helper.sh` 从活动 Xcode 工具链
  `usr/lib/swift-*/macosx/` 复制，随 `pcm2text-libs/` 分发并 ad-hoc 重签；本地工具链
  （Xcode 27.3 / Swift 6.4.4）没有独立的 Swift LICENSE 文件，
  `LICENSES/Swift-Runtime-LICENSE.txt` 的归属与 Runtime Library Exception 文本逐字取自
  Xcode `Contents/Resources/Acknowledgments.pdf`（Rev. 06-08-2026，SHA-256
  `08d855918383e2b661381a593c0a7d1f4760a19b393b982d5ba11f930e1a81f1`），Apache-2.0 全文
  共用 `LICENSES/Apache-2.0-LICENSE.txt`；macOS 14/15 上运行期兼容性仍未真机验证。
- 上表与 `LICENSES/native-dependencies.tsv` 一致；`packaging/ci/check-deps-license.sh` 校验
  两者一致、7 列格式、许可族白名单（MIT/BSD-2-Clause/BSD-3-Clause/Apache-2.0/ISC 等 OSI
  认可族）、逐组件许可文本存在、每个 pin 的 identity/version/revision/location 与 Cmlx
  artifact 校验和，以及 XKCP 符号门禁。当前实现同时校验 `engine/Package.resolved`、
  `engine/Package.swift` 的本地路径包与 `engine/build-helper.sh` 的本地/二进制固定值。
- 本节仅登记 `engine/` 引擎组件；第 6 节中通过 CocoaPods/SPM 引入的 macOS 原生插件均对应
  `soundcore-manager/pubspec.lock` 中的 pub 包，已逐项登记在 `LICENSES/pub-dependencies.tsv`。

## 7. 可选 ASR 功能

App 保留可选的 ASR（语音转写）功能代码，支持内置本地引擎（独立 helper `pcm2text` + 用户按需下载的 OSI 模型，见 §7.1）、OpenAI 兼容、原生 `/inference` 与多家云端
服务商适配器（由使用者自行配置），属于可选功能；外部 ASR 服务不随 App 或驱动产物分发：

- 云端/外部 ASR 服务由使用者自行部署或配置；除内置本地 helper `pcm2text` 外，本仓库不内置云端 ASR 服务端或模型权重。
- `examples/asr-shims/` 提供不随安装包打包的可选示例（`mlx_whisper_shim.py` 与说明文档），
  按根 `LICENSE` 的 MIT 条款授权：`mlx_whisper_shim.py` 仅使用 Python 3 标准库并在转写时
  惰性调用使用者自行安装的第三方运行时，不内置模型、权重或运行时。mlx-whisper、whisper.cpp
  等第三方工具不在本仓库内，遵循各自许可。
- 该服务不参与 `PcmTap → pcm2blackhole → soundcore Work` 麦克风链路；它的监听地址、
  鉴权与 TLS 配置由使用者负责。不要把未加鉴权的明文服务暴露到公网或不可信局域网。

### 7.1 本地转写引擎与可选下载的模型权重

- **本地引擎**：`engine/` 的 `pcm2text` helper 是 Swift MLX 代码，按根 `LICENSE` 的 MIT
  条款授权；其 SwiftPM 传递依赖与 vendored 组件（`mlx-swift`、`mlx-audio-swift`、
  `swift-transformers`、`swift-huggingface`、`swift-jinja`、`swift-crypto`、`swift-asn1`、
  `swift-collections`、`swift-numerics`、`EventSource`、`yyjson`、`zstd`、
  `Cmlx.xcframework`、MLX、mlx-c、fmt、nlohmann/json、metal-cpp、PocketFFT、BoringSSL、
  XKCP（未链接）、`libswiftCompatibilitySpan`）逐项见第 6.1 节与
  `LICENSES/native-dependencies.tsv`。`pcm2text` 仅监听 `127.0.0.1`、每次启动使用随机
  token、不含第三方 HTTP 库；`Cmlx.xcframework` 由 `engine/build-helper.sh` 按固定 SHA-256
  下载校验（`096f91a34e760cf1b255a9c9bcad4131f9a6b856bb2ea0b460ce353d4610531d`），构建产物
  不提交进 git 仓库。
- **模型权重不进入仓库，也不随仓库捆绑**：git 仓库、源码归档与安装包均不包含模型权重文件
  （仓库中没有任何 `*.safetensors` 权重）。默认不下载权重，未启用本地引擎时不启动 helper；
  只有用户明确选择后，才会从配置的来源（`mlx-community` 仓库）下载开源模型目录到应用自己
  的沙箱容器，并按每个文件的固定字节数与 SHA-256 校验。
- 以下 5 档模型为**可选下载**，不属于已捆绑依赖，不计入 `LICENSES/pub-dependencies.tsv`
  或 `LICENSES/native-dependencies.tsv`；每档由 `TranscriptionModelCatalog`
  （`soundcore-manager/lib/platform/transcription_model_catalog.dart`）提供固定 revision
  与逐文件大小/SHA-256：

| 档位 / 模型（目录 id） | 来源仓库（`mlx-community/`）与固定 revision | 运行文件数 / 总体积 | 许可（目录记录） |
|---|---|---|---|
| 轻量 / 快速：`cohere-transcribe-2.0-nano-8bit` | `cohere-transcribe-2.0-nano-8bit` · `a672c2ff33b580749bd81473b4526a1a0b021e9f` | 11 文件 / 568,348,043 B | Apache-2.0 |
| 默认 zh / zh-en：`qwen3-asr-0.6b-8bit` | `Qwen3-ASR-0.6B-8bit` · `89e96d92ba34aca20b3e29fb10cc284097d1219f` | 9 文件 / 1,010,771,234 B | Apache-2.0 |
| 旗舰 zh / zh-en：`qwen3-asr-1.7b-8bit` | `Qwen3-ASR-1.7B-8bit` · `a8379a2e2f9e313c9292cdf1af4055ab56d50d55` | 9 文件 / 2,467,856,503 B | Apache-2.0 |
| 粤语 / 方言：`glm-asr-nano-2512-4bit` | `GLM-ASR-Nano-2512-4bit` · `35553fa5bebfcc3ece3ce7d47b98827cb0ac9eef` | 5 文件 / 1,288,403,898 B | MIT |
| 多语言：`whisper-large-v3-turbo-asr-8bit` | `whisper-large-v3-turbo-asr-8bit` · `f0fca477e0a885ef4a61088d6cbbc8fc25e53268` | 12 文件 / 868,345,830 B | MIT（上游权重 MIT；mlx 卡片未写许可） |

- 表格中“运行文件数 / 总体积”为仓库修订中运行所需文件（去掉 `.gitattributes`、`README.md`
  与 GLM 的 4 个作者 Python 脚本）；各文件均为 `*.safetensors` 权重与 JSON/tokenizer 配置，
  逐文件字节与 SHA-256 固定见应用模型目录。
- 上表许可列来自应用模型目录（`TranscriptionModel.license` 的 SPDX 标识）记录的上游仓库
  声明；本项目未对权重文件本身做独立的法律核验，也不对这些权重再许可。Whisper 档的上游
  权重为 MIT，但 `mlx-community` 模型卡未写许可，使用/再分发前仍应复核上游；如需把权重与
  产物一起分发，应自行复核对应仓库的许可条款。模型下载与权重的安全边界不改变第 5 节与
  第 10 节的依赖树口径。

## 8. 图片与品牌素材

以下素材保留在公开树中，未替换、未删除，但不在根许可的 MIT 或 `blackhole-src/` 的
GPL-3.0-only 授权范围内；权利归各自权利人，逐项说明见 `NOTICE` 的「图片与品牌素材」。

- **Anker / soundcore 产品图与图标**：`soundcore-manager/assets/product/` 的产品图、
  macOS AppIcon（`soundcore-manager/macos/Runner/Assets.xcassets/AppIcon.appiconset/`）
  与驱动图标 `blackhole-src/BlackHole/D3200Mic.icns`。上游仓库包含同一组素材不能证明
  Anker 授权；MIT 也不能覆盖 Anker 的版权/商标。
- **BlackHole 品牌素材与 Apple 截图**：`blackhole-src/Images/*`、
  `blackhole-src/BlackHole/BlackHole.icns`、`README.md`、`CHANGELOG.md`、
  `Installer/*.html` 中的名称/图片，受 `blackhole-src/LICENSE` 第 5、7–9 行的保留声明
  约束；`blackhole-src/Images/audio-midi-setup.png` 是 macOS Audio MIDI Setup 截图，
  不属于 BlackHole 品牌素材，但同样不是本项目原创、不在本项目授权范围内。

## 9. 可移植校验

`LICENSES/SHA256SUMS` 收录 `LICENSES/` 下除自身以外的全部文件，条目使用仓库相对
路径，便于在仓库根执行：

```bash
shasum -a 256 -c LICENSES/SHA256SUMS
```

逐字节来源校验（公开文件校验用 `PUB_CACHE` / `FLUTTER_ROOT`；SwiftPM 依赖的许可证与
NOTICE 在 `engine/build-helper.sh` 检出/解压后位于 `ENGINE_BUILD`）：

```bash
# 根 LICENSE 是 MIT 全文 + 范围说明，不含 GPL 正文。
head -n 1 LICENSE        # MIT License
cmp soundcore-manager/LICENSE LICENSES/MIT-Soundcore-Manager.txt
cmp blackhole-src/LICENSE LICENSES/GPL-3.0-BlackHole.txt
# blackhole-src/LICENSE 第 12 行起是 GPL-3.0-only 全文。
tail -n +12 blackhole-src/LICENSE | cmp - LICENSES/GPL-3.0.txt
# libopus 1.4 COPYING 已收录在 LICENSES/。如需与上游逐字节比对，先从
# 上游 libopus 1.4 源码发行包取得 opus-1.4.tar.gz，再执行：
cmp /path/to/opus-1.4/COPYING LICENSES/libopus-COPYING.txt
cmp "$PUB_CACHE/hosted/pub.dev/pointycastle-4.0.0/LICENSE" \
    LICENSES/pointycastle-4.0.0-LICENSE.txt
cmp "$PUB_CACHE/hosted/pub.dev/pointycastle-4.0.0/licenses/LICENSE-scrypt.txt" \
    LICENSES/pointycastle-4.0.0-LICENSE-scrypt.txt
cmp "$PUB_CACHE/hosted/pub.dev/flutter_opus-1.0.4/LICENSE" \
    LICENSES/flutter_opus-1.0.4-LICENSE.txt
cmp "$FLUTTER_ROOT/bin/cache/artifacts/material_fonts/MaterialIcons_LICENSE.txt" \
    LICENSES/MaterialIcons-LICENSE.txt
cmp "$FLUTTER_ROOT/LICENSE" LICENSES/Flutter-SDK-LICENSE.txt
# SwiftPM 依赖（Zstandard 许可原文；swift-crypto / swift-asn1 的 NOTICE；mlx-swift 的合并声明）：
cmp "$ENGINE_BUILD/spm/checkouts/zstd/LICENSE" LICENSES/BSD-3-Clause-LICENSE.txt
cmp "$ENGINE_BUILD/spm/checkouts/swift-crypto/NOTICE.txt" LICENSES/swift-crypto-NOTICE.txt
cmp "$ENGINE_BUILD/spm/checkouts/swift-asn1/NOTICE.txt" LICENSES/swift-asn1-NOTICE.txt
cmp "$ENGINE_BUILD/mlx-swift/ACKNOWLEDGMENTS.md" LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt
# LICENSES/Apache-2.0-LICENSE.txt 以 swift-crypto/LICENSE.txt 的 Apache-2.0 正文为底，
# 末尾追加组件归属说明；LICENSES/MIT-LICENSE.txt 合并 MIT 组件版权声明与标准 MIT 文本
# （并附 {fmt} 可选例外）；逐组件归属以 THIRD-PARTY.md §6.1 与 native-dependencies.tsv 为准。
# libswiftCompatibilitySpan 无独立 LICENSE 文件：许可文本取自 Xcode
# Contents/Resources/Acknowledgments.pdf 的 Swift 条目与 Runtime Library Exception。
```

`LICENSES/pub-dependencies.tsv` 的完整性可用以下方式核对（需 Python 3）：

```bash
python3 -I - <<'PY'
import csv, io
lines = [l for l in open('LICENSES/pub-dependencies.tsv', encoding='utf-8-sig').read().splitlines() if not l.startswith('#')]
rows = list(csv.DictReader(io.StringIO('\n'.join(lines)), delimiter='\t'))
assert len(rows) == 102, len(rows)
assert len({r['name'] for r in rows}) == 102
assert all(r['license'].strip() for r in rows)
print('OK: 102 unique dependencies, all with explicit license')
PY
```

`LICENSES/native-dependencies.tsv` 的完整性可用以下方式核对（需 Python 3）：

```bash
python3 -I - <<'PY'
import csv, io
lines = [l for l in open('LICENSES/native-dependencies.tsv', encoding='utf-8-sig').read().splitlines() if not l.startswith('#')]
rows = list(csv.DictReader(io.StringIO('\n'.join(lines)), delimiter='\t'))
assert len(rows) == 22, len(rows)
expected = {
    'mlx-swift', 'mlx-audio-swift', 'swift-transformers', 'swift-huggingface',
    'swift-jinja', 'swift-crypto', 'swift-asn1', 'swift-collections',
    'swift-numerics', 'EventSource', 'yyjson', 'zstd', 'Cmlx.xcframework',
    'MLX', 'mlx-c', 'fmt', 'nlohmann/json', 'metal-cpp', 'PocketFFT',
    'BoringSSL', 'XKCP', 'libswiftCompatibilitySpan',
}
assert {r['name'] for r in rows} == expected
assert all(r['version'].strip() and r['direct'].strip() and r['license'].strip() and r['origin'].strip() and r['obligations'].strip() and r['notes'].strip() for r in rows)
assert {r['license'] for r in rows} <= {'MIT', 'Apache-2.0', 'BSD-3-Clause', 'MIT + Apache-2.0 + BSD-3-Clause', 'CC0-1.0'}
print('OK: 22 native/SwiftPM dependencies')
PY
```

## 10. 许可与发布状态

- 根 `LICENSE` 已定稿：MIT 覆盖本项目自有代码与文档（Copyright (c) 2026 Lionelsy，
  另含 Portions Copyright (c) 2026 Rocky Shi），适用范围见该文件。
- `soundcore-manager/` 上游代码保持 MIT（Copyright (c) 2026 Rocky Shi，
  `soundcore-manager/LICENSE` 原样保留）；本地修改与新增按 `LICENSE.local` 的 MIT
  声明，与根许可一致。
- `blackhole-src/` 中可构建驱动的代码与构建文件按 GPL-3.0-only；该目录的上游文档与
  品牌素材不由本项目重新许可，图片与品牌素材不在本项目授权范围内。
- 当前依赖树中的全部软件依赖均采用 OSI 认可的开源许可，不含自定义许可、非商业许可或来源许可限制的组件。
该句只陈述当前软件依赖树（`soundcore-manager/pubspec.lock`、`LICENSES/pub-dependencies.tsv`、
`LICENSES/native-dependencies.tsv` 与原生组件）；XKCP 是 swift-crypto 源码树内 vendored 的
CC0/公有领域组件，不在 OSI 名单，未链接进分发的 helper（符号数 0），不作为分发产物的软件
依赖；Material Icons 为 CC BY 4.0 字体素材，图片与品牌素材以及 `blackhole-src/` 中保留的
上游文档与素材不在该句范围内。许可族白名单由
`packaging/ci/check-deps-license.sh` 校验（见 `CONTRIBUTING.md` §5 第 14 条）；依赖的
  具体许可与义务以本文件与 `LICENSES/` 为准；这不是本仓库可以代为判断的
  法律问题。
- 本地转写引擎（Swift MLX）的 SwiftPM 传递依赖与 vendored 组件按第 6.1 节登记；所有链接到
  helper 的第三方软件依赖均为 OSI 认可许可，许可全文与 NOTICE 收录于 `LICENSES/` 并登记在
  `LICENSES/native-dependencies.tsv`；XKCP 为 swift-crypto 源码树内 vendored 的 CC0/公有领域
  组件（非 OSI），未链接进 helper（符号数 0），不是分发产物依赖。`pcm2text` 的 HTTP 服务为
  自写 Swift 代码，未使用任何第三方 HTTP 库或组件。可选下载的模型权重不进入仓库、不随仓库
  捆绑，不改变上述依赖树口径（见第 7.1 节）。
- 本仓库的 GitHub Release 流程（`docs/RELEASING.md`）可提供未签名、未公证的预编译
  安装包与驱动包，并在同一 Release 附上固定 tag 源码归档、许可与第三方声明；该流程不
  改变许可边界。MIT App 与 GPL 驱动不链接，App 通过 CoreAudio 写虚拟设备；二者装进
  同一个 installer pkg 是否构成 GPLv3 的单一作品/聚合，需要律师确认。对外分发驱动
  二进制时必须同时提供对应源码与安装脚本，或提供 GPLv3 §6 允许的书面 offer。
- BlackHole 品牌条款、Anker/soundcore 商标与产品素材的再分发许可属于风险项：保留策略
  按 owner 决定执行；正式发布前建议律师复核。
- 以上均为事实与风险陈述，非法律意见。
