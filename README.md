# D3200 Bridge — for soundcore Work（D3200）

把飞书版安克 AI 录音豆（D3200 / soundcore Work）变成 macOS 上任意应用都能直接使用的实时麦克风，同时提供本地离线语音转文字、时间戳分段、热词词典与 Wi-Fi 一键导出。

[English](README.en.md) · [安装指南](INSTALL.md) · [文档索引](docs/README.md) · [从源码构建](docs/install-from-source.md) · [更新日志](CHANGELOG.md)

[![Release v1.10.0 · macOS 14+ Apple Silicon](https://img.shields.io/badge/release-v1.10.0%20%C2%B7%20macOS%2014%2B%20Apple%20Silicon-2E5AD8)](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.10.0) [![legacy v1.3.0 · macOS 12+ universal](https://img.shields.io/badge/legacy-v1.3.0%20%C2%B7%20macOS%2012%2B%20universal-555555)](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.3.0) [![pkg unsigned | ad-hoc app/driver](https://img.shields.io/badge/pkg-unsigned%20%7C%20ad--hoc%20app%2Fdriver-C43C3F)](INSTALL.md#gatekeeper-放行) [![License: MIT + GPL-3.0-only](https://img.shields.io/badge/license-MIT%20%2B%20GPL--3.0--only-555555)](#许可与声明)

> **非官方说明**：本项目为第三方社区开源工具，与 Anker Innovations、soundcore 及字节跳动 / 飞书（Lark）没有任何隶属、授权或背书关系。
>
> **平台与签名**：最新 **`v1.10.0`** 仅支持 **Apple Silicon（M 系列）+ macOS 14.0+**；Intel Mac 或 macOS 12/13 请使用 legacy [`v1.3.0`](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.3.0)（universal，不含本地转写引擎）。安装包由 GitHub Actions 自动构建，**未签名、未公证**，首次打开如遇 Gatekeeper 拦截请按 [INSTALL.md](INSTALL.md#gatekeeper-放行) 放行（不要关闭 SIP 或 Gatekeeper）。

---

## 快速开始

1. **下载安装包**：前往 [v1.10.0 Release](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.10.0) 下载 **`D3200Bridge-Installer.pkg`**（同时安装 App 与虚拟麦克风驱动）。推荐一并下载 `SHA256SUMS.txt` 校验：
   ```bash
   shasum -a 256 -c --ignore-missing SHA256SUMS.txt
   ```
2. **安装**：升级前先从菜单栏退出旧版 `D3200 Bridge`，双击 `D3200Bridge-Installer.pkg` 并输入管理员密码。若遇 Gatekeeper 提示，请右键 → 打开，或在「系统设置 → 隐私与安全性」点 **仍要打开**。
3. **连接并开录**：
   - 打开 `D3200 Bridge`，允许**蓝牙**与**麦克风**权限（macOS 15+ 首次 Wi-Fi 导出需允许**本地网络**）；
   - 在系统「声音 → 输入」选择 **`soundcore Work`**，在 Typeless 选择 **`Auto-detect (soundcore Work)`** 或 **`soundcore Work`**；
   - 唤醒录音豆（关闭手机蓝牙/飞书占用），在 App 连接后点录音或直接按录音豆实体按键即可开始。

完整安装、迁移、卸载与故障排查见 [INSTALL.md](INSTALL.md)。

![D3200 Bridge 工作台示意图](docs/images/workbench-placeholder.svg)

---

## 核心功能

### 实时虚拟麦克风
- **低延迟音频链路**：实时解码录音豆 BLE 音频（48 kHz / PCM16 / 单声道），经 App 内置桥接写入虚拟麦克风 `soundcore Work`，供 Typeless、会议软件或任何录音应用直接使用。
- **四档声场 & 试音自检**：支持 `原声`（直通）/ `贴嘴` / `衣领` / `远端` 实时热切换，内置 3 秒试音自检与推荐声场；支持「防止蓝牙耳机抢走麦克风」默认输入守卫。
- **菜单栏常驻**：关窗隐藏到菜单栏继续工作，随时在菜单栏控制开始/暂停/结束录音与切换声场。

### 本地离线 & 云端语音转文字（可选，默认关闭）
- **内置 Apple Silicon 本地 MLX 引擎（`pcm2text`）**：音频全程留在本机不上传外网；默认不启动、不下载模型，在「设置 → 语音转文字与热词」支持 **ModelScope（魔搭）与 Hugging Face 双源**一键下载（可按需切换下载源或自定义镜像）3 档开源模型：
  - **Qwen3-ASR-0.6B (8-bit)**（默认推荐，约 1.01 GB，支持热词）
  - **Qwen3-ASR-1.7B (8-bit)**（旗舰精度，约 2.47 GB，支持热词）
  - **Whisper large-v3 (6-bit)**（多语言离线推荐，约 1.27 GB）
  - 支持为历史录音单独指定**离线转写模型**（例如实时用轻量模型、离线整段用更高精度模型）。
- **实时流式 + 整段离线 / 批量 / 设备端转写**：支持 App 按钮与录音豆实体按键实时流式转写；关闭「录音时自动转写」不会清空服务配置，且录音中途开关转写自动保存已有文字、零丢字；支持详情页一键整段转写、本地录音库多选批量转写，以及对设备端录音直接「下载并转写」。
- **云端与自定义服务**：内置火山引擎豆包、科大讯飞、通用 OpenAI 兼容（含 OpenAI、Groq、SiliconFlow、Together、Mistral、阿里云百炼等）与 `whisper.cpp`（`/inference`）预设，密钥隔离保存在系统 Keychain。

### 时间戳分段 & 自定义热词词典
- **时间轴分段阅读**：实时与离线转写均按自然停顿自动分段并附带精确毫秒时间戳，告别一整段文字墙；旧的无分段录音也会自动按句末标点分段排版。
- **点击跳转播放与逐段复制**：点击任意时间戳直接跳转到对应位置播放并高亮当前段；悬停或聚焦任意分段即可一键复制单段纯文本，也可切换时间戳显示或复制整篇文字稿。
- **热词词典与 CSV**：支持搜索、增删改、单条开关、批量粘贴与实时 UTF-8 2048 字节预算条；支持 **UTF-8 BOM CSV 导入 / 导出与模板导出**（Excel / Numbers 直接打开中文不乱码），实时与离线自动生效于 Qwen3-ASR。

### Linen Cobalt 桌面体验与设备安全
- **Linen Cobalt 浅/深双模式设计语言**：暖亚麻浅色 × 暖炭亚麻深色与钴蓝强调色、统一透明标题栏、macOS Source List 侧栏、8 秒真实电平实时录音卡片、两栏 macOS 设置表单与统一内联批量任务进度条，支持「跟随系统 / 浅色 / 深色」即时切换与简体中文 / English 双语；设置页整理为 **通用与外观 / 音频与设备 / 语音转文字与热词 / 存储与诊断** 四大分组。
- **多设备防误绑**：扫描列表按信号强度排序，显示 MAC 尾号与「本机已绑定 / 未配对 / 已被其他设备绑定」状态；以硬件 MAC 作为稳定归属键抵御 macOS BLE UUID 轮换，绝不静默抢连他人录音豆，手动连接他人已绑定设备需二次确认，重连自动核验序列号（SN）。
- **Wi-Fi 一键导出 & 安全删除策略**：在「录音库 → 设备端」一键自动连接录音豆热点批量下载、断开热点前完成完整性校验并自动恢复原 Wi-Fi（支持断点续传）；「用完自动清理设备录音」默认开启且只删除 App 发起并完整校验落盘的实时会话，设备按键独立录音一律保留（物理按键发起的录音在 App 与菜单栏中保持只读）。

---

## 工作原理与「两个同名的 soundcore Work」

```text
录音豆 soundcore Work（蓝牙设备）
  ──BLE──▶ D3200 Bridge（解码 48 kHz PCM16 → 127.0.0.1:17890）
             ├──▶ 内置桥接 pcm2blackhole ──▶ 虚拟麦克风 soundcore Work ──▶ Typeless 等应用
             └──▶ （可选）本地 MLX 引擎 pcm2text / 云端 ASR ──▶ 带时间戳文字稿
```

系统里有两个都叫 **`soundcore Work`** 的对象，排查问题时注意区分：

| 对象 | 含义 | 查看位置 |
|---|---|---|
| **蓝牙设备** | 录音豆硬件广播的 BLE 名称 | App「设备」页、蓝牙扫描列表 |
| **虚拟麦克风** | `D3200Mic.driver` 提供的系统虚拟输入设备 | 系统「声音 → 输入」、Typeless 麦克风列表 |

> **请勿创建聚合设备（Aggregate Device）**：把虚拟声卡放进聚合设备会导致环回静音；直接在系统和应用中选择 `soundcore Work` 即可。

---

## 系统要求

| 版本 | 适用设备与系统 | 说明 |
|---|---|---|
| **`v1.10.0`（最新）** | Apple Silicon（M 系列）+ **macOS 14.0+** | Linen Cobalt 原生菜单栏弹出面板改版与桌面精修、设置页重构、物理按键录音只读保护与录音期 WAV 统计修复 |
| **[`v1.3.0`](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.3.0)（Legacy）** | Intel Mac 或 **macOS 12 / 13**（universal） | 仅含蓝牙录音与虚拟麦克风，不含 `pcm2text` 本地转写 |

普通用户通过 `.pkg` 安装不需要 Xcode 或 Flutter，仅安装/卸载驱动需要管理员密码；如需自行编译请看 [从源码构建](docs/install-from-source.md)。本项目仅支持 macOS。

---

## 常见问题速查

- **Typeless 没声音或不出字**：确认系统「声音 → 输入」和 Typeless 麦克风都选了 `soundcore Work`，确认录音豆正处于**录音状态**（不录音时无实时音频），且 App 与 Typeless 均已授予麦克风权限。
- **声音设置里看不到 `soundcore Work`**：确认安装的是完整一键包 `D3200Bridge-Installer.pkg`（或重装 `D3200Mic-Driver.pkg`）；覆盖安装后首次启动桥接可能需要等待数十秒重新加载驱动。
- **App 扫描不到录音豆**：确认录音豆已唤醒且未被手机蓝牙或飞书占用（先关闭手机蓝牙或放回充电盒再取出）。
- **安装提示“无法打开”或“已损坏”**：先用 `SHA256SUMS.txt` 校验通过，再右键 → 打开或在「隐私与安全性」点**仍要打开**。
- **结尾偶尔少一两个字**：蓝牙与固件链路存在约 1–1.5 秒固有延迟，说完稍停半秒再结束即可。

更多问题（日志位置、旧版迁移、彻底卸载等）见 [INSTALL.md](INSTALL.md)。

---

## 隐私、边界与验证说明

- **默认纯本地**：录音、设置、热词与文字稿均保存在本机沙箱容器（`~/Library/Containers/io.github.lionelsy.d3200bridge`），默认不联网、不上传任何音频。
- **按需外连**：模型权重只在你主动点击下载时拉取；云端 ASR 只在你手动配置并触发转写/测试时发送音频。
- **固件边界**：协议基于 **04.92** 基线，更高固件未验证；固件 03.56+ 绑定密钥认证尚未实现。
- **测试边界**：本仓库离线单元测试与云端 CI（4,313 项 Flutter 测试 / 0 跳过 + 63 项引擎离线测试 + 桥接与驱动宿主测试 + 静态与打包门禁）均通过；涉及具体机型硬件、macOS 14/15 实机与长时间 30 分钟 soak 仍受硬件环境边界约束。安全威胁模型与漏洞私下报告请见 [SECURITY.md](SECURITY.md)（[GitHub Security Advisories](https://github.com/lionelsy/d3200-bridge/security/advisories/new)）。

---

## 文档导航

- **普通用户**：[安装、放行与卸载](INSTALL.md) · [English Install Guide](INSTALL.en.md) · [更新日志](CHANGELOG.md)
- **开发者与维护者**：[公开文档总索引](docs/README.md) · [从源码构建](docs/install-from-source.md) · [架构与技术规格](docs/architecture.md) · [贡献指南](CONTRIBUTING.md) · [发布流程](docs/RELEASING.md)

---

## 许可与声明

- **自有代码与文档（MIT）**：`bridge/`、`packaging/`、`engine/`、`examples/`、文档及 `soundcore-manager/` 的本地修改采用 MIT（`Copyright (c) 2026 Lionelsy`），详见 [LICENSE](LICENSE) 与 [NOTICE](NOTICE)。
- **上游客户端（MIT）**：`soundcore-manager/` 衍生自 [tacshi/Soundcore](https://github.com/tacshi/Soundcore)（`Copyright (c) 2026 Rocky Shi`），原样保留 [soundcore-manager/LICENSE](soundcore-manager/LICENSE)。
- **虚拟声卡驱动（GPL-3.0-only）**：`blackhole-src/` 中可构建驱动的代码与构建文件改自 [BlackHole 0.7.1](https://github.com/ExistentialAudio/BlackHole)，按 **GPL-3.0-only** 授权（[LICENSE](blackhole-src/LICENSE) / [NOTICE](blackhole-src/NOTICE)）；该目录中的上游文档与品牌素材不由本项目重新许可，`blackhole-src/README.md` 为本项目重写的说明（MIT）。每次 Release 同发对应 tag 完整源码归档（GPLv3 §6）。
- **素材与依赖**：App 图标、产品图、驱动图标与第三方品牌图片权利归各自权利人，不在本项目许可授予范围内；当前依赖树中的全部软件依赖均采用 OSI 认可的开源许可（BLE 直接使用系统 CoreBluetooth，无第三方 BLE 插件），完整组件与许可清单见 [THIRD-PARTY.md](THIRD-PARTY.md) 与 [LICENSES/](LICENSES/)。

感谢 [tacshi/Soundcore](https://github.com/tacshi/Soundcore)、[ExistentialAudio/BlackHole](https://github.com/ExistentialAudio/BlackHole)、[ml-explore/mlx-swift](https://github.com/ml-explore/mlx-swift) 与 [Neywa-Labs/mlx-audio-swift](https://github.com/Neywa-Labs/mlx-audio-swift) 等开源项目。
