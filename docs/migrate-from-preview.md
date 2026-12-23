# 从旧版升级与迁移

[English](migrate-from-preview.en.md) · [返回安装说明](../INSTALL.md) · [项目主页](../README.md) · [文档索引](README.md)

本文说明如何从旧预览版（bundle ID `dev.d3200.bridge`）、最早一代 `安克录音豆`（`com.anker.ankerRecorder`）及两代旧驱动升级到当前 **D3200 Bridge**。当前 App 是 `D3200 Bridge`（bundle ID `io.github.lionelsy.d3200bridge`，版本 `1.4.0+15`，准备中的发布 tag `v1.4.0`，尚未创建），当前驱动是 `D3200Mic.driver`（bundle ID `io.github.lionelsy.d3200mic.driver`）。

建议顺序：先按 [INSTALL.md](../INSTALL.md) 完成下载校验并阅读 Gatekeeper 与卸载说明 → 退出旧 App，备份旧容器并按需备份旧驱动 → 安装当前 `D3200Bridge-Installer.pkg` → 打开一次新 App 创建容器 → 按「App 容器迁移」复制数据 → 重新授予权限并处理登录项与安装收据 → 按「升级后核对」检查。不迁移旧数据也是允许的选择。

迁移没有自动脚本：升级不会自动搬运旧容器、旧收据、TCC 授权或登录项；除旧版 ASR 密钥由新 App 首次读取时自动迁移外，本文其余步骤都需要手动确认。

首个公开版本 `1.1.5` 为仅源码发布；当前已发布版本 `1.3.0+14`（发布 tag `v1.3.0`，对应提交 `f3fab08`）的 Release 资产由 GitHub Actions 从该 tag 的冻结源码构建（该 tag 的二进制为 universal、macOS 12.0+），先上传 Draft 再由维护者人工发布；当前 `main` 源码版本为 `1.4.0+15`（准备中的发布 tag `v1.4.0`，尚未创建、尚未发布），其 arm64-only / macOS 14.0+ 目标需按 [RELEASING.md](RELEASING.md) 创建并推送新 tag 后才会发布。App 与驱动为 ad-hoc 签名，pkg 未签名、未公证，没有 Apple Developer ID。下载校验、Gatekeeper 放行与安装步骤以 [INSTALL.md](../INSTALL.md) 为准；不要为升级关闭 SIP 或 Gatekeeper。

## 适用范围与判定规则

当前目标身份如下；安装包只看名字容易与旧版混淆，升级前先核对：

| 项 | 当前值 |
|---|---|
| App | `D3200 Bridge` / `io.github.lionelsy.d3200bridge` / 版本 `1.4.0+15`（准备中的 tag `v1.4.0`，尚未创建） |
| 一键安装包 | `D3200Bridge-Installer.pkg` |
| 独立驱动包 | `D3200Mic-Driver.pkg` |
| 驱动 bundle / bundle ID | `D3200Mic.driver` / `io.github.lionelsy.d3200mic.driver` |
| 驱动可执行文件 / 图标 | `D3200Mic` / `D3200Mic.icns` |
| 驱动 `CFBundleName` | `D3200 Mic`（内部值，不是虚拟麦克风显示名） |
| 显示名 | 蓝牙设备与虚拟麦克风都叫 `soundcore Work`（同名不同对象） |

驱动已经用过三代；判断历史遗留只能依据 bundle 文件名与 bundle ID，不能依据显示名、`CFBundleName` 或 UID：

| 代 | bundle 文件 | bundle ID | 显示名 | 派生 UID |
|---|---|---|---|---|
| 最早 | `soundcoreWork.driver` | `com.soundcore.work.driver` | `soundcore Work` | `soundcore Work_UID` |
| 第二代 | `AnkerMic.driver` | `com.anker.ankermic.driver` | `Anker Mic`（与当前不同） | 旧 UID（由旧驱动名派生） |
| 当前 | `D3200Mic.driver` | `io.github.lionelsy.d3200mic.driver` | `soundcore Work` | `soundcore Work_UID` |

