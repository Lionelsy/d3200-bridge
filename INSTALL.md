# 安装指南：D3200 Bridge（soundcore Work）

[English](INSTALL.en.md) · [项目首页](README.md) · [文档索引](docs/README.md) · [从源码构建](docs/install-from-source.md)

> **非官方 & 未签名说明**：本项目为第三方社区开源工具（与 Anker / soundcore / 飞书无关）。安装包由 GitHub Actions 从冻结源码自动构建，**未签名、未公证**（App 与驱动为 ad-hoc 签名），首次安装如遇 Gatekeeper 提示请按下方步骤放行，**不要关闭 SIP 或 Gatekeeper**。

---

## 1. 安装前确认

- **系统要求**：
  - 最新 **`v1.10.0`**（推荐）：**Apple Silicon（M 系列）+ macOS 14.0+**
  - Intel Mac 或 macOS 12/13：请下载 legacy [`v1.3.0`](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.3.0)（universal，不含本地 MLX 转写引擎）
- **无需开发环境**：直接装 `.pkg` 不需要 Xcode、Flutter 或 Swift，仅安装/卸载虚拟麦克风驱动时需要管理员密码。
- **先退出旧版 App**：如已装过旧版，先点菜单栏图标 → 退出（或终端执行 `osascript -e 'quit app "D3200 Bridge"'`）。
- **短暂静音属正常**：安装或卸载虚拟声卡驱动会重载系统 CoreAudio，几秒钟后恢复。

---

## 2. 下载与安装（`v1.10.0`）

前往 [v1.10.0 Release](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.10.0) 下载：

- **`D3200Bridge-Installer.pkg`**：一键安装包（含 `D3200 Bridge.app` + `D3200Mic.driver` 虚拟麦克风驱动，日常使用下这个即可）
- **`D3200Mic-Driver.pkg`**：独立驱动包（仅在需要单独修复驱动时使用）
- **`SHA256SUMS.txt`**（推荐）：校验下载文件完整无篡改

### 校验文件（推荐）
在下载目录打开终端：

```bash
# 只下了 pkg + SHA256SUMS.txt：
shasum -a 256 -c --ignore-missing SHA256SUMS.txt

# 下载了全部 14 个 Release 资产做完整核验：
shasum -a 256 -c SHA256SUMS.txt
```

看到 `OK` 再继续；任何 `FAIL` 请勿安装。

### 执行安装
- **双击安装**：双击 `D3200Bridge-Installer.pkg` 并输入管理员密码；若被 Gatekeeper 拦住见下一节。
- **终端安装**：
  ```bash
  sudo installer -pkg "D3200Bridge-Installer.pkg" -target /
  ```

安装器会自动把 `D3200 Bridge.app` 放到 `/Applications`，把 `D3200Mic.driver` 装到 `/Library/Audio/Plug-Ins/HAL/`，自动清理旧版本遗留驱动（不会动上游 `BlackHole2ch.driver`），并重载 CoreAudio。

---

## 3. Gatekeeper 放行

因为没有 Apple Developer ID，`.pkg` 安装包未签名、未公证，App 与驱动为 ad-hoc 签名，首次打开被系统拦截属于正常现象：

- **放行安装包**：在 Finder 右键 `D3200Bridge-Installer.pkg` → **打开**；若新版 macOS 右键没有「打开」，先双击触发提示，再到 **系统设置 → 隐私与安全性** 底部点 **仍要打开**（也可直接使用上方 `sudo installer` 命令）。
- **放行 App**：同样右键 `/Applications/D3200 Bridge.app` → **打开**，或在 **系统设置 → 隐私与安全性** 点 **仍要打开**。
- **切勿关闭 SIP 或全局关闭 Gatekeeper**，按上述方式单次放行即可。

---

## 4. 首次配置

1. **授予权限**：打开 `/Applications/D3200 Bridge.app`，按提示允许 **蓝牙** 和 **麦克风** 权限；macOS 15+ 首次使用 Wi-Fi 一键导出时，还需在 **系统设置 → 隐私与安全性 → 本地网络** 允许 `D3200 Bridge`。
2. **选择系统输入**：在 **系统设置 → 声音 → 输入** 选择 **`soundcore Work`**（也可在 App「设置 → 音频与设备」一键点「设为默认输入」）。
3. **配置 Typeless 或其他应用**：在 Typeless 麦克风设置中选 **`Auto-detect (soundcore Work)`** 或 **`soundcore Work`**，并确认 Typeless 拥有麦克风权限（不要选 `BlackHole2ch`，也**不要创建聚合设备**）。
4. **连接录音豆并试录**：关闭手机蓝牙/飞书避免抢占，唤醒录音豆并在 App「设备」页点击扫描连接；开始录音说话，看到电平条跳动即配置成功。

> **两个同名的 `soundcore Work`**：蓝牙扫描列表里的 `soundcore Work` 是录音豆硬件；系统「声音 → 输入」里的 `soundcore Work` 是本机虚拟麦克风。两者同名但是不同设备，蓝牙连不上和驱动无关。

---

## 5. 常用设置速览（4 分组设置页）

打开 App 左下角「设置」即可按 4 个清晰分组按需调整：

