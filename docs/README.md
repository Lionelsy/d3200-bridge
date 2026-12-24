# D3200 Bridge 公开文档索引

- 本索引列出仓库中的公开文档、模板与上游材料，并为每项标注语言与用途。
- “路径”列按仓库根相对路径展示；链接从本文件（`docs/`）出发解析：根文件用 `../`，同目录文件直接用文件名，`.github/` 用 `../.github/`，`docs/images/` 用 `images/`。
- 语言标注使用文末固定词表。

## 英文入口

大多数开发、维护与设计文档只有中文；以下入口提供英文版，英文版在指向仅中文文档时标注 `(Chinese)`。

- [README.en.md](../README.en.md) — 英文项目总览、产品身份、快速开始、非官方声明与许可披露。
- [INSTALL.en.md](../INSTALL.en.md) — 英文安装（未签名 pkg 安装）、Gatekeeper 放行、首次配置、升级与迁移、卸载与 FAQ；从源码构建另见 [docs/install-from-source.en.md](install-from-source.en.md)。
- [docs/install-from-source.en.md](install-from-source.en.md) — 英文从源码构建 App、驱动与安装包的前提与步骤。
- [docs/migrate-from-preview.en.md](migrate-from-preview.en.md) — 英文旧容器数据手动迁移与 Keychain 自动迁移指南。
- [docs/architecture.en.md](architecture.en.md) — 英文术语、架构、数据通路、配置默认值与关键约束。

## 用户与安装

新用户从 [README.md](../README.md) 开始，再按 [INSTALL.md](../INSTALL.md) 安装（常见问题见其「常见问题」，英文版为 FAQ）；从源码构建见 [install-from-source.md](install-from-source.md)，从旧预览版升级见 [migrate-from-preview.md](migrate-from-preview.md)。Release 二进制由 GitHub Actions 从冻结 tag/SHA 构建，App 与驱动为 ad-hoc 签名、pkg 未签名且未公证；当前已发布 [`v1.4.0`](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.4.0)（2026-12-23，arm64-only、macOS 14.0+，含 Swift MLX `pcm2text` 本地引擎），面向 Intel Mac 与 macOS 12/13 的 legacy 版本为 `v1.3.0`（universal、macOS 12.0+）。首次打开可能被 Gatekeeper 拦截，按 INSTALL 的说明放行（不要关闭 SIP 或 Gatekeeper）。

下载 Release 资产后，把本 Release 的全部 14 个资产（13 个被校验文件 + `SHA256SUMS.txt` 本身）放在同一目录并执行 `shasum -a 256 -c SHA256SUMS.txt`，全部 OK 才继续，任何 FAIL（含缺失文件）都不要安装；只校验部分已下载文件时必须用 `shasum -a 256 -c --ignore-missing SHA256SUMS.txt`，它只证明已下载文件未损坏，不证明资产集或 Release 完整。

