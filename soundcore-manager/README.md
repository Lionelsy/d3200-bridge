# soundcore-manager：macOS App

本目录是项目里的 Flutter macOS 客户端（产品显示名 **D3200 Bridge**，bundle ID
`io.github.lionelsy.d3200bridge`）：BLE 连接 `soundcore Work`（D3200）、控制录音、
把实时音频镜像到本机回环端口、管理本地录音库，并监督内置的 Swift 桥接；可选本地转写
helper `pcm2text` 按需启动，模型权重不随仓库或安装包分发。

本项目是第三方、非官方项目，与 Anker Innovations、soundcore 及字节跳动 / 飞书（Lark）没有隶属、赞助、授权或背书关系。
完整说明见根目录 **[README.md](../README.md)**，安装、Gatekeeper 放行与卸载见 **[INSTALL.md](../INSTALL.md)**，从源码构建见 **[docs/install-from-source.md](../docs/install-from-source.md)**，公开文档索引见 **[docs/README.md](../docs/README.md)**。
发布构建会把本目录的 App 安装为 `D3200 Bridge.app`（`APP_NAME` 来自仓库根的
`packaging/product.env`）。

## 在本项目中的角色

```
soundcore Work --BLE--> 本 App --PCM 48 kHz/16-bit/mono--> 127.0.0.1:17890
    --> pcm2blackhole（App 内置，自动启动）--> soundcore Work（虚拟麦克风）--> Typeless

可选转写：127.0.0.1:17890 的另一条回环客户端（App 内 ASR）
    --> pcm2text（本地引擎，默认不启动，用户按需下载模型）或用户配置的 ASR 服务
```

蓝牙设备与虚拟麦克风都叫 `soundcore Work`：前者是录音豆广播的硬件名，后者是
`D3200Mic.driver` 提供的音频设备。两者同名但无关；本 App 只负责蓝牙设备与 PCM 镜像，
虚拟麦克风由驱动提供。

- `lib/audio/pcm_tap.dart`：监听 `127.0.0.1:17890`，把每帧实时 Opus 解码出的 PCM16
  （48 kHz、单声道、小端）广播给本机客户端；同目录还有实时电平、声场配置与 Ogg/WAV 转换。
- `lib/ble/`：扫描广播解析、GATT 请求、实时流与离线文件拉取；通过 `BleTransport` 端口访问
  平台能力（生产实现 `MethodChannelBleTransport`，测试注入假实现），平台实现位于
  `macos/Runner/Ble/`。
- `lib/platform/bridge_service.dart`：启动并监督 `Contents/Resources/pcm2blackhole`，
  崩溃自动重启；日志写入 App 容器的 `Library/Logs/soundcore-bridge.log`（串行写入，超 1 MB
  轮转到 `.log.1`）。
- `lib/platform/bridge_health.dart`：把 helper 日志归并为 engine / TCP / readback 三轴
  健康状态（回读轴含空闲休眠态 `idle`，空闲时显示「正常（空闲）」且仍视为端到端就绪）。
- `lib/platform/transcription_engine_service.dart`：按需启动并监督
  `Contents/Resources/pcm2text`（arm64 / macOS 14.0+ 的 Swift MLX helper，随包
  `Contents/Resources/pcm2text-libs/{Cmlx.framework,libswiftCompatibilitySpan.dylib}`；
  `--parent-pid`、`--host 127.0.0.1`、`--port 0`、`--token-stdin`、`--model <模型目录>`、
  `--language`、`--idle-timeout`，可选 `--max-seconds`；热词 / 上下文仅对 Qwen3-ASR 在每次请求以
  multipart `context` 发送（UTF-8 上限 2048 字节），不进入启动参数，修改热词不重启 helper；每次启动生成随机 token
  经 stdin 以 `--token-stdin` 传入，不出现在进程参数），解析 stderr 生命周期标记并只暴露
  回环端点；`lib/platform/transcription_model_catalog.dart` 是 3 档 OSI 许可
  `mlx-community` MLX safetensors 模型目录的纯数据目录（约 0.87–2.47 GB），
  `lib/platform/transcription_model_store.dart` 负责按需下载多文件模型到
  `transcription-models/<modelId>/model/`、固定 `.staging/<相对路径>.part` 续传（取消 / 瞬时失败保留，`refresh()` 上报已暂存字节）、逐文件
  字节数 / SHA-256 校验、整体原子提交与 `manifest.json`（schema 2 /
  `catalogVersion=2`）；`lib/platform/model_transfer.dart` 是原生 `soundcore/modelTransfer`
  通道封装（可用空间、系统代理与防休眠活动）。
