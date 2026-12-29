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

| 组件 | 要求 |
|---|---|
| 构建机 | Apple Silicon（arm64）+ **macOS 26.2+**（随 Xcode 26.4 宿主要求） |
| 运行目标 | Apple Silicon（arm64）+ **macOS 14.0+**（不支持 Intel 与 macOS 12/13） |
| Xcode / Swift | **Xcode ≥ 26.4**（**Swift ≥ 6.3**，含 Command Line Tools） |
| Flutter & CocoaPods | **Flutter 3.50.0 stable** + CocoaPods（`flutter build macos` 会执行 `pod install`） |
| `pcm2text` 构建 | 首次联网拉取固定 `mlx-swift` 0.33.1 / `mlx-audio-swift` v0.2.2 与预编译 `Cmlx.xcframework`（SHA-256 固定，无需 CMake 或 Metal Toolchain） |
| 可选工具 | `ffmpeg`（仅用于桥接自测生成测试音）、`shellcheck`（本地跑 `--require-shellcheck`） |

不需要 Apple Developer 账号；App 与驱动均为 ad-hoc 签名，pkg 未签名、未公证。完整构建步骤见 [docs/install-from-source.md](docs/install-from-source.md)。

**GitHub Actions**：
- 日常 CI（`.github/workflows/ci.yml`）：`hygiene`（Ubuntu 静态门禁 + shellcheck）、`changes`（路径分流）、`flutter`（`gen-l10n` 新鲜度 + `flutter analyze` + `flutter test --concurrency=3`）、`app-build`（`macOS app compile`，仅改 `soundcore-manager/macos/**` 或 `.github/workflows/ci.yml` 时（以及 `workflow_dispatch`）运行：未签名 Debug 构建 + `xcodebuild build-for-testing`，只编译 App 与 `RunnerTests` 测试包，不运行任何 XCTest）、`native`（仅改原生/桥接/引擎/驱动时运行：桥接、引擎测试与构建、驱动宿主测试）。CI 只编译 `RunnerTests` 测试包、不运行 XCTest；需要 GUI 会话的 `RunnerTests`（XCTest）由维护者手动运行，命令与 `HOME` 隔离见 [docs/contributing/verification.md](docs/contributing/verification.md)。`app-build` job 与 release 工作流的 `ci-gate` 门禁都尚未在 GitHub runner 上实际运行：编译命令只在本地执行过（未执行 XCTest），门禁脚本只用假 `gh` 夹具测试过。
- 未签名发布（`.github/workflows/release.yml`）：仅手动 `workflow_dispatch`，`ci-gate`（只读，`permissions: contents: read` + `actions: read`）要求冻结提交上有一次完成的成功 `macOS CI` 运行（由 `push` 或手动 `workflow_dispatch` 触发，`pull_request` 运行不算），且四个必需 job（`static hygiene and licenses`、`flutter analyze and test`、`bridge, engine and driver tests`、`macOS app compile`）的结论全部为 `success`，被路径过滤 `skipped` 的 job 永不算通过；`build`（只读，`needs: ci-gate`）构建并校验全部 14 项资产，`upload-draft`（仅写 Draft）上传到 Draft Release，由维护者人工复核后手动 Publish，详见 [docs/RELEASING.md](docs/RELEASING.md)。

## 3. 仓库结构

