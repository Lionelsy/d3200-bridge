# soundcore-manager：macOS App

本目录是项目里的 Flutter macOS 客户端（产品显示名 **D3200 Bridge**，bundle ID
`io.github.lionelsy.d3200bridge`）：BLE 连接 `soundcore Work`（D3200）、控制录音、
把实时音频镜像到本机回环端口、管理本地录音库，并监督内置的 Swift 桥接。

这是第三方、非官方项目，与 Anker Innovations、soundcore、飞书 / Lark 无关联。
完整说明见根目录 **[README.md](../README.md)**，安装与构建见 **[INSTALL.md](../INSTALL.md)**。
发布构建会把本目录的 App 安装为 `D3200 Bridge.app`（`APP_NAME` 来自仓库根的
`packaging/product.env`）。

## 在本项目中的角色

```
soundcore Work --BLE--> 本 App --PCM 48 kHz/16-bit/mono--> 127.0.0.1:17890
    --> pcm2blackhole（App 内置，自动启动）--> soundcore Work（虚拟麦克风）--> Typeless
```

蓝牙设备与虚拟麦克风都叫 `soundcore Work`：前者是录音豆广播的硬件名，后者是
`D3200Mic.driver` 提供的音频设备。两者同名但无关；本 App 只负责蓝牙设备与 PCM 镜像，
虚拟麦克风由驱动提供。

- `lib/audio/pcm_tap.dart`：监听 `127.0.0.1:17890`，把每帧实时 Opus 解码出的 PCM16
  （48 kHz、单声道、小端）广播给本机客户端。
- `lib/platform/bridge_service.dart`：启动并监督 `Contents/Resources/pcm2blackhole`，
  崩溃自动重启；日志写入 App 容器的 `Library/Logs/soundcore-bridge.log`。
- `lib/platform/bridge_health.dart`：把 helper 日志归并为 engine / TCP / readback 三轴
  健康状态。
- `lib/state/recorder_controller.dart`：录音状态机、实时流、本地镜像、自动删除判定。
- `lib/ui/`：首页、设备、本地录音库、设置与菜单栏快照。

## 平台

- **只维护 macOS**（部署目标 12.0，产品名 `D3200 Bridge`）。
- 上游移动端工程不在本仓库中，也不在支持范围内。

## 目录

```
lib/
├── audio/       # PcmTap、Opus→PCM、声场 DSP 配置
├── ble/         # 扫描广播、GATT、实时流、离线文件拉取
├── crypto/      # 设备端 ECDH / AES 会话加解密
├── platform/    # 桥接监督与健康、ASR 客户端、菜单栏、启动时间线
├── protocol/    # 帧格式、命令字、数据模型
├── state/       # Provider 状态：设备、录音、本地库、设置、take 身份
├── theme/       # 主题与配色
├── ui/          # 首页 / 设备 / 本地库 / 设置页面与组件
└── wifi/        # SoftAP 连接与批量导出
```

## 构建与运行

只调试 App（不生成安装包）：

```bash
cd soundcore-manager
flutter pub get
flutter build macos --debug
# 产物：build/macos/Build/Products/Debug/D3200 Bridge.app
open "build/macos/Build/Products/Debug/D3200 Bridge.app"
```

> `scripts/debug-mac.sh` 已使用 `D3200 Bridge.app`（`APP_NAME="D3200 Bridge"`），
> 干净构建后 `--open` 可以直接打开调试包。更早的旧名 App（例如
> `Soundcore Manager.app` 与 `安克录音豆.app`）不在本仓库中，也不要启动本机残留的旧
> 构建，避免与新 App 争用 17890 端口。

> 单独 `flutter build` **不会**重编/重嵌 `Contents/Resources/pcm2blackhole`；发布或验收
> 必须从仓库根目录走 `packaging/build-installer.sh --build-app`，它会重编、重嵌并重签。
> 详见 [INSTALL.md](../INSTALL.md)。

## 测试

```bash
cd soundcore-manager
flutter test
```

测试覆盖协议帧编解码、设备加解密、PCM tap、桥接参数/健康、录音状态机、自动删除判据、
本地库与 ASR 客户端契约等。仓库另有离线门禁 `packaging/verify-offline.sh`，会跑静态
分析与全量测试；本目录的文档整理没有代替它执行。门禁口径见
[../docs/contributing/verification.md](../docs/contributing/verification.md)。

## 与上游的差异

本目录来自 [tacshi/Soundcore](https://github.com/tacshi/Soundcore)（MIT，基线
`d296a1c`）。上游的云端与设备端转写子系统已从本分支移除；当前版本的转写只作为
**可选的、用户自行配置或自建服务**的客户端存在（见下）。同时新增了：

- 实时 PCM 镜像（17890）与内置桥接监督/健康；
- 菜单栏模式与快捷键录音控制；
- 本地录音库、搜索/排序、批量重命名与分享；
- Wi-Fi SoftAP 批量导出与解密；
- 自动删除设备录音的 fail-closed 判据与 take 身份持久化；
- 声场 DSP 的三档热切换。

本仓库的源码已经包含全部改动，不需要再对现有目录打任何补丁。

## 可选实时转写

App 是纯客户端，只连接用户自行配置或自建的 OpenAI 兼容 ASR 服务（本地或云端；默认
关闭，服务不可用不影响录音和虚拟麦克风）。**ASR 服务的实现与部署材料不在本仓库中**；
本仓库只保留 App 侧的客户端功能代码，它是可选功能，不属于麦克风链路。

## 文档

- 根 [README.md](../README.md)：项目总览、架构、限制。
- 根 [INSTALL.md](../INSTALL.md)：安装、构建、卸载、常见问题。
- [../bridge/README.md](../bridge/README.md)：桥接原理与调试。
- [../packaging/README.md](../packaging/README.md)：打包与安装包。
- [../docs/contributing/verification.md](../docs/contributing/verification.md)：验证门禁。

## 许可证

本目录的上游代码按 [MIT License](LICENSE) 授权（`Copyright (c) 2026 Rocky Shi`），
上游版权与许可全文保留在该文件中；上游声明原样保留，不因本项目的许可调整而改变。

本地修改与新增部分同样采用 MIT，版权为 **Copyright (c) 2026 Lionelsy**，见
[LICENSE.local](LICENSE.local)。根 [LICENSE](../LICENSE) 是 MIT 全文加适用范围说明；
`blackhole-src/` 中可构建驱动的代码与构建文件按 GPL-3.0-only 授权；该目录的上游文档
与品牌素材不重新许可，与本目录的 MIT 代码不冲突。第三方依赖
（包括非 OSI 的 FlutterBluePlus License 1.5）见根
[THIRD-PARTY.md](../THIRD-PARTY.md)。App 的 `PRODUCT_COPYRIGHT`
（`macos/Runner/Configs/AppInfo.xcconfig`）应与上述署名保持一致。