| 路径 | 受众 | 语言 | 用途 |
|---|---|---|---|
| [README.md](../README.md) | 新用户 / 所有人 | 中文 | 项目总览、产品身份、快速开始、架构摘要、非官方声明与许可披露。 |
| [README.en.md](../README.en.md) | 新用户 / 所有人 | English | 英文项目总览、产品身份、快速开始、非官方声明与许可披露。 |
| [INSTALL.md](../INSTALL.md) | 新用户 | 中文 | 安装（未签名 pkg 安装）、Gatekeeper 放行、首次配置、升级与迁移、卸载、常见问题；从源码构建另见 [install-from-source.md](install-from-source.md)。 |
| [INSTALL.en.md](../INSTALL.en.md) | 新用户 | English | 英文安装（未签名 pkg 安装）、Gatekeeper 放行、首次配置、升级与迁移、卸载与 FAQ；从源码构建另见 [install-from-source.en.md](install-from-source.en.md)。 |
| [docs/install-from-source.md](install-from-source.md) | 开发者 / 构建者 | 中文 | 从源码构建 App、驱动与安装包的前提与步骤。 |
| [docs/install-from-source.en.md](install-from-source.en.md) | 开发者 / 构建者 | English | 英文从源码构建 App、驱动与安装包的前提与步骤。 |
| [docs/migrate-from-preview.md](migrate-from-preview.md) | 旧预览版用户 | 中文 | 旧容器数据手动迁移与 Keychain 自动迁移。 |
| [docs/migrate-from-preview.en.md](migrate-from-preview.en.md) | 旧预览版用户 | English | 旧容器数据手动迁移与 Keychain 自动迁移。 |
| [docs/architecture.md](architecture.md) | 进阶用户 / 贡献者 | 中文 | 术语、组件架构、数据通路、配置默认值与关键实现约束。 |
| [docs/architecture.en.md](architecture.en.md) | 进阶用户 / 贡献者 | English | 英文术语、架构、数据通路、配置默认值与关键约束。 |
| [docs/audio-input-independence.md](audio-input-independence.md) | 遇到输入消失的用户 / 维护者 | 中文 | 虚拟麦克风输入与输出静音/音量解耦的根因、修复与部署机验证状态。 |
| [CHANGELOG.md](../CHANGELOG.md) | 用户 / 贡献者 | 中文 | 版本变更记录与版本号事实。 |
| [docs/README.md](README.md) | 所有人 | 中文 | 本索引：公开文档入口、语言标注与维护规则。 |

## 示例

语音转文字是可选功能，设置页提供「关闭 / 本地模型 / 云端 / 自定义」三档模式、服务列表与弹窗编辑，支持内置本地引擎（独立 helper `pcm2text`，Swift MLX 实现，仅 Apple Silicon arm64 / macOS 14.0+，随 App 分发 `Cmlx.framework` 与 `libswiftCompatibilitySpan.dylib`；用户按需下载 3 档 OSI 许可的 `mlx-community` MLX safetensors 模型目录，约 0.87–2.47 GB）、OpenAI 兼容（含阿里云百炼）、原生 `/inference` 与火山 / 讯飞云端适配器（内置 13 条预设）；云端适配器仅通过本地假服务完成离线契约测试，未使用真实服务账号或真实网络做端到端验证；除内置本地 helper `pcm2text` 外，仓库与安装包不内置云端 ASR 服务端或模型权重（`*.safetensors` 权重文件不入库），模型文件只在用户明确操作时按固定文件清单下载到 App 沙箱容器并逐文件校验字节数与 SHA-256，整体提交后写入 `manifest.json`。以下示例仅供自行搭建本地 ASR 服务时参考，不随安装包打包。

| 路径 | 受众 | 语言 | 用途 |
|---|---|---|---|
| [examples/asr-shims/README.md](../examples/asr-shims/README.md) | 自行搭建本地 ASR 的用户 / 贡献者 | 中文 | 可选 ASR 示例：whisper.cpp server 直连原生 `/inference`（`127.0.0.1:8080`、批量、免 Key）与 mlx-whisper 的 OpenAI 兼容 shim（`127.0.0.1:8390`）的启动步骤、预设用法与隐私提醒。 |
| [examples/asr-shims/mlx_whisper_shim.py](../examples/asr-shims/mlx_whisper_shim.py) | 自行搭建本地 ASR 的用户 / 贡献者 | English | 极简 OpenAI 兼容 HTTP shim（Python 3 标准库）：`/health`、`/v1/models`、`/v1/audio/transcriptions`，仅在转写时惰性导入 `mlx_whisper`；不内置模型、权重或运行时。 |
| [engine/README.md](../engine/README.md) | 贡献者 / 调试者 | English | 本地转写 helper `pcm2text`（Swift MLX）的接口、鉴权、生命周期标记、VAD 分段、模型家族、分发/构建与离线测试说明。 |

示例按项目 MIT 许可（根 [LICENSE](../LICENSE) 覆盖）；`mlx-whisper` 等第三方工具不在本仓库内，遵循各自许可。

## 合规、安全与社区

许可与安全披露以根 `LICENSE`、`NOTICE`、`THIRD-PARTY.md` 为准；安全漏洞只通过 GitHub Security Advisories 私下报告，不要开公开 Issue。