| 路径 | 说明 |
|---|---|
| `soundcore-manager/` | Flutter macOS App（PCM tap + 内置桥接；上游 `tacshi/Soundcore`，MIT） |
| `soundcore-manager/macos/Runner/Ble/` | BLE 由 App 内原生 Swift 层直接使用系统框架 CoreBluetooth，不引入第三方 BLE 组件；包含 `BleChannel`、`BleCentralService`、`CoreBluetoothRadio` 等文件 |
| `blackhole-src/` | 虚拟声卡源码（BlackHole 0.7.1 修改版；构建为 `D3200Mic.driver`，显示名 `soundcore Work`） |
| `bridge/` | Swift 桥接 `pcm2blackhole`（arm64、macOS 14），可独立编译调试 |
| `engine/` | 本地转写 helper `pcm2text`：单一 Swift MLX SwiftPM 包（`Package.swift`、`Package.resolved`、`Sources/pcm2text/`、`engine/patches/`、`engine/build-helper.sh`、Swift 离线测试；MIT；`v1.4.0` 起内置，legacy `v1.3.0` 发布包不含） |
| `packaging/` | 驱动、`pcm2text` helper（Swift MLX）与安装包的构建、卸载与验证脚本 |
| `docs/` | 公开文档索引（[docs/README.md](docs/README.md)）、架构与验证门禁 |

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
flutter test test/tooling/menu_bar_native_source_test.dart   # 只跑相关文件（示例）
flutter build macos --debug
```

`flutter build` **不会**重新编译或重新嵌入桥接 helper，`Contents/Resources/pcm2blackhole`
会保留上一次嵌入的二进制。验证打包/部署路径必须走
`./packaging/build-installer.sh --build-app`（重编 + 重嵌 + 重签）。

调试构建后如需让 Debug App 内嵌的 helper 与当前 `bridge/` 源码一致，在仓库根目录运行：

```bash
./packaging/embed-debug-helper.sh          # 编译宿主架构 helper、嵌入 Debug App、重签并校验
./packaging/embed-debug-helper.sh --check  # 只编译与校验，不改 App bundle
```

helper 在临时目录与嵌入后均以 ad-hoc 无 entitlements 签名，App 用
`soundcore-manager/macos/Runner/DebugProfile.entitlements` 重签，然后调用
`packaging/check-embedded-helper.sh` 校验内嵌结果；默认只改
`soundcore-manager/build/macos/Build/Products/Debug/<APP_NAME>`，可用 `--app <path>` 指定，
不碰 `dist/`、Release 产物、`/Applications` 或正在运行的 App。嵌入前请先退出 Debug App。

### 4.2 桥接（Swift，可独立调试）

```bash
cd bridge
swiftc -swift-version 5 -target arm64-apple-macos14.0 -o pcm2blackhole main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift \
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

两个脚本的版本默认从 `soundcore-manager/pubspec.yaml` 的 `version` 解析出短版本与构建号
（例如 `1.6.0+17`），要求带 `+BUILD` 后缀并校验格式；`VERSION`（短版本）与 `BUILD_NUMBER`
可显式覆盖。驱动与安装包构建固定 `umask 022` 并对 payload 执行 `chmod -R a+rX`。