- 判定旧驱动只看两对 **(bundle 文件名, `CFBundleIdentifier`)**：`soundcoreWork.driver` + `com.soundcore.work.driver`，以及 `AnkerMic.driver` + `com.anker.ankermic.driver`；显示名、`CFBundleName` 与 UID 都不能作为判据。
- 当前驱动与最早一代的显示名同为 `soundcore Work`，派生 UID 也同为 `soundcore Work_UID`；只有 bundle 文件名与 bundle ID 不同，因此绝不能按显示名或 UID 区分新旧驱动。
- `D3200Mic.driver` 的 `CFBundleName` 是内部值 `D3200 Mic`，不是虚拟麦克风显示名；虚拟麦克风显示名是 `soundcore Work`，与蓝牙录音豆的广播名同名但不是同一个对象。
- 安装包的 preinstall 会按上述两对自动移除 `soundcoreWork.driver` 与 `AnkerMic.driver`（只处理 `/Library/Audio/Plug-Ins/HAL/` 里的精确路径，不 glob，不碰 `BlackHole2ch.driver`）。
- 若同名路径是 symlink、不是 bundle 目录、`Contents/Info.plist` 缺失或不可读、bundle ID 不匹配，或删除失败，preinstall 会以非零状态中止安装；安装包设置了 `require-scripts="true"`，中止时不会写入 payload。
- 需要人工处理冲突路径时，先确认来源：bundle 用 Finder 移到废纸篓或用 `sudo mv` 移出 HAL 到自己的备份目录，symlink 则移走该链接，然后重新运行安装；不要对 HAL 目录执行 `rm -rf`，也不要手工 `cp` 驱动进 HAL。
- 安装包只处理 `/Library/Audio/Plug-Ins/HAL/` 中的驱动并把当前 App 装到 `/Applications/D3200 Bridge.app`；它不会删除其它路径的旧 App 文件，也不会清理旧容器、本地录音或日志，这些旧数据需要按本文手动处理。
- 旧驱动不需要先手动卸载：安装 `D3200Bridge-Installer.pkg` 的 preinstall 会按上述两对清理旧驱动并安装当前驱动；只有需要清理残留或只卸载驱动时才单独运行 `uninstall.sh`。
- 安装与卸载只走 pkg 或 `packaging/uninstall.sh`；本项目是第三方、非官方项目，与 Anker Innovations、soundcore 及字节跳动 / 飞书（Lark）没有隶属、赞助、授权或背书关系。

## 驱动升级与 UID

驱动的设备 UID 由 `kDriver_Name`（驱动名）派生；当前驱动名是 `soundcore Work`，所以设备 UID 是 `soundcore Work_UID`。升级与回滚按代确认：

| 从哪一代升级 | UID 变化 | 安装后必须做什么 |
|---|---|---|
| 最早 `soundcoreWork.driver`（`com.soundcore.work.driver`） | 不变（仍是 `soundcore Work_UID`） | 打开声音设置确认默认输入没有回落；确认 Typeless 仍选中 `soundcore Work` |
| 第二代 `AnkerMic.driver`（`com.anker.ankermic.driver`） | 旧 UID → `soundcore Work_UID` | **必须重选**系统「声音 → 输入」、需要时重选系统输出（如果曾选它）以及 Typeless 麦克风；旧选择会失效 |
| 全新安装 | 首次出现 `soundcore Work_UID` | 选择系统输入与 Typeless 麦克风 |