| 路径 | 受众 | 语言 | 用途 |
|---|---|---|---|
| [LICENSE](../LICENSE) | 所有人 / 分发者 | English | MIT 全文与适用范围（自有代码与文档 Copyright (c) 2026 Lionelsy；保留 soundcore-manager 上游 MIT 声明）。 |
| [NOTICE](../NOTICE) | 所有人 / 分发者 | 中文 | 版权归属、上游归因、图片权利、排除项与 26 个第三方/品牌图片声明。 |
| [THIRD-PARTY.md](../THIRD-PARTY.md) | 所有人 / 分发者 | 中文 | 第三方组件、版本、许可证清单、已知例外与 GPLv3 §6 对应源码说明。 |
| [SECURITY.md](../SECURITY.md) | 报告者 / 所有人 | 中文 | 威胁模型、漏洞报告渠道（GitHub Security Advisories）与已知风险。 |
| [CODE_OF_CONDUCT.md](../CODE_OF_CONDUCT.md) | 社区成员 | 中文导言 + Contributor Covenant 2.1 英文原文 | 行为准则、适用范围与举报渠道。 |

许可要点：自有代码与文档采用 MIT（Copyright (c) 2026 Lionelsy，含 `engine/` 的 `pcm2text` helper）；上游 `soundcore-manager/` 保持 MIT（Copyright (c) 2026 Rocky Shi），许可见 [soundcore-manager/LICENSE](../soundcore-manager/LICENSE)；`blackhole-src/` 中可构建驱动的代码与构建文件为 GPL-3.0-only，上游文档与品牌素材不由本项目重新许可（其中 `blackhole-src/README.md` 是本项目重写的驱动说明、按 MIT 授权，不属于“上游文档与品牌素材不重新许可”之列），许可见 [blackhole-src/LICENSE](../blackhole-src/LICENSE) 与 [blackhole-src/NOTICE](../blackhole-src/NOTICE)；图片与品牌素材不在本项目 MIT 或 GPL-3.0-only 授予范围内。分发驱动二进制须按 GPLv3 §6 随包提供对应源码或书面 offer，同一 Release 随附固定 tag 源码归档、`LICENSE`、`NOTICE`、`THIRD-PARTY.md` 与 `LICENSES.tar.gz`。

当前依赖树中的全部软件依赖均采用 OSI 认可的开源许可，不含自定义许可、非商业许可或来源许可限制的组件。该句只陈述当前软件依赖树（`soundcore-manager/pubspec.lock`、`LICENSES/pub-dependencies.tsv` 与原生依赖 `LICENSES/native-dependencies.tsv`；后者对应 `engine/Package.resolved` 固定的 SwiftPM 传递依赖：`mlx-swift` 0.33.1、`mlx-audio-swift` v0.2.2、`swift-transformers`、`swift-huggingface`、`swift-jinja`、`swift-crypto`、`swift-asn1`、`swift-collections`、`swift-numerics`、`EventSource`、`yyjson` 与 `zstd`，许可为 MIT / Apache-2.0 / BSD-3-Clause；`Cmlx.xcframework` 内包含 MLX / mlx-c、{fmt}、nlohmann/json、PocketFFT（MIT / BSD-3-Clause）与 metal-cpp（Apache-2.0）；`swift-crypto` 内的 BoringSSL 源码声明为 Apache-2.0（部分文件 ISC），macOS 构建中 `Crypto` 目标委托系统 CryptoKit、helper 未链接 BoringSSL 符号）；BLE 由 App 内原生 Swift 层直接使用系统框架 CoreBluetooth，不引入第三方 BLE 组件；`swift-crypto` 内 vendored 的 XKCP 声明为 CC0（公有领域），未被链接进最终 helper（符号数为 0），不计入已链接依赖；随包分发的 `libswiftCompatibilitySpan.dylib` 是 Apple Swift 工具链的运行库兼容库（许可文本随 `LICENSES/` 收录）；Material Icons（CC BY 4.0 字体素材）、图片与品牌素材以及 `blackhole-src/` 中保留的上游文档与素材不在该句范围内。可选下载的 3 档 MLX safetensors 模型目录权重（Apache-2.0 / MIT）不进入仓库、不随仓库捆绑，也不计入依赖树。完整第三方清单见 [THIRD-PARTY.md](../THIRD-PARTY.md)，许可全文见 [LICENSES/](../LICENSES/)。

