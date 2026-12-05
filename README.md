# D3200 Bridge — for soundcore Work（D3200）

把飞书版安克 AI 录音豆（蓝牙广播名 **`soundcore Work`**，型号 **D3200**）变成 macOS 上
可用的麦克风。录音豆经 BLE 连接到一个 Flutter 客户端，客户端把实时音频解码为
**48 kHz / 16-bit / 单声道 PCM**，通过本机回环 TCP 送到一个小的 Swift 桥接，桥接再写入
名为 **`soundcore Work`** 的虚拟声卡。Typeless 等应用把它当普通输入设备即可。

[English README](README.en.md) · [安装说明](INSTALL.md) · [部署与验收](DEPLOYMENT.md) ·
[贡献](CONTRIBUTING.md)

> **首发状态（2026-12-05）**：首个公开版本是 **1.1.5**（`soundcore-manager/pubspec.yaml`
> 为 `1.1.5+7`）。**首发只发源码，不提供预编译安装包，也不发布 Release 二进制资产**；
> 需要安装包时按 [INSTALL.md](INSTALL.md) 在本机构建。
> 仓库地址：<https://github.com/lionelsy/d3200-bridge>。
> 许可边界：自有代码 MIT；`blackhole-src/` 中可构建驱动的代码与构建文件为
> GPL-3.0-only，上游文档与品牌素材不重新许可；上游
> `soundcore-manager/` 代码保持 MIT。`flutter_blue_plus` 2.3.10 不是 OSI 开源许可，
> 本项目按非商业项目维护，详见下文与 [THIRD-PARTY.md](THIRD-PARTY.md)。

## 非官方声明

本项目是第三方、非官方项目，与 Anker Innovations、soundcore、飞书 / Lark 均无关联，
未获其背书、赞助或授权。设备协议来自社区逆向与上游开源项目；固件升级后协议可能失效。
「soundcore Work」「Anker」等名称仅用于说明兼容的设备与软件，权利归各自权利人。
本仓库不包含厂商固件、厂商私钥或官方 App 的代码。

**图片权利**：仓库保留的 App 图标、App 内产品图与驱动图标（`D3200Mic.icns`）呈现的是
Anker / soundcore 产品与品牌，权利归 Anker Innovations / soundcore 或其权利人；
`blackhole-src/Images/` 等目录含 BlackHole 品牌素材与 Apple 系统截图，权利归
Existential Audio Inc. 与 Apple。这些图片仅用于说明本项目兼容的硬件与界面，**不在本
项目的 MIT 或 GPL-3.0-only 许可授予范围内**；本项目未获授权再许可这些素材。除图片外的第三方
商标与产品名称同样归各自权利人；本仓库自有的文档与代码按 MIT 授权（见下文）。

## FlutterBluePlus 许可（非商业）

本项目的 BLE 客户端依赖 **`flutter_blue_plus` 2.3.10**，它使用 **FlutterBluePlus
License 1.5**，**不是 OSI 认证的开源许可**：

- 个人、非营利与经认证的教育机构免费；
- 任何营利使用（包括个人的商业使用、以及营利组织内的使用）都需要向权利人取得商业
  许可，且不得再许可；
- 该许可允许个人与非营利组织按许可条件分发源码或二进制，但这不是开源许可，也不能
  被当成 MIT / BSD 一类许可使用。

**本项目按非商业项目维护，不提供商业授权。** 如果你要在营利场景使用、分发或再发布
本项目，请先自行取得 FlutterBluePlus 的商业许可。完整条款与第三方组件清单见
[THIRD-PARTY.md](THIRD-PARTY.md) 与 [LICENSES/](LICENSES/)。

## 这是什么

- **一个 macOS App**：显示名 **D3200 Bridge**，bundle ID
  **`io.github.lionelsy.d3200bridge`**（`soundcore-manager/`，Flutter）。它扫描并连接
  录音豆、控制录音、管理本地录音库，并把实时音频镜像到本机端口。
