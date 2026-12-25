# soundcore-manager：macOS App

本目录是 **D3200 Bridge** 的 Flutter macOS 客户端（bundle ID `io.github.lionelsy.d3200bridge`，仅维护 macOS 14.0+ / arm64）：负责 BLE 连接录音豆（`soundcore Work`）、录音控制、实时 PCM 回环广播、本地录音库、Wi-Fi 一键导出、可选本地/云端转写、热词词典、暗色主题与菜单栏交互。

项目首页见 [README.md](../README.md)，安装说明见 [INSTALL.md](../INSTALL.md)，从源码打包见 [docs/install-from-source.md](../docs/install-from-source.md)，引擎细节见 [engine/README.md](../engine/README.md)。

## 目录结构

```text
lib/
├── audio/       # PcmTap (127.0.0.1:17890)、Opus→PCM 解码、声场配置与 WAV 导出
├── ble/         # 扫描广播解析、GATT 协议、实时流与文件拉取（经 BleTransport 端口）
├── crypto/      # 设备端 ECDH / AES 会话加解密
├── l10n/        # 中英文 ARB 文案与 flutter gen-l10n 生成文件
├── platform/    # 桥接与 pcm2text 监督、本地模型管理、ASR 适配器、Wi-Fi、菜单栏与 Keychain
├── protocol/    # 帧格式、命令字与数据模型
├── state/       # Provider 状态：录音状态机、take 身份、自动删除、时间戳分段、热词词典与 CSV
├── theme/       # Apple macOS 中性浅色与深色 Aqua 语义主题（ThemeExtension）
├── ui/          # 双栏工作台（home/）、设备、录音库、详情时间轴、4 分组设置页与公共组件
└── wifi/        # SoftAP 一键连热点导出与断点续传

macos/Runner/
├── Ble/         # 原生 Swift CoreBluetooth 层（不引入第三方 BLE 插件）
├── MenuBar/     # 原生菜单栏面板与本地化文案表
└── Wifi/        # CoreWLAN + networksetup 原生通道
```

## 常用开发命令

```bash
cd soundcore-manager
flutter pub get
flutter gen-l10n     # 修改 lib/l10n/*.arb 后运行并提交生成文件
flutter analyze
flutter test --concurrency=3
flutter build macos --debug
```

> **提示**：单独执行 `flutter build` **不会**重新编译或嵌入 `Contents/Resources/pcm2blackhole` 与 `pcm2text`。
> - 调试改了 `bridge/` 后，在仓库根目录运行 `./packaging/embed-debug-helper.sh` 重嵌并重签 Debug App；
> - 正式打包与验收请在仓库根目录运行 `./packaging/build-installer.sh --build-app`。

## 核心改动概览（相对上游 `tacshi/Soundcore`）

本目录衍生自 [tacshi/Soundcore](https://github.com/tacshi/Soundcore)（MIT，`Copyright (c) 2026 Rocky Shi`），移除了上游移动端与旧云端转写代码，主要新增：

- **实时麦克风桥接**：48 kHz / PCM16 / 单声道回环广播、`pcm2blackhole` 自动监督与三轴健康状态、四档声场与 3 秒试音自检、默认输入守卫。
- **本地 MLX + 云端转写**：三模式设置（关闭 / 本地模型 / 云端与自定义）与独立「录音时自动转写」开关（录音中途开关不丢文字、关闭不影响离线转写）、ModelScope/Hugging Face 双源按需下载 3 档 `mlx-community` MLX 模型（Qwen3-ASR-0.6B/1.7B、Whisper large-v3）、可选独立离线转写模型、本地 VAD 实时流式转写（含硬件按键录音）、详情/多选批量/设备端离线转写、豆包 / 讯飞 / OpenAI 兼容 / `whisper.cpp` 预设与 Keychain 隔离凭据。
- **时间戳分段 & 热词词典**：实时与离线转写均支持时间戳分段、详情页时间轴点击跳转播放与高亮、带时间戳复制；自定义热词词典支持增删改、搜索、批量粘贴、2048 字节预算条与 UTF-8 BOM CSV 导入导出及模板导出。
- **桌面体验与安全**：浅/深色语义主题（跟随系统 / 浅色 / 深色）、中英双语、4 分组设置页、菜单栏常驻、详情路由单栈防堆叠、多设备 BLE 防误绑（MAC 尾号 / RSSI / 他人设备二次确认 / 重连 SN 校验）、Wi-Fi 一键导出续传与严格保护硬件按键录音的自动删除策略。

## 许可证

- 上游代码保留 MIT（`Copyright (c) 2026 Rocky Shi`），见 [LICENSE](LICENSE)。
- 本地新增与修改同样采用 MIT（`Copyright (c) 2026 Lionelsy`），见 [LICENSE.local](LICENSE.local)。
- 全部软件依赖均为 OSI 开源许可，完整第三方与驱动 GPL-3.0-only 边界见根 [LICENSE](../LICENSE)、[NOTICE](../NOTICE) 与 [THIRD-PARTY.md](../THIRD-PARTY.md)。