## 贡献、验证与发布

离线门禁与单元测试不等于真机验收；BLE 配对/连接、设备按键录音、自动删除、Wi-Fi 导出/热点、驱动安装/重载、CoreAudio 实际输出与 30 分钟 soak 等真机项未在离线门禁中覆盖；本地转写 helper 在真实 App 内的模型下载、沙箱内启动、真实 D3200 音频（中文 / 中英混合）转写质量 / 速度 / 内存、长音频与 30 分钟 soak、自定义镜像仍未完成真机验收；当前 `v1.4.0` Release（与当前 `main` 源码构建）为 Apple Silicon（arm64）与 macOS 14.0+ 构建（legacy `v1.3.0` Release 按其冻结 tag 为 universal、macOS 12.0+），尚未在 macOS 14 / 15 实机上运行验证（含随包 `libswiftCompatibilitySpan.dylib` 在该系统上的加载与 `Cmlx.framework` 在真实 App bundle 内的签名/运行）。固件 03.56+ 的绑定密钥认证未实现，高于 04.92 基线未验证。

| 路径 | 受众 | 语言 | 用途 |
|---|---|---|---|
| [CONTRIBUTING.md](../CONTRIBUTING.md) | 贡献者 | 中文 | 开发约定、硬性技术约束、许可边界与 Issue/PR 流程。 |
| [docs/contributing/verification.md](contributing/verification.md) | 贡献者 / 维护者 | 中英混合 | 各门禁覆盖范围、通过标准、blocked 记录与离线/硬件验证边界。 |
| [docs/RELEASING.md](RELEASING.md) | 维护者 | 中文 | 未签名二进制 Release 的冻结 tag 构建、Draft 上传、校验、人工发布与发布后核对。 |
| [DEPLOYMENT.md](../DEPLOYMENT.md) | 部署机操作者 / 维护者 | 中文 | 源码构建、部署机验收、30 分钟 soak、看门狗验收与回滚。 |
| [packaging/README.md](../packaging/README.md) | 构建者 / 维护者 | 中文 | 打包、校验、安装包结构、安装与卸载脚本说明。 |
| [packaging/install-notes.txt](../packaging/install-notes.txt) | 最终用户（随 Release 提供） | 中文 | 精简安装说明：校验和、Gatekeeper 放行、安装、升级与卸载。 |
| [packaging/driver/DEPRECATED.md](../packaging/driver/DEPRECATED.md) | 维护者 / 迁移用户 | English | 两代历史遗留驱动 bundle 的文件名与 bundle ID 对照（只按文件名 + bundle ID 判断）。 |
| [bridge/README.md](../bridge/README.md) | 贡献者 / 调试者 | 中文 | `pcm2blackhole` 桥接原理、构建、调试、自测与故障排查。 |
| [soundcore-manager/README.md](../soundcore-manager/README.md) | 贡献者 / 调试者 | 中文 | Flutter App 的结构、构建、运行、测试与可选语音转文字说明（三档模式、本地引擎与模型管理、弹窗编辑与本地 / 云端适配器）。 |
| [docs/ui/design-technical-spec.md](ui/design-technical-spec.md) | 贡献者 / 设计维护者 | 中文 | 菜单栏 NSPopover、多选整理与分阶段实施的交互与技术设计规格。 |
| [docs/ui/design-visual-spec.md](ui/design-visual-spec.md) | 贡献者 / 设计维护者 | 中文 | 音频工作台的视觉设计规格与落地更新记录。 |
| [docs/images/README.md](images/README.md) | 截图贡献者 / 维护者 | 中文 | 截图与占位图规范；当前唯一占位图 `docs/images/workbench-placeholder.svg` 为本项目原创示意图、按 MIT 授权，不属于 `NOTICE` 的 26 个第三方/品牌图片。 |