- **从第二代 `AnkerMic.driver` 升级**：UID 从旧值变为 `soundcore Work_UID`。安装后打开系统「声音 → 输入」选 `soundcore Work`，需要时把系统输出也重选；Typeless 选 `Auto-detect (soundcore Work)` 或 `soundcore Work`。只改显示名不会自动迁移这些选择。
- **从最早 `soundcoreWork.driver` 升级**：UID 仍是 `soundcore Work_UID`，通常不需要重选；但 bundle 文件名与 bundle ID 已改变，安装器会移除旧 bundle、放入新 bundle，升级后仍应打开声音设置确认默认输入没有回落，并确认 Typeless 选中 `soundcore Work`。
- 从旧预览版升级时，先按「bundle 文件名 + bundle ID」两对判定机器上实际安装的是哪一代驱动，再按表中对应行处理；不要按显示名猜测。
- **升级后系统输入或 Typeless 的条目失效**：若来自 `AnkerMic.driver`，先按上表重新选择 `soundcore Work`；若系统里完全看不到 `soundcore Work` 虚拟麦克风，按 [INSTALL.md](../INSTALL.md) 的常见问题排查驱动与系统音频，不要创建聚合设备（聚合设备会让环回静音）。
- App 会检测系统默认输入：首页（桥接端到端就绪且已连接/录音时显示横幅）与菜单栏 popover 在默认输入不是 `soundcore Work` 时提示并引导切换；设置页「音频链路」显示「蓝牙设备 / 驱动 / 系统输入」三行状态并提供「设为默认输入」按钮。该按钮只尝试一次，失败会打开系统设置 → 声音 → 输入；这是检测与引导，不保证一键切换一定成功。
- **回滚**：反向同样成立。回滚到 `AnkerMic.driver` 时 UID 会变回旧值，必须重新选择输入/输出与 Typeless 麦克风；回滚到 `soundcoreWork.driver` 时 UID 不变，但同样要确认系统默认输入。回滚会改变或保留 UID 取决于目标代，不要用显示名判断回滚后的设备是哪一代。
- **版本必须配套**：App 内置桥接 helper，回滚时重装上一版安装包，不要只回滚 App 或只回滚驱动；二者版本不匹配会造成启动与设备识别问题（例如 `device not found` 循环）。
- **升级前备份历史驱动**：安装包会删除 `soundcoreWork.driver` 与 `AnkerMic.driver`。如果之后还要回滚或运行旧版本，先把机器上实际安装的旧驱动备份到 HAL 目录之外：

```bash
ditto /Library/Audio/Plug-Ins/HAL/soundcoreWork.driver \
  ~/Desktop/soundcoreWork.driver.backup
# 若机器上装的是第二代驱动，也一并备份：
ditto /Library/Audio/Plug-Ins/HAL/AnkerMic.driver \
  ~/Desktop/AnkerMic.driver.backup
```

- 旧收据可单独清理：`sudo pkgutil --forget com.soundcore.work.driver`（仅当 `pkgutil --pkgs` 中确实存在时）。
- 只卸载驱动时使用 root 命令；脚本会先列出待删路径并要求输入 `yes`，只删除 HAL 里 ID 匹配的驱动并在有删除时重载 CoreAudio，不删除 App、`BlackHole2ch.driver`、容器或录音：

```bash
# 仓库根目录：只删除当前驱动 D3200Mic.driver
sudo ./packaging/uninstall.sh
# 仓库根目录：同时清理两代历史驱动（文件与 bundle ID 精确匹配才删除；ID 不匹配会跳过并告警）
sudo ./packaging/uninstall.sh --legacy
```

- 随 Release 下载的 `uninstall.sh` 同样要求 root，使用 `chmod +x uninstall.sh && sudo ./uninstall.sh --legacy` 或 `sudo bash uninstall.sh --legacy`；未提权会直接退出。

## App 容器迁移

App 的沙箱容器由 bundle ID 决定，路径是 `~/Library/Containers/<bundle ID>`。bundle ID 改变后系统**不会自动迁移**旧容器，权限（TCC）、登录项与安装收据也按 bundle ID 记录，不会自动继承。

| App 代 | bundle ID / 容器 | 旧名与旧 App |
|---|---|---|
| 最早 | `com.anker.ankerRecorder` | 旧名 `安克录音豆`，旧 App 文件 `/Applications/安克录音豆.app` |
| 旧预览版 | `dev.d3200.bridge` | 预览版 `D3200 Bridge`（历史身份，仅用于迁移说明） |
| 当前 | `io.github.lionelsy.d3200bridge` | 当前 `D3200 Bridge`（`1.4.0+15`） |

