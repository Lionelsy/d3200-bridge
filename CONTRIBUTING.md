# 贡献指南（Contributing）

> **非官方声明**：本项目是非官方、社区驱动的本地互操作工具，与 Anker Innovations、soundcore
> 及字节跳动 / 飞书（Lark）没有隶属、赞助、授权或背书关系；「Anker」「soundcore」「飞书」
> 等名称与商标归各自权利人所有。本项目通过本地逆向的设备协议让录音豆在 macOS 上作为麦克风
> 使用，固件或服务端升级后协议可能失效。
>
> 项目由个人维护、按原样提供（AS IS），不承诺响应时限，也不保证任何提交会被合并。
> 许可已定稿，见 §9。

## 1. 接受与不接受的贡献

欢迎：可复现的 Bug 报告、最小复现用例、测试、文档修正、macOS 兼容性修复、桥接稳定性改进。

不接受：

- 绕过设备授权、破解付费权益、伪造设备身份或序列号的改动；
- 分发他人专有固件、官方 App 或 APK 的产物，或从这些产物中提取的专有代码；
- 未经授权的第三方素材（官方 PDF 全文、新增产品图、App 图标替换、GitHub issue 快照等）；
- 把 App 改成“对外提供服务”或默认上传用户音频、密钥的设计；
- 把构建产物、真实录音、个人数据提交进仓库。

## 2. 开发环境

| 组件 | 要求 | 依据 |
|---|---|---|
| macOS（构建机） | 13.5 或更新（Xcode 15 的最低宿主） | `INSTALL.md`「前提」的 macOS 条；Xcode 15 的宿主要求 |
| 运行目标 | macOS 12.0 及以上（App、驱动与桥接的部署目标，不是构建宿主要求） | `soundcore-manager/macos/Runner.xcodeproj/project.pbxproj` 的部署目标、`soundcore-manager/macos/Podfile` 的平台行 |
| Xcode + Command Line Tools | 提供 `xcodebuild`、`swiftc`、`codesign` 等 | `INSTALL.md`「前提」的 Xcode / Command Line Tools 条 |
| Flutter | 3.50.0 stable（本仓库开发使用） | `INSTALL.md`「前提」的 Flutter 条；`soundcore-manager/pubspec.yaml` 要求 Dart `^3.13.0`；`soundcore-manager/pubspec.lock` 要求 `flutter >=3.47.0` |
| CocoaPods | `flutter build macos` 会触发 `pod install`，首次需要联网 | `INSTALL.md`「前提」的 CocoaPods 条；`soundcore-manager/macos/Podfile`（`Podfile.lock` 已入库） |
| ffmpeg | 可选，仅用于桥接自测 | `INSTALL.md`「前提」的可选 ffmpeg 条；`bridge/README.md` 的自测命令 |

表中 `INSTALL.md`「前提」指「方式 B：从源码构建」下的「前提」一节（该节列出构建机
macOS 13.5 及以上、Xcode 与 Command Line Tools、Flutter 3.50.0、CocoaPods 与可选
ffmpeg）。macOS 12.0 是运行/部署目标，不是构建机要求；Xcode 15 无法安装在 macOS 12 上。

不需要 Apple Developer 账号：App 与驱动都用 ad-hoc 签名（`packaging/README.md` 的签名说明；
`packaging/build-driver.sh` 与 `packaging/build-installer.sh` 中的 `codesign ... -s -`），
不需要 Team ID、证书或 notarization。

CI（`.github/workflows/ci.yml`）：默认的 `macos` job 在 push / PR 上只跑 `flutter pub get`、
`flutter analyze`、`flutter test`、`flutter build macos --debug` 与桥接编译；原生 RunnerTests
需要 GUI 会话，只在登录的 Mac 上手动运行。手动触发的 `publish-snapshot` job（仅
`workflow_dispatch`）对已提交的 HEAD 树跑快照门禁（`--head-only --strict-hygiene`）；未传
`--skip-heavy` 时会调用 `packaging/build-driver.sh` 构建驱动，默认还传 `--skip-installer`，
所以只有 `build_installer` 为 true 才构建安装器。它同样不安装任何东西、不提权（`ci.yml`
顶部注释、`packaging/verify-publish-snapshot.sh` 的 `stage_driver`；该脚本自述 never
installs / never uses sudo）。