- `lib/platform/main_window_visibility.dart`：`soundcore/window` 的原生主窗口可见性窄信号
  （`mainWindowVisible` 查询与 `windowVisibilityChanged` 推送），供主窗口提醒横幅判断窗口
  是否真的可见；`lib/platform/system_notification.dart` 管理应用内提醒与只读事件流。
- `lib/state/recorder_controller.dart`：录音状态机、实时流、本地镜像、自动删除判定、
  Wi-Fi 导出与断点续传控制。
- `lib/ui/`：首页 / 录音库、设备、本地录音库、设置、详情、导航与菜单栏快照；其中
  `lib/ui/home/` 承载工作台头部、可拖拽分栏、提醒横幅与活动录音条计时。

## 平台

- **只维护 macOS**（部署目标 14.0、arm64-only，产品名 `D3200 Bridge`）。
- 上游移动端工程不在本仓库中，也不在支持范围内。

## 目录

```
lib/
├── audio/       # PcmTap、Opus→PCM、声场 DSP 配置
├── ble/         # 扫描广播、GATT、实时流、离线文件拉取
├── crypto/      # 设备端 ECDH / AES 会话加解密
├── platform/    # 桥接/本地转写监督与健康、模型目录与下载、主窗口可见性、应用内提醒、默认输入与 ASR、菜单栏、启动时间线
├── protocol/    # 帧格式、命令字、数据模型
├── state/       # Provider 状态：设备、录音、本地库、设置、take 身份
├── theme/       # 主题与配色
├── ui/          # 首页（home/）、设备、本地库、设置、详情页面与组件
└── wifi/        # SoftAP 连接与批量导出

macos/
└── Runner/
    └── Ble/     # 原生 BLE 层：BleChannel、BleCentralService、CoreBluetoothRadio
```

`macos/Runner/Ble/` 是 App 内原生 Swift BLE 层：`BleChannel` 注册 MethodChannel
`soundcore/ble` 与通知 EventChannel `soundcore/ble/notifications`，`BleCentralService`
维护扫描、连接、待决请求与写入状态机，`CoreBluetoothRadio` 直接使用系统框架 CoreBluetooth
（`CBCentralManager` / `CBPeripheral`），不引入第三方 BLE 组件。Dart 侧通过 `BleTransport`
端口访问该层，不直接依赖平台通道。原生 Swift 测试（`macos/RunnerTests/` 的
`BleCentralTypesTests`、`BleCentralServiceTests`、`BleChannelTests`）使用假 radio 与假消息
网关覆盖纯逻辑、状态机与通道契约，不创建真实 CoreBluetooth 对象；BLE 配对、连接与设备按键
录音等硬件行为仍需真机验证，尚未标记为已验证。

## 构建与运行

只调试 App（不生成安装包）：

```bash
cd soundcore-manager
flutter pub get
flutter build macos --debug
# 产物：build/macos/Build/Products/Debug/D3200 Bridge.app
open "build/macos/Build/Products/Debug/D3200 Bridge.app"
```

> `scripts/debug-mac.sh` 已使用 `D3200 Bridge.app`（`APP_NAME="D3200 Bridge"`），
> 干净构建后 `--open` 可以直接打开调试包。更早的旧名 App（例如
> `Soundcore Manager.app` 与 `安克录音豆.app`）不在本仓库中，也不要启动本机残留的旧
> 构建，避免与新 App 争用 17890 端口。