1. **完全退出旧 App**：在旧 App 的菜单栏图标菜单点「退出」（最早一代 `安克录音豆` 也可运行 `osascript -e 'quit app "安克录音豆"'`），确认进程已结束；再备份旧容器里的以下三处路径到旧容器之外的安全位置（三处保存不同数据，缺一处会丢对应内容）。

| 旧容器内路径 | 内容 |
|---|---|
| `Data/Documents/AnkerRecorder` | 本地录音（`exports/` 下的 `.opus`/`.wav`）、设置、绑定的设备、转写 |
| `Data/Library/Application Support/<旧 bundle ID>/AnkerRecorder` | 实时接收的文件密钥（`realtime_file_keys.json`）、录音身份记录（`take_identity.json` 及其 `.bak`）、ASR 密钥写入标记（`asr_secret_save.json`），以及 Keychain 不可用时的 ASR 密钥副本（`asr_api_key`） |
| `Data/Library/Application Support/AnkerRecorder` | 声场模式设置（`audio_profile.json`），这一层不带 bundle ID |

`<旧 bundle ID>` 对旧预览版是 `dev.d3200.bridge`，对最早一代是 `com.anker.ankerRecorder`；`AnkerRecorder` 是内部目录名，保持不变是为了数据兼容，不代表产品名。

2. **打开一次新 App 创建新容器**：启动当前 `D3200 Bridge` 一次，让系统创建 `~/Library/Containers/io.github.lionelsy.d3200bridge`；复制期间不要运行新 App 写入数据，复制完成后再开始使用。

3. **复制到新容器对应位置**：目标目录不存在时先手动创建同名目录（包括 `Data/Library/Application Support/io.github.lionelsy.d3200bridge/AnkerRecorder` 这一层），三处都要复制：

| 备份来源（旧容器） | 复制到（新容器） |
|---|---|
| `Data/Documents/AnkerRecorder` | `Data/Documents/AnkerRecorder` |
| `Data/Library/Application Support/<旧 bundle ID>/AnkerRecorder` | `Data/Library/Application Support/io.github.lionelsy.d3200bridge/AnkerRecorder` |
| `Data/Library/Application Support/AnkerRecorder` | `Data/Library/Application Support/AnkerRecorder` |

Application Support 下带 bundle ID 的目录名由 App 自己的 bundle ID 决定，旧 `.../Application Support/<旧 bundle ID>/AnkerRecorder` 必须复制到新 `.../Application Support/io.github.lionelsy.d3200bridge/AnkerRecorder`；只复制不带 bundle ID 的 `Application Support/AnkerRecorder` 会漏掉文件密钥与录音身份记录，只复制 Documents 会漏掉全部录音与设置。

4. **不要直接重命名容器目录**：容器元数据与 bundle ID 绑定，直接改名不会完成迁移；也不要为了清理新 App 而误删旧容器。

5. **不迁移也是明确选择**：如果不需要旧录音与设置，可以不复制；新 App 从空库开始，不读取旧容器。旧容器仍留在原处，确认不再需要后再单独清理——其中含本地录音、日志、设置与可能保存的 ASR 密钥。

- 旧容器目录名就是旧 bundle ID，可以在 Finder 中前往 `~/Library/Containers/` 按修改时间确认。
- 复制时保留原目录结构和文件名，不要重命名 `AnkerRecorder`、`realtime_file_keys.json`、`take_identity.json` 或其 `.bak`、`asr_api_key` 与 `audio_profile.json`；新 App 按固定名称读取这些数据。
- 复制前确认新容器里还没有你新录的内容；如果已经在新 App 里产生了新数据，先备份新容器再复制旧数据，避免覆盖新内容。
- 迁移只覆盖上表三处数据与设置；旧容器里的日志、缓存和临时文件不在迁移清单内，通常不需要复制。
- 复制完成后再打开新 App，检查本地录音库是否能列出旧录音、设置与声场模式是否符合预期；看不到旧录音时，重点确认 `Data/Documents/AnkerRecorder/exports` 是否复制完整。