## 3. 仓库结构

| 路径 | 说明 |
|---|---|
| `soundcore-manager/` | Flutter macOS App（PCM tap + 内置桥接；上游 `tacshi/Soundcore`，MIT） |
| `blackhole-src/` | 虚拟声卡源码（BlackHole 0.7.1 修改版；构建为 `D3200Mic.driver`，显示名 `soundcore Work`） |
| `bridge/` | Swift 桥接 `pcm2blackhole`，可独立编译调试 |
| `packaging/` | 驱动与安装包的构建、卸载与验证脚本 |
| `docs/` | 设计规格、验证门禁与开发记录 |

音频链路固定为 **48 kHz / PCM16 / 单声道**：设备 --BLE--> App --PCM--> `127.0.0.1:17890`
--> `pcm2blackhole` --> 虚拟声卡 `soundcore Work`。蓝牙设备（录音豆）与虚拟麦克风在系统里
都显示为 `soundcore Work`，但它们是两个同名的不同对象；不要引入聚合设备。

## 4. 常用命令

### 4.1 App（Flutter）

```bash
cd soundcore-manager
flutter pub get
flutter analyze
flutter test                    # 全量
flutter test test/menu_bar_native_source_test.dart   # 只跑相关文件（示例）
flutter build macos --debug
```

`flutter build` **不会**重新编译或重新嵌入桥接 helper，`Contents/Resources/pcm2blackhole`
会保留上一次嵌入的二进制。验证打包/部署路径必须走
`./packaging/build-installer.sh --build-app`（重编 + 重嵌 + 重签）。

### 4.2 桥接（Swift，可独立调试）

```bash
cd bridge
swiftc -swift-version 5 -o pcm2blackhole main.swift AudioProcessor.swift DriftResampler.swift \
  -framework AVFoundation -framework CoreAudio
```

需要测试音时先生成 2 秒 440 Hz / 48 kHz / 单声道 PCM16（`*.raw`、`*.wav` 不入库）：

```bash
ffmpeg -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=2" \
  -ac 1 -ar 48000 -f s16le ./tone48k.raw
```

再按实时速度喂给桥接：

```bash
ffmpeg -re -f s16le -ar 48000 -ac 1 -i ./tone48k.raw -f s16le - | ./pcm2blackhole
```

### 4.3 驱动与安装包：只构建，不安装

```bash
# 仓库根目录
./packaging/build-driver.sh        # 产物：dist/r4/D3200Mic.driver、dist/r4/D3200Mic-Driver.pkg
./packaging/build-installer.sh     # 需要已有 Release App；部署机才用 --build-app
```

构建是安全的；**安装不是**。安装会写 `/Library/Audio/Plug-Ins/HAL/`、通常需要管理员权限并让
`coreaudiod` 重新加载驱动。这类操作只应由用户在自己的机器上按 `INSTALL.md` 执行，贡献者与
CI 都不要做。

### 4.4 全量离线门禁（维护者合并前跑）

```bash
./packaging/verify-offline.sh
```

它依次运行 `flutter analyze`、全量 `flutter test`、`flutter build macos --debug`、原生
RunnerTests、桥接独立编译与 helper 嵌入断言；脚本声明它从不安装任何东西、不用 `sudo`、
不触碰 HAL 目录、也不启动 helper 或 ffmpeg。每类改动该跑哪个门禁、什么才算绿、什么必须
记为 blocked，见 [docs/contributing/verification.md](docs/contributing/verification.md)。

## 5. 不要做的事（安全与契约边界）

