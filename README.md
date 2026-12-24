# D3200 Bridge — for soundcore Work（D3200）

把飞书版安克 AI 录音豆（D3200 / soundcore Work）变成 macOS 上任何应用都能用的麦克风。

[English](README.en.md) · [安装说明](INSTALL.md) · [文档索引](docs/README.md) · [架构与术语](docs/architecture.md) · [GitHub](https://github.com/lionelsy/d3200-bridge)

[![Release v1.4.0 · macOS 14+ Apple Silicon](https://img.shields.io/badge/release-v1.4.0%20%C2%B7%20macOS%2014%2B%20Apple%20Silicon-1A6E76)](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.4.0) [![legacy v1.3.0 · macOS 12+ universal](https://img.shields.io/badge/legacy-v1.3.0%20%C2%B7%20macOS%2012%2B%20universal-555555)](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.3.0) [![pkg unsigned | ad-hoc app/driver](https://img.shields.io/badge/pkg-unsigned%20%7C%20ad--hoc%20app%2Fdriver-C43C3F)](INSTALL.md) [![License: MIT + GPL-3.0-only · see notices](https://img.shields.io/badge/license-MIT%20%2B%20GPL--3.0--only%20%c2%B7%20see%20notices-555555)](README.md#许可与第三方内容)

> **重要说明**：本项目为**第三方非官方**工具（与 Anker / soundcore / 飞书无关）。当前发布版本 **`v1.4.0`**（`1.4.0+15`，tag `v1.4.0` 对应提交 `a30abf7`，2026-12-23 发布）提供由 GitHub Actions 从该 tag 的冻结源码构建的未签名 macOS 安装包（仅 Apple Silicon（arm64）、macOS 14.0+，不支持 Intel Mac 与 macOS 12/13；App 与驱动为 ad-hoc 签名，pkg 未签名、未公证；首个公开版 `1.1.5` 为仅源码发布），包含单一 Swift MLX 实现的本地转写引擎 `pcm2text` 与 3 档 `mlx-community` 多文件模型管理、设置页语音转文字三层模式（关闭 / 本地模型 / 云端自定义；OpenAI 兼容 / 原生 `/inference` / 火山引擎、科大讯飞、阿里云百炼等，共 13 条预设），以及 Wi-Fi 一键自动连接、导出与恢复，并支持简体中文 / English 双语界面与菜单栏。面向 Intel Mac 与 macOS 12/13 用户的 legacy 版本为 [`v1.3.0`](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.3.0)（`1.3.0+14`，提交 `f3fab08`，universal、macOS 12.0+，不含 `pcm2text` 本地 helper 或模型权重）。`v1.4.0` 及当前源码树中的全部软件依赖均采用 OSI 认可的开源许可，不含自定义许可、非商业许可或来源许可限制的组件；BLE 由 App 内原生 Swift 层直接使用系统框架 CoreBluetooth，不引入第三方 BLE 组件；`1.2.1` 及更早的历史构建按其发布时的许可说明（见对应 Release 与 `CHANGELOG.md`）。当前开发与离线验证环境为 macOS 27.2（Apple Silicon），离线测试通过不等于 macOS 14/15 实机或真实 D3200 音频已验证（详见「已知限制与验证状态」）。

## 快速开始

1. **下载安装包**：打开 [v1.4.0 Release](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.4.0) 下载 **`D3200Bridge-Installer.pkg`**（v1.4.0 安装包为 macOS 14.0+、仅 Apple Silicon（arm64）；Intel Mac 或 macOS 12/13 用户请改用 legacy [v1.3.0 Release](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.3.0) 的 universal 安装包）。建议同时下载 `SHA256SUMS.txt` 在终端校验（校验单文件：`shasum -a 256 -c --ignore-missing SHA256SUMS.txt`；下载全部 14 个资产完整校验：`shasum -a 256 -c SHA256SUMS.txt`），任意 `FAIL` 请勿安装。
2. **退出旧版并安装**：升级前先退出菜单栏里正在运行的旧版 `D3200 Bridge`；双击 `D3200Bridge-Installer.pkg`（或运行 `sudo installer -pkg "D3200Bridge-Installer.pkg" -target /`）并输入管理员密码。因 pkg 未签名、未公证，如被 Gatekeeper 拦截请按 [INSTALL.md](INSTALL.md) 仅本次放行（不要关闭 SIP 或 Gatekeeper）。
3. **选麦克风并开录**：打开 `D3200 Bridge`，允许蓝牙与麦克风权限（macOS 15+ 首次 Wi-Fi 导出需允许「本地网络」）；在系统「声音 → 输入」选择 `soundcore Work`，在 Typeless 选 `Auto-detect (soundcore Work)` 或 `soundcore Work`（其他应用直接选 `soundcore Work`）；唤醒录音豆并连接后，点录音或按设备按键即可开始。

从旧版 App 或旧驱动升级时，安装完成后请重新检查系统输入与 Typeless 麦克风选择；完整步骤、Gatekeeper 放行、卸载与常见问题见 [INSTALL.md](INSTALL.md)。

Release 资产还包含单独驱动包 `D3200Mic-Driver.pkg`、安装说明、卸载脚本、许可材料与固定 tag 源码归档；日常安装只需运行 `D3200Bridge-Installer.pkg`。

![D3200 Bridge 工作台占位示意图（非真机截图）](docs/images/workbench-placeholder.svg)

图注：界面占位示意图，待补拍实机截图后替换；截图要求与隐私脱敏见 [docs/images/README.md](docs/images/README.md)。

## 这是什么

D3200 Bridge 由 App、虚拟声卡驱动与内置桥接组成；`v1.4.0` 起随安装包附带可按需启用的本地转写 helper `pcm2text`（默认不启动、不下载模型权重；legacy `v1.3.0` 发布包不含，详见下文）。安装完成后由 App 自动启动桥接，日常使用不需要终端或开发环境（首次下载校验时会用终端执行一次 `shasum`）。

> 录音豆（蓝牙设备 **`soundcore Work`**，D3200）→ **D3200 Bridge**（BLE 连接并解码为 PCM 48 kHz / 16-bit / 单声道，写入本机 `127.0.0.1:17890`）→ 内置桥接 **`pcm2blackhole`** → 虚拟麦克风 **`soundcore Work`** → **Typeless** 等应用。

- **D3200 Bridge**：显示名 `D3200 Bridge`，bundle ID `io.github.lionelsy.d3200bridge`；负责扫描和连接录音豆、控制录音、管理本地录音库，并把实时音频送到本机回环端口。
- **虚拟声卡驱动**：bundle 为 `D3200Mic.driver`，bundle ID `io.github.lionelsy.d3200mic.driver`，可执行文件 `D3200Mic`，图标 `D3200Mic.icns`；安装后在系统里显示为虚拟麦克风 `soundcore Work`。
- **内置桥接**：`pcm2blackhole` 把 `127.0.0.1:17890` 的 PCM 写入虚拟麦克风，由 App 启动并监督；技术规格与硬性约束见 [docs/architecture.md](docs/architecture.md)，界面与交互规格见 [docs/ui/design-technical-spec.md](docs/ui/design-technical-spec.md) 与 [docs/ui/design-visual-spec.md](docs/ui/design-visual-spec.md)。
- **本地转写 helper（可选，默认不启动；`v1.4.0` 起内置）**：`v1.4.0` 安装包内置 `pcm2text`（单一 Swift MLX 引擎，随附 `Cmlx.framework` 与 `libswiftCompatibilitySpan.dylib`），只在本机回环端口提供转写接口；helper 自身源码无出站网络调用（传递 SwiftPM 依赖仍链接 Hub 客户端，当前 3 档模型目录经静态审查与离线预检仅走本地目录加载，断网真实权重实测待做）；模型权重不随仓库或安装包分发，需在 App 内按需下载 3 档 `mlx-community` MLX safetensors 模型目录到沙箱容器。legacy `v1.3.0` 发布二进制不含本地 helper 与模型权重。
- **安装包**：一键安装包 `D3200Bridge-Installer.pkg` 同时安装 App 与驱动；只需单独修复或重装驱动时使用 `D3200Mic-Driver.pkg`。

## 两个同名的 soundcore Work

| 对象 | 显示名 | 它是什么 | 在哪里看到 |
|---|---|---|---|
| **蓝牙设备**（录音豆 D3200） | `soundcore Work` | 硬件自己广播的 BLE 名称，App 靠它发现并连接录音豆 | App「设备」页、蓝牙扫描列表 |
| **虚拟麦克风** | `soundcore Work` | `D3200Mic.driver` 提供的本机音频设备，内置桥接把 PCM 写入它 | 系统「声音 → 输入」、Typeless 麦克风列表 |

两者同名但是两个不同的对象，彼此没有从属关系：蓝牙连不上与虚拟麦克风是否存在无关，系统输入里看不到虚拟麦克风也与蓝牙无关。

- 驱动 bundle 的内部名称是 `D3200 Mic`（仅内部值，不是虚拟麦克风的显示名）；不要按显示名判断旧驱动，旧驱动的识别与清理见 [INSTALL.md](INSTALL.md) 的「升级与迁移」。
- **不要创建或使用聚合设备**（Aggregate Device）：把只含虚拟声卡的聚合设备设为默认输入会让环回静音；请直接使用 `soundcore Work`，也不要与官方 BlackHole 等其它虚拟声卡混用或选错设备。

## 功能

- **实时麦克风**：录音时把设备实时音频以 48 kHz / 16-bit / 单声道 PCM 送入虚拟麦克风 `soundcore Work`，Typeless 等应用可直接选用；音频只经本机回环传输。
- **连接与设备按键录音**：在 App「设备」页扫描、连接、解绑并查看电量与状态；可在 App 或菜单栏开始、暂停、继续和结束录音，也可按录音豆按键开始或停止录音。
- **四档声场**：`远端`、`衣领`、`贴嘴`、`原声`（关闭软件声场处理，直通）；可在设置页或菜单栏切换，只影响虚拟麦克风输出，不改变设备内的原始录音。
- **本地录音库**：搜索、排序、播放、重命名、批量选择、分享和删除本地录音；详情页支持播放与单次导出 WAV。
- **详情播放与快捷操作**：详情页支持空格播放 / 暂停、← / → 后退或前进 5 秒、倍速与「在 Finder 中显示」；批量重命名可用模板变量并逐项预览，确认前可重置。
- **本地试音自检**：设置 → 诊断 → 试音自检会录 3 秒并给出音量是否太轻或削波、参考声场建议，可一键切换到推荐声场；电平取自设备输入，不含声场处理。
- **用完删除设备录音（默认开）**：只删除 App 自己开始并正常结束、且 Mac 本地副本完整校验通过的实时会话；设备按键开始/停止、暂停、断连的录音一律保留；设置损坏或不可读时回退为关闭（不删除任何设备录音）。
- **同时保留 WAV 副本（默认关）**：设置 → 录音保留 → 同时保留 WAV 副本开启后，仅对之后完成的录音额外生成 WAV，不回填历史；详情页「更多操作 → 导出为 WAV」的单次导出不受该开关限制。
- **Wi-Fi 一键导出与续传**：在「录音库」→「设备端」点「通过 Wi-Fi 下载全部」后点击即走一键流程：优先用 CoreWLAN、失败回退 `networksetup` 自动连接录音豆热点，导出结束先经 BLE 关闭设备热点再断开 Wi-Fi，并自动恢复原网络；未连接 Wi-Fi 的 Mac 会干净断开，恢复失败时首页与录音库横幅提供「再试一次」与「打开 Wi-Fi 设置」并保留会话记录供下次启动恢复，菜单栏只显示错误文本。不需要定位权限，也不修改 Wi-Fi 电源开关；未完成批次可在录音库顶部横幅选择继续或丢弃（丢弃不会删除已导出文件）；macOS 15+ 首次导出需在「系统设置 → 隐私与安全性 → 本地网络」中允许 `D3200 Bridge`；设置 → 传输可选择「加入设备热点的方式：自动（推荐）/ 手动」。
- **语音转文字 / 实时转写（默认关）**：可选功能，设置页提供互斥的「关闭 / 本地模型 / 云端 / 自定义」三档模式（关闭会清空启用项并安全关闭自动转写），未关闭时显示「录音时自动转写」开关（服务未就绪时禁用并说明原因）；本地模型栏显示推荐下载或已就绪模型选择器、引擎状态与「管理模型（已下载 X/3）」弹窗；云端 / 自定义栏显示已保存服务列表（单选启用、状态、测试、编辑、删除）与「添加服务」弹窗。支持内置本地引擎（独立 Swift MLX helper `pcm2text` + 用户按需下载的 3 档 OSI 开源模型目录；`v1.4.0` 起内置，legacy `v1.3.0` 发布包不含）、OpenAI 兼容服务（含 OpenAI、Groq、SiliconFlow、Together、Mistral、阿里云百炼等）、原生 `/inference`（如 whisper.cpp）以及火山引擎豆包、科大讯飞（语音听写 / 录音文件 / 实时语音转写）云端适配器（共 13 条预设）；旧配置中已移除的服务商显示为「不再支持的旧服务（可删除）」并失败关闭；云端适配器仅通过本地假服务完成离线契约测试，未使用真实服务账号或真实网络做端到端验证，接口、配额与计费以服务商官方为准；只连接内置本地引擎、你自行配置或自建的服务，已保存录音可在详情页或右键选择「转写 / 重新转写」，未配置服务时不显示入口；除内置本地 helper `pcm2text` 外，仓库与安装包不内置云端 ASR 服务端或模型权重，`examples/asr-shims/` 仅提供不随安装包打包的可选示例。
- **菜单栏与提醒**：菜单栏图标可开始、暂停、继续、结束录音，切换声场，查看连接与默认输入状态以及「最近提醒」；关闭窗口只是隐藏到菜单栏，录音与桥接继续。应用内提醒（提示音、未读角标、「最近提醒」、主窗口横幅）默认开，保留最近 20 条，菜单栏面板显示其中 5 条，打开面板只清除未读角标。
- **默认输入守卫（默认关）**：设置 → 音频链路开启「防止蓝牙耳机抢走麦克风」后，系统默认输入原为虚拟麦克风且被蓝牙耳机等设备变化切走时会尝试自动切回；「设为默认输入」只尝试一次，失败时打开系统声音设置。
- **后台监听空闲休眠（默认开）与诊断**：设置 → 诊断「空闲时暂停回读监听」默认开启（下一次启动生效）；空闲时暂停后台监听，通常可让菜单栏麦克风指示灯熄灭，音频到来时自动唤醒，极端情况下录音开头可能延迟恢复，期间界面可能显示「正常（空闲）」；同一页还提供本地试音自检、导出诊断包与重新校验并删除设备副本。
- **界面语言**：简体中文 / English（设置 → 语言，可选跟随系统、简体中文或 English）；应用内界面与原生菜单栏文案即时切换，主菜单与权限说明随系统语言在启动时生效。

## 使用

1. 给录音豆开机或唤醒，确认它没有被手机占用（关闭手机蓝牙或飞书）；设备不在可发现状态时 App 扫描不到它。
2. 打开 `D3200 Bridge`，在「设备」页扫描并连接蓝牙设备 `soundcore Work`。
3. 在 App 里点录音，或按录音豆上的按键开始录音；只有设备处于录音状态时才会推送实时流。
4. 对录音豆说话，确认系统输入电平跳动且 Typeless 开始出字；使用其他应用时，在其麦克风设置中选择 `soundcore Work`，也可用系统输入电平或任意录音应用试录验证；若没有反应，先检查系统输入与 Typeless 麦克风是否都选了虚拟麦克风 `soundcore Work`，再确认 Typeless 有麦克风权限。
5. 结束后在本地录音库播放、重命名、分享或导出；「用完删除设备录音」默认开启时，满足本地副本完整性校验的本次会话会从设备删除。Wi-Fi 批量导出在「录音库」→「设备端」点「通过 Wi-Fi 下载全部」后会自动连接录音豆热点（也可在设置中改为手动），导出结束自动关闭设备热点、断开并恢复原网络；不需要定位权限，也不修改 Wi-Fi 电源开关；macOS 15+ 首次需要允许「本地网络」。

录音时可在 App 顶部看到计时与输入电平；若系统输入电平不动，先确认设备正在录音并查看 [INSTALL.md](INSTALL.md) 的排查步骤。

## 系统要求

下表标注当前发布的 `v1.4.0` Release（由其冻结 tag 构建，arm64-only、macOS 14.0+）与面向 Intel Mac 与 macOS 12/13 的 legacy `v1.3.0` Release（universal、macOS 12.0+）：

| 项 | 要求 |
|---|---|
| macOS | 当前 `v1.4.0` Release 安装包：**14 及以上**（不支持 macOS 12 / 13）；legacy `v1.3.0` Release 安装包：**12 及以上** |
| 架构 | 当前 `v1.4.0` Release 安装包：**仅 Apple Silicon（arm64）**（App、驱动、桥接与本地转写 helper 均为 arm64-only；不支持 Intel Mac）；legacy `v1.3.0` Release 安装包：Apple Silicon 与 Intel 均可（universal） |
| 权限 | 安装/卸载需要管理员密码；首次运行需要允许蓝牙、麦克风；macOS 15+ 上 Wi-Fi 导出还需要允许本地网络；Wi-Fi 一键导出不申请定位权限，也不会修改 Wi-Fi 电源开关 |
| 开发环境 | 使用 pkg 安装不需要；只有从源码构建才需要构建工具 |

从当前 `main` 源码构建需要 Apple Silicon Mac（arm64）上的 **macOS 26.2 及以上**（Xcode 26.4 的宿主要求，以 Apple 对所用 Xcode 的要求为准）、**Xcode ≥ 26.4（Swift ≥ 6.3）**、Flutter **3.50.0 stable**（Flutter 3.47–3.49 未验证；`pubspec.lock` 下界为 Dart ≥3.13 / Flutter ≥3.47）、CocoaPods（构建时会触发 `pod install`）以及网络访问；本地转写 helper 由 `packaging/build-engine.sh`（调用 `engine/build-helper.sh`）构建，使用固定版本的 `mlx-swift` 0.33.1 / `mlx-audio-swift` v0.2.2 与官方预编译 `Cmlx.xcframework`（SHA-256 固定），首次需要联网拉取这些固定输入，**不需要 CMake 或 Metal Toolchain**。完整步骤和系统要求见 [docs/install-from-source.md](docs/install-from-source.md)。本项目只提供 macOS 实现，不支持 Windows 或 Linux。

- 安装或卸载驱动时系统音频会短暂中断；覆盖安装后首次启动桥接可能要等系统重新加载驱动，通常数十秒内就绪，不要据此误判为驱动损坏。
- 如果误拒了权限，可在 **系统偏好设置 → 安全性与隐私**（macOS 12）或 **系统设置 → 隐私与安全性**（macOS 13+）里重新勾选 `D3200 Bridge` 的蓝牙与麦克风权限；macOS 15+ 上还可在「系统设置 → 隐私与安全性 → 本地网络」中允许 `D3200 Bridge`。

## 从源码构建

如果 Release 二进制资产可用，普通用户不需要任何开发环境。只有 Release 资产不可用、需要本机构建或想参与开发时，才按 [docs/install-from-source.md](docs/install-from-source.md)（[English](docs/install-from-source.en.md)）准备构建机并操作；构建本身不需要 `sudo`，本机构建产物也不会自动上传或发布，发布流程见 [docs/RELEASING.md](docs/RELEASING.md)。

公开树包含构建所需的全部输入（驱动图标、许可材料与测试夹具），干净检出即可构建，不需要打补丁或额外拷贝上游仓库；桥接、打包、测试与贡献流程可从 [docs/README.md](docs/README.md) 与 [CONTRIBUTING.md](CONTRIBUTING.md) 进入。

## 可选：语音转文字（实时转写）

实时转写是可选功能，默认关闭，不影响录音与虚拟麦克风链路：

- **统一的语音转文字设置**：设置 → 语音转文字 只操作统一的 profile 模型（保存在 `asr_profiles.json`）；第一层选择「关闭 / 本地模型 / 云端 / 自定义」，「云端 / 自定义」列表管理多个已保存服务（单选启用、状态徽章、测试、编辑、删除）与「添加服务」。添加 / 编辑在独立弹窗中完成：选择服务商预设后自动填入默认值，表单默认只显示名称、凭据与模型 / 地址等必填项，Base URL、语言、分块秒数、超时、协议与字段配置收进可折叠的「高级设置」，底部统一「发送测试音频」与「保存」，测试结果显示在弹窗内。每个服务有独立的凭据引用，API Key 等敏感字段不写入 `asr_profiles.json`；旧版裸表单已移除，旧版 `asr_settings.json` 只在首次加载时只读迁移一次，不会被删除或改写；若迁移结果无法落盘，当次以只读方式展示并在下次启动重试，不会丢失原配置。
- **支持的本地与通用协议**：OpenAI 兼容（批量 `/v1/audio/transcriptions`，OpenAI 适配器可选流式 `/v1/stream`）与原生 `/inference`（如 whisper.cpp server，仅批量、免 Key）；内置 OpenAI、Groq、SiliconFlow、Together、Mistral、自定义 OpenAI 兼容服务、本地免 Key 服务（`http://127.0.0.1:8390`）、whisper.cpp（`/inference`，`http://127.0.0.1:8080`）与阿里云百炼（OpenAI 兼容 `https://dashscope.aliyuncs.com/compatible-mode`）预设，不同服务商所需的字段差异（如 `languages[]`、字段配置、是否发送 `response_format`）由预设选项处理。
- **内置本地引擎（按需启用；`v1.4.0` 起内置，legacy `v1.3.0` 发布包不含）**：`v1.4.0` 安装包随包分发的独立 helper `pcm2text` 是单一 Swift MLX 引擎（`mlx-swift` 0.33.1 + `mlx-audio-swift` v0.2.2，官方预编译 `Cmlx.xcframework`；随附 `Contents/Resources/pcm2text-libs/` 下的 `Cmlx.framework` 与 `libswiftCompatibilitySpan.dylib` 两个 sidecar；helper 自身源码无出站网络调用，但传递 SwiftPM 依赖仍链接 Hub 客户端，当前 3 档模型目录经静态审查与离线预检仅走本地目录加载），默认不启动、不下载权重。可在「设置 → 语音转文字 → 本地模型」从 3 档 OSI 开源 MLX 模型目录（均为 `mlx-community/` 的 safetensors 多文件目录，逐文件固定字节数与 SHA-256，体积约 0.87–2.47 GB）中一键下载到 App 沙箱容器 `Library/Application Support/AnkerRecorder/transcription-models/<modelId>/model/<相对路径>`：Qwen3-ASR-0.6B 8-bit（Apache-2.0，约 1.01 GB，默认/推荐，支持热词与上下文）、Qwen3-ASR-1.7B 8-bit（Apache-2.0，约 2.47 GB，旗舰）、Whisper large-v3-turbo 8-bit（MIT，约 0.87 GB，多语言）；默认模型为 Qwen3-ASR-0.6B 8-bit。热词 / 上下文由 App 每次请求以 multipart `context` 发送（UTF-8 上限 2048 字节，不进入启动参数，修改热词不重启 helper），仅 Qwen3-ASR 生效，其他模型忽略并在 `model-loaded` 中标记 `"context":false`。下载前要求可用空间不少于模型体积的 1.2 倍；逐文件先写固定 `.staging/<相对路径>.part`（取消或瞬时失败保留并可续传，`refresh()` 上报已暂存字节，逐文件最多 3 次重试），完成后核对固定字节数与逐文件 SHA-256，并做目录结构校验（`config.json` 的 `model_type`、`model.safetensors` 或其分片索引、各模型家族必需文件），全部通过后原子提交 `model/` 目录并写入 `manifest.json`（schema 2 / catalogVersion 2）；仅在字节数、Content-Length、SHA-256、非法 206 范围或结构校验不符时丢弃对应 `.part` 或暂存目录，支持 `.trash` 崩溃恢复；旧版单文件模型目录会被迁移清理，设置页提示「本地引擎模型已升级，需要重新下载」。自定义镜像为根 URL（拒绝包含 userinfo 的地址），同样按固定 SHA-256 校验。helper 只监听回环 `127.0.0.1` 的动态端口（`--port 0`），每次启动生成 256-bit 随机 token（仅内存保存、不落盘、不写入日志，经 stdin 管道以 `--token-stdin` 传给同机 helper，不出现在进程参数中；命令行 token 选项会被拒绝），所有请求包括 `/health` 都需携带 `X-D3200-Token`，缺失或错误返回 401；启动时加载模型并用 1 秒静音做一次预热后才进入 ready，`/health` 在加载与预热期间返回 503，预热失败以 `failed {"reason":"warmup-failed"}` 退出；空闲 120 秒（可配置 30–1800 秒）自动退出，可在设置页「立即释放」，父进程退出时也会自停。本地转写时音频只在本机回环传输，不上传到外网。离线测试通过不等于真实 App 内模型下载与沙箱内 helper 启动、真实 D3200 音频与 macOS 14/15 实机已验证（详见「已知限制与验证状态」）。
- **支持的云端服务**：火山引擎豆包流式、科大讯飞语音听写 / 录音文件转写 / 实时语音转写，以及通过 OpenAI 兼容适配器接入的 OpenAI、Groq、SiliconFlow、Together、Mistral、阿里云百炼等服务；不同服务按自身能力使用流式或批量，带默认端点的服务在地址留空时使用官方默认端点。
- **测试与转写入口**：内置预设与自定义服务均可一键填入表单字段并继续手动修改；「发送测试音频」用 1.5 秒合成音按当前服务配置上传一次，只证明服务接受请求并返回响应；每个已保存服务可单独测试，编辑页会显示对应服务商的隐私政策链接（若提供）；已保存录音可在详情页「更多操作」或列表右键选择「转写 / 重新转写」，未配置服务时没有该入口。
- **按需联网、无后台出站**：默认不下载模型权重，未启用本地引擎时不会启动 `pcm2text` helper；只有你在「设置 → 语音转文字 → 本地模型」主动下载 / 续传模型或启用本地模型后才会启动 helper，模型下载只在你主动点击下载 / 续传时连接模型来源（或自定义镜像）。未开启实时转写且不点击测试 / 转写 / 「重新检查服务」时不会向任何 ASR 服务发起请求，没有后台轮询或自动上传。只有当你主动发送测试音频、点击「重新检查服务」、对已保存录音发起转写、开启实时转写（触发一次探测）或在已开启时切换启用服务，以及在录音且实时转写开启时，音频才会发送到你配置的服务。使用云端服务时音频会离开本机并受服务商条款约束；使用本地引擎或本地服务时音频不会离开本机。
- **凭据存储**：每个服务的凭据按 profile 隔离保存，优先存入系统 Keychain（service `io.github.lionelsy.d3200bridge.asr`，account `profile.<profileId>`），不可用时回退到 App 容器内 0600 文件或内存；删除服务只删除该服务自己的凭据，旧版只读迁移引用保持不动。旧版 Keychain 条目的一次性迁移规则见 [docs/migrate-from-preview.md](docs/migrate-from-preview.md)。
- **不内置云端服务端与权重**：除内置本地 helper `pcm2text` 外，本仓库与安装包不内置云端 ASR 服务端，也不附带模型权重（`*.safetensors`、`*.gguf`、`*.bin`、`*.onnx` 均不入库、不随源码归档或安装包分发）；本地引擎按需从公开源下载 3 档 `mlx-community` 模型目录到 App 沙箱容器。`examples/asr-shims/` 仅提供不随安装包打包的可选示例（说明见 [examples/asr-shims/README.md](examples/asr-shims/README.md)）。

## 数据与隐私

- 录音、设置与绑定信息默认保存在本机 App 容器内（`~/Library/Containers/io.github.lionelsy.d3200bridge`），不会自动上传。
- 只有当你主动发送测试音频、点击「重新检查服务」、对已保存录音发起转写、开启实时转写（触发一次探测）或在录音且实时转写开启时，音频或录音才会发送到你配置的服务；未开启实时转写且无上述操作时不会发起 ASR 出站请求。使用本地引擎时音频只在本机 `127.0.0.1` 回环传输，不离开本机；使用云端服务时音频会离开本机。模型下载只在你主动点击下载 / 续传时连接模型来源（或自定义镜像）。
- ASR 多服务配置保存在 `asr_profiles.json`，敏感凭据按 profile 隔离保存在系统 Keychain 或 App 容器内 0600 文件 / 内存，不写入配置文件；本地引擎每次启动的随机 token 只保存在进程内存，经 stdin 管道写入 helper 的 `--token-stdin`，不出现在进程参数中，不落盘、不写入日志。
- 本机回环端口 `127.0.0.1:17890` 没有鉴权，App 启动后即监听；只有设备处于录音状态时才有 PCM 数据，但同机其他进程可以连接并读取录音期间的音频。本地转写 helper 的端口只绑定回环并使用每次启动的随机 token 鉴权（所有请求含 `/health` 都要求 `X-D3200-Token`，缺失或错误返回 401）；token 经 stdin 管道写入 helper 的 `--token-stdin`，不出现在进程参数中，但同一用户进程仍可能读取同一进程的 stdin 或内存，威胁模型仍是单用户 Mac。
- 桥接与 App 日志、本地录音都位于 App 容器内；日志位置和排查方法见 [INSTALL.md](INSTALL.md)，威胁模型、已知设计限制与漏洞报告方式见 [SECURITY.md](SECURITY.md)。
- 卸载脚本只移除驱动，不删除 App、本地录音与日志；彻底移除 App、容器、登录项与安装收据的步骤见 [INSTALL.md](INSTALL.md)。

## 已知限制与验证状态

- **端到端延迟**：设备到 App 约有 1–1.5 秒固有延迟（含设备时钟误差与固件/BLE 缓冲），桥接只能优化自己这一段；说完请稍等再按结束，或改用设备录音后转写。
- **仅支持 macOS**：没有 Windows 或 Linux 实现；驱动是 macOS 音频插件，桥接依赖 macOS 音频框架。
- **固件边界**：协议基线为 **04.92**，高于 04.92 基线的固件未验证；固件升级后协议可能变化。固件 03.56+ 的绑定密钥认证**尚未实现**，App 会给出固件提示，但不会改变绑定与录音行为。
- **不要使用聚合设备、不要与其它虚拟声卡混用**：聚合设备会让环回静音；系统输入与 Typeless 请直接选择 `soundcore Work`。
- **真机状态**：当前开发与离线验证环境为 macOS 27.2（Apple Silicon）；离线测试与门禁只覆盖不依赖硬件的逻辑，**通过不等于 macOS 14/15 实机运行或真实 D3200 音频已验证**，也不能代替真实录音豆与 Mac 上的逐项确认。以下功能仍需真机确认：BLE 配对与连接、设备按键录音、自动删除设备录音、Wi-Fi 导出与热点、驱动安装与重载、CoreAudio 实际输出、30 分钟 soak、macOS 14 / 15 实机运行 App 与 helper。Wi-Fi 一键流程的真机与跨 macOS 版本矩阵（覆盖 macOS 14 / 15 / 26 / 27 上的 CoreWLAN 与 `networksetup` 行为、无定位权限关联、热点记住与防回连、BLE 重连关闭热点、强制退出恢复及管理员授权场景）尚未执行，仍待逐项真机验收；蓝牙耳机切换时的默认输入守卫、应用内提示音、后台监听空闲休眠的唤醒、主窗口关闭/隐藏与恢复时的提醒横幅行为，也同样需要真机确认。
- **提醒只在应用内呈现**：不使用 macOS 通知中心；提醒通过提示音、未读角标、菜单栏面板「最近提醒」与主窗口横幅显示，App 隐藏到菜单栏时不会弹出系统通知。
- **未签名、未公证**：App 与驱动为 ad-hoc 签名，pkg 未签名且未公证，没有 Apple Developer ID；首次安装与打开需按 [INSTALL.md](INSTALL.md) 放行 Gatekeeper，且不要关闭 SIP 或 Gatekeeper。
- **云端 ASR 适配器**：所有云端服务适配器均以本地假服务完成离线契约测试，未使用真实服务账号或真实网络做端到端验证；服务商接口、模型可用性、配额与计费以官方为准，启用前请用「发送测试音频」核对并阅读对应隐私政策。
- **内置本地引擎**：默认不启动、不下载模型；Swift 离线引擎测试（覆盖回环鉴权、`--parent-pid` / 空闲退出、协议与生命周期、模型配置）与 Flutter 模型存储测试（覆盖逐文件校验与错误路径）通过不代表真机可用：真实 App 内 3 档模型下载与校验、沙箱内 helper 启动、真实语音转写质量 / 速度 / 内存、长音频与 30 分钟 soak、自定义镜像、真实 D3200 音频、macOS 14 / 15 实机运行均尚未完成真机验收；模型下载也依赖外部网络与公开源可用性。

## 常见问题

- **Typeless 或其他应用没声音或不出字**：确认系统「声音 → 输入」已选择 `soundcore Work`（虚拟麦克风）；Typeless 麦克风选择 `Auto-detect (soundcore Work)` 或 `soundcore Work` 并确认它有麦克风权限，其他应用则在其麦克风设置中选择 `soundcore Work`，可用系统输入电平或任意录音应用试录确认；设备不处于录音状态时没有实时音频，这并不代表桥接损坏。
- **系统声音设置里没有 `soundcore Work`**：确认已安装完整的 `D3200Bridge-Installer.pkg`（其中包含驱动 `D3200Mic.driver`），并按 [INSTALL.md](INSTALL.md) 的 Gatekeeper 放行与安装后检查处理；不要创建聚合设备，仍不可见时按 INSTALL 的排查步骤处理。
- **App 扫描不到录音豆**：确认录音豆已开机或唤醒且没有被手机占用（关闭手机蓝牙或飞书），可放回充电盒再取出；必要时在手机 App 中解绑后重试。
- **录音时系统输入没有电平**：先确认录音豆正处于录音状态（不录音时没有实时流），再确认系统输入选的是虚拟麦克风 `soundcore Work` 而不是蓝牙设备；仍无反应时按 [INSTALL.md](INSTALL.md) 查看日志与排查步骤。
- **安装时提示 pkg 已损坏或无法打开**：先确认 14 个资产全部校验通过且每行 `OK`；若校验通过后仍被拦截，通常是未签名、未公证包的 Gatekeeper 提示，按 [INSTALL.md](INSTALL.md) 的 Gatekeeper 说明仅本次放行，不要关闭 SIP 或 Gatekeeper。
- **升级后输入或麦克风选择失效**：从旧驱动或旧版 App 升级后，系统输入、输出与 Typeless 麦克风选择可能需要重新指定；App 数据容器不会自动迁移，详见 [INSTALL.md](INSTALL.md) 的「升级与迁移」与 [docs/migrate-from-preview.md](docs/migrate-from-preview.md)。
- **更多问题**：安装、卸载（需管理员权限）与排查问题见 [INSTALL.md](INSTALL.md) 的「常见问题」。

## 术语

术语表（蓝牙设备、虚拟麦克风、PcmTap、桥接 / helper、SoftAP 等）与架构不变量已迁至 [docs/architecture.md 的「术语」一节](docs/architecture.md#术语)；本标题保留以兼容旧链接。

## 文档

- [docs/README.md](docs/README.md)：全部公开文档的总索引，逐项标注语言与用途。
- [INSTALL.md](INSTALL.md)（[English](INSTALL.en.md)）：安装、Gatekeeper 放行、首次配置、升级与迁移、卸载、常见问题。
- [docs/install-from-source.md](docs/install-from-source.md)（[English](docs/install-from-source.en.md)）：从源码构建的前提、步骤与产物。
- [examples/asr-shims/README.md](examples/asr-shims/README.md)：可选的本地 ASR 示例（whisper.cpp server 直连原生 `/inference` 与 mlx-whisper 的 OpenAI 兼容 shim）；不随安装包打包，示例本身不内置模型、权重或运行时。
- [engine/README.md](engine/README.md)：本地转写 helper `pcm2text` 的接口、生命周期标记、模型后端与构建测试说明。
- [docs/migrate-from-preview.md](docs/migrate-from-preview.md)（[English](docs/migrate-from-preview.en.md)）：从旧预览版迁移本地数据与密钥。
- [docs/architecture.md](docs/architecture.md)（[English](docs/architecture.en.md)）：音频链路、技术规格、术语与硬性约束。
- 维护、发布与许可：[DEPLOYMENT.md](DEPLOYMENT.md)、[docs/RELEASING.md](docs/RELEASING.md)、[CONTRIBUTING.md](CONTRIBUTING.md)、[SECURITY.md](SECURITY.md)、[THIRD-PARTY.md](THIRD-PARTY.md)。
- 开发与子目录说明：[bridge/README.md](bridge/README.md)、[packaging/README.md](packaging/README.md)、[soundcore-manager/README.md](soundcore-manager/README.md)。

## 贡献与安全

- 欢迎 issue 与 pull request；提交前请阅读 [CONTRIBUTING.md](CONTRIBUTING.md) 与 [docs/contributing/verification.md](docs/contributing/verification.md)，并保持音频链路为 48 kHz / PCM16 / 单声道、设备与驱动身份不变。
- 请不要在公开 issue 或 PR 中贴出密钥、设备序列号、真实录音或未脱敏的日志。
- 安全问题请通过 [GitHub Security Advisories](https://github.com/lionelsy/d3200-bridge/security/advisories/new) 私下报告，不要先公开；威胁模型与已知风险见 [SECURITY.md](SECURITY.md)。
- 行为准则见 [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)；提交 PR 时请说明验证方式以及该项是否经过真机验证。

## 非官方声明

本项目是第三方、非官方项目，与 Anker Innovations、soundcore 及字节跳动 / 飞书（Lark）没有隶属、赞助、授权或背书关系。

设备协议来自社区逆向与上游开源项目，固件升级后协议可能失效。「soundcore Work」「Anker」等名称仅用于说明兼容的硬件与软件，权利归各自权利人。本仓库不包含厂商固件、厂商私钥或官方 App 的代码。

## 许可与第三方内容

- **自有代码与文档采用 MIT**：`bridge/`、`packaging/`、`engine/`（本地转写 helper `pcm2text` 的 Swift MLX 源码、清单、上游补丁、构建脚本与离线测试）、`examples/`、仓库文档，以及 `soundcore-manager/` 的本地修改与新增部分，版权为 **Copyright (c) 2026 Lionelsy**；根 [LICENSE](LICENSE) 是 MIT 全文加适用范围说明，归因与排除项见 [NOTICE](NOTICE)。
- **上游 `soundcore-manager/` 保持 MIT**：基于 [tacshi/Soundcore](https://github.com/tacshi/Soundcore)，上游 MIT 声明（**Copyright (c) 2026 Rocky Shi**）原样保留在 [soundcore-manager/LICENSE](soundcore-manager/LICENSE)，本地修改声明见 [soundcore-manager/LICENSE.local](soundcore-manager/LICENSE.local)。
- **`blackhole-src/` 可构建驱动的代码与构建文件为 GPL-3.0-only**：它是 BlackHole 0.7.1 的修改版（含 GPLv3 §5(a) 修改声明）；完整许可见 [blackhole-src/LICENSE](blackhole-src/LICENSE)，修改声明见 [blackhole-src/NOTICE](blackhole-src/NOTICE)。
- **`blackhole-src/` 中的上游文档与品牌素材不由本项目重新许可**：例如 `CHANGELOG.md`、`VERSION`、`Installer/*.html`、`Images/`、`BlackHole.icns` 等仍属 Existential Audio Inc. 或其权利人，不在本项目的 GPL-3.0-only 授权范围内。
- **`blackhole-src/README.md` 按 MIT 授权**：它是本项目重写的驱动说明，不是上游 README，明确不属于“上游文档与品牌素材不重新许可”之列；其中重复的上游版权与商标声明仍归 Existential Audio Inc.。
- **图片与品牌素材不在 MIT 或 GPL-3.0-only 授予范围内**：App 图标、App 内产品图、驱动图标 `D3200Mic.icns`、BlackHole 品牌素材与 Apple 系统截图的权利归各自权利人，仓库原有 26 个第三方/品牌图片文件全部保留（见 [NOTICE](NOTICE)）；`docs/images/workbench-placeholder.svg` 是本项目原创示意图，按 MIT 授权，不属于这 26 个文件，也不改动该声明。
- **分发驱动二进制时**：须按 GPLv3 §6 随包提供对应源码或书面 offer；同一 Release 随附固定 tag 的源码归档 `D3200Bridge-<version>-source.tar.gz`、`LICENSE`、`NOTICE`、`THIRD-PARTY.md` 与 `LICENSES.tar.gz`，详见 [THIRD-PARTY.md](THIRD-PARTY.md) 与 [docs/RELEASING.md](docs/RELEASING.md)。
- **全部软件依赖均采用 OSI 认可的开源许可（100% OSI）**：当前依赖树中的全部软件依赖均采用 OSI 认可的开源许可，不含自定义许可、非商业许可或来源许可限制的组件。该句只陈述当前软件依赖树（`soundcore-manager/pubspec.lock`、`engine/Package.resolved`、`LICENSES/pub-dependencies.tsv` 与 `LICENSES/native-dependencies.tsv`）；BLE 由 App 内原生 Swift 层直接使用系统框架 CoreBluetooth，不引入第三方 BLE 组件；本地转写 helper 为单一 Swift MLX 实现，其第三方 SwiftPM 依赖（`mlx-swift`、`mlx-audio-swift`、`swift-transformers`、`swift-huggingface`、`swift-jinja`、`swift-crypto`、`swift-asn1`、`swift-collections`、`swift-numerics`、`EventSource`、`yyjson`、`zstd`）为 MIT / Apache-2.0 / BSD-3-Clause，官方预编译 `Cmlx.xcframework` 包含 MIT / Apache-2.0 组件，随包的 `libswiftCompatibilitySpan.dylib` 来自 Swift 工具链；`swift-crypto` 内 vendored 的 XKCP（CC0 / 公有领域，不是 OSI 认可许可）未被链接，构建会校验 helper 与 sidecar 符号表中不含 XKCP / Keccak / Kangaroo / FIPS202 符号；Material Icons（CC BY 4.0 字体素材）、图片与品牌素材以及 `blackhole-src/` 中保留的上游文档与素材不在该句范围内。可选下载的模型权重（3 档 `mlx-community` 目录，Apache-2.0 / MIT，见 [THIRD-PARTY.md](THIRD-PARTY.md)）不进入仓库、不随仓库捆绑，也不计入依赖树。
- **其余第三方组件**：libopus（BSD-3-Clause）、Flutter / Dart（BSD-3-Clause）、Material Icons（Google，CC BY 4.0，署名见 [NOTICE](NOTICE)）、pointycastle / scrypt、helper 的 SwiftPM 依赖与 `Cmlx.xcframework` 等组件的完整清单、版本与许可全文见 [THIRD-PARTY.md](THIRD-PARTY.md) 与 [LICENSES/](LICENSES/)。
- **历史遗留驱动**：公开树不包含旧驱动 bundle；安装与卸载脚本只按 bundle 文件名与 bundle ID 识别并清理历史遗留驱动，不按显示名删除，详见 [INSTALL.md](INSTALL.md) 的「升级与迁移」。

以上是事实与许可范围说明，不构成法律意见；对外分发前建议咨询律师。

## 上游与致谢

- [tacshi/Soundcore](https://github.com/tacshi/Soundcore)：上游的 Flutter 客户端与协议笔记（MIT；Copyright (c) 2026 Rocky Shi）；本仓库的 `soundcore-manager/` 是其衍生作品。
- [ExistentialAudio/BlackHole](https://github.com/ExistentialAudio/BlackHole)：HAL 虚拟声卡驱动源码基础（GPL-3.0-only；上游文档与品牌素材不重新许可）。
- [ml-explore/mlx-swift](https://github.com/ml-explore/mlx-swift) 与 [Neywa-Labs/mlx-audio-swift](https://github.com/Neywa-Labs/mlx-audio-swift)：本地转写 helper 的 Swift MLX 运行时与模型加载基础；可选模型来自 `mlx-community` 仓库（权重许可见 [THIRD-PARTY.md](THIRD-PARTY.md)）。
- 以及 Flutter、Dart、libopus 等第三方依赖的作者；所有上游版权与许可声明均不因本项目而弱化或改变。