## Keychain 密钥迁移

当前多服务配置（`asr_profiles.json`）中，每个服务的凭据按 profile 隔离保存在 macOS Keychain：service 为 `io.github.lionelsy.d3200bridge.asr`，account 为 `profile.<profileId>`；Keychain 不可用时（例如 ad-hoc 签名的沙箱构建下 Keychain 探测失败），回退到 App 容器内 0600 文件 `Library/Application Support/AnkerRecorder/asr_secrets/<profileId>.json` 或仅内存（重启后需重新填写）。

旧版单服务配置的默认凭据（account 为 `api-key`）及其两个历史 service：旧预览版的 `dev.d3200.bridge.asr` 与最早一代的 `com.anker.ankerRecorder.asr` 只读迁移，不需要手动导出或修改 Keychain 条目：

- 首次读取旧版默认密钥时，若当前 service `io.github.lionelsy.d3200bridge.asr` 的 `api-key` account 已有条目，就直接使用；没有时按「预览版优先」顺序检查旧 service：先 `dev.d3200.bridge.asr`，再 `com.anker.ankerRecorder.asr`，只读一次找到的第一个旧条目并迁移到当前 service 的 `api-key` account，不会继续读取另一个旧条目。
- 如果用户跨多代升级且中途改过密钥，预览版的条目优先，避免取回更早一代的旧密钥。
- 读取旧条目不会删除它；迁移结果在配置中以只读旧版引用（`legacy-keychain` / `legacy-file0600`）指向默认凭据，旧版 `asr_settings.json` 也不会被改写或删除。
- 在设置页删除某个转写服务或清除其凭据，只删除该服务自己的 profile 凭据（`profile.<profileId>` 或对应的 0600 文件），不会删除当前 service 的默认 `api-key` 条目或两个旧 service 条目，旧版只读引用继续保留。
- 两个旧条目与默认 `api-key` 都不存在时，旧版配置显示未配置，重新填写即可；迁移不需要也不应该在任何终端命令、日志或截图中展示真实密钥。
- 旧版 Keychain 不可用时（例如 ad-hoc 签名的沙箱构建下 Keychain 探测失败），App 会把旧版 ASR 密钥保存在容器内的 0600 文件 `asr_api_key`；该文件已在 App 容器迁移的第二处路径中一并复制，无需单独处理。profile 凭据使用上面的 `asr_secrets/<profileId>.json`，位于同一 `AnkerRecorder` 目录下，按容器迁移说明整体复制即可。
- 迁移只针对旧版 ASR 默认密钥对应的固定 service 与 account，不会读取、迁移或删除 Keychain 中的其它应用条目或其它 profile 的条目。

## 安装收据与权限

当前安装会写入以下两个收据；历史收据不会自动消失。需要清理时先列出，再逐个 `pkgutil --forget` 只对确实存在的收据执行：

| 收据 ID | 来源 | 迁移时处理 |
|---|---|---|
| `io.github.lionelsy.d3200bridge` | 当前 App | 保留；仅在完全卸载时 forget |
| `io.github.lionelsy.d3200mic.driver` | 当前驱动 | 保留；仅在完全卸载时 forget |
| `com.anker.ankermic.driver` | 第二代驱动 | 旧收据，可按需清理 |
| `com.soundcore.work.driver` | 最早驱动 | 旧收据，可按需清理 |
| `com.anker.ankerRecorder` | 最早一代 App（`安克录音豆`） | 仅当 `pkgutil --pkgs` 列出该 ID 时清理 |
| `dev.d3200.bridge` | 旧预览版 App | 仅当 `pkgutil --pkgs` 列出该 ID 时清理 |

