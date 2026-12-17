# D3200 Bridge {{TAG}} — for soundcore Work (D3200)

Version: `{{VERSION}}+{{BUILD_NUMBER}}` · Tag: `{{TAG}}` · Frozen source commit:
`{{SOURCE_SHA}}`

## 中文说明

**未签名、未公证（unsigned / not notarized）。** 本发布由 GitHub Actions 从上述冻结提交
构建，没有 Apple Developer ID，也不包含签名或公证步骤。App 与驱动为 **ad-hoc 签名**，
安装包（pkg）**未签名、未公证**；首次打开可能被 Gatekeeper 拦截。这是预期状态，不是
构建损坏。

安装前请先核对校验和，并确认文件与本次 Release 的 `SHA256SUMS.txt` 一致：

```bash
shasum -a 256 -c SHA256SUMS.txt
```

`SHA256SUMS.txt` 覆盖本 Release 中除它自身以外的全部文件；任何一行 FAIL 都不要安装。
如果 Gatekeeper 拦截 pkg，可在 Finder 中右键 pkg → **打开**；较新的 macOS 若没有
「打开」，到 **系统设置 → 隐私与安全性** 点 **仍要打开**。App 被拦截时同样处理。
不要关闭 SIP 或 Gatekeeper。完整安装、升级、迁移与卸载步骤以仓库
[INSTALL.md]({{REPO_URL}}/blob/{{TAG}}/INSTALL.md) 与随附的 `{{NOTES}}` 为准。

### 下载哪个文件

- `{{INSTALLER}}`：一键安装包，同时安装 `{{APP_NAME}}` 与虚拟声卡驱动
  `{{DRIVER_BUNDLE}}`，支持 Apple Silicon 与 Intel（universal）。
- `{{DRIVER_PKG}}`：只安装或修复驱动的独立包。
- `{{NOTES}}`：精简安装说明；`uninstall.sh`：卸载脚本（若下载后没有可执行位，可用
  `chmod +x uninstall.sh` 或 `bash uninstall.sh`）。
- `build-manifest.txt`：本次构建的驱动 SHA-256 与构建指纹。
- `LICENSE`、`NOTICE`、`THIRD-PARTY.md`、`LICENSES.tar.gz`：许可与第三方声明。
- `{{SOURCE_ARCHIVE}}`：从冻结提交生成的完整源码归档（也是 GPL Corresponding Source），
  `SOURCE-SHA.txt` 与 `RELEASE-INFO.txt` 记录源码身份。
- `RELEASE-NOTES.md`：本说明；`SHA256SUMS.txt`：全部资产的校验和。

### 验证状态与已知限制

自动化门禁覆盖静态检查、单元测试、快照构建、驱动与安装包校验及发行资产校验；**这不等于
真机硬件验证**。真实录音豆的 BLE 配对/连接、设备按键录音、自动删除、Wi-Fi 导出与热点
关联、驱动安装/重载、CoreAudio 实际输出与 30 分钟 soak 等项仍须在真实部署机逐项验收；
未验收项不得标记为「已验证」。固件 03.56+ 可能要求的绑定密钥认证未实现，高于已验证
基线 04.92 的固件兼容性未验证。本项目是非官方第三方项目，与 Anker Innovations、
soundcore、飞书 / Lark 均无关联。

### 许可、第三方组件与对应源码

- 自有代码与文档：MIT，Copyright (c) 2026 Lionelsy。
- `soundcore-manager/` 上游代码：MIT，Copyright (c) 2026 Rocky Shi，原声明保留。
- `blackhole-src/` 中可构建驱动的代码与构建文件：GPL-3.0-only 修改版；该目录的上游文档
  与品牌素材不重新许可。
- 图片与品牌素材（App 图标、产品图、驱动图标、BlackHole/Apple 图片）不在本项目的 MIT 或
  GPL-3.0-only 授予范围内，权利归各自权利人。
- **FlutterBluePlus 2.3.10**：FlutterBluePlus License 1.5，**非 OSI 开源许可**；个人、
  非营利与经认证的教育机构免费，任何营利使用（含个人商业使用）需要商业许可，且禁止
  再许可。本项目按非商业项目维护，不提供商业授权。
- 驱动二进制（`{{DRIVER_PKG}}` 与 `{{INSTALLER}}` 内）的 GPL Corresponding Source 为
  同一 Release 中的 `{{SOURCE_ARCHIVE}}`（对应固定提交 `{{SOURCE_SHA}}`）以及仓库 tag
  `{{TAG}}`；`LICENSE`、`NOTICE`、`THIRD-PARTY.md`、`LICENSES.tar.gz` 也在同一 Release
  中提供。完整条款见 [THIRD-PARTY.md]({{REPO_URL}}/blob/{{TAG}}/THIRD-PARTY.md)。以上为
  工程与许可事实说明，不构成法律意见。

## English summary

**Unsigned and not notarized.** This release is built by GitHub Actions from the frozen
commit above without an Apple Developer ID or any signing/notarization step. The app and
driver use **ad-hoc signatures** and the installer pkg is **unsigned and not notarized**;
Gatekeeper may block the first launch. Verify `shasum -a 256 -c SHA256SUMS.txt` before
installing, and follow [INSTALL.md]({{REPO_URL}}/blob/{{TAG}}/INSTALL.en.md) if blocked.
Do not disable SIP or Gatekeeper. Verify the hashes first and do not install on any FAIL.

**Hardware status:** offline gates and unit tests do not replace real-device acceptance.
BLE pairing, device-button recording, automatic device deletion, Wi-Fi export/hotspot
flows, driver installation/reload, real CoreAudio output and the 30-minute soak must still
be verified on real hardware; nothing here claims they are verified. Binding-key
authentication for firmware 03.56+ is not implemented, and firmware newer than the verified
04.92 baseline is untested.

**License and corresponding source:** original code/docs are MIT; upstream
`soundcore-manager/` code remains MIT; buildable driver code and build files in
`blackhole-src/` are GPL-3.0-only (upstream docs and brand assets are not relicensed);
images/brand assets are outside the project's license grant. `flutter_blue_plus` 2.3.10
uses the non-OSI FlutterBluePlus License 1.5: free for personal, non-profit and accredited
educational use; for-profit use needs a commercial license and relicensing is prohibited.
The GPL Corresponding Source for the driver binaries is the `{{SOURCE_ARCHIVE}}` archive
and the `{{TAG}}` tag provided in this same release, together with `LICENSE`, `NOTICE`,
`THIRD-PARTY.md` and `LICENSES.tar.gz`. See
[THIRD-PARTY.md]({{REPO_URL}}/blob/{{TAG}}/THIRD-PARTY.md) for full notices. This is an
unofficial third-party project, not affiliated with Anker Innovations, soundcore, or
Feishu/Lark. This is not legal advice.