以下 14 条是项目的硬性约定；改动前先读对应源码与 `docs/contributing/verification.md`。

1. 音频链路固定 **48 kHz / PCM16 / 单声道**（设备实时流 160 B / 20 ms）；解码器、PcmTap
   与桥接输入格式都必须是 48 kHz。
2. 命名固定：蓝牙设备与虚拟麦克风都显示 `soundcore Work`（两个同名的不同对象）；App
   bundle 是 `io.github.lionelsy.d3200bridge`，驱动 bundle 是 `D3200Mic.driver`
   （`io.github.lionelsy.d3200mic.driver`）。不要为了区分它们而改动设备显示名。
3. 不要引入聚合设备（Aggregate Device）；直接使用改名的 HAL 驱动。
4. 不要删除或弱化桥接的 readback watchdog——它解决的是“引擎在跑但设备没声”（假运行）。
5. 桥接队列必须闭环控制：真实积压 = 已调度 − 已渲染（`playerTime.sampleTime`），目标
   120 ms，连续 >320 ms 才丢弃陈旧积压并跳到实时边缘；不要改回“已调度 vs 墙钟”的 backlog。
6. 不要激进压缩桥接队列（BLE 数据突发是正常的，留 60–200 ms 缓冲），也不要删除
   `DriftResampler` 的微调。
7. 录音通知的 150 ms 节流必须有尾随补发；掉线、`forceDisconnect`、dispose 必须重置节流
   窗口，finalize/状态边沿继续立即通知。
8. 菜单栏快照保持 **25 键**；计时心跳在 presenter，停止/dispose 必须取消，不要新增键或把
   心跳周期调到 ≤200 ms。
9. 自动删除只针对 App 自己 start（探测确认设备空闲）并自己 stop、实时 final 为 `done`、
   本地副本完整且设备清单 `payloadBytes` 精确匹配的 take；设备按键开始/停止、暂停、断连、
   探测超时的 take 一律保留。不要放宽本地完整性或 manifest 匹配。
10. 实时切片在没有 file key 时必须丢弃，不能把 160-B 密文当 Opus 解码；暂停/恢复要按
    fileId 持久化与校验 file key。
11. 同一 `fileId` 的新 take 不得追加旧导出：take 身份由 `take_identity.dart` 决策、
    `take_identity_store.dart` 持久化；canonical `<fileId>.opus` 从 0 写，旧字节移到
    `exports/.quarantine`，不得删除。
12. 不要 `sudo`，不要运行安装器，不要把文件拷进或删出 `/Library/Audio/Plug-Ins/HAL/`，
    不要 `killall coreaudiod`。
13. 不要把测试指向真实的 `127.0.0.1:17890`；测试里用 OS 分配的端口（`port 0`）。
14. 不要为了“跑通”放宽断言、跳过用例或伪造日志；也不要删除或改写上游 MIT / GPL 声明，
    或把 BlackHole 的代码改标为 MIT。

## 6. 提交内容规范

不要提交：

- 构建产物：`dist/` 下的 `.pkg`、`.app/`、`r4/`、`archive/`，`build-packaging*/`，
  `soundcore-manager/build/`、`.dart_tool/`、`macos/Pods/`，`bridge/pcm2blackhole`
  与 `bridge/*.raw|wav|log`。
- 本机绝对路径（含用户名的 home 目录路径）：脚本用
  `ROOT="$(cd "$(dirname "$0")/.." && pwd)"`，文档用相对路径。
- 凭据与标识：API Key、Bearer token、Wi-Fi 密码、设备序列号/MAC、配对密钥、
  `keys.json` 之类的解密材料。
- 真实录音、导出文件、听写文本；测试请用合成音频或占位字符串。
- 未经授权的第三方素材（官方 PDF 全文、issue 快照、固件、新增图片）。仓库里现有的图片
  按 `NOTICE` 的「图片与品牌素材」保留并注明权利，不要删除，也不要再引入同类素材。

