# D3200 Bridge 公开文档索引

本索引列出仓库中的公开文档、模板与上游材料；路径按仓库根相对路径展示，链接从本文件（`docs/`）解析。语言标签：`中文`、`English`、`中英混合`、`模板（中英）`、`English（上游，不重新许可）`、`English（本项目重写，MIT）`。

## 核心入口

| 路径 | 受众 | 语言 | 用途 |
|---|---|---|---|
| [README.md](../README.md) | 所有人 | 中文 | 项目总览、产品身份、快速开始、架构摘要、非官方声明与许可披露。 |
| [README.en.md](../README.en.md) | 所有人 | English | 英文项目总览与快速开始。 |
| [INSTALL.md](../INSTALL.md) | 新用户 | 中文 | 安装、Gatekeeper 放行、首次配置、升级与迁移提示、卸载、常见问题。 |
| [INSTALL.en.md](../INSTALL.en.md) | 新用户 | English | 英文安装、升级与 FAQ。 |
| [docs/install-from-source.md](install-from-source.md) | 开发者 | 中文 | 从源码构建 App、驱动、桥接、`pcm2text` 与安装包。 |
| [docs/install-from-source.en.md](install-from-source.en.md) | 开发者 | English | 英文从源码构建说明。 |
| [docs/architecture.md](architecture.md) | 贡献者 / 所有人 | 中文 | 术语、架构、数据通路、配置默认值与关键约束（含输入/输出控制解耦摘要）。 |
| [docs/architecture.en.md](architecture.en.md) | 贡献者 / 所有人 | English | 英文架构与约束。 |
| [docs/RELEASING.md](RELEASING.md) | 维护者 | 中文 | 未签名二进制 Release 的冻结 tag 构建、Draft 上传、校验与人工发布流程。 |
| [CONTRIBUTING.md](../CONTRIBUTING.md) | 贡献者 | 中文 | 开发环境、仓库结构、验证要求、硬性约定与许可边界。 |
| [docs/contributing/verification.md](contributing/verification.md) | 贡献者 / 维护者 | 中英混合 | 自动/手动门禁、结果口径、GUI/硬件验收边界与记录模板。 |
| [SECURITY.md](../SECURITY.md) | 报告者 / 所有人 | 中文 | 威胁模型、漏洞报告渠道（GitHub Security Advisories）与已知风险。 |
| [CODE_OF_CONDUCT.md](../CODE_OF_CONDUCT.md) | 社区成员 | 中文导言 + Contributor Covenant 2.1 英文原文 | 行为准则与举报渠道。 |
| [CHANGELOG.md](../CHANGELOG.md) | 所有人 | 中文 | 版本变更历史。 |

## 许可与合规

| 路径 | 用途 |
|---|---|
| [LICENSE](../LICENSE)、[NOTICE](../NOTICE)、[THIRD-PARTY.md](../THIRD-PARTY.md) | 根许可范围、修改声明与第三方组件清单。 |
| [LICENSES/](../LICENSES/) | 第三方许可全文、SwiftPM/原生依赖清单与校验和。 |
| [soundcore-manager/LICENSE](../soundcore-manager/LICENSE)、[soundcore-manager/LICENSE.local](../soundcore-manager/LICENSE.local) | 上游 MIT 与本地新增独立 MIT 声明。 |
| [blackhole-src/LICENSE](../blackhole-src/LICENSE)、[blackhole-src/NOTICE](../blackhole-src/NOTICE) | GPL-3.0-only 与修改声明。 |

## 子目录与构建说明

| 路径 | 受众 | 语言 | 用途 |
|---|---|---|---|
| [packaging/README.md](../packaging/README.md) | 构建者 / 维护者 | 中文 | 打包、校验、产物结构、部署机验收/soak/回滚、安装与卸载脚本。 |
| [packaging/install-notes.txt](../packaging/install-notes.txt) | 最终用户（随 Release 提供） | 中文 | 精简安装说明：校验和、Gatekeeper、升级与卸载。 |
| [packaging/driver/DEPRECATED.md](../packaging/driver/DEPRECATED.md) | 维护者 / 迁移用户 | English | 两代历史遗留驱动 bundle 文件名与 bundle ID 对照。 |
| [bridge/README.md](../bridge/README.md) | 贡献者 / 调试者 | 中文 | `pcm2blackhole` 机制、构建、自测、soak 与故障排查。 |
| [engine/README.md](../engine/README.md) | 开发者 | English | 本地转写 helper `pcm2text` 接口、生命周期、模型后端与构建测试。 |
| [soundcore-manager/README.md](../soundcore-manager/README.md) | 贡献者 / 调试者 | 中文 | Flutter App 结构、构建、测试与 ASR 说明。 |
| [examples/asr-shims/README.md](../examples/asr-shims/README.md) | 开发者 | 中文 | 可选本地 ASR 示例；不随安装包分发。 |
| [docs/images/README.md](images/README.md) | 截图贡献者 | 中文 | 截图与占位图规范。 |
| [packaging/ci/release-notes-template.md](../packaging/ci/release-notes-template.md) | 维护者 | 模板（中英） | Release notes 双语模板与必备披露。 |
| [.github/pull_request_template.md](../.github/pull_request_template.md) | 贡献者 | 模板（中英） | PR 摘要、测试证据与许可检查清单。 |

## 上游材料

| 路径 | 语言 | 用途 |
|---|---|---|
| [blackhole-src/README.md](../blackhole-src/README.md) | English（本项目重写，MIT） | 本项目重写的驱动说明。 |
| [blackhole-src/LICENSE](../blackhole-src/LICENSE) | English（上游，不重新许可） | BlackHole 0.7.1 GPL-3.0-only 许可全文。 |
| [blackhole-src/NOTICE](../blackhole-src/NOTICE) | English（上游，不重新许可） | 修改版声明与上游版权。 |
| [blackhole-src/CHANGELOG.md](../blackhole-src/CHANGELOG.md) | English（上游，不重新许可） | 上游变更记录。 |

上游文档与品牌素材不由本项目重新许可，权利归各自权利人。新增、移动、重命名或删除公开文档时必须同步本索引。