- **通用与外观**：Linen Cobalt 亚麻与钴蓝双模式主题（跟随系统 / 浅色 / 深色）、界面语言（跟随系统 / 简体中文 / English）、开机自启、应用内提醒。
- **音频与设备**：四档声场（原声 / 贴嘴 / 衣领 / 远端）、3 秒本地试音自检、默认输入守卫（防蓝牙耳机抢走麦克风）、Wi-Fi 一键自动连热点与自动回传。
- **语音转文字与热词**：
  - 选择「关闭 / 本地模型 / 云端与自定义」，独立控制「录音时自动转写」（关闭不影响历史/设备端手动离线转写，录音中途开关不丢文字）；
  - **本地模型**：支持 ModelScope（魔搭）与 Hugging Face 双源下载 Qwen3-ASR-0.6B（推荐）、Qwen3-ASR-1.7B 或 Whisper large-v3，可选单独指定离线转写模型，音频仅在本机回环处理不上传；
  - **热词词典**：支持增删改、批量粘贴、2048 字节预算条、导出 CSV 模板及 UTF-8 BOM CSV 导入导出（生效于 Qwen3-ASR）。
- **存储与诊断**：「录音存储与保留」（用完自动清理设备录音，默认开，仅删 App 发起且校验完整的会话，绝不删硬件按键独立录音；额外保存 WAV 副本，默认关；打开本地录音目录 / 隔离目录；清理设备残留录音）与「音频桥接与诊断」（空闲时暂停音频监听、桥接日志、故障诊断包）。

---

## 6. 升级、迁移与卸载

### 升级与迁移
- 升级前先退出菜单栏中的旧版 App，直接覆盖运行新版 `D3200Bridge-Installer.pkg` 即可。
- 如从更早的预览版（不同 bundle ID）或旧代驱动 `AnkerMic.driver` 升级：
  - 安装器会按 bundle 文件名与 ID 自动清理旧驱动，装完请重新确认系统输入与 Typeless 麦克风选中 `soundcore Work`；
  - 系统权限（蓝牙 / 麦克风 / 本地网络）和登录项需重新授权；
  - 旧预览版的沙箱容器不会自动迁移，如需保留旧录音可手动把旧容器下 `Data/Documents/AnkerRecorder` 复制到 `~/Library/Containers/io.github.lionelsy.d3200bridge/Data/Documents/AnkerRecorder`（旧版 Keychain 中的 ASR 密钥会在首次启动时自动只读迁移）。

### 卸载
1. 先退出菜单栏中的 `D3200 Bridge`。
2. 卸载虚拟麦克风驱动（在 Release 下载目录运行，或仓库根目录运行 `sudo ./packaging/uninstall.sh`）：
   ```bash
   sudo bash uninstall.sh           # 删除当前 D3200Mic.driver
   sudo bash uninstall.sh --legacy  # 同时清理两代历史遗留驱动
   ```
   脚本会列出待删路径并要求输入 `yes` 确认，永远不会删除上游 `BlackHole2ch.driver`。
3. 卸载 App：直接把 `/Applications/D3200 Bridge.app` 拖入废纸篓。
4. （可选）彻底删除本地数据与安装记录：
   - 备份需要保留的录音后，移除容器目录 `~/Library/Containers/io.github.lionelsy.d3200bridge`；
   - 在「系统设置 → 通用 → 登录项」移除 `D3200 Bridge`；
   - 清理安装收据：
     ```bash
     sudo pkgutil --forget io.github.lionelsy.d3200bridge
     sudo pkgutil --forget io.github.lionelsy.d3200mic.driver
     ```

---

## 7. 常见问题排查

| 现象 | 排查方式 |
|---|---|
| 声音设置里没有 `soundcore Work` | 检查 `/Library/Audio/Plug-Ins/HAL/D3200Mic.driver` 是否存在；覆盖安装后稍等几十秒或重装 `D3200Mic-Driver.pkg`；必要时注销重登；切勿创建聚合设备 |
| Typeless 每 2–4 秒顿一下 | 通常是 App 缺少麦克风权限（看门狗读不到回环音频不断重启）；去「系统设置 → 隐私与安全性 → 麦克风」重新勾选 `D3200 Bridge` 并重启 App |
| Typeless 不出字 / 系统输入无电平 | 确认录音豆正处于录音状态，且系统输入与 Typeless 均选了虚拟麦克风 `soundcore Work` |
| 扫描不到或连不上录音豆 | 唤醒设备、关闭手机蓝牙与飞书占用；多台设备时可在扫描列表核对 MAC 后 4 位 |
| Wi-Fi 导出连不上设备热点 | macOS 15+ 需允许「本地网络」权限；确认手机未抢占设备；可在「设置 → 音频与设备」切换手动连接热点模式 |
| 声音输出里选不了 `soundcore Work` | 正常设计：虚拟麦克风仅作输入设备，防止系统提示音串入录音 |
| 如何查看日志与反馈问题 | 桥接日志位于 `~/Library/Containers/io.github.lionelsy.d3200bridge/Data/Library/Logs/soundcore-bridge.log`（含轮转 `.log.1`），或在「设置 → 存储与诊断」一键导出脱敏诊断包 |

---

## 8. 边界与许可说明

- **验证与固件边界**：`v1.10.0` 通过完整离线单元测试与云端 CI，但离线测试不能代替全机型 macOS 14/15 真机与长时间 30 分钟稳定性（soak）验收；固件基线为 04.92，03.56+ 绑定密钥认证尚未实现。
- **许可概要**：自有代码与文档为 MIT；上游 `soundcore-manager/` 保留 MIT；`blackhole-src/` 可构建驱动代码与构建文件为 **GPL-3.0-only**（上游文档与品牌素材不重新许可），每次 Release 同发对应 tag 完整源码归档（`D3200Bridge-1.10.0-source.tar.gz`）及许可全文；软件依赖均为 OSI 开源许可，图标与品牌图片归各自权利人所有。详见 [LICENSE](LICENSE)、[NOTICE](NOTICE) 与 [THIRD-PARTY.md](THIRD-PARTY.md)。