## 7. 测试证据要求

每个 PR 至少提供：

- `flutter analyze` 干净（0 issue）；
- 与改动相关的 `flutter test` 通过：贴出命令与输出摘要（例如 `+12: All tests passed!`）；
- 涉及 `bridge/` 时，`swiftc` 命令编译通过；
- 涉及原生菜单栏、窗口或退出流程时，RunnerTests 通过；
- 涉及打包/驱动脚本时，实际运行对应脚本并说明**没有安装**。

真机项（BLE 配对/电量、设备按键开始/停止、自动删除、驱动重载、Typeless 实际输入、
Wi-Fi 导出）当前没有常驻硬件。**没有真机证据就不要勾选“已验证”**，在 PR 里写“未在真机
验证”并说明原因——这比一个乐观的勾选有用得多。

## 8. PR 流程

1. 先搜现有 Issue；较大的改动先开 Issue 对齐范围。
2. 从 `main` 切分支，一个 PR 只做一件事，避免顺带重构。
3. 按 `.github/pull_request_template.md` 填写：摘要、变更类型、测试证据、真机项、许可与
   保密检查。
4. 维护者评审，并在本地跑全量门禁与（必要时）真机项；可能需要你补测试或缩小范围。
5. 合并与发布由维护者完成。仓库没有 CLA 流程，也不需要 DCO 签署。

## 9. 许可与贡献授权

> 本节是事实与风险陈述，**非法律意见**；正式发布前建议咨询律师。发布版本的许可清单与
> 全文见 `LICENSE`、`NOTICE`、`THIRD-PARTY.md` 与 `LICENSES/`。

- 根 `LICENSE` 是 MIT 全文加适用范围说明（Copyright (c) 2026 Lionelsy；另含
  Portions Copyright (c) 2026 Rocky Shi）：覆盖 `bridge/`、`packaging/`、仓库文档，以及
  `soundcore-manager/` 中的本地修改与新增。
- `soundcore-manager/` 上游代码保持 MIT（Copyright (c) 2026 Rocky Shi，
  `soundcore-manager/LICENSE:1-3` 原样保留）；本地修改与新增有
  `soundcore-manager/LICENSE.local` 的独立 MIT 声明（Copyright (c) 2026 Lionelsy）。
- `blackhole-src/` 中可构建驱动的代码与构建文件按 GPL-3.0-only 授权
  （`blackhole-src/LICENSE:3`），修改声明见 `blackhole-src/NOTICE` 与
  `blackhole-src/BlackHole/BlackHole.c` 文件头。`blackhole-src/LICENSE:5` 保留
  Existential Audio 对官方编译二进制的权利，`:7-9` 保留名称、logo、包装设计、美术素材与
  商标；上游文档与图片不由本项目重新许可，不在本项目授权范围内。
- **FlutterBluePlus 2.3.10 是非商业许可**（`soundcore-manager/pubspec.lock` 锁定版本）：
  FlutterBluePlus License 1.5 是非 OSI 自定义许可，个人、非营利、经认证的教育机构免费；任何营利
  使用（包括个人的商业使用）需要商业许可；禁止 relicense。本项目定位为非商业；不要在未
  取得商业许可的情况下把它用于营利分发。
- 不要删除或改写上游声明，也不要在未确认许可的情况下引入或升级第三方组件；第三方组件
  的完整清单与许可见 `THIRD-PARTY.md` 与 `LICENSES/`。
- 本项目**不要求签署 CLA**。提交 PR 即表示你同意：你的贡献按发布版本中该文件适用的许可
  授权；如果你不接受发布版本的许可，请不要提交。

## 10. 行为准则与安全问题

- 参与本项目即表示你同意遵守 [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)（Contributor
  Covenant 2.1）。
- 安全漏洞请不要开公开 Issue，请按 [SECURITY.md](SECURITY.md) 通过 GitHub Security
  Advisories 私下报告。