## 模板

| 路径 | 受众 | 语言 | 用途 |
|---|---|---|---|
| [.github/ISSUE_TEMPLATE/bug_report.yml](../.github/ISSUE_TEMPLATE/bug_report.yml) | 报告问题的用户 | 模板（中英） | Bug 报告模板（含非官方声明与隐私提醒）。 |
| [.github/ISSUE_TEMPLATE/feature_request.yml](../.github/ISSUE_TEMPLATE/feature_request.yml) | 提出建议的用户 | 模板（中英） | 功能请求模板（含非官方声明与隐私提醒）。 |
| [.github/ISSUE_TEMPLATE/config.yml](../.github/ISSUE_TEMPLATE/config.yml) | 维护者 / 报告问题的用户 | 模板（中英） | Issue 模板停用开关与联系链接（安全报告走 Security Advisories）。 |
| [.github/pull_request_template.md](../.github/pull_request_template.md) | 贡献者 | 模板（中英） | PR 摘要、测试证据、真机项与许可/保密检查清单。 |
| [packaging/ci/release-notes-template.md](../packaging/ci/release-notes-template.md) | 维护者 | 模板（中英） | 版本无关的 Release notes 双语模板（未签名披露、校验和与 GPLv3 §6 对应源码）。 |

## 上游材料

| 路径 | 受众 | 语言 | 用途 |
|---|---|---|---|
| [blackhole-src/README.md](../blackhole-src/README.md) | 驱动贡献者 / 维护者 | English（本项目重写，MIT） | 本项目重写的驱动说明，非上游 README，按 MIT 授权。 |
| [blackhole-src/LICENSE](../blackhole-src/LICENSE) | 所有人 / 分发者 | English（上游，不重新许可） | BlackHole 0.7.1 上游 GPL-3.0-only 许可全文与商标声明。 |
| [blackhole-src/NOTICE](../blackhole-src/NOTICE) | 所有人 / 分发者 | English（上游，不重新许可） | BlackHole 0.7.1 修改版声明、上游版权与修改日期。 |
| [blackhole-src/CHANGELOG.md](../blackhole-src/CHANGELOG.md) | 驱动贡献者 / 维护者 | English（上游，不重新许可） | 上游 BlackHole 变更记录。 |
| [blackhole-src/.github/ISSUE_TEMPLATE/bug_report.yml](../blackhole-src/.github/ISSUE_TEMPLATE/bug_report.yml) | 上游反馈者 | English（上游，不重新许可） | 上游 BlackHole Bug 报告模板（指向 BlackHole 社区）。 |
| [blackhole-src/.github/ISSUE_TEMPLATE/config.yml](../blackhole-src/.github/ISSUE_TEMPLATE/config.yml) | 上游反馈者 | English（上游，不重新许可） | 上游 BlackHole Issue 模板联系链接配置。 |

上表中的上游文档与品牌素材不由本项目重新许可，权利归各自权利人；`blackhole-src/README.md` 是本项目重写、按 MIT 授权，不属于“上游文档与品牌素材不重新许可”之列。

## 语言标签与维护

- `中文`：仅中文正文（本索引 `docs/README.md` 与 `docs/images/README.md` 均为仅中文，不提供英文版）。
- `English`：英文文档；`中英混合`：正文中英对照或逐节双语（如 `docs/contributing/verification.md`）。
- `English（上游，不重新许可）`：来自上游 BlackHole 的英文材料，不由本项目重新许可。
- `English（本项目重写，MIT）`：本项目重写并按 MIT 授权的英文材料（`blackhole-src/README.md`）。
- `模板（中英）`：供 Issue、PR 与 Release 使用的双语模板。
- `中文导言 + Contributor Covenant 2.1 英文原文`：`CODE_OF_CONDUCT.md` 的中文导言加英文原文。

维护规则：新增、移动、重命名或删除公开文档时必须同步本索引；路径列保持仓库根相对路径，链接保持从 `docs/` 解析的相对路径。