构建是安全的；**安装不是**。安装会写 `/Library/Audio/Plug-Ins/HAL/`、通常需要管理员权限并让
`coreaudiod` 重新加载驱动。这类操作只应由用户在自己的机器上按 [INSTALL.md](INSTALL.md#安装) 执行，
贡献者与 CI 都不要做。

### 4.4 离线检查与全量门禁

提交前在仓库根目录跑只读静态门禁（macOS / Ubuntu，需要 `python3`；本机有 shellcheck 时同时检查）：

```bash
bash packaging/verify.sh                        # 许可/依赖清单/公开树卫生/l10n/身份/版本
bash packaging/verify.sh --require-shellcheck   # 同时要求 shellcheck -S warning 通过
bash packaging/verify.sh --deployable           # 有 dist/ 时做完整产物验收（macOS，安装前必跑）
bash engine/tests/run.sh                        # pcm2text 离线 Swift 测试（需 swiftc，不下载模型权重）
bash packaging/build-engine.sh                  # 仅构建 Swift MLX pcm2text（arm64、macOS 14；首次联网准备固定输入；不下载模型权重）
```

`packaging/build-engine.sh` 调用 `engine/build-helper.sh`，把固定提交的 `mlx-swift` 0.33.1 /
`mlx-audio-swift` v0.2.2 检出、`engine/patches/` 补丁与官方预编译 `Cmlx.xcframework`（SHA-256
固定）缓存在 `engine/.build/`，产出 `dist/r4/pcm2text` 与
`dist/r4/pcm2text-libs/{Cmlx.framework, libswiftCompatibilitySpan.dylib}`；支持 `--rebuild`
忽略输入指纹缓存强制重建。它不调用 Metal 工具链、不需要 CMake，不下载模型权重、不安装、
不提权。

维护者合并前的全量门禁：CI 的 `flutter` job（`flutter analyze` + 全新 `TMPDIR` 下全量
`flutter test --concurrency=3`）、`app-build` job（`macOS app compile`，仅改
`soundcore-manager/macos/**` 或 `.github/workflows/ci.yml` 时（以及 `workflow_dispatch`）运行：未签名 Debug 构建 +
`xcodebuild build-for-testing`，只编译 App 与 `RunnerTests` 测试包，不运行任何 XCTest；新
runner 首次运行需要网络下载 Flutter artifacts、pub 依赖与 CocoaPods）、`native` job（桥接编译/
`--self-test`/`bridge/tests/run-*.sh`、`engine/tests/run.sh`、`build-engine.sh` 与
`check-helper-arch.sh`、驱动宿主测试）、`hygiene` job（`packaging/verify.sh --require-shellcheck`）。
这些只证明软件逻辑、未签名编译与打包契约；CI 只编译 `RunnerTests` 测试包、不运行 XCTest，
也不证明真机、真实音频或 macOS 14/15 兼容性。桥接离线测试可单独运行
`for t in bridge/tests/run-*.sh; do bash "$t"; done`，驱动宿主测试为
`bash blackhole-src/BlackHoleTests/run-host-tests.sh`；需要 GUI 会话的原生 RunnerTests（XCTest）
由维护者手动运行，命令与 `HOME` 隔离见 [docs/contributing/verification.md](docs/contributing/verification.md)。每类
改动该跑哪个门禁、什么才算绿、什么必须记为 blocked，见
[docs/contributing/verification.md](docs/contributing/verification.md)。

## 5. 不要做的事（安全与契约边界）

以下 15 条是项目的硬性约定；改动前先读对应源码与 `docs/contributing/verification.md`。

1. 音频链路固定 **48 kHz / PCM16 / 单声道**（设备实时流 160 B / 20 ms）；解码器、PcmTap
   与桥接输入格式都必须是 48 kHz。
2. 命名固定：蓝牙设备与虚拟麦克风都显示 `soundcore Work`（两个同名的不同对象）；App
   bundle 是 `io.github.lionelsy.d3200bridge`，驱动 bundle 是 `D3200Mic.driver`
   （`io.github.lionelsy.d3200mic.driver`，可执行文件 `D3200Mic`，图标 `D3200Mic.icns`；
   `CFBundleName` 是内部值 `D3200 Mic`，不是显示名）。不要为了区分它们而改动设备显示名。
   历史遗留驱动只按「bundle 文件名 + `CFBundleIdentifier`」两对判定：
   `soundcoreWork.driver` / `com.soundcore.work.driver` 与
   `AnkerMic.driver` / `com.anker.ankermic.driver`；不得按显示名、`CFBundleName` 或 UID
   判断旧驱动（新驱动与最早一代同名，UID 也相同）。
3. 不要引入聚合设备（Aggregate Device）；直接使用改名的 HAL 驱动。
4. 不要删除或弱化桥接的 readback watchdog——它解决的是“引擎在跑但设备没声”（假运行）。
5. 桥接队列必须闭环控制：真实积压 = 已调度 − 已渲染（`playerTime.sampleTime`），目标
   120 ms，连续 >320 ms 才丢弃陈旧积压并跳到实时边缘，仍不降则重启引擎；不要改回
   “已调度 vs 墙钟”的 backlog。`player.stop()` 会把 `playerTime.sampleTime` 归零，丢弃或
   重启后必须同时重置队列计数（已调度 / 已渲染 / 最后采样位置）。
6. 不要激进压缩桥接队列（BLE 数据突发是正常的，留 60–200 ms 缓冲），也不要删除
   `DriftResampler` 的微调。
7. 录音通知的 150 ms 节流必须有尾随补发；掉线、`forceDisconnect`、dispose 必须重置节流
   窗口，finalize/状态边沿继续立即通知。
8. 菜单栏快照保持 **25 键**；计时心跳在 presenter，停止/dispose 必须取消，不要新增键或把
   心跳周期调到 ≤200 ms。
9. 自动删除只针对 App 自己 start（探测确认设备空闲）并自己 stop、实时 final 为 `done`、
   本地 `.opus` 长度等于 `bytesReceived`、切片序号连续（无缺口）、未 resume / 无完整性
   疑点、同一设备同连接代次、且设备清单 `payloadBytes` 精确匹配的 take；设备按键开始 /
   停止、暂停、断连、探测超时的 take 一律保留，设备按键或外部产生的 take 没有删除所有权。
   不要放宽本地完整性或 manifest 匹配。
10. 实时切片在没有 file key 时必须丢弃，不能把 160-B 密文当 Opus 解码；暂停/恢复要按
    fileId 持久化与校验 file key。
11. 同一 `fileId` 的新 take 不得追加旧导出：take 身份由 `take_identity.dart` 决策、
    `take_identity_store.dart` 持久化，导出身份、来源录音机与版本记在 `export_provenance.dart`
    （`export_provenance.json`）；canonical `<fileId>.opus` 从 0 写，旧字节移到
    `exports/.quarantine`，不得删除。离线导出（BLE / Wi-Fi）经 `local_export_publish.dart`
    统一发布：绝不静默覆盖内容不同的旧字节（先连同 `<fileId>.wav` 移入 `exports/.quarantine/`），
    取消或失败保持旧文件不变；同一 `fileId` 的新旧两份版本按身份区分，删除其中一份不得删掉
    另一份。
12. 不要 `sudo`，不要运行安装器，不要把文件拷进或删出 `/Library/Audio/Plug-Ins/HAL/`，
    不要执行 `killall coreaudiod`。例外只限两处本项目自有脚本侧的重载：安装 postinstall
    （`packaging/driver-scripts/postinstall`）与卸载脚本（`packaging/uninstall.sh`）可以使用
    `/usr/bin/killall coreaudiod`；`blackhole-src/Uninstaller/`（含 `create_uninstaller.sh` 与
    `Scripts/postinstall`）是原样保留的上游文件，不属于本项目脚本，`packaging/verify.sh`
    的扫描范围也不覆盖 `blackhole-src/`。文档里的手动命令可以写；除上述两处自有脚本与上游
    文件外，其余本项目脚本与文案不得出现该字面量。
13. 不要把测试指向真实的 `127.0.0.1:17890`；测试里用 OS 分配的端口（`port 0`）。
14. 不要为了“跑通”放宽断言、跳过用例或伪造日志；测试依赖的文件必须在公开树里；也不要
    删除或改写上游 MIT / GPL 声明，或把 BlackHole 的代码改标为 MIT。仓库提供可选的未签名
    二进制 Release 流程（见 `docs/RELEASING.md`）：只能由 GitHub Actions 从冻结 tag/SHA
    构建、先上传到 Draft 并人工复核发布，不新增 Apple Developer ID 签名 / 公证步骤，不得
    把 ad-hoc/未签名资产描述为已签名或已公证。发布还要求冻结提交上有一次成功的 `macOS CI`
    运行（由 `push` 或手动 `workflow_dispatch` 触发，`pull_request` 运行不算），其中每个
    必需 job 的结论都是 `success`，被路径过滤跳过的 job 永不算通过，详见
    `docs/RELEASING.md`。依赖树保持全 OSI 许可：
    当前依赖树中的全部软件依赖均采用 OSI 认可的开源许可，不含自定义许可、非商业许可或来源许可限制的组件。
    该句只陈述当前软件依赖树（`soundcore-manager/pubspec.lock`、`engine/Package.resolved`、
    `LICENSES/pub-dependencies.tsv` 与 `LICENSES/native-dependencies.tsv`）；本地转写 helper
    是单一 Swift MLX 实现，其第三方 SwiftPM 依赖（`mlx-swift`、`mlx-audio-swift`、
    `swift-transformers`、`swift-huggingface`、`swift-jinja`、`swift-crypto`、`swift-asn1`、
    `swift-collections`、`swift-numerics`、`EventSource`、`yyjson`、`zstd`）为 MIT /
    Apache-2.0 / BSD-3-Clause，官方预编译 `Cmlx.xcframework` 包含 MIT / Apache-2.0 组件，
    随包的 `libswiftCompatibilitySpan.dylib` 来自 Swift 工具链；`swift-crypto` 内 vendored 的
    XKCP（CC0 / 公有领域，不是 OSI 认可许可）未被链接，构建会校验 helper 与 sidecar 符号表中
    不含 XKCP / Keccak / Kangaroo / FIPS202 符号；可选下载的 3 档 `mlx-community` 模型目录
    （Apache-2.0 / MIT）不进入仓库、不随仓库捆绑，也不计入依赖树；Material Icons 为
    CC BY 4.0 字体素材，图片与品牌素材以及 `blackhole-src/` 中保留的上游文档与素材不在该句
    范围内。新增或升级依赖必须通过 `packaging/verify.sh` 静态模式的许可族白名单，
    并在 `THIRD-PARTY.md`（pub 依赖见 §5.1/§5.2，原生 / SwiftPM 依赖见 §6.1）与对应的
    `LICENSES/pub-dependencies.tsv` / `LICENSES/native-dependencies.tsv` 登记；模型权重与示例
    不进入依赖树（见 §9）。
15. 用户可见界面文案只进 ARB 单一来源：`soundcore-manager/lib/l10n/app_zh.arb`（模板）与
    `app_en.arb`，经 `flutter gen-l10n` 生成的 `soundcore-manager/lib/l10n/generated/`
    必须入库并随 ARB 同步更新，生成文件不得手改；widget 用 `context.l10n`、非 widget 层用
    `AppL10n.current` 取词，原生菜单栏经 `soundcore/menubar` 的 `updateLocalization`
    旁路表下发，不要新增 Swift 硬编码文案。产品与设备身份、第三方名称、技术单位与缩写、
    文件名与路径、端口与地址、配置键、线协议值、helper stderr 标记与 `ValueKey` 一律禁译
    （清单见 `docs/architecture.md` 的界面本地化一节）。`lib/l10n/` 之外不得新增中文字符串
    字面量，源码卫生门禁只白名单既有固定项；英文 ARB 值不得含 CJK（仅语言名白名单
    `settingsLanguageTitle`、`settingsLanguageZh`）、直引号 `'`、全角标点或禁用 token，
    且必须保留中文值中的禁译标识符。

## 6. 提交内容规范

不要提交：

- 构建产物：`dist/` 下的 `.pkg`、`.app/`、`r4/`、`archive/`，`build-packaging*/`，
  `soundcore-manager/build/`、`.dart_tool/`、`macos/Pods/`，`engine/.build/` 与
  `build-packaging/engine-cache/`，`bridge/pcm2blackhole`
  与 `bridge/*.raw|wav|log`；性能基准 `--out-dir` 写出的 `results.jsonl` / `results.json`
  等临时结果（除非 PR 需要附作证据）。
- 模型权重与缓存：`*.safetensors`、`*.gguf`、`*.bin`、`*.onnx` 等权重文件（本地引擎模型只在
  App 容器内按需下载，不入库、不进源码归档或安装包）。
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
- 涉及 `bridge/` 时，用 `swiftc -target arm64-apple-macos14.0` 编译通过，并运行相关的
  `bridge/tests/run-*.sh` 离线运行器（涉及 helper 构建或架构时另跑
  `bash packaging/ci/check-helper-arch.sh <helper>`，它要求 `pcm2text` 仅含 arm64 且拒绝
  x86_64）；涉及 `engine/` 或本地模型目录 / 下载器时运行 `bash engine/tests/run.sh` 与
  相关 `flutter test`；
- 涉及原生菜单栏、窗口或退出流程时，RunnerTests 通过（CI 的 `app-build` job 只编译 `RunnerTests` 测试包、不运行 XCTest，需要本机 GUI 会话手动运行，见 [docs/contributing/verification.md](docs/contributing/verification.md)）；
- 涉及打包/驱动脚本时，实际运行对应脚本并说明**没有安装**；涉及 CI 或打包辅助脚本时，
  至少运行 `bash packaging/verify.sh --require-shellcheck`（构建产物另跑
  `bash packaging/verify.sh --deployable`），涉及 Flutter 工具测试/源码卫生时跑
  `cd soundcore-manager && flutter analyze && flutter test test/tooling/`，并贴出结果
  （shellcheck 缺失时记录）；涉及驱动时另跑 `bash blackhole-src/BlackHoleTests/run-host-tests.sh`；
- 涉及高频音频/状态路径的性能敏感改动时，在 PR 中说明相关测试、性能影响与真机验证缺口；
  离线热路径测试不替代真机看门狗、延迟与 30 分钟 soak 验收。

新增测试应与主题对应，放在公开树的现有测试文件或新增的 `soundcore-manager/test/<category>/*_test.dart`（`<category>` 为现有分类目录之一）、`engine/tests/`、`bridge/tests/run-*.sh` 或 `blackhole-src/BlackHoleTests/` 中，自包含、离线、不依赖真实设备、网络、真实时钟或共享临时目录；Flutter 测试由 CI `flutter` job 的 `flutter test` 运行，桥接/引擎/驱动宿主测试由 `native` job 运行，公开树与许可规则由 `bash packaging/verify.sh --require-shellcheck` 检查。发现生产缺陷时不要把失败用例留在会统一运行的测试目录里；先在 PR 中说明复现条件。

真机项（BLE 配对/电量、设备按键开始/停止、自动删除、驱动重载、Typeless 实际输入、
Wi-Fi 导出与断点续传、热点自动加入及等待超时后平台迟到落地时的自动切回原网络、应用内
提醒与主窗口横幅 / 原生主窗口可见性信号、回读监听空闲休眠唤醒、本地转写 3 档真实权重
模型下载与沙盒内推理、真实 D3200 音频的转写质量 / 速度 / 内存、macOS 14 / 15 实机运行
App 与 helper）当前没有常驻硬件。当前开发与离线验证环境为 macOS 27.2（Apple Silicon），
**离线测试 / 门禁通过不等于 macOS 14/15 或真实 D3200 音频已验证**。
**没有真机证据就不要勾选“已验证”**，在 PR 里写“未在真机
验证”并说明原因——这比一个乐观的勾选有用得多。

## 8. PR 流程

1. 先搜现有 Issue；较大的改动先开 Issue 对齐范围。
2. 从 `main` 切分支，一个 PR 只做一件事，避免顺带重构。
3. 按 `.github/pull_request_template.md` 填写：摘要、变更类型、测试证据、真机项、许可与
   保密检查。
4. 维护者评审，并在本地跑全量门禁与（必要时）真机项；同时核对 PR 的 `hygiene`、`flutter`、`app-build`（`macOS app compile`，改动 `soundcore-manager/macos/**` 或 `.github/workflows/ci.yml` 时运行）与（涉及原生改动时）`native` job 结果（CI 只编译 `RunnerTests` 测试包、不运行 XCTest；RunnerTests 的 XCTest 与真机项由维护者在本地 / 部署机验收）；可能需要你补测试或缩小范围。
5. 合并与发布由维护者完成。仓库没有 CLA 流程，也不需要 DCO 签署。

## 9. 许可与贡献授权

> 本节是事实与风险陈述，**非法律意见**；正式发布前建议咨询律师。发布版本的许可清单与
> 全文见 `LICENSE`、`NOTICE`、`THIRD-PARTY.md` 与 `LICENSES/`。

- **自有代码与文档（MIT）**：根 [LICENSE](LICENSE)（`Copyright (c) 2026 Lionelsy`）覆盖 `bridge/`、`packaging/`、`engine/`、`examples/`、仓库文档及 `soundcore-manager/` 的本地修改（见 `soundcore-manager/LICENSE.local`）。
- **上游 `soundcore-manager/`（MIT）**：保留 `Copyright (c) 2026 Rocky Shi`（[soundcore-manager/LICENSE](soundcore-manager/LICENSE)）。
- **`blackhole-src/` 驱动（GPL-3.0-only）**：可构建驱动代码与构建文件按 GPL-3.0-only 授权（[LICENSE](blackhole-src/LICENSE) / [NOTICE](blackhole-src/NOTICE)）；该目录上游文档与品牌素材不重新许可，`blackhole-src/README.md` 为本项目重写文档（MIT）。
- **全 OSI 软件依赖政策**：当前依赖树中的全部软件依赖均采用 OSI 认可的开源许可，不含自定义许可、非商业许可或来源许可限制的组件；新增或升级依赖必须通过 `packaging/verify.sh` 白名单检查，并同步登记至 [THIRD-PARTY.md](THIRD-PARTY.md) 与 `LICENSES/pub-dependencies.tsv` / `LICENSES/native-dependencies.tsv`（模型权重、图标与品牌图片不计入依赖树，完整清单见 [THIRD-PARTY.md](THIRD-PARTY.md) 与 [LICENSES/](LICENSES/)）。
- 本项目**不要求签署 CLA**。提交 PR 即表示同意按对应文件适用的开源许可授权。

## 10. 行为准则与安全问题

- 参与本项目即表示你同意遵守 [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)（Contributor
  Covenant 2.1）。
- 安全漏洞请不要开公开 Issue，请按 [SECURITY.md](SECURITY.md) 通过 GitHub Security
  Advisories 私下报告。