```bash
pkgutil --pkgs | grep -E 'ankerRecorder|d3200|soundcore|ankermic'

# 历史收据（仅当上一条输出中存在时逐个执行）：
sudo pkgutil --forget com.anker.ankermic.driver
sudo pkgutil --forget com.soundcore.work.driver
sudo pkgutil --forget com.anker.ankerRecorder
sudo pkgutil --forget dev.d3200.bridge
```

- 当前收据 `io.github.lionelsy.d3200bridge` 与 `io.github.lionelsy.d3200mic.driver` 迁移时保留，不要在上面执行 forget；仅在完全卸载时按 [INSTALL.md](../INSTALL.md) 的卸载一节处理。
- **权限（TCC）按 bundle ID 记录，不会自动继承**：首次启动新 App 时重新允许**蓝牙**与**麦克风**；macOS 15+ 上首次 Wi-Fi 导出时允许**本地网络**。如果之前拒绝过，到 macOS 12「安全性与隐私」/ macOS 13+「隐私与安全性」→ 蓝牙 / 麦克风重新勾选 `D3200 Bridge`（macOS 15+ 的本地网络在「系统设置 → 隐私与安全性 → 本地网络」中允许），完全退出再打开 App。
- **登录项**：如果开启过「登录时自动启动」，旧登录项仍指向旧 App；macOS 12 到 **系统偏好设置 → 用户与群组 → 登录项**，macOS 13+ 到 **系统设置 → 通用 → 登录项**，移除旧条目，再在新 App 的设置里重新开启。
- **旧 App 留在 `/Applications`**：先退出并移入废纸篓，避免两个 App 争用 17890 端口。最早一代旧 App 文件是 `/Applications/安克录音豆.app`；预览版显示名同样是 `D3200 Bridge`，不要与当前 App 混淆；当前 App 安装在 `/Applications/D3200 Bridge.app`。
- **旧容器单独清理**：`~/Library/Containers/com.anker.ankerRecorder` 与 `~/Library/Containers/dev.d3200.bridge` 不归当前 App 使用；确认无需保留后，再把对应旧容器移入废纸篓，不要直接重命名旧容器，也不要为了清理新 App 误删旧数据。旧容器与旧 App 文件不会因清理收据而消失，需分别处理。
- **不需要先卸载旧 App 才能升级**：安装当前 pkg 会把 `D3200 Bridge` 装到 `/Applications/D3200 Bridge.app`；但若机器上还留有 `/Applications/安克录音豆.app` 或另一个旧预览版 App，仍需先退出并移入废纸篓，避免两个 App 争用 17890 端口。
- **收据与文件是两回事**：`sudo pkgutil --forget <id>` 只删除指定安装收据记录，不会删除 `/Applications` 里的 App、`/Library/Audio/Plug-Ins/HAL/` 里的驱动或容器数据；移动 App、删除容器也不会自动清理收据。
- **`pkgutil --forget` 提示找不到收据**：说明该 ID 当前不存在（旧版本可能从未用 pkg 安装），直接跳过即可；只对 `pkgutil --pkgs` 列出的 ID 执行 forget。

## 升级后核对

```bash
ls -l /Library/Audio/Plug-Ins/HAL/
ls -ld /Library/Audio/Plug-Ins/HAL/D3200Mic.driver
/usr/bin/plutil -extract CFBundleIdentifier raw -o - \
  /Library/Audio/Plug-Ins/HAL/D3200Mic.driver/Contents/Info.plist
codesign --verify --deep --strict /Library/Audio/Plug-Ins/HAL/D3200Mic.driver
/usr/bin/plutil -extract CFBundleIdentifier raw -o - \
  "/Applications/D3200 Bridge.app/Contents/Info.plist"
pkgutil --pkgs | grep -E 'ankerRecorder|d3200|soundcore|ankermic'
system_profiler SPAudioDataType | grep -A2 'soundcore Work'
```