- **一个虚拟声卡驱动**：bundle 文件 **`D3200Mic.driver`**，bundle ID
  **`io.github.lionelsy.d3200mic.driver`**，内部可执行文件 `D3200Mic`，图标
  `D3200Mic.icns`；设备**显示名是 `soundcore Work`**。它基于 BlackHole 0.7.1
  （GPL-3.0-only）源码修改并改名编译，安装到
  `/Library/Audio/Plug-Ins/HAL/`。
- **一个桥接进程**：`pcm2blackhole`（`bridge/`），App 内置并在启动时自动拉起，
  把 17890 端口的 PCM 写入虚拟声卡 `soundcore Work`，带队列闭环控制与断流恢复。

三者合起来，Typeless 等只认普通麦克风的应用就能直接使用录音豆。

## 两个同名的 soundcore Work

改名后有两样不同的东西都叫 `soundcore Work`，文档与排查时必须按上下文区分：

| 对象 | 名字 | 它是什么 | 在哪里看到 |
|---|---|---|---|
| **蓝牙设备** | `soundcore Work` | 录音豆自己广播的 BLE 名称；App 靠它发现并连接设备 | App 的设备页 / 蓝牙扫描列表 |
| **虚拟麦克风** | `soundcore Work` | `D3200Mic.driver` 提供的 HAL 音频设备；桥接把 PCM 写进它 | 系统「声音 → 输入」、Typeless 的麦克风列表 |

两者同名是刻意的，但它们没有从属关系：前者是硬件，后者是本机驱动。App 连不上录音豆
与虚拟麦克风是否存在无关；系统输入里看不到麦克风也与蓝牙连接无关。

## 产品身份