> 单独 `flutter build` **不会**重编/重嵌 `Contents/Resources/pcm2blackhole` 与
> `Contents/Resources/pcm2text`（以及固定的 `Contents/Resources/pcm2text-libs/` 两个 sidecar）；
> 发布或验收必须从仓库根目录走 `packaging/build-installer.sh --build-app`，它会重编、重嵌并重签。
> 从源码构建与打包见 [docs/install-from-source.md](../docs/install-from-source.md)；安装与卸载见 [INSTALL.md](../INSTALL.md)；升级与迁移见 [INSTALL.md](../INSTALL.md#升级与迁移)。

## 测试

```bash
cd soundcore-manager
flutter test
```

测试覆盖协议帧编解码、设备加解密、PCM tap、桥接参数与三轴健康（含回读空闲态）、录音状态机、
自动删除判据与 take 身份、本地库与 ASR 客户端契约、本地转写 helper 监督 / 模型目录 / 模型
商店边界、Wi-Fi 导出与续传竞态、实时电平与试音自检、应用内提醒与主窗口横幅的原生可见性、
默认输入守卫、主题令牌、响应式布局与无障碍/键盘交互等。仓库另有离线门禁
`packaging/verify.sh`（静态模式）与 `.github/workflows/ci.yml` 的 `flutter` job，会跑静态分析与全量测试；本目录的
文档整理没有代替它执行。门禁口径见
[../docs/contributing/verification.md](../docs/contributing/verification.md)。

## 与上游的差异

本目录来自 [tacshi/Soundcore](https://github.com/tacshi/Soundcore)（MIT，基线
`d296a1c`）。上游的云端与设备端转写子系统已从本分支移除；当前版本的转写以**内置本地引擎
（独立 helper `pcm2text` + 用户按需下载的 OSI 模型）与可选的、用户自行配置或自建服务的
客户端**存在（见下）。同时新增了：

- 实时 PCM 镜像（17890）与内置桥接监督/健康；可选的回读监听空闲休眠
  （`monitorSleepWhenIdle`，设置 → 诊断「空闲时暂停回读监听」，默认开启）；
- 实时电平与 3 秒试音自检（实测 RMS / 峰值、推荐声场与一键切换）；
- 离线转写（本地 `.opus` 直解）与语音转文字设置（关闭 / 本地模型 / 云端自定义三档模式、已保存服务列表、弹窗编辑与 13 条预设、测试上传、API Key 显隐与未保存提示）；
- 内置本地转写引擎（独立 Swift MLX helper `pcm2text`）与本地模型管理：3 档 OSI 许可的
  `mlx-community` MLX safetensors 模型目录按需一键下载、逐文件字节数与 SHA-256 校验、
  整体原子提交、`.part` 续传与删除；默认不启动、不下载权重；
- 应用内提醒（提示音、状态栏未读红点、菜单栏「最近提醒」）、主窗口提醒横幅及其原生主窗口
  可见性信号（`soundcore/window`）；不使用系统通知中心；
- 默认输入检测与引导切换（`autoRestoreDefaultInput` 默认输入守卫、设置页与首页 / 菜单栏
  「设为默认输入」按钮，均按驱动 bundle ID 定位虚拟麦克风）；
- 诊断包导出（自动脱敏、不含 App 版本号）、打开隔离目录与重新校验并删除设备副本；
- Wi-Fi SoftAP 批量导出与解密、断点 journal 续传横幅、热点引导有界等待与一次自动继续、
  热点自动加入（`autoJoinSoftAp`，默认关闭）；
- 菜单栏模式（可滚动 popover：状态头、录音控制、声场四档、默认输入三态、最近提醒）与快捷键
  录音控制；
- 本地录音库、搜索/排序/多选、批量重命名、分享与列表/详情键盘操作；工作台三栏可拖拽分栏
  （`listPaneWidth` 宽度记忆，300–440 pt）、跨断点共享库页状态；本地默认只保留 `.opus`，
  「同时保留 WAV 副本」（`autoGenerateWav`）默认关闭；
- 自动删除设备录音的 fail-closed 判据与 take 身份持久化；
- 声场 DSP 的四档热切换（`off` 为直通，不做软件声场处理）；
- 界面语言：简体中文 / English（设置 → 语言：跟随系统 / 简体中文 / English）；文案集中在
  `lib/l10n/` 的 ARB 与 `flutter gen-l10n` 生成的 `AppLocalizations`，原生菜单栏经
  `soundcore/menubar` 的 `updateLocalization` 旁路表热切换，主菜单与权限说明走 macOS 资源
  本地化（`zh-Hans.lproj/`、`en.lproj/`）。

本仓库的源码已经包含全部改动，不需要再对现有目录打任何补丁。

## 可选实时转写

实时转写默认关闭，服务不可用不影响录音和虚拟麦克风。设置页「语音转文字」第一层提供互斥的
「关闭 / 本地模型 / 云端 / 自定义」三档模式（关闭会清空启用项并安全关闭自动转写），未关闭时
第二层显示「录音时自动转写」开关（服务未就绪时禁用并说明原因）；本地模型栏显示推荐下载按钮
或已就绪模型选择器、引擎状态与「管理模型（已下载 X/3）」弹窗；云端 / 自定义栏显示已保存服务
列表（单选启用、状态、测试、编辑、删除）与「添加服务」弹窗。统一配置保存在 `asr_profiles.json`
（schema 2），旧版 `asr_settings.json` 只在首次加载时只读迁移一次。支持内置本地引擎
（独立 helper `pcm2text` + 用户按需下载的 3 档 OSI 模型）、OpenAI 兼容（含 OpenAI / Groq /
SiliconFlow / Together / Mistral / 阿里云百炼等）、原生 `/inference` 与火山 / 讯飞云端适配器；
旧配置中已移除的服务商 id 会在列表标为「不再支持的旧服务（可删除）」并失败关闭，不会导致加载
崩溃。云端适配器仅通过本地假服务完成离线契约测试，未使用真实服务账号或真实网络做端到端验证；
服务商接口、模型可用性、配额与计费以官方为准，启用前请用「发送测试音频」核对并阅读对应隐私
政策。**除内置本地 helper `pcm2text` 外，本仓库与安装包不内置云端 ASR 服务端或模型权重**（`*.safetensors`
权重文件不入库、不随源码归档或安装包分发）；本地引擎 `pcm2text` 由 `engine/` 源码构建并随 App 分发，它是
可选功能，不属于麦克风链路。

内置本地引擎（默认不启动、不下载权重；`v1.4.0` 起内置，legacy `v1.3.0` 发布包不含；当前
`main` 源码版本为 `1.6.0+17`，准备中的 tag `v1.6.0` 尚未创建、尚未推送、尚未发布；已发布
tag `v1.5.0` 于 2026-12-24 发布为 Latest，14/14 资产）：在
「设置 → 语音转文字 → 本地模型」可从 3 档 OSI 许可的 `mlx-community` MLX safetensors 模型目录中
一键下载到 App 容器 `Library/Application Support/AnkerRecorder/transcription-models/<modelId>/model/`：
`qwen3-asr-0.6b-8bit`（默认推荐，9 文件，约 1.01 GB，Apache-2.0）、
`qwen3-asr-1.7b-8bit`（旗舰，9 文件，约 2.47 GB，Apache-2.0）与
`whisper-large-v3-turbo-asr-8bit`（多语言，12 文件，约 868 MB，MIT）；单档体积约 0.87–2.47 GB，
每档固定完整修订与逐文件字节数 / SHA-256。下载前要求可用空间 ≥1.2×，先写入固定
`.staging/<相对路径>.part`（取消或瞬时失败保留并可续传，逐文件最多 3 次尝试；仅字节数 / SHA-256 /
Content-Length / 非法 206 范围不符时丢弃分片），逐文件校验通过后整体原子提交为 `model/` 并写入
`manifest.json`（schema 2 / `catalogVersion=2`），支持删除、`.trash` 崩溃恢复与旧单文件清单迁移清理，
自定义镜像仍按固定逐文件 SHA-256 校验。helper（Swift MLX，arm64 / macOS 14.0+，随包 arm64-only
`Cmlx.framework` 与 `libswiftCompatibilitySpan.dylib`）只监听回环 `127.0.0.1` 的动态端口（`--port 0`），每次启动生成
随机 token（仅内存保存、不落盘、不写入日志，经 stdin 管道以 `--token-stdin` 传给同机 helper，
不出现在进程参数中），所有请求含 `/health` 都要求 `X-D3200-Token`，缺失或错误返回 401；
模型加载后先做 1 秒静音预热才进入 `ready`，加载与预热期间 `/health` 返回 503；helper 自身源码无出站网络调用（传递 SwiftPM 依赖仍链接 Hub 客户端，当前 3 档模型目录经静态审查与离线预检仅走本地目录加载，断网真实权重实测待做）；
热词 / 上下文通过每次请求的 multipart `context` 仅对 Qwen3-ASR 生效（上限 2048 UTF-8 字节）；
空闲 120 秒（可配置 30–1800 秒）自动退出，可在设置页「立即释放」，父进程退出时也会自停。
本地转写时音频只在本机回环传输，不上传到外网。真实 App 内的模型下载、沙箱内 helper 启动、
真实 D3200 音频转写质量 / 长时稳定性以及 macOS 14 / 15 实机运行仍待真机确认。

设置页内置 13 条预设（本地 / 自定义 / 云端），包括 OpenAI、Groq、SiliconFlow、Together、
Mistral、自定义 OpenAI 兼容服务、本地免 Key 服务（`http://127.0.0.1:8390`）、whisper.cpp
（原生 `/inference`，默认 `http://127.0.0.1:8080`，批量、免 Key）、阿里云百炼（OpenAI 兼容
`https://dashscope.aliyuncs.com/compatible-mode`）以及火山引擎豆包、科大讯飞（语音听写 /
录音文件 / 实时语音转写）；选中后自动填入地址、模型、传输模式等字段，仍可手动修改。
旧版 `asr_settings.json` 只在首次加载时只读迁移一次，不删除或改写；迁移结果无法落盘时
当次只读展示并在下次启动重试。每个服务的凭据按 profile 隔离保存在 Keychain 或容器内 0600
文件 / 内存，不写入配置文件。可用 1.5 秒代码合成音「发送测试音频」按当前服务配置发一次
真实上传；实测只证明服务接受上传并返回响应，不证明录音链路或流式模式。自行搭建本地 ASR
服务可参考 [examples/asr-shims/README.md](../examples/asr-shims/README.md)：whisper.cpp
server 可直连原生 `/inference`，`mlx_whisper_shim.py` 为 mlx-whisper 提供 OpenAI 兼容端点；
示例不随安装包打包，也不内置模型、权重或运行时。

已保存的本地录音也可以在详情页「更多操作」或列表右键选择「转写 / 重新转写」，使用同一套
ASR 配置（包括本地引擎 profile；模型未下载时会提示先下载）；未配置服务时不显示该入口，
直接从 `.opus` 解码，实时开关关闭时同样可用。

## 文档

- 根 [README.md](../README.md)：项目总览与入口。
- 根 [INSTALL.md](../INSTALL.md)：安装、Gatekeeper、首次配置、卸载、FAQ。
- [docs/README.md](../docs/README.md)：公开文档索引与语言标注。
- [docs/architecture.md](../docs/architecture.md)：架构、术语、配置键与默认值。
- [docs/install-from-source.md](../docs/install-from-source.md)：从源码构建 App、驱动与安装包。
- [INSTALL.md](../INSTALL.md#升级与迁移)：从旧版升级与迁移。
- [../bridge/README.md](../bridge/README.md)：桥接原理与调试。
- [../engine/README.md](../engine/README.md)：本地转写 helper `pcm2text`（Swift MLX）的接口、模型家族、生命周期标记、分发与离线构建测试说明。
- [../examples/asr-shims/README.md](../examples/asr-shims/README.md)：可选本地 ASR 示例（whisper.cpp 直连与 mlx-whisper shim）。
- [../packaging/README.md](../packaging/README.md)：打包与安装包。
- [../docs/contributing/verification.md](../docs/contributing/verification.md)：验证门禁。

## 许可证

本目录的上游代码按 [MIT License](LICENSE) 授权（`Copyright (c) 2026 Rocky Shi`），
上游版权与许可全文保留在该文件中；上游声明原样保留，不因本项目的许可调整而改变。

本地修改与新增部分同样采用 MIT，版权为 **Copyright (c) 2026 Lionelsy**，见
[LICENSE.local](LICENSE.local)。根 [LICENSE](../LICENSE) 是 MIT 全文加适用范围说明；
`blackhole-src/` 中可构建驱动的代码与构建文件按 GPL-3.0-only 授权；该目录的上游文档
与品牌素材不重新许可，与本目录的 MIT 代码不冲突；`blackhole-src/README.md` 是本项目重写的
驱动说明，按 MIT 授权，不属于「上游文档与品牌素材不重新许可」之列。App 图标、App 内产品图
与 BlackHole/Apple 图片不在本项目 MIT 或 GPL-3.0-only 授予范围内，权利归各自权利人。第三方
依赖见根 [THIRD-PARTY.md](../THIRD-PARTY.md)：当前依赖树中的全部软件依赖均采用 OSI 认可的开源许可，不含自定义许可、非商业许可或来源许可限制的组件（含 `engine/Package.resolved` 固定的 SwiftPM 依赖与官方预编译 `Cmlx.xcframework` 内组件；`swift-crypto` 内 vendored 的 XKCP 为 CC0 且未被链接进 helper；用户按需下载的 3 档 `mlx-community` 模型权重 Apache-2.0 / MIT 不进入仓库、不随安装包分发，也不计入依赖树）。
该句只陈述当前软件依赖树，BLE 由 App 内原生 Swift 层直接使用系统框架 CoreBluetooth，不引入第三方 BLE 组件，Material Icons（CC BY 4.0 字体素材）、图片与品牌素材以及 `blackhole-src/` 中保留的上游文档与素材不在该句范围内。
App 的 `PRODUCT_COPYRIGHT`（`macos/Runner/Configs/AppInfo.xcconfig`）应与上述署名保持一致。