- `ls -l /Library/Audio/Plug-Ins/HAL/`：只应有 `D3200Mic.driver`（以及其它厂商驱动，例如你安装过的 `BlackHole2ch.driver`），不应再有 `soundcoreWork.driver` 或 `AnkerMic.driver`。
- 驱动的 `plutil` 应输出 `io.github.lionelsy.d3200mic.driver`，`ls -ld` 确认当前驱动路径存在；`codesign --verify --deep --strict` 应通过（ad-hoc 签名是当前预期，不是错误）。
- App 的 `plutil` 应输出 `io.github.lionelsy.d3200bridge`；如果输出 `dev.d3200.bridge`、`com.anker.ankerRecorder` 或其它值，说明 `/Applications/D3200 Bridge.app` 不是当前版本 App，先退出旧 App 并移入废纸篓，再重装当前 pkg。
- `pkgutil --pkgs`：应列出当前 App 与驱动收据；旧收据若已清理则不再出现，未清理旧收据不影响当前版本工作，可按需 forget。
- `system_profiler`：应当只有**一个** `soundcore Work` 音频设备；若出现两个，说明旧驱动仍在，先退出 App，按「bundle 文件名 + bundle ID」确认残留 bundle 再重跑安装或 `sudo ./packaging/uninstall.sh --legacy`。不要用显示名判断哪个是旧驱动。
- 这里核对的是音频设备；蓝牙列表与系统设置里的 `soundcore Work` 是录音豆本身，不是虚拟麦克风。同时确认 Typeless 的麦克风已选 `Auto-detect (soundcore Work)` 或 `soundcore Work`；若声音设置里看不到虚拟麦克风，按 [INSTALL.md](../INSTALL.md) 的常见问题处理。
- App 设置页核对：到设置页「音频链路」确认「蓝牙设备 / 驱动 / 系统输入」三行状态，需要时点「设为默认输入」；失败时按提示打开系统设置 → 声音 → 输入手动选择。
- 以上命令都是只读核对；不要手动删除 `/Library/Audio/Plug-Ins/HAL/` 中的其它厂商驱动，也不要复制驱动进 HAL。
- 若仍无法确定某个遗留 bundle 是哪一代，可用同样的 `plutil` 命令读取其 `Contents/Info.plist` 中的 `CFBundleIdentifier`，再对照「适用范围与判定规则」的两对判定；不要按显示名或 `CFBundleName` 猜测。

验证边界：本文描述文件位置、迁移规则与核对命令；离线门禁与单元测试不等于真机验收。BLE 配对/连接、设备按键录音、自动删除、Wi-Fi 导出/热点、驱动安装/重载、CoreAudio 实际输出与 30 分钟 soak 仍未在真机验证；既有 `v1.3.0` Release 按其冻结 tag 为 universal、macOS 12.0+，当前 `main` / 下一版本源码为 Apple Silicon（arm64）与 macOS 14.0+ 构建，尚未在 macOS 14 / 15 实机运行验证（含本地转写 helper 与随包 `Cmlx.framework` / `libswiftCompatibilitySpan.dylib`），真实 D3200 音频与真实模型权重转写同样未验证；固件 03.56+ 绑定密钥认证未实现，高于 04.92 基线未验证。

## 相关文档

- [INSTALL.md](../INSTALL.md)：安装、校验、Gatekeeper 放行、升级与迁移摘要、卸载与常见问题。
- [docs/architecture.md](architecture.md)：音频链路、组件与数据存储、Keychain 迁移规则。
- [docs/README.md](README.md)：全部公开文档索引与语言标注。
- [DEPLOYMENT.md](../DEPLOYMENT.md)：部署、卸载与回滚、驱动 UID 变化与验收边界。
- [docs/install-from-source.md](install-from-source.md)：从源码构建与安装前提。
- [SECURITY.md](../SECURITY.md)：安全问题报告入口与支持范围。
- [THIRD-PARTY.md](../THIRD-PARTY.md)：第三方组件清单与许可归因。
- [README.md](../README.md)：项目主页与快速开始。