| 项 | 值 |
|---|---|
| App 显示名 | `D3200 Bridge` |
| App bundle ID | `io.github.lionelsy.d3200bridge` |
| 仓库 | <https://github.com/lionelsy/d3200-bridge> |
| 一键安装包 | `D3200Bridge-Installer.pkg` |
| 独立驱动包 | `D3200Mic-Driver.pkg` |
| 驱动 bundle | `D3200Mic.driver` |
| 驱动 bundle ID | `io.github.lionelsy.d3200mic.driver` |
| 驱动可执行文件 / 图标 | `D3200Mic` / `D3200Mic.icns` |
| 驱动 `CFBundleName` | `D3200 Mic`（内部值，不是虚拟麦克风的显示名） |
| 虚拟麦克风显示名 | `soundcore Work` |
| 蓝牙设备名 | `soundcore Work`（设备广播名，保持不变） |
| 版本 | `1.1.5+7`；首个公开版本记为 `1.1.5` |
| 版权 | Copyright (c) 2026 Lionelsy |
| 安全报告 | [GitHub Security Advisories](https://github.com/lionelsy/d3200-bridge/security/advisories/new) |

## 当前状态

- **首发只发源码。** 仓库包含构建所需的全部输入（`packaging/product.env`、驱动图标、
  根许可材料与测试夹具）；没有预编译安装包、`dist/` 产物或 Release 资产。构建与门禁
  需要在 macOS 构建机上按 [INSTALL.md](INSTALL.md) 执行。
- 源码可以在**没有真实录音豆**的 Mac 上完成构建；构建过程需要联网获取 Flutter / Dart
  依赖与 CocoaPods 依赖。
- 真机相关路径（BLE 配对与连接、电量、设备按键录音、自动删除、Wi-Fi 批量导出、
  30 分钟 soak）尚未在发布流程中逐项回归，**不能视为已验证**。
- 离线门禁脚本（`packaging/verify-offline.sh`）与单元测试在仓库内，便于贡献者自查。
  发布提交已在干净检出上通过发布签收门禁
  `packaging/verify-publish-snapshot.sh --head-only --strict-hygiene`（依赖解析、静态分析、
  全量测试、debug 构建、桥接编译、驱动与安装包构建）；真机相关门禁不在其中，见上一条。
- 本地基线是上游 `tacshi/Soundcore` 的 `d296a1c`。上游后续为 firmware 03.56+ 增加的
  绑定密钥认证**不在**本仓库中，与这类固件的兼容性未验证。

## 架构

```
录音豆 soundcore Work (D3200)          ← 蓝牙设备
        │  BLE（FlutterBluePlus）
        ▼
D3200 Bridge（macOS App，Flutter）
        │  实时 Opus 解码 → PCM 48 kHz / 16-bit / mono
        ▼
127.0.0.1:17890（仅本机回环 TCP）
        ▼
pcm2blackhole（App 内置 Swift 桥接，随 App 自动启动）
        ▼
soundcore Work（虚拟麦克风，D3200Mic.driver，改名的 BlackHole 0.7.1）  ← 音频设备
        ▼
Typeless 等应用
```

关键约束（不要改动）：

- 全链路固定 **48 kHz / PCM16 / 单声道**；设备实时流约 160 B / 20 ms。
- 蓝牙设备与虚拟麦克风都叫 **`soundcore Work`**；HAL 驱动 bundle 是
  **`D3200Mic.driver`**（bundle ID `io.github.lionelsy.d3200mic.driver`）。两者同名但
  不是同一个对象。
- 不使用聚合设备（Aggregate Device）；直接使用改名后的 HAL 驱动。
- 桥接按播放器真实播放位置做队列闭环控制：目标 120 ms，连续超过 320 ms 才丢弃陈旧
  积压并跳到实时边缘；readback watchdog 负责识别「引擎在跑但声卡没声」。
- App 对录音状态的通知节流为 150 ms，且必须有尾随补发；菜单栏快照保持 25 个顶层键。

## 功能

- **设备连接**：BLE 扫描、连接、解绑；设备电量和录音状态。
- **录音控制**：开始 / 暂停 / 继续 / 结束；菜单栏可直接开始录音、暂停、继续和结束。
- **实时麦克风**：录音进行中把解码后的 PCM 镜像到 `127.0.0.1:17890`，供桥接和可选的
  ASR 客户端各自读取。
- **内置桥接**：App 自动启动并监督 `pcm2blackhole`，崩溃自动重启，日志写入 App 容器。
- **断流恢复**：第二路输入流读回虚拟声卡内容；判定输出无声时自动重建播放引擎。
- **声场模式**：`远端` / `衣领` / `贴嘴` 三档软件 DSP（高通、AGC、噪声门、2 ms 前瞻限幅），
  可通过设置页或菜单栏热切换。
- **本地录音库**：浏览、播放、重命名、批量选择、分享、删除；支持搜索与排序。
- **Wi-Fi 批量导出**：连接设备 SoftAP 后按协议拉取并解密录音，导出为本地 `.opus`；
  解密或完整性校验失败会放弃本次导出，不会把密文写成可播放文件。
- **自动删除设备录音**：仅对 App 自己开始、自己结束且本地副本完整的实时会话生效；
  设备按键开始/停止、暂停、断连的录音一律保留（fail-closed）。
- **可选实时转写**：App 是纯客户端，只连接**用户自行配置或自建**的 OpenAI 兼容 ASR
  服务（本地或云端）；默认关闭，不配置时不影响麦克风链路。ASR 服务本身不在本仓库。
- **菜单栏模式**：App 以 `LSUIElement` 运行，关闭窗口只是隐藏，录音与桥接继续。

## 系统要求

**运行（目标机器）**

| 项 | 要求 |
|---|---|
| macOS | **12 及以上**（App、驱动和桥接的部署目标均为 12.0；macOS 12 的系统入口叫「系统偏好设置」，13+ 叫「系统设置」） |
| 架构 | Apple Silicon 与 Intel 均可（驱动与桥接为 universal） |
| 权限 | 安装/卸载驱动需要管理员密码；首次运行需要蓝牙、麦克风权限；Wi-Fi 导出需要本地网络权限 |
| 开发环境 | 使用已构建的 pkg 时不需要；首发不提供预构建包，只有一台 Mac 的用户必须同时充当构建机，安装下面的 Xcode 与 Flutter |

**构建（构建机）**

| 项 | 要求 |
|---|---|
| macOS | **13.5 及以上**（Xcode 15 的最低宿主；用更高版本 Xcode 时以 Apple 的要求为准） |
| Xcode | **15 或更新**（含 `xcodebuild` 与 Command Line Tools；Flutter 3.50 工具链的最低检查是 Xcode 15） |
| Flutter | **3.50.0 stable**；`pubspec.lock` 只要求 Flutter ≥3.47.0 / Dart ≥3.13.0，**3.47–3.49 未在本项目验证**。安装见 <https://docs.flutter.dev/get-started/install/macos>，用 `flutter --version` 核对 |
| 其他 | CocoaPods（`flutter build macos` 会触发 `pod install`）；`swiftc`、`pkgbuild`、`productbuild`、`codesign`；可选 `ffmpeg`（桥接自测） |
| 网络 | 首次构建需要访问 pub.dev 与 CocoaPods 源 |

运行只需要 macOS 12+ 与管理员权限（安装驱动）。**如果使用已构建的 pkg**，目标机不需要
开发环境；首发不提供公开 pkg，只有一台 Mac 的用户必须在本机安装 Xcode 15+、Flutter
3.50.0 与 CocoaPods，并按「从源码构建」操作。构建还需要网络访问 pub.dev 与 CocoaPods
源。**不支持 Windows / Linux**：本项目只提供 macOS 实现。

## 安装

首发**不提供**可下载的 `.pkg` 或 Release 资产，所以安装路径是：先按下一节在本机构建
安装包，再按 [INSTALL.md](INSTALL.md) 的「方式 A」安装。`dist/` 里的文件（如果本机
构建过）只是构建产物，不是发布包。

构建完成后，`D3200Bridge-Installer.pkg` 会同时安装 App 与驱动。安装与首次配置的
完整步骤、Gatekeeper 放行、卸载和迁移见 [INSTALL.md](INSTALL.md)。摘要：

1. 先退出菜单栏里正在运行的旧版本 App（旧进程可能占用 17890 或指向旧设备名）。
2. 运行 `sudo installer -pkg "D3200Bridge-Installer.pkg" -target /`，或在 Finder 里
   双击并输入管理员密码；未签名/未公证的包会被 Gatekeeper 拦截，按 INSTALL 的说明放行。
3. 打开 `D3200 Bridge`，允许**蓝牙**与**麦克风**权限；Wi-Fi 导出首次需要**本地网络**权限。
4. **系统设置（macOS 12 为系统偏好设置）→ 声音 → 输入**选择 **`soundcore Work`**（虚拟麦克风）。
5. Typeless 的麦克风选择 **`Auto-detect (soundcore Work)`** 或 **`soundcore Work`**；
   Typeless 自身也需要麦克风权限（部分版本还需要辅助功能权限）才能出字。

从第二代 `AnkerMic.driver` 升级的用户必须重新选择输入/输出与 Typeless 麦克风，原因见
[INSTALL.md 的「升级与迁移」](INSTALL.md#升级与迁移)。

## 从源码构建

在仓库根目录依次执行（构建本身不需要 `sudo`）：

```bash
./packaging/build-driver.sh
./packaging/build-installer.sh --build-app
```

公开树包含构建所需的全部输入：`packaging/product.env`、驱动图标
`blackhole-src/BlackHole/D3200Mic.icns`，以及根 `LICENSE`、`NOTICE`、
`THIRD-PARTY.md`、`LICENSES/`。打包脚本在缺少这些输入时会 fail-closed；源码树不需要
再打任何补丁，也不依赖未公开的历史文件。

- 第一条构建 universal 驱动，产物在 `dist/r4/`（`D3200Mic.driver` 与
  `D3200Mic-Driver.pkg`）。
- 第二条用 `--build-app` 先做一次 Flutter release 构建，再编译 universal 桥接、嵌入、
  重签 App，最后打包驱动与 App，输出到 `dist/`。
- **不要**先手动 `cd soundcore-manager && flutter build macos --release` 再跑
  `build-installer.sh`：`--build-app` 会重新构建一次，而手动 `flutter build` 不会重嵌
  helper，容易得到「新 helper + 旧 App」或重复构建。
- 末尾会自动运行 `packaging/verify-r4.sh --require-deployable`；失败时这份 `dist/`
  不可安装。

细节与卸载见 [INSTALL.md](INSTALL.md)，打包脚本说明见 [packaging/README.md](packaging/README.md)。

## 使用

1. 给录音豆开机/唤醒，确认它没有连在手机上；关闭手机蓝牙（或至少关闭飞书），避免
   录音豆被手机占用。设备不在可发现状态时，App 扫描不到它。
2. 打开 App，在「设备」页扫描并连接 `soundcore Work`（蓝牙设备）。
3. 在 App 里点录音，或按录音豆上的按键开始录音。只有设备处于录音状态时才会推送实时流。
4. 对录音豆说话，Typeless 应开始出字。若 Typeless 没反应，先确认系统输入和 Typeless
   麦克风都选了 `soundcore Work`（虚拟麦克风），再确认 Typeless 有麦克风权限。
5. 结束后可在 App 的本地录音库里播放、重命名或分享；「用完删除设备录音」默认开启时，
   满足完整性判据的本次会话会从设备删除。Wi-Fi 批量导出还需要 macOS 的「本地网络」
   权限，首次导出时按系统提示允许。

## 已知限制

- **端到端有约 1–1.5 s 固有延迟**：来自设备固件 / BLE 流水线，桥接无法消除。说完稍等
  再按结束键，或改用设备录音后转写。
- **不要使用聚合设备**：把只含虚拟声卡的聚合设备设为默认输入会让环回静音；请直接使用
  `soundcore Work`（虚拟麦克风）。
- **虚拟麦克风与蓝牙设备同名**：两者都叫 `soundcore Work`，排查时先确认你操作的是系统
  输入里的音频设备，还是蓝牙扫描列表里的硬件。
- **本机回环端口无鉴权**：App 启动时就会监听（bind）`127.0.0.1:17890`（与是否连接设备
  无关），但只有设备处于录音状态时才会有 PCM 数据；空闲时连接不会收到音频。同机其它
  进程可以连接并读取录音期间的 PCM。这是本机威胁模型的一部分，详见
  [SECURITY.md](SECURITY.md)。
- **pkg 未签名、未公证**：App 与驱动为 ad-hoc 签名，首次打开会被 Gatekeeper 提示；
  没有 Developer ID 无法消除该提示，但可右键 pkg/App → **打开**（或到「安全性与隐私
  （macOS 12）/ 隐私与安全性（macOS 13+）」点 **仍要打开**）放行本次安装。
- **实时流只存在于录音状态**：设备不在录音时 17890 端口没有数据，不代表桥接损坏。
- **不要与官方 BlackHole 混用**：`BlackHole2ch.driver` 可以与本项目的驱动共存，但系统
  输入与 Typeless 不要选错设备，也不要建聚合设备。
- **固件兼容性未穷举**：协议在固件升级后可能变化；当前基线不含 firmware 03.56+ 的绑定
  密钥认证。
- **依赖许可限制**：`flutter_blue_plus` 2.3.10 对营利使用要求商业许可，且禁止再许可；
  本项目不改变该限制，也不提供商业授权。
- **仅 macOS**：没有 Windows 或 Linux 实现；桥接依赖 CoreAudio / AVFoundation，驱动是
  macOS HAL 插件。

## 术语

| 术语 | 在本文档里的意思 |
|---|---|
| **PCM** | 未压缩的音频采样。本项目固定 48 kHz、16-bit、单声道、小端。 |
| **helper / 桥接** | `pcm2blackhole` 进程：把 17890 的 PCM 写入虚拟麦克风 `soundcore Work`。它由 App 启动并监督。 |
| **engine / TCP / readback 三轴** | 桥接健康的三条独立证据：播放引擎在跑、已连上 17890、第二路输入流能从声卡读回声音。三轴全绿才显示「正常」。 |
| **readback watchdog** | 第二路输入流读回虚拟声卡内容；发现「引擎在跑但没声」时自动重建引擎。 |
| **fail-closed** | 无法确认安全/完整时选择「不删除、不继续、不输出」，而不是猜测放行。例如自动删除设备录音只删能证明归属和本地副本完整的 take。 |
| **take** | 设备端的一次录音文件及其归属/完整性元数据；同一 `fileId` 可能对应多次 take。 |
| **SoftAP** | 录音豆自己开的热点。App 连接它做 Wi-Fi 批量导出；SSID/密码由设备时间戳派生。 |
| **HAL / 虚拟声卡** | macOS 的音频驱动层。本项目安装的 `D3200Mic.driver` 在系统里显示为 `soundcore Work`。 |
| **聚合设备（Aggregate Device）** | macOS 把多个音频设备组合成一个的逻辑设备。本项目明确不使用；它会让环回静音。 |
| **AGC / 噪声门 / 2 ms 前瞻限幅** | 桥接的软件 DSP：自动增益、低于阈值的底噪压掉、用 2 ms 未来样本防止削波。只影响虚拟麦克风输出。 |

## 可选：实时转写

App 的「实时转写」是可选功能，默认关闭：

- App 只作为客户端连接**用户自行配置或自建**的 OpenAI 兼容 ASR 服务（本地或云端），
  不安装模型、不启动本地 ASR 运行时、不下载权重。
- **ASR 服务的实现与部署材料不在本仓库中**；本仓库只保留 App 侧的客户端功能代码。
  它是可选功能，不是麦克风链路的必需部分。
- 在 App 设置页填写服务根地址（不要带 `/v1`）、模型与语言，保存后按需开启。
- 使用云端 ASR 时音频会离开本机，受服务商条款约束；只用 `soundcore Work` 虚拟麦克风
  + Typeless 时，音频只在本机回环内流动。

## 目录结构

| 路径 | 说明 |
|---|---|
| `soundcore-manager/` | Flutter macOS App：BLE、录音、PCM 镜像、本地库、可选 ASR 客户端 |
| `bridge/` | Swift 桥接 `pcm2blackhole`（App 内置；也可独立调试） |
| `blackhole-src/` | 虚拟声卡源码（BlackHole 0.7.1 的修改版；可构建驱动的代码与构建文件按 GPL-3.0-only 授权） |
| `packaging/` | 驱动、App、安装包的构建脚本，校验、卸载与离线门禁 |
| `docs/` | 补充说明、设计规格与验证门禁 |

`dist/` 是本机构建产物目录，不随仓库跟踪；首发不提供其中的任何二进制。

## 文档

- [INSTALL.md](INSTALL.md)：安装、从源码构建、首次配置、升级与迁移、卸载、常见问题。
- [DEPLOYMENT.md](DEPLOYMENT.md)：部署机验收、30 分钟 soak、看门狗验收与回滚。
- [bridge/README.md](bridge/README.md)：桥接原理、调试与自测。
- [packaging/README.md](packaging/README.md)：打包、校验与安装包结构。
- [soundcore-manager/README.md](soundcore-manager/README.md)：App 的结构、构建与测试。
- [docs/audio-input-independence.md](docs/audio-input-independence.md)：虚拟声卡输入与
  输出静音/音量解耦的根因与验证状态。
- [docs/contributing/verification.md](docs/contributing/verification.md)：各门禁覆盖
  什么、什么才算通过、什么必须记为 blocked。
- [docs/ui/design-technical-spec.md](docs/ui/design-technical-spec.md)：菜单栏、多选与
  分阶段实施的交互与技术规格。
- [docs/ui/design-visual-spec.md](docs/ui/design-visual-spec.md)：音频工作台的视觉设计
  规格。
- [CONTRIBUTING.md](CONTRIBUTING.md)：开发约定、硬性技术约束与验证要求。
- [SECURITY.md](SECURITY.md)：威胁模型、漏洞报告渠道与已知风险。

## 贡献

欢迎 issue 与 pull request。提交前请：

1. 阅读 [CONTRIBUTING.md](CONTRIBUTING.md) 与
   [docs/contributing/verification.md](docs/contributing/verification.md)。
2. 保持音频链路为 48 kHz / PCM16 / 单声道；保持蓝牙设备与虚拟麦克风都叫
   `soundcore Work`，驱动身份只按 bundle 文件名与 bundle ID 判断。
3. 至少运行相关的 `flutter analyze` 与定向 `flutter test`；涉及桥接时说明验证方式。
4. 不要在 PR 中提交构建产物、真实录音、密钥或厂商固件。

## 安全

漏洞与隐私问题请按 [SECURITY.md](SECURITY.md) 的方式，通过
[GitHub Security Advisories](https://github.com/lionelsy/d3200-bridge/security/advisories/new)
私下报告，不要先公开 issue。威胁模型与已知风险（本机 17890 回环、可选云端 ASR、
SoftAP 导出）见该文件。

## 许可证与第三方内容

- **自有代码采用 MIT**：`bridge/`、`packaging/`、文档，以及 `soundcore-manager/` 的
  本地修改与新增部分，版权为 **Copyright (c) 2026 Lionelsy**。根 [LICENSE](LICENSE)
  是 MIT 全文加适用范围说明；[NOTICE](NOTICE) 记录归因、图片权利与排除项。
- **`blackhole-src/` 中可构建驱动的代码与构建文件按 GPL-3.0-only 授权**：它是
  BlackHole 0.7.1 的修改版；GPL 范围包括 `BlackHole/` 下的 C 源码与 plist、
  Xcode 工程及其 workspace/scheme、`BlackHoleTests/`、`Installer/` 与
  `Uninstaller/` 下的安装/卸载脚本，并带修改声明；完整许可见
  [blackhole-src/LICENSE](blackhole-src/LICENSE)。该目录中的上游文档与品牌素材
  （如 `CHANGELOG.md`、`VERSION`、`Images/`、`BlackHole.icns`）不由本项目重新许可，
  权利归各自权利人。
- **`blackhole-src/README.md`** 是本项目重写的驱动说明，不是上游 README，作为仓库
  文档按 MIT 授权。
- **`soundcore-manager/` 上游代码保持 MIT**：来自
  [tacshi/Soundcore](https://github.com/tacshi/Soundcore)
  （Copyright (c) 2026 Rocky Shi）；上游版权与许可全文原样保留在
  [soundcore-manager/LICENSE](soundcore-manager/LICENSE)。
- **图片不在本项目许可授予范围内**：App 图标、App 内产品图与驱动图标呈现
  Anker / soundcore 产品与品牌；`blackhole-src/Images/` 含 BlackHole 品牌素材与 Apple
  系统截图。权利归各自权利人，本项目未获授权再许可。
- **FlutterBluePlus 2.3.10**：FlutterBluePlus License 1.5（非 OSI）。个人、非营利与
  经认证的教育机构免费；任何营利使用（含个人商业使用）需要商业许可，且禁止再许可。
  本项目按非商业项目维护。
- **其余第三方组件**：libopus（BSD-3-Clause）、Flutter/Dart（BSD-3-Clause）、
  Material Icons（Google，CC BY 4.0，署名与许可链接见 [NOTICE](NOTICE)）、
  pointycastle / scrypt（MIT + Apache-2.0）等依赖的完整声明见
  [THIRD-PARTY.md](THIRD-PARTY.md) 与 [LICENSES/](LICENSES/)。
- **分发驱动二进制时**：按 GPL-3.0-only 随包提供对应源码或书面 offer，见
  [THIRD-PARTY.md](THIRD-PARTY.md) 的 GPL 章节。首发只发源码，不涉及驱动二进制的对外
  分发。

以上是事实与许可范围说明，不构成法律意见；对外分发前建议咨询律师。

## 上游与致谢

- [tacshi/Soundcore](https://github.com/tacshi/Soundcore)：上游的 Flutter 客户端与协议笔记
  （MIT）。本仓库的 `soundcore-manager/` 是其衍生作品。
- [ExistentialAudio/BlackHole](https://github.com/ExistentialAudio/BlackHole)：HAL 虚拟
  声卡（GPL-3.0-only）。
- 以及 Flutter、Dart、FlutterBluePlus、just_audio、flutter_opus 等第三方依赖的作者。
