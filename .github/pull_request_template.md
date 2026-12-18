> **非官方声明 / Unofficial notice**：本项目是第三方、非官方项目，与 Anker Innovations、soundcore 及字节跳动 / 飞书（Lark）没有隶属、赞助、授权或背书关系。This is a third-party, unofficial project; it is not affiliated with, sponsored by, authorized by, or endorsed by Anker Innovations, soundcore, or ByteDance / Feishu (Lark).
>
> **隐私提醒 / Privacy**：提交前请确认没有包含 API Key、序列号、Wi-Fi 密码、配对/解密材料、含用户名的绝对路径或真实录音/听写内容。 / Confirm this PR contains no API keys, serial numbers, Wi-Fi passwords, pairing/decryption material, absolute paths containing a username, or real recordings/transcripts.
>
> **安全漏洞 / Security vulnerabilities**：不要开公开 PR 或 Issue；请按 [SECURITY.md](https://github.com/lionelsy/d3200-bridge/blob/main/SECURITY.md) (Chinese) 与 [GitHub Security Advisories](https://github.com/lionelsy/d3200-bridge/security/advisories/new) 私下报告。 / Do not open a public PR or issue for security vulnerabilities; report them privately via [SECURITY.md](https://github.com/lionelsy/d3200-bridge/blob/main/SECURITY.md) (Chinese) and [GitHub Security Advisories](https://github.com/lionelsy/d3200-bridge/security/advisories/new).

## 摘要 / Summary

<!-- 这个 PR 做了什么、为什么需要；关联 Issue 用 "Closes #123" 写在下文 / What this PR changes and why; link issues with "Closes #123" below -->

## 变更类型 / Type of change

- [ ] Bug 修复 / Bug fix
- [ ] 新功能 / Feature
- [ ] 重构 / 性能 / Refactor or performance
- [ ] 测试 / Tests
- [ ] 文档 / 打包 / Docs or packaging
- [ ] 依赖 / 许可 / Dependencies or licensing

## 关联 Issue / Related issue

<!-- 例如 Closes #123；没有就写“无” / e.g. Closes #123, or "none" -->

## 测试证据 / Test evidence

> 只勾选实际运行过的项，并贴出命令与输出摘要（例如 `+12: All tests passed!`）；不要只写“已测试”。未运行的项请注明原因（BLOCKED / NOT RUN）。离线门禁与单元测试不等于真机验收；各门禁覆盖范围与结果口径见 [docs/contributing/verification.md](https://github.com/lionelsy/d3200-bridge/blob/main/docs/contributing/verification.md) (Chinese)。 / Check only what you actually ran and paste the command with its output summary (for example `+12: All tests passed!`); do not just write "tested". Explain any item you did not run (BLOCKED / NOT RUN). Offline gates and unit tests are not real-device acceptance; see [docs/contributing/verification.md](https://github.com/lionelsy/d3200-bridge/blob/main/docs/contributing/verification.md) (Chinese) for what each gate covers.

- [ ] `cd soundcore-manager && flutter analyze` 无 issue / no issues
- [ ] 相关 `flutter test <文件>` 通过（在下方列出文件） / relevant `flutter test` passes (list the files below)
- [ ] 没有通过跳过用例、删除断言或放宽匹配来让门禁变绿 / no skipped tests, removed assertions, or relaxed matches to make gates pass
- [ ] 新增或修改的测试位于公开树、可离线运行，不依赖真实设备、网络、真实时钟或共享临时目录 / new or changed tests live in the public tree and run offline without a real device, network, real clock, or shared temp root
- [ ] 涉及 `bridge/`：`swiftc` 编译通过，并运行相关离线测试 / `bridge/` changed: `swiftc` build and related offline tests pass
- [ ] 涉及原生菜单栏 / 窗口 / 退出流程：RunnerTests 通过（需已登录的 GUI 会话，不进 CI；无 GUI 时记为 BLOCKED） / native menu bar, window, or quit flow changed: RunnerTests passes (needs a logged-in GUI session; not run in CI; record BLOCKED without GUI)
- [ ] 涉及打包或驱动脚本：实际运行对应脚本并附结果，且确认**没有安装**任何东西 / packaging or driver scripts run with results, and **nothing was installed**
- [ ] 涉及驱动：`bash blackhole-src/BlackHoleTests/run-host-tests.sh` 通过 / driver changed: host tests pass
- [ ] 涉及 CI 或打包辅助脚本：已运行相关静态检查（如 `packaging/verify-license.sh`、`packaging/verify-r4.sh`、`packaging/ci/run-packaging-tests.sh`）并附结果 / CI or packaging helper scripts changed: relevant static checks run and results attached
- [ ] 涉及高频音频或状态路径：已附 `bash packaging/ci/run-bench.sh` 摘要 / performance-sensitive audio or state paths: `bash packaging/ci/run-bench.sh` summary attached
- [ ] 没有执行 `sudo`、没有安装驱动、没有写入 `/Library/Audio/Plug-Ins/HAL/`、没有 `killall coreaudiod` / no `sudo`, no driver install, no writes to `/Library/Audio/Plug-Ins/HAL/`, no `killall coreaudiod`

```text
# 命令与输出摘要 / Commands and output summary
```

## 真机项 / Real-device status

> 如实选择；没有真机证据不要勾选“已在真机验证”。 / Choose honestly; do not claim real-device verification without evidence.

- [ ] 本 PR 不涉及真机行为 / Does not involve real-device behavior
- [ ] 已在真机验证（在下方写明设备型号、固件版本与 macOS 版本） / Verified on a real device (state device model, firmware version, and macOS version below)
- [ ] 涉及真机行为，但**未在真机验证**（在下方说明原因与残余风险） / Involves real-device behavior but **not verified on a real device** (explain why and the residual risk below)

```text
# 真机验证记录或未验证说明 / Real-device record or reason not verified
```

## 许可与保密检查 / License and confidentiality checks

> 许可边界：本项目自有代码与文档采用 MIT（Copyright (c) 2026 Lionelsy）；上游 `soundcore-manager/` 保持 MIT（Copyright (c) 2026 Rocky Shi 原样保留）；`blackhole-src/` 中可构建驱动的代码与构建文件为 GPL-3.0-only，该目录中的上游文档与品牌素材不由本项目重新许可，`blackhole-src/README.md` 是本项目重写的驱动说明、按 MIT 授权；图片与品牌素材不在 MIT 或 GPL-3.0-only 授予范围内。`flutter_blue_plus` 2.3.10 使用非 OSI 的 FlutterBluePlus License 1.5：个人、非营利与经认证教育机构免费，个人/非营利可按许可条件分发源码或二进制；任何营利使用（含个人商业使用）需要商业许可，且禁止再许可（relicensing is prohibited）；本项目按非商业项目维护，不提供商业授权。完整清单见 `LICENSE`、`NOTICE`、[THIRD-PARTY.md](https://github.com/lionelsy/d3200-bridge/blob/main/THIRD-PARTY.md) (Chinese) 与 [CONTRIBUTING.md](https://github.com/lionelsy/d3200-bridge/blob/main/CONTRIBUTING.md) (Chinese) §9；上游与驱动许可原文见 [soundcore-manager/LICENSE](https://github.com/lionelsy/d3200-bridge/blob/main/soundcore-manager/LICENSE)、[blackhole-src/LICENSE](https://github.com/lionelsy/d3200-bridge/blob/main/blackhole-src/LICENSE) 与 [blackhole-src/NOTICE](https://github.com/lionelsy/d3200-bridge/blob/main/blackhole-src/NOTICE)。以下为事实与保密检查，非法律意见。

- [ ] 没有提交构建产物（`dist/` 产物、`bridge` 二进制、`build/`、`.dart_tool/`、`Pods/`） / no build artifacts committed
- [ ] 没有提交含用户名的绝对路径、API Key、序列号、Wi-Fi 密码、配对/解密材料或真实录音与听写文本 / no paths containing a username, API keys, serial numbers, Wi-Fi passwords, pairing/decryption material, or real recordings/transcripts
- [ ] 没有提交无权授权的第三方素材或代码（官方 PDF 全文、issue 快照、固件、新增图片等） / no unauthorized third-party assets or code (full official PDFs, issue snapshots, firmware, new images, etc.)
- [ ] 没有删除或改写 `soundcore-manager/LICENSE`、`blackhole-src/LICENSE`、`blackhole-src/NOTICE` 中的上游/修改声明，也没有把 BlackHole 源代码改标为 MIT / upstream and modification notices in `soundcore-manager/LICENSE`, `blackhole-src/LICENSE`, and `blackhole-src/NOTICE` are preserved, and BlackHole source is not relicensed as MIT
- [ ] 同意按发布版本中该文件适用的许可授权本 PR 的贡献（本项目不需要 CLA） / agree to license this contribution under the applicable license for each file in the release (no CLA)

## 备注 / Notes and residual risks

<!-- 已知限制、未覆盖的路径、需要维护者决定的事项 / Known limits, uncovered paths, items needing a maintainer decision -->
