# 安装：D3200 Bridge — for soundcore Work（D3200）

[English](INSTALL.en.md) · [文档索引](docs/README.md) · [安装](#安装) · [卸载](#卸载) · [从源码构建](docs/install-from-source.md) · [升级与迁移](#升级与迁移)

> **非官方声明**：本项目是第三方、非官方项目，与 Anker Innovations、soundcore 及字节跳动 / 飞书（Lark）没有隶属、赞助、授权或背书关系。
>
> **未签名 / 未公证**：当前发布版本 `1.5.0+16`（tag `v1.5.0` 对应提交 `dfade6b`，2026-12-24 发布为 Latest；`macOS CI` Run `51542066046`、候选构建 Run `51545978606`（13m26s）、Draft 上传 Run `51548520184` 均通过，14/14 资产、`D3200Bridge-Installer.pkg` 23,724,180 字节）的 Release 二进制资产由 GitHub Actions 从该 tag 的冻结源码构建，先上传 Draft 再由维护者人工发布；App 与驱动为 ad-hoc 签名，安装包（pkg）未签名、未公证，没有 Apple Developer ID。首次打开可能被 Gatekeeper 拦截；不要关闭 SIP 或 Gatekeeper。首个公开版本 `1.1.5` 为仅源码发布。**平台区分**：`v1.5.0` 安装包仅支持 Apple Silicon（arm64）与 macOS 14.0+（不支持 Intel Mac 与 macOS 12/13），并内置本地转写引擎 `pcm2text`（单一 Swift MLX 实现）与 3 档多文件模型管理、本地 VAD 流式转写与设备按键实时转写、云端 ASR 多服务配置中心与 Wi-Fi 一键导出；面向 Intel Mac 与 macOS 12/13 用户的 legacy 版本为 [`v1.3.0`](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.3.0)（`1.3.0+14`，提交 `f3fab08`，universal、macOS 12.0+，不含本地 helper 或模型权重）。当前 `main` 源码版本为 `1.6.0+17`，准备中的发布 tag `v1.6.0` 尚未创建、尚未推送、尚未发布；本页下载链接指向已发布 `v1.5.0`。

本文面向准备安装、升级或卸载的普通用户：目标机器只需 macOS 与管理员密码，不需要 Xcode、Flutter 等开发环境。构建、测试或开发见 [从源码构建](docs/install-from-source.md)，旧版本升级与迁移见[升级与迁移](#升级与迁移)。

| 项 | 值 |
|---|---|
| App | 显示名 `D3200 Bridge`，bundle ID `io.github.lionelsy.d3200bridge` |
| 驱动 | bundle `D3200Mic.driver`，bundle ID `io.github.lionelsy.d3200mic.driver`，可执行文件 `D3200Mic`，图标 `D3200Mic.icns` |
| 驱动 `CFBundleName` | `D3200 Mic`（bundle 内部值，不是虚拟麦克风的显示名） |
| 蓝牙设备与虚拟麦克风显示名 | 都叫 `soundcore Work`（两个同名但不同的对象，见下文） |
| 安装包 | 一键包 `D3200Bridge-Installer.pkg`；独立驱动包 `D3200Mic-Driver.pkg` |
| 版本 / 版权 | `1.6.0+17`（准备中的发布 tag `v1.6.0`，尚未创建、尚未推送、尚未发布；当前已发布 tag `v1.5.0` 对应源码 `1.5.0+16`、提交 `dfade6b`，2026-12-24 发布为 Latest；已发布 `v1.4.0` 对应源码 `1.4.0+15`、提交 `a30abf7`；legacy `v1.3.0` 对应提交 `f3fab08`，Release 为 universal、macOS 12.0+）；`Copyright (c) 2026 Lionelsy` |

---

## 安装前须知

- **系统与硬件**：当前 `v1.5.0` Release 安装包要求 **macOS 14 或更高**、**仅 Apple Silicon（arm64）**（App、驱动、桥接与本地转写 helper 均为 arm64-only），不支持 Intel Mac 与 macOS 12/13；Intel Mac 或 macOS 12/13 用户请使用 legacy `v1.3.0` Release 安装包（universal，支持 **macOS 12 或更高**）。使用 pkg 安装不需要 Xcode、Flutter 等开发环境，但安装、卸载驱动需要管理员密码。
- **先退出旧 App**：点菜单栏图标 → 退出，或执行 `osascript -e 'quit app "D3200 Bridge"'`，避免旧进程占用桥接或仍指向旧设备名。
- **会短暂中断音频**：安装或卸载驱动会重新加载 CoreAudio，系统音频短暂中断是正常现象；覆盖安装后首次启动桥接可能要等几十秒才就绪，稍等或重启 App 即可。
- **不要手工操作 HAL**：不要手动把驱动复制到 `/Library/Audio/Plug-Ins/HAL/`，不要移除 ad-hoc 签名，不要创建聚合设备（Aggregate Device）；用安装包安装、用 `uninstall.sh` 卸载。
- **两个安装包**：`D3200Bridge-Installer.pkg` 一键安装 App 与驱动；`D3200Mic-Driver.pkg` 只安装或修复虚拟麦克风驱动。请只从 [GitHub Releases](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.5.0) 下载，或按 [从源码构建](docs/install-from-source.md) 自行构建。
- **适用范围**：本文只覆盖已构建好的 pkg；当前 `main`（`1.6.0+17`）源码的构建机要求（Apple Silicon Mac（arm64）上的 macOS 26.2 及以上（Xcode 26.4 的宿主要求，以 Apple 为准）、Xcode ≥ 26.4（Swift ≥ 6.3）、Flutter 3.50.0 stable（3.47–3.49 未验证）、CocoaPods；本地转写 helper 的固定 SwiftPM 依赖与官方预编译 `Cmlx.xcframework` 首次需联网拉取，不需要 CMake 或 Metal Toolchain）与构建步骤见 [从源码构建](docs/install-from-source.md)。

---

## 安装

**从 GitHub Release 安装（推荐）。** 打开 [v1.5.0 Release](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.5.0)，把该 Release 的**全部 14 个资产**下载到同一个目录（例如「下载」文件夹；不要只挑 pkg 和校验文件）：

```text
D3200Bridge-Installer.pkg  D3200Mic-Driver.pkg  INSTALL-NOTES.txt
uninstall.sh  build-manifest.txt  LICENSE  NOTICE  THIRD-PARTY.md
LICENSES.tar.gz  D3200Bridge-1.5.0-source.tar.gz  SOURCE-SHA.txt
RELEASE-INFO.txt  RELEASE-NOTES.md  SHA256SUMS.txt
```

`SHA256SUMS.txt` 精确覆盖除它自身以外的 13 个资产；必须把全部 14 个文件（13 个被校验文件 + `SHA256SUMS.txt` 本身）放在同一目录。打开终端并进入该目录（例如下载到「下载」文件夹时执行 `cd ~/Downloads`；或输入 `cd `（含空格）后把存放这些资产的文件夹拖入终端窗口并按回车），再运行：

```bash
shasum -a 256 -c SHA256SUMS.txt
```

每一行都应输出 `OK`，全部通过才继续安装；任何 `FAIL`（包括缺少文件）都不要安装。只校验已下载的部分文件时只能改用 `shasum -a 256 -c --ignore-missing SHA256SUMS.txt`，它只证明已下载文件未损坏，**不证明资产集或 Release 完整**。

1. 双击 `D3200Bridge-Installer.pkg`，按提示输入管理员密码；被 Gatekeeper 拦截时见下一节。
2. 或在放有 pkg 的目录中执行 `sudo installer -pkg "D3200Bridge-Installer.pkg" -target /`。
3. 安装包会把 `D3200 Bridge.app` 安装到 `/Applications`，把 `D3200Mic.driver` 安装到 `/Library/Audio/Plug-Ins/HAL/`，按 bundle 文件名与 bundle ID 清理两代历史遗留驱动（不会删除上游 BlackHole 的 `BlackHole2ch.driver`），并重新加载 CoreAudio。
4. 只需单独安装或修复驱动时，双击 `D3200Mic-Driver.pkg`（或执行 `sudo installer -pkg "D3200Mic-Driver.pkg" -target /`）。
5. 装完重新打开 App；如果 App 提示找不到设备，先确认已重启 App 并重新选择系统输入。

安装后可在终端核对驱动身份与系统识别结果：

```bash
ls -ld /Library/Audio/Plug-Ins/HAL/D3200Mic.driver
/usr/bin/plutil -extract CFBundleIdentifier raw -o - \
  /Library/Audio/Plug-Ins/HAL/D3200Mic.driver/Contents/Info.plist   # io.github.lionelsy.d3200mic.driver
system_profiler SPAudioDataType | grep -A 12 -B 2 'soundcore Work'
```

`system_profiler` 里应当有**一个** `soundcore Work` 音频设备；如果旧驱动仍在，说明清理没有完成，先退出 App、按 bundle 文件名与 ID 核对后重跑安装或卸载。不要用显示名判断哪个是旧驱动。

---

## Gatekeeper 放行

`D3200Bridge-Installer.pkg` 与 `D3200Mic-Driver.pkg` **未签名、未公证**，App 与驱动为 **ad-hoc 签名**，没有 Apple Developer ID；因此 pkg 与 App 首次打开都可能被 Gatekeeper 拦截。这是预期状态，不是构建损坏；ad-hoc 签名只用于保证 bundle 在本机的完整性，不代表 Apple 认证或公证。

先核对校验和（在放有全部 14 个文件的下载目录执行 `shasum -a 256 -c SHA256SUMS.txt`，全部 `OK` 才继续），再按需检查签名状态（未签名 / ad-hoc 是当前预期，不是错误）：

```bash
shasum -a 256 -c SHA256SUMS.txt
pkgutil --check-signature "D3200Bridge-Installer.pkg"   # 预期 Status: no signature
codesign -dv "/Applications/D3200 Bridge.app"           # 安装后预期 Signature=adhoc、TeamIdentifier=not set
```

- **放行 pkg**：在 Finder 中右键 `D3200Bridge-Installer.pkg` → **打开**。较新的 macOS 右键菜单可能没有「打开」：到 **系统偏好设置 → 安全性与隐私**（macOS 12）或 **系统设置 → 隐私与安全性**（macOS 13+），在「已阻止使用…」提示旁点 **仍要打开**，确认后再双击 pkg；也可以在终端执行 `sudo installer -pkg "D3200Bridge-Installer.pkg" -target /`。
- **放行 App**：在 Finder 中右键 `/Applications/D3200 Bridge.app` → **打开**；或到上文的 **系统偏好设置 → 安全性与隐私**（macOS 12）/ **系统设置 → 隐私与安全性**（macOS 13+）页面点 **仍要打开**。
- **提示无法打开或已损坏时**：未签名、未公证的 pkg 被 Gatekeeper 拦截时可能这样提示；先确认已对全部 14 个文件完成校验且全部 `OK`，再按上面的右键 → **打开** / **仍要打开** 放行。校验有任一 `FAIL` 时不要安装，也不要信任非官方转发的安装包。
- **不一致就不装**：哈希不符、签名状态与上文预期不一致时不要安装（自行构建者再与自己的构建记录比对）；`SHA256SUMS.txt` 只能证明文件与清单一致，不能证明来源可信。
- **不要关闭 SIP 或 Gatekeeper**：按上述方式仅放行本次安装即可；不要全局关闭安全设置、移除签名或跳过校验。

---

## 首次配置

1. 打开 `/Applications/D3200 Bridge.app`。首次启动按系统提示允许**蓝牙**与**麦克风**权限；macOS 15+ 上首次 Wi-Fi 导出还需在「系统设置 → 隐私与安全性 → 本地网络」中允许 `D3200 Bridge`。如果误点拒绝，到 **系统偏好设置 → 安全性与隐私**（macOS 12）或 **系统设置 → 隐私与安全性**（macOS 13+）的 蓝牙 / 麦克风 中重新勾选 `D3200 Bridge`（macOS 15+ 的本地网络在「系统设置 → 隐私与安全性 → 本地网络」中允许），完全退出再打开。
2. 在 **系统偏好设置 → 声音 → 输入**（macOS 12）或 **系统设置 → 声音 → 输入**（macOS 13+）选择 `soundcore Work`（虚拟麦克风）；也可在 设置 → 音频链路 点「设为默认输入」（只尝试一次，失败时会打开系统设置 → 声音 → 输入）；首页与菜单栏面板在需要时也会提示并提供该按钮。
3. 在 Typeless 的麦克风设置里选择 **`Auto-detect (soundcore Work)`** 或 **`soundcore Work`**，并在 Typeless 自己的权限设置里确认它有麦克风权限（部分版本还需要辅助功能权限）；其他应用在其麦克风设置中选择 `soundcore Work`；不要选 `BlackHole2ch`。
4. 唤醒录音豆并关闭手机蓝牙或飞书对它的占用，在 App 设备页连接 `soundcore Work`（蓝牙设备），然后点开始录音；扫描不到设备时先把录音豆放回充电盒再取出，或在手机 App 解绑后重试。
5. 对录音豆说话，确认 App 顶部输入电平跳动且 Typeless 开始出字；也可用系统输入电平或任意录音应用试录验证。

## 默认行为与可选设置

以下行为默认生效或为可选设置，无需首次配置时逐项操作：

- **分清两个同名的 `soundcore Work`**：它们同名但不是同一个对象，排查前先确认你在看哪一个。

| 对象 | 名字 | 它是什么 | 在哪里看到 |
|---|---|---|---|
| 蓝牙设备 | `soundcore Work` | 录音豆（D3200）自己广播的 BLE 名称，App 靠它发现并连接设备 | App 设备页 / 蓝牙扫描列表 |
| 虚拟麦克风 | `soundcore Work` | `D3200Mic.driver` 提供的 HAL 音频设备，桥接把 PCM 写进它 | 系统「声音 → 输入」、Typeless 麦克风列表 |

- **桥接自动启动**：桥接由 App 自动启动并写入虚拟麦克风，不需要终端或任何脚本；只有设备处于录音状态时才会有实时音频。**不要使用聚合设备**（Aggregate Device），它会导致虚拟麦克风没有声音。
- **后台监听空闲休眠（默认开）**：设置 → 诊断 →「空闲时暂停回读监听」默认开启，暂停空闲时的回读监听以释放麦克风占用；音频到来时会自动唤醒，期间界面可能显示「正常（空闲）」，极端情况下录音开头可能延迟恢复；更改在下一次启动 App 生效，可在同一设置中关闭。唤醒时序仍待真机确认。
- **录音保留**：设置 → 录音保留 → 「用完删除设备录音」默认开启：只删除 App 自己开始并正常结束、且本地副本完整的实时录音；设备按键开始/停止、暂停、断连的录音会保留。「同时保留 WAV 副本」默认关闭，默认只保留 `.opus`。
- **声场模式与语音转文字**：声场模式（设置或菜单栏可切换）：`远端` / `衣领` / `贴嘴` / `原声`；`原声` 关闭软件声场处理，直接输出设备解码后的音频。实时转写默认关闭，设置 →「语音转文字」提供互斥的「关闭 / 本地模型 / 云端 / 自定义」三档模式（关闭会清空启用项并安全关闭自动转写），未关闭时显示「录音时自动转写」开关；支持内置本地引擎（独立 Swift MLX helper `pcm2text` + 按需下载的 3 档 OSI 模型目录）、OpenAI 兼容（含 OpenAI、Groq、SiliconFlow、Together、Mistral、阿里云百炼等）、原生 `/inference` 与火山引擎豆包、科大讯飞（语音听写 / 录音文件 / 实时语音转写）云端适配器（共 13 条预设）；添加 / 编辑服务在独立弹窗中完成，表单默认只显示必填项，高级设置可折叠；旧配置中已移除的服务商显示为「不再支持的旧服务（可删除）」并失败关闭；云端适配器仅通过本地假服务完成离线契约测试，未使用真实服务账号或真实网络做端到端验证，服务商接口、模型可用性、配额与计费以官方为准；除内置本地 helper `pcm2text` 外，仓库与安装包不内置云端 ASR 服务端或模型权重，`examples/asr-shims/` 仅提供不随安装包打包的可选示例。
- **内置本地引擎（默认不启动；`v1.4.0` 起内置，legacy `v1.3.0` 发布包不含）**：设置 → 语音转文字 → 本地模型 可从 3 档 OSI 开源 MLX 模型目录（`mlx-community/` 的 safetensors 多文件目录，逐文件固定字节数与 SHA-256，体积约 0.87–2.47 GB；Apache-2.0 / MIT）中按需一键下载到 App 容器 `Library/Application Support/AnkerRecorder/transcription-models/<modelId>/model/<相对路径>`：Qwen3-ASR-0.6B 8-bit（约 1.01 GB，默认/推荐，支持热词与上下文）、Qwen3-ASR-1.7B 8-bit（约 2.47 GB，旗舰）、Whisper large-v3-turbo 8-bit（约 0.87 GB，多语言）；默认模型为 Qwen3-ASR-0.6B 8-bit。下载前检查可用空间 ≥1.2×，逐文件先写 `.part`（支持续传），完成后核对固定字节数、逐文件 SHA-256 并做目录结构校验（`config.json` 的 `model_type`、`model.safetensors` 或分片索引、家族必需文件），全部通过后原子提交并写入 `manifest.json`，支持删除；取消或失败保留旧的已提交模型目录，字节数 / SHA-256 / 结构不符时清理本次 `.part`；旧版单文件模型目录会被迁移清理并在设置页提示重新下载。默认不下载权重、未启用不启动 helper；helper 为单一 Swift MLX 引擎（随附 `Cmlx.framework` 与 `libswiftCompatibilitySpan.dylib`），只监听回环 `127.0.0.1` 动态端口，每次启动生成 256-bit 随机 token（仅从 stdin 管道经 `--token-stdin` 传入，命令行 token 选项被拒绝，不出现在进程参数中；所有请求含 `/health` 需 `X-D3200-Token`，缺失或错误返回 401），helper 自身源码无出站网络调用（传递 SwiftPM 依赖仍链接 Hub 客户端；当前 3 档模型目录经静态审查与离线预检仅走本地目录加载，断网真实权重实测待做）；加载模型后用 1 秒静音预热才进入 ready；空闲 120 秒自动退出（可配置 30–1800 秒，也可在设置页「立即释放」）；本地转写音频只在本机回环传输，不上传到外网。离线测试通过不等于真实 App 内模型下载与沙盒内 helper 启动、真实 D3200 音频与 macOS 14/15 实机已验证。
- **试音自检**：设置 → 诊断 提供「试音自检」：录 3 秒给出音量太轻 / 削波判定、实测 RMS 与峰值，并可一键切换到推荐声场；录音时的实时电平显示设备原始输入，不含声场处理。
- **应用内提醒**：应用内提醒默认开启，包含提示音、状态栏角标、菜单栏「最近提醒」与主窗口顶部横幅；可在 设置 → 提醒 调整总开关、分类与提示音。
- **菜单栏模式**：App 以菜单栏模式运行：关窗只是隐藏，蓝牙连接、录音与桥接继续在后台；菜单栏图标提供显示主窗口、开始/暂停/继续/结束录音、切换声场与退出。

---

## 卸载

先退出 App（菜单栏图标 → 退出，或执行 `osascript -e 'quit app "D3200 Bridge"'`）。

在下载目录中执行（`uninstall.sh` 是 Release 的 14 个资产之一）；脚本强制要求 root，未提权会直接退出：

```bash
sudo bash uninstall.sh
# 或者
chmod +x uninstall.sh && sudo ./uninstall.sh
```

在仓库根目录执行时用 `sudo ./packaging/uninstall.sh`。脚本会列出待删路径并要求输入 `yes` 确认；默认只按 bundle 文件名与 bundle ID 精确删除当前驱动 `D3200Mic.driver`，加 `--legacy` 时还会清理两代历史遗留驱动（下载目录用 `sudo bash uninstall.sh --legacy`，仓库用 `sudo ./packaging/uninstall.sh --legacy`）。bundle ID 不匹配的 bundle 与符号链接会被跳过并警告，上游 BlackHole 的 `BlackHole2ch.driver` 永远不会被删除；只有实际删除了驱动才会重新加载 CoreAudio。

`uninstall.sh` **不会**删除 `/Applications/D3200 Bridge.app`、App 容器、本地录音或日志。卸载 App 时请把 `/Applications/D3200 Bridge.app`（以及旧名 App，如果有）拖进**废纸篓**，不要直接永久删除；废纸篓中的 App 还可以恢复。

只想停用虚拟麦克风、保留录音时，先备份容器里的本地录音，再按上面的命令卸载驱动；是否删除 App 与容器由你决定。

**完全移除（可选，按需逐项）**：

1. 退出 App，并到 **系统偏好设置 → 用户与群组 → 登录项**（macOS 12）或 **系统设置 → 通用 → 登录项**（macOS 13+）移除 `D3200 Bridge`。
2. 运行带 `--legacy` 的卸载命令删除 HAL 中的驱动（含两代历史遗留）。
3. 把 `/Applications/D3200 Bridge.app` 移入废纸篓。
4. 删除 App 容器：`~/Library/Containers/io.github.lionelsy.d3200bridge`（内含本地录音、日志、设置、按需下载的本地模型与可能保存的 ASR 密钥）。删除前确认没有要保留的录音；建议在 Finder 中把该文件夹移到废纸篓。
5. 如需要，清理当前安装收据：

```bash
sudo pkgutil --forget io.github.lionelsy.d3200bridge
sudo pkgutil --forget io.github.lionelsy.d3200mic.driver
```

以上步骤只影响本机，不会动设备端录音。旧容器、旧 App、旧驱动、旧 Keychain 条目与历史收据需按下方「升级与迁移」手动核对或清理。

---

## 升级与迁移

- **升级前先退出旧 App**，并用同一 Release 的安装包同时更新 App 与驱动；如果之后可能需要回滚，请在升级前备份旧驱动 bundle（如 `D3200Mic.driver`、`AnkerMic.driver` 或 `soundcoreWork.driver`）。回滚同样可能改变驱动 UID，App 与驱动必须配套，不要只回滚或只升级其中一个。
- **从第二代 `AnkerMic.driver` 升级**：驱动 UID 会变化，安装后必须重新选择系统输入、系统输出（如果曾选它）与 Typeless 麦克风（`Auto-detect (soundcore Work)` 或 `soundcore Work`）；从最早一代 `soundcoreWork.driver` 升级时 UID 不变，但仍要确认系统默认输入没有回落。
- **App 容器不会自动迁移**：新容器是 `~/Library/Containers/io.github.lionelsy.d3200bridge`，不要直接重命名旧容器；需要保留旧录音、设置与（若存在的）容器内 ASR 密钥回退文件时，按迁移文档手动复制，或选择不迁移、从空库开始。两个旧 Keychain 条目（旧版 ASR 密钥）由新 App 首次读取时自动迁移（首个旧条目优先，至多一个），无需手动复制。权限（蓝牙、麦克风；macOS 15+ 上还有本地网络）与登录项也按 bundle ID 记录，换到当前 App 后需要重新授权与重新开启。
- **历史遗留驱动只按 bundle 文件名 + bundle ID 判定**：不要按显示名、`CFBundleName` 或 UID 判断——最早一代驱动与当前驱动显示名同为 `soundcore Work`，UID 也相同。安装器与 `uninstall.sh --legacy` 都只认文件名与 bundle ID；HAL 里若有同名但 bundle ID 不匹配的 bundle 或同名符号链接，安装会中止以免误删，先人工确认并移走后重试。

- **从旧预览版升级**：旧容器不会自动迁移，也不应直接重命名；需要保留数据时，先退出旧 App，再把旧容器的 `Data/Documents/AnkerRecorder`、`Data/Library/Application Support/<旧 bundle ID>/AnkerRecorder` 与 `Data/Library/Application Support/AnkerRecorder` 三处按原结构复制到新容器对应路径（不迁移则从空库开始）。
- **旧版 ASR 密钥**：旧版 Keychain 条目与新 App 首次读取时只读自动迁移，旧条目和旧版 `asr_settings.json` 永不删除或改写，无需手动复制密钥。
- **旧驱动与收据**：旧驱动只按 bundle 文件名 + bundle ID 判断（见 [packaging/driver/DEPRECATED.md](packaging/driver/DEPRECATED.md)），安装器会清理两代旧驱动；旧 `/Applications` 旧 App 移入废纸篓并重新授予蓝牙/麦克风/本地网络权限、重加登录项，历史收据可只在 `pkgutil --pkgs` 列出时逐个 `pkgutil --forget`。

---

## 常见问题

| 现象 | 处理 |
|---|---|
| 安装包或 App 被 Gatekeeper 拦住 | 右键 pkg 或 App → **打开**；较新 macOS 没有「打开」时到 **系统偏好设置 → 安全性与隐私**（macOS 12）或 **系统设置 → 隐私与安全性**（macOS 13+）点 **仍要打开**；App 同样处理。不要关闭 SIP 或 Gatekeeper |
| 声音设置里没有 `soundcore Work`（虚拟麦克风） | 确认 `/Library/Audio/Plug-Ins/HAL/D3200Mic.driver` 存在；重装 `D3200Mic-Driver.pkg`；注销并重新登录。仍没有时检查驱动是否被系统加载。注意这是音频设备，不是蓝牙列表里的同名硬件；不要创建聚合设备 |
| Typeless 每 2–4 秒顿一下 | 常见原因是 App 缺少麦克风权限；到 **系统偏好设置 → 安全性与隐私 → 麦克风**（macOS 12）或 **系统设置 → 隐私与安全性 → 麦克风**（macOS 13+）重新勾选 `D3200 Bridge`，完全退出再打开 App |
| Typeless 没出字 | 系统输入和 Typeless 麦克风都要选 `soundcore Work`（虚拟麦克风）；确认设备正在录音；确认 Typeless 自己有麦克风权限（部分版本还需辅助功能权限） |
| App 扫描不到或连不上录音豆 | 确认录音豆已开机/唤醒，关闭手机蓝牙或飞书占用，检查蓝牙权限；仍不行时重启录音豆或在手机 App 解绑后重试 |
| Wi-Fi 导出失败或连不上设备热点 | 在「录音库」→「设备端」点「通过 Wi-Fi 下载全部」发起导出；macOS 15+ 首次导出时在「系统设置 → 隐私与安全性 → 本地网络」允许 App 的「本地网络」权限；确认手机没有抢占设备；导出完成后确认设备热点已关闭 |
| 声音设置里 `soundcore Work` 不能选为默认输出 | 预期行为：虚拟麦克风只作为输入设备，不会成为默认输出或系统提示音输出；需要外放时选内置扬声器或其他输出设备 |
| 日志在哪里 | 桥接日志在 App 容器内：`~/Library/Containers/io.github.lionelsy.d3200bridge/Data/Library/Logs/soundcore-bridge.log`；文件超过 1 MB 会轮转为 `soundcore-bridge.log.1`，排查时两份都要看。App 设置 → 诊断 可「导出诊断包…」（自动脱敏） |

更多排查入口：

- **升级后默认输入/输出变化，或 Typeless 里找不到麦克风**：见 [升级与迁移](#升级与迁移)。
- **蓝牙耳机一连接就抢走系统输入**：设置 → 音频链路 → 「防止蓝牙耳机抢走麦克风」（默认关闭），机制说明见 [docs/architecture.md](docs/architecture.md)。
- **有数据但没声音**：确认设备仍在录音、系统输入与 Typeless 都选了 `soundcore Work`（虚拟麦克风），查看 App 容器日志与 [bridge/README.md](bridge/README.md) 的故障排查；仍不行时完全退出再打开 App。
- **录音时系统输入没有电平**：确认录音豆正处于录音状态（不录音时没有实时音频），并确认系统输入选的是虚拟麦克风 `soundcore Work` 而不是蓝牙设备；仍无反应时查看日志与 [bridge/README.md](bridge/README.md) 的故障排查。
- **安装后日志反复出现找不到设备**：确认已重启 App，驱动位于 `/Library/Audio/Plug-Ins/HAL/D3200Mic.driver` 且 bundle ID 正确；旧驱动残留按 [升级与迁移](#升级与迁移) 处理。
- **Typeless 结尾少一两个字**：端到端约有 1–1.5 s 固有延迟（包含设备与 BLE 缓冲），说完稍等再结束，或改用设备录音后转写。
- **设备里还留着刚才的录音**：确认「用完删除设备录音」已开启；设备按键开始/停止、暂停、断连或本地副本不完整的录音不会自动删除。
- **装过上游 BlackHole**：本项目只使用 `soundcore Work`（虚拟麦克风），不要选 `BlackHole2ch`，也不要创建聚合设备。
- **卸载脚本直接退出**：`uninstall.sh` 强制要求 root，按[卸载](#卸载)用 `sudo bash uninstall.sh` 或 `chmod +x uninstall.sh && sudo ./uninstall.sh`；仓库中用 `sudo ./packaging/uninstall.sh`。

---

## 验证状态与已知限制

当前 `v1.5.0` Release 为 arm64-only、macOS 14.0+；legacy `v1.3.0` Release 按其冻结 tag 为 universal、macOS 12.0+。当前开发与离线验证环境为 macOS 27.2（Apple Silicon）。离线自动化测试只覆盖不依赖硬件的软件逻辑，**通过不等于 macOS 14/15 实机运行或真实 D3200 音频已验证**，也不能替代真实录音豆与部署机上的硬件验证。以下项目仍需要逐项真机确认，不能视为已验证：macOS 14 / 15 实机运行 App 与 helper、录音豆 BLE 配对与连接、设备按键录音、设备端录音自动删除、Wi-Fi 导出与热点关联、驱动安装与重载、CoreAudio 实际输出、真实 D3200 音频的本地转写（真实权重模型下载与校验、沙箱内 helper 启动、转写质量 / 速度 / 内存、长音频）、以及 30 分钟长时间稳定性（soak）。

固件边界：固件 03.56+ 的绑定密钥认证尚未实现；高于 04.92 基线未验证。未在真机上确认的行为不会被当作已验证或已修复。

---

## 许可与第三方内容

- **自有代码与文档（MIT）**：`bridge/`、`packaging/`、`examples/`、`engine/`（本地转写 helper `pcm2text` 的 Swift MLX 源码、清单、上游补丁、构建脚本与离线测试）、文档，以及 `soundcore-manager/` 的本地修改与新增部分，版权为 **Copyright (c) 2026 Lionelsy**，按 [LICENSE](LICENSE) 的 MIT 条款授权；根 [LICENSE](LICENSE) 是 MIT 全文加适用范围说明，[NOTICE](NOTICE) 记录归因与排除项。
- **上游 `soundcore-manager/`（MIT）**：来自 [tacshi/Soundcore](https://github.com/tacshi/Soundcore)，**Copyright (c) 2026 Rocky Shi**，MIT 声明原样保留在 [soundcore-manager/LICENSE](soundcore-manager/LICENSE)。
- **`blackhole-src/` 可构建驱动的代码与构建文件（GPL-3.0-only）**：`BlackHole/` 下的 C 源码与 plist、Xcode 工程及其 workspace/scheme、测试、安装/卸载脚本按 GPL-3.0-only 授权，并带 GPLv3 §5(a) 修改声明；全文见 [blackhole-src/LICENSE](blackhole-src/LICENSE)，修改声明见 [blackhole-src/NOTICE](blackhole-src/NOTICE)。该目录中的上游文档与品牌素材不由本项目重新许可。
- **[blackhole-src/README.md](blackhole-src/README.md)（MIT）**：这是本项目重写的驱动说明，不是上游 README，作为仓库文档按 MIT 授权，不属于「上游文档与品牌素材不重新许可」之列。
- **图片与品牌素材不在许可授予范围内**：App 图标、App 内产品图、驱动图标、BlackHole 与 Apple 图片不在本项目的 MIT 或 GPL-3.0-only 授予范围内，权利归各自权利人；原有 26 个图片文件全部保留（详见 [NOTICE](NOTICE) 与 [THIRD-PARTY.md](THIRD-PARTY.md)）。
- **驱动二进制的对应源码（GPLv3 §6）**：分发驱动二进制（`D3200Mic-Driver.pkg` 或 `D3200Bridge-Installer.pkg` 内的驱动）时，必须随包提供对应源码或 GPLv3 §6 允许的书面 offer。本仓库 Release 在同一 Release 随附固定 tag 的源码归档 `D3200Bridge-<version>-source.tar.gz`（`v1.5.0` 为 `D3200Bridge-1.5.0-source.tar.gz`；legacy `v1.3.0` 为 `D3200Bridge-1.3.0-source.tar.gz`）、`LICENSE`、`NOTICE`、`THIRD-PARTY.md` 与 `LICENSES.tar.gz`。
- **全部软件依赖均采用 OSI 认可的开源许可**：当前依赖树中的全部软件依赖均采用 OSI 认可的开源许可，不含自定义许可、非商业许可或来源许可限制的组件。该句只陈述当前软件依赖树（`soundcore-manager/pubspec.lock`、`engine/Package.resolved`、`LICENSES/pub-dependencies.tsv` 与 `LICENSES/native-dependencies.tsv`）；BLE 由 App 内原生 Swift 层直接使用系统框架 CoreBluetooth，不引入第三方 BLE 组件；本地转写 helper 为单一 Swift MLX 实现，其第三方 SwiftPM 依赖（`mlx-swift`、`mlx-audio-swift`、`swift-transformers`、`swift-huggingface`、`swift-jinja`、`swift-crypto`、`swift-asn1`、`swift-collections`、`swift-numerics`、`EventSource`、`yyjson`、`zstd`）为 MIT / Apache-2.0 / BSD-3-Clause，官方预编译 `Cmlx.xcframework` 包含 MIT / Apache-2.0 组件，随包的 `libswiftCompatibilitySpan.dylib` 来自 Swift 工具链；`swift-crypto` 内 vendored 的 XKCP（CC0 / 公有领域，不是 OSI 认可许可）未被链接，构建会校验 helper 与 sidecar 符号表中不含 XKCP / Keccak / Kangaroo / FIPS202 符号；Material Icons（CC BY 4.0 字体素材）、图片与品牌素材以及 `blackhole-src/` 中保留的上游文档与素材不在该句范围内。可选下载的模型权重（3 档 `mlx-community` 目录，Apache-2.0 / MIT，见 [THIRD-PARTY.md](THIRD-PARTY.md)）不进入仓库、不随仓库捆绑，也不计入依赖树。
- 其余依赖的完整声明见 [THIRD-PARTY.md](THIRD-PARTY.md) 与 [LICENSES/](LICENSES/)。以上为事实与许可范围说明，不构成法律意见。

---

## 相关文档

- [docs/README.md](docs/README.md)：公开文档索引与语言标注
- [docs/install-from-source.md](docs/install-from-source.md)：从源码构建（构建机要求、打包与调试）
- [docs/architecture.md](docs/architecture.md)：架构、术语、默认值与技术细节
- [bridge/README.md](bridge/README.md)：桥接行为、自测与故障排查
- [engine/README.md](engine/README.md)：本地转写 helper `pcm2text` 的接口、生命周期标记与构建测试说明
- [docs/RELEASING.md](docs/RELEASING.md) 与 [packaging/README.md](packaging/README.md)：构建、发布、部署机验收、30 分钟 soak 与回滚
- [docs/RELEASING.md](docs/RELEASING.md)：Release 流程与资产校验
- [README.md](README.md) · [packaging/README.md](packaging/README.md) · [THIRD-PARTY.md](THIRD-PARTY.md)
