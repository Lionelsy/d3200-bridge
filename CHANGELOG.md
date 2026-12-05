# Changelog

本文件记录本项目值得注意的变更。格式参考
[Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，版本号遵循
[语义化版本](https://semver.org/lang/zh-CN/)。

> **非官方声明**：本项目是非官方、社区驱动的本地互操作工具，与 Anker Innovations、soundcore
> 及字节跳动 / 飞书（Lark）没有隶属、赞助、授权或背书关系；「Anker」「soundcore」「飞书」
> 等名称与商标归各自权利人所有。固件或服务端升级后，本项目依赖的设备协议可能失效。

版本号事实（可在仓库内核对）：

- 首个公开版本是 **1.1.5**，源码版本 `1.1.5+7`（`soundcore-manager/pubspec.yaml` 的
  `version`）。
- 公开历史是一个全新的单一根提交；此前只在本地出现过的版本与构建记录不在公开历史中，
  所以不列旧版本条目或提交号。
- 本文件只记录代码与构建层面的变化。涉及 BLE 配对/电量、设备按键录音、自动删除、驱动重载
  等硬件行为的变化，在真机验收前不会写成“已验证”。

## [1.1.5] — 2026-12-05

首个公开版本。首发只发布源码，不提供预编译安装包。

### Added

- 桥接健康改为 engine / TCP / readback 三轴：只有 `endToEndReady`（三轴全 up）才显示
  「正常」，未知轴按 `unknown` 处理，失败原因跨随后的通用 `helper exited` 保留
  （`soundcore-manager/lib/platform/bridge_health.dart`）。
- 冷启动分段计时，用于定位启动慢在哪一段
  （`soundcore-manager/lib/platform/startup_timeline.dart`）。
- 库页设备端未连接空态的就地扫描入口，以及设备/本地列表的刷新失败条与重试
  （`soundcore-manager/lib/ui/screens/files_screen.dart`）。

### Changed

- **产品身份定稿**：App 显示名 `D3200 Bridge`（文档写作
  「D3200 Bridge — for soundcore Work」），bundle ID 由 `dev.d3200.bridge` 改为
  `io.github.lionelsy.d3200bridge`，安装包名 `D3200Bridge-Installer.pkg`。
- **虚拟麦克风改名**：驱动设备显示名从第二代驱动的显示名改为 `soundcore Work`，与蓝牙
  设备同名。两者是不同对象：`soundcore Work` 蓝牙设备是录音豆本身，`soundcore Work`
  虚拟麦克风是 HAL 驱动提供的音频输入。文档同时说明这一点。
- **驱动改名**：驱动 bundle 由 `AnkerMic.driver` 改为 `D3200Mic.driver`，bundle ID 由
  `com.anker.ankermic.driver` 改为 `io.github.lionelsy.d3200mic.driver`，内部可执行文件
  `D3200Mic`，图标 `D3200Mic.icns`，独立驱动包名 `D3200Mic-Driver.pkg`。
- `soundcore-manager/pubspec.yaml` 由 `1.1.4+6` 升为 `1.1.5+7`。
- 文档与许可定稿：根 `LICENSE` 为 MIT 全文加范围说明（署名 Lionelsy，另含
  Portions Copyright (c) 2026 Rocky Shi）；`soundcore-manager/` 上游保持 MIT，
  `LICENSE.local` 的版权署名为 Lionelsy；`blackhole-src/` 中可构建驱动的
  代码与构建文件为 GPL-3.0-only，上游文档与图片不重新许可；`NOTICE`、`THIRD-PARTY.md`
  重写并补充图片权利声明与 FlutterBluePlus 非商业许可披露；补 pointycastle scrypt 的
  Apache-2.0 文本/署名与 Material Icons 的 CC BY 4.0 署名。
- 文档：README/INSTALL 说明源码构建的必需输入、Gatekeeper 的 pkg 放行路径、完整卸载清单、
  macOS 12 的设置入口与术语表；安装说明不再使用 `rm -rf` 删除 App。

### Removed

- 移除调试用的聚合设备工具 `bridge/mkaggregate.swift`（聚合设备会让环回静音，项目不再
  提供该路径）。
- 移除按旧 App 名查找产物的 `soundcore-manager/scripts/build-dmg.sh`；首发只发源码，不再
  提供 DMG 打包路径。
- 删除已无引用的 `LICENSES/MIT.txt` 通用模板；MIT 正文仍分别保留在根 `LICENSE`、
  `soundcore-manager/LICENSE`（上游声明，原样保留）、
  `soundcore-manager/LICENSE.local`（本地修改与新增声明）与
  `LICENSES/MIT-Soundcore-Manager.txt`（上游副本）。

### Fixed

- Wi-Fi 导出取消改为单调 epoch：入口捕获 `runEpoch`，在 head 校验、flush、length 与 rename
  之前分别检查，取消不再覆盖或截断已提交的 `.opus`
  （`soundcore-manager/lib/wifi/wifi_export_service.dart`）。
- 播放进度 tick 不再触发全局 `notifyListeners`，只更新
  `RecorderController.playbackPosition`，由播放器局部重建
  （`soundcore-manager/lib/state/recorder_controller.dart`）。

### Migration

- 安装与卸载脚本按 **bundle 文件名 + bundle ID** 清理历史遗留的 `soundcoreWork.driver`
  （`com.soundcore.work.driver`）与 `AnkerMic.driver`
  （`com.anker.ankermic.driver`）；判断依据不是设备显示名，因为新的虚拟麦克风显示名
  `soundcore Work` 与最早那代驱动相同。
- App bundle ID 改变后，旧的沙箱容器不会自动迁移（需要保留数据时手动复制，见
  `INSTALL.md` 的「升级与迁移」）。Keychain 里的 ASR 密钥会在新 App 首次读取时从两个旧
  service（`com.anker.ankerRecorder.asr` 与 `dev.d3200.bridge.asr`）只读迁移到
  `io.github.lionelsy.d3200bridge.asr`；删除密钥时会一并清除旧条目。
