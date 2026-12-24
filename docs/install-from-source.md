# 从源码构建 D3200 Bridge

[English](install-from-source.en.md) · [返回安装说明](../INSTALL.md) · [项目总览](../README.md) · [文档索引](README.md)

> 本项目是第三方、非官方项目，与 Anker Innovations、soundcore 及字节跳动 / 飞书（Lark）没有隶属、赞助、授权或背书关系。本文只说明如何从源码构建与调试；使用已构建的 pkg 安装并配置 Typeless 请看 [INSTALL.md](../INSTALL.md)。

## 适用范围

- 已经使用或准备使用 `D3200Bridge-Installer.pkg` / `D3200Mic-Driver.pkg` 的读者请直接看 [INSTALL.md](../INSTALL.md)；目标机器不需要 Xcode、Flutter、CocoaPods 或任何开发环境：当前 `v1.5.0` Release 与从当前 `main` 源码构建的 pkg 要求 macOS 14.0 及以上、仅 Apple Silicon（arm64）；legacy `v1.3.0` Release 的 pkg 支持 macOS 12 及以上的 Apple Silicon 与 Intel Mac（universal）；两者都需要管理员密码。
- 本文面向需要自行构建或本机调试的开发者：从干净检出构建驱动、App、helper 与安装包，不执行安装、不运行 `sudo`，也不修改 `/Applications` 或 HAL 目录。
- 产品身份以打包配置为准：App 为 `D3200 Bridge`（bundle ID `io.github.lionelsy.d3200bridge`）；驱动为 `D3200Mic.driver`（bundle ID `io.github.lionelsy.d3200mic.driver`，可执行文件 `D3200Mic`，图标 `D3200Mic.icns`，内部 `CFBundleName` 为 `D3200 Mic`）；虚拟麦克风与蓝牙设备显示名都为 `soundcore Work`，两者同名但是两个不同对象。
- 安装、首次配置、升级与迁移、Gatekeeper 放行与卸载均以 [INSTALL.md](../INSTALL.md) 为准；部署机验收、30 分钟 soak 与回滚见 [packaging/README.md](../packaging/README.md#部署机验收soak-与回滚)。

## 前提

**构建机**

| 项 | 要求 |
|---|---|
| macOS | **26.2 及以上**（Xcode 26.4 的宿主要求，以 Apple 对所用 Xcode 的要求为准），且为 Apple Silicon（arm64）；本项目的 GitHub Actions CI 与 Release Build 运行在编号 `macos-26` runner 上（镜像默认 Xcode 26.6） |
| Xcode | **26.4 或更新**（对应 **Swift ≥ 6.3**：Swift 6.3 自 Xcode 26.4 起提供；`engine/Package.swift` 与上游 SwiftPM 包使用 `swift-tools-version: 6.3`），含 Command Line Tools（提供 `xcodebuild`、`swiftc`、`pkgbuild`、`productbuild`、`codesign` 等）；CI 与 Release Build 的所有步骤都使用 `macos-26` 镜像的默认 Xcode（不覆盖 `DEVELOPER_DIR`），其中 Swift MLX helper 构建与离线测试步骤在开头以只读门禁校验 Xcode ≥ 26.4 与 Swift ≥ 6.3 |
| Flutter | **3.50.0 stable**；`soundcore-manager/pubspec.lock` 下界为 Dart ≥3.13.0 / Flutter ≥3.47.0，**Flutter 3.47–3.49 未在本项目验证**；用 `flutter --version` 核对，安装说明见 <https://docs.flutter.dev/get-started/install/macos> |
| CocoaPods | 需已安装；`flutter build macos` 会触发 `pod install`，缺失会构建失败 |
| Swift MLX helper 构建输入 | `engine/build-helper.sh`（由 `packaging/build-engine.sh` 调用）需要 git、curl、tar、unzip、shasum、lipo、codesign；检出固定 tag 的 `mlx-swift` 0.33.1（`4838dd67…`）与 `mlx-audio-swift` v0.2.2（`ea001a10…`）、应用 `engine/patches/` 两处补丁、下载并校验官方预编译 `Cmlx.xcframework`（SHA-256 `096f91a34e760cf1b255a9c9bcad4131f9a6b856bb2ea0b460ce353d4610531d`）到 `engine/.build/` 本地缓存，再用 `--force-resolved-versions` 按 `engine/Package.resolved` 构建。**不需要 CMake，也不调用 `xcrun metal` / 不依赖 Metal Toolchain** |
| 网络 | 首次构建需要联网访问 pub.dev、CocoaPods 源、GitHub（SwiftPM 固定依赖与 `Cmlx.xcframework` 固定输入；不下载模型权重） |
| 可选 ffmpeg | 仅用于桥接自测生成 48 kHz 测试音，不参与正式构建 |
| 运行目标 | `v1.5.0` Release 与从当前 `main` 构建的产物部署目标为 **macOS 14.0 及以上**，仅支持 **Apple Silicon（arm64）**；App、驱动、桥接与 `pcm2text` helper 均为 arm64-only（`vtool -show-build` minos 14.0），不生成 x86_64 切片、不支持 Intel Mac。legacy `v1.3.0` tag 的发布二进制按其冻结源码构建，为 universal、macOS 12.0+ |
| 签名 | 不需要 Apple Developer 账号、证书或 Team ID；App 与驱动为 ad-hoc 签名，pkg 未签名、未公证 |
| 平台 | 仅支持 macOS；不支持 Windows 或 Linux（桥接依赖 AVFoundation / CoreAudio，驱动是 macOS HAL 插件） |

**必需输入（公开树已包含）**

公开树已包含全部构建输入：`packaging/product.env`、驱动图标 `blackhole-src/BlackHole/D3200Mic.icns`、根 `LICENSE` / `NOTICE` / `THIRD-PARTY.md` / `LICENSES/` 与测试夹具；干净检出即可构建，不需要额外源码改动，也不需要克隆上游或依赖未公开文件。以下输入缺一不可，打包脚本按 fail-closed 处理：

| 路径 | 用途 | 缺失时的行为 |
|---|---|---|
| `packaging/product.env` | 产物名、bundle ID、驱动名与显示名 | 构建与校验脚本直接退出 |
| `blackhole-src/BlackHole/D3200Mic.icns` | 驱动图标 | 驱动构建直接失败 |
| `LICENSE`、`NOTICE`、`THIRD-PARTY.md`、`LICENSES/` | 随 App 与 `dist/` 分发的许可与声明材料 | 打包在签名前检查，缺失即拒绝出包 |

如果构建报告缺件，先确认检出完整（完整 clone 或源码归档），不要用空文件或其它来源临时补齐。

## 构建步骤

以下命令都在**仓库根目录**执行；脚本只构建并生成文件，不安装、不需要 `sudo`，不会写入 `/Applications` 或 `/Library/Audio/Plug-Ins/HAL/`，也不会重载 CoreAudio。

```bash
# 在仓库根目录按顺序执行
./packaging/build-driver.sh
./packaging/build-installer.sh --build-app
```

- `build-driver.sh`：用 `xcodebuild` 构建 **arm64-only、macOS 14.0 部署目标**的驱动（`ARCHS=arm64`、`MACOSX_DEPLOYMENT_TARGET=14.0`），改名 bundle 与可执行文件、写入 `Info.plist`、ad-hoc 重签并校验（`lipo -archs` 必须只有 arm64，`vtool` minos 14.0），产出 `dist/r4/D3200Mic.driver` 与 `dist/r4/D3200Mic-Driver.pkg`；输入与工具链未变时复用缓存，任一不一致时全量重建。
- `build-installer.sh --build-app`：先运行 `flutter build macos --release`，再用 `swiftc -O -swift-version 5 -target arm64-apple-macos14.0` 编译 arm64 桥接并嵌入 `D3200 Bridge.app`；每次都会先运行 `packaging/build-engine.sh`（调用 `engine/build-helper.sh`，用固定 `mlx-swift` 0.33.1 / `mlx-audio-swift` v0.2.2 与官方预编译 `Cmlx.xcframework` 构建 Swift MLX helper，不需要 CMake 或 Metal Toolchain），产出 `dist/r4/pcm2text` 与两个 arm64-only sidecar `dist/r4/pcm2text-libs/Cmlx.framework`、`dist/r4/pcm2text-libs/libswiftCompatibilitySpan.dylib`（由工具链通用 dylib 以 `lipo -thin arm64` 瘦身），对 `pcm2text` 做 `strip -x`（移除构建机 STAB 路径）、rpath 清理与 ad-hoc 签名；随后把 `pcm2text` 与 `pcm2text-libs/` 嵌入 `Contents/Resources/`，对 helper 与 sidecar 逐个 ad-hoc 签名，再以显式 `Release.entitlements` 重签 App，最后生成一键安装包（驱动 + App；Distribution 固定 `hostArchitectures="arm64"` 与 `<os-version min="14.0"/>`）并写入顶层 `dist/D3200Mic-Driver.pkg`。
- 不要在 `soundcore-manager/` 等子目录里执行这两条命令，也不要在它们之前手动运行 `cd soundcore-manager && flutter build macos --release`。
- 版本号默认从 `soundcore-manager/pubspec.yaml` 的 `version` 解析（当前 `1.6.0+17` 得到短版本 `1.6.0` 与构建号 `17`），不需要手动改版本号；`VERSION` 与 `BUILD_NUMBER` 仅供一次性覆盖，格式非法时脚本直接失败。
- 构建前 `build-driver.sh` 会把 `dist/` 里不匹配当前产品名的旧 App 或安装包移到 `dist/archive/<时间戳>/`，归档目录里的包不要双击。
- `build-installer.sh` 末尾会自动运行 `./packaging/verify.sh --deployable`；失败时脚本删除 `dist/build-manifest.txt` 与 `dist/SHA256SUMS` 并返回非零，这份 `dist/` 不能用于安装或验收。
- 首次构建需要网络下载 Flutter、CocoaPods 依赖，以及 `build-engine.sh` / `engine/build-helper.sh` 所需的固定 SwiftPM 依赖与官方预编译 `Cmlx.xcframework`（不下载模型权重）；构建过程不需要启动 App、不需要连接录音豆、也不需要预先安装驱动。

## 为什么用 --build-app

- `build-installer.sh` 默认**不调用 Flutter**：它复用已有 Release App（默认 `soundcore-manager/build/macos/Build/Products/Release/D3200 Bridge.app`），并在打包前检查该 App 的 `App.framework` Dart AOT 镜像是否含 `helper args parent-pid` 与 `--parent-pid` 标记；缺失（旧版 App 产物）时拒绝打包并提示改用 `--build-app`。
- `--build-app` 在打包脚本中是唯一会运行 Flutter 的路径，也是首次构建与部署构建应使用的参数：它总是重新构建默认位置的 Release App，再重编并嵌入 arm64 `pcm2blackhole` 与 Swift MLX `pcm2text` helper（含 `pcm2text-libs/{Cmlx.framework,libswiftCompatibilitySpan.dylib}`）、重签 App 并打包。
- `APP_SRC` 与 `--build-app` 互斥：显式指定 `APP_SRC` 时不能加 `--build-app`；`--build-app` 不会使用自定义 App 路径。
- 单独运行 `flutter build macos --release` 后直接使用其产物时会保留旧 helper（`flutter build` 不会重编或重嵌 `Contents/Resources/pcm2blackhole` 与 `Contents/Resources/pcm2text`），该产物不要直接用于打包或验收；Release 请按「构建步骤」运行 `./packaging/build-installer.sh --build-app` 重新构建、编译并嵌入 arm64 helper 后打包，不要先手动 `flutter build` 后再加 `--build-app`（那才是重复构建；默认 `build-installer.sh` 会在打包时重新编译 arm64 桥接并嵌入、校验并嵌入 `pcm2text` 及其 sidecar、重签 App）。`embed-debug-helper.sh` 仅适用于 Debug 产物，会拒绝修改 Release 或 `dist/` 产物。
- 混用新旧产物会失败或表现为无麦克风：App 默认以 9 项参数启动桥接 helper（含 `--monitor-idle-sleep`），旧 helper 不认识该参数会在启动时退出；旧 App 缺少父进程监督绑定。打包脚本会检查 AOT 标记、桥接 helper 的 `--parent-pid`、`engine restart succeeded`、插件 ID `io.github.lionelsy.d3200mic.driver`、设备名 `soundcore Work` 且不含旧名 `Anker Mic`，并检查嵌入的 `pcm2text` 与两个 sidecar 为 arm64-only、`pcm2text` minos 14.0、ad-hoc 签名、rpath 只含 `@executable_path/pcm2text-libs`、依赖只含系统库与 `Cmlx.framework`/`libswiftCompatibilitySpan.dylib`、无构建机 STAB 路径、含必需生命周期标记且不含 XKCP 符号；任一不满足即失败。
- 因此部署构建固定按「构建步骤」的两条命令执行，不要手工拼接旧 App、旧 helper 或旧驱动。

## 产物

构建与校验通过后，`dist/` 下应有：

```text
dist/D3200 Bridge.app            # Release App（arm64；内置 arm64 pcm2blackhole 与 pcm2text helper）
dist/D3200Bridge-Installer.pkg   # 一键安装：驱动 + App（arm64-only，macOS 14.0+）
dist/D3200Mic-Driver.pkg         # 只含虚拟麦克风驱动（arm64-only，macOS 14.0+）
dist/INSTALL-NOTES.txt           # 给最终用户的安装说明
dist/uninstall.sh                # 卸载脚本（与 packaging/uninstall.sh 逐字节一致）
dist/build-manifest.txt          # 构建指纹；仅自检与 --deployable 通过时保留
dist/SHA256SUMS                  # 本机构建 dist 的校验清单
dist/r4/D3200Mic.driver          # arm64 驱动 bundle（macOS 14.0+）
dist/r4/D3200Mic-Driver.pkg      # 驱动包（与顶层同名包内容等价）
dist/r4/pcm2text                 # arm64 Swift MLX 本地转写 helper（build-engine.sh 产物，不入库）
dist/r4/pcm2text-libs/           # 固定两个 sidecar：Cmlx.framework 与 libswiftCompatibilitySpan.dylib（不入库）
```

- `dist/archive/<YYYYmmdd-HHMMSS>/` 是构建前隔离的旧产物，不要双击。
- 本机构建不是发布资产：Release 资产由 GitHub Actions 从冻结 tag/SHA 构建，先上传 Draft，再由维护者人工发布；不要手工上传本机 `dist/`。当前 `pubspec.yaml` 版本为 `1.6.0+17`（准备中的发布 tag `v1.6.0`，尚未创建、尚未推送、尚未发布；当前已发布 tag `v1.5.0` 对应源码 `1.5.0+16`、提交 `dfade6b`，2026-12-24 发布为 Latest；`macOS CI` Run `51542066046`、候选构建 Run `51545978606`（13m26s）、Draft 上传 Run `51548520184` 均通过，14/14 资产）；已发布 tag `v1.4.0`（`1.4.0+15`，提交 `a30abf7`）与 legacy 发布 tag `v1.3.0`（提交 `f3fab08`）均已存在且不可移动，其中 legacy 发布二进制为 universal、macOS 12.0+，首个公开版本 `1.1.5` 为仅源码发布；发布流程与资产清单见 [RELEASING.md](RELEASING.md)。
- `SHA256SUMS` 只用于本机构建的 `dist/`，覆盖一键包、驱动包、安装说明、`uninstall.sh` 与存在的 `build-manifest.txt`，不要与 Release 的 `SHA256SUMS.txt` 混用；`--deployable` 在安装前仍是整份 `dist/` 的最终门禁，脚本细节见 [packaging/README.md](../packaging/README.md)。
- App 与 `dist/` 在构建时从仓库根复制 `LICENSE`、`NOTICE`、`THIRD-PARTY.md` 与 `LICENSES/`；缺少这些材料时打包脚本在签名前拒绝出包。

## 内置 helper 启动参数

App 启动 `Contents/Resources/pcm2blackhole` 时使用固定顺序的 8 项参数；默认在末尾追加第 9 项无值参数 `--monitor-idle-sleep`：

```text
--tcp 127.0.0.1:17890 --profile <far|shirt|close|off> \
  --profile-file <audio_profile.json 路径> --parent-pid <App 进程 pid> \
  --monitor-idle-sleep
```

- `--tcp 127.0.0.1:17890`：连接 App 的 PcmTap 本机回环端口，传输 48 kHz / 16-bit / 单声道 PCM；只有设备处于录音状态时才有实时流数据。
- `--profile <far|shirt|close|off>`：声场模式的启动初值（`far` 远端、`shirt` 衣领、`close` 贴嘴、`off` 原声直通）；运行中热切换不重启 helper，而由 `--profile-file` 指向的 App 容器内 `audio_profile.json` 所在目录的文件事件驱动（约 50 ms 合并，另有 ≤15 s 兜底轮询）。
- `--profile-file <path>`：声场配置 JSON 路径；写入方必须以同目录临时文件 + rename 原子替换文件。
- `--parent-pid <pid>`：App 进程 PID；父进程退出时 helper 自动退出，避免继续占用虚拟设备。
- `--monitor-idle-sleep`：无值布尔参数，对应设置 → 诊断「空闲时暂停回读监听」（后端配置键 `monitorSleepWhenIdle`，默认开启，下一次 helper 启动才生效）；为 true 时追加第 9 项，关闭时只传前 8 项。启用后回读监听在空闲 20 s 后休眠并释放监听引擎，来音频时重建唤醒；唤醒失败会在本 helper 进程余下时间禁用休眠。独立运行桥接时默认不传该参数（回读监听常开）。
- 旧 helper 不认识 `--monitor-idle-sleep`，收到后会直接退出，所以修改桥接或参数契约后必须重新走 `--build-app`（或 Debug 用 `embed-debug-helper.sh`）。参数细节、日志与回读监听说明见 [bridge/README.md](../bridge/README.md) 与 [architecture.md](architecture.md)。

### 本地转写 helper（`pcm2text`）

App 只在本地引擎 profile 启用且模型就绪时启动 `Contents/Resources/pcm2text`（arm64、macOS 14.0+ 的 Swift MLX helper，随包 arm64-only `Contents/Resources/pcm2text-libs/Cmlx.framework` 与 `libswiftCompatibilitySpan.dylib`），参数由 `TranscriptionEngineService` 固定构造（`--parent-pid`、`--host 127.0.0.1`、`--port 0`、`--token-stdin`、`--model <模型目录>`、`--language`、`--idle-timeout`，可选 `--max-seconds`）；热词 / 上下文仅对 Qwen3-ASR 在每次请求的 multipart `context` 字段中发送（UTF-8 上限 2048 字节），不进入启动参数，修改热词不重启 helper；已移除的 `--threads`、`--lib-dir` 与命令行 token 选项都会被 helper 拒绝。默认不启动、不下载模型权重；模型由用户在设置页按需下载 3 档 `mlx-community` MLX safetensors 模型目录到 App 容器 `Library/Application Support/AnkerRecorder/transcription-models/<modelId>/model/` 并逐文件校验固定字节数与 SHA-256。每次启动随机生成的 token 只存在内存，经 stdin 管道写入 helper 的 `--token-stdin`（不出现在进程参数中，不落盘、不写入日志）；所有请求（含 `/health`）需携带 `X-D3200-Token`。模型加载后会先跑一次 1 秒静音预热再进入 `ready`；`/health` 在加载与预热期间返回 503。不要手动启动第二个实例或复用旧 token。接口、模型家族、生命周期标记与离线测试见 [engine/README.md](../engine/README.md)。

## 可选：实时转写配置

实时转写默认关闭，属于可选功能；**除内置本地 helper `pcm2text` 外，本仓库与安装包不内置云端 ASR 服务端或模型权重**（`*.safetensors` 权重文件不入库、不随源码归档或安装包分发）。云端/外部服务仍是纯客户端：ASR 客户端本身不直接启动外部进程、不安装模型、不下载权重；可选的本地引擎由独立监督器在该 profile 被使用且模型就绪时按需启动随 App 分发的 `pcm2text` helper，默认不启动、不下载权重，模型权重只在用户明确操作时下载到 App 沙箱容器。未配置或服务不可达时只影响转写，不影响录音、虚拟麦克风与 Typeless。

- 在 App 设置页「语音转文字」的第一层模式中选择「关闭」「本地模型」或「云端 / 自定义」；关闭会清空启用项并安全关闭自动转写，未关闭时第二层显示「录音时自动转写」开关（服务未就绪时禁用并说明原因）。云端 / 自定义模式只展示已保存的服务列表（单选启用、状态、测试、编辑、删除）与「添加服务」。
- 「添加服务 / 编辑」在独立弹窗中完成：可从 13 条服务商预设（OpenAI、Groq、SiliconFlow、Together、Mistral、自定义 OpenAI 兼容、本地服务、whisper.cpp、阿里云百炼、火山引擎豆包、讯飞语音听写 / 录音文件 / 实时语音转写）选择并修改；表单默认只展示名称、凭据与模型 / 地址等必填项，Base URL、语言、分块秒数、超时与协议 / 字段配置收在可折叠的「高级设置」中；底部统一为「发送测试音频」与「保存」，测试结果显示在弹窗内。
- 内置本地引擎（设置 → 语音转文字 → 本地模型；`v1.4.0` 起内置，legacy `v1.3.0` 发布包不含）：可从 3 档 OSI 许可的 `mlx-community` MLX safetensors 模型目录一键下载到 App 容器 `Library/Application Support/AnkerRecorder/transcription-models/<modelId>/model/`——`qwen3-asr-0.6b-8bit`（默认推荐，Apache-2.0，9 文件，约 1.01 GB）、`qwen3-asr-1.7b-8bit`（旗舰，Apache-2.0，9 文件，约 2.47 GB）与 `whisper-large-v3-turbo-asr-8bit`（多语言，MIT，12 文件，约 868 MB），单档体积约 0.87–2.47 GB；每档固定完整修订与逐文件字节数 / SHA-256。下载前检查可用空间 ≥1.2×，先写入固定 `.staging/<相对路径>.part`（取消或瞬时失败保留并可续传，`refresh()` 上报已暂存字节，逐文件最多 3 次重试；仅字节数 / SHA-256 / Content-Length / 非法 206 范围不符时丢弃分片），逐文件校验通过后整体原子提交为 `model/` 并写入 `manifest.json`（schema 2 / `catalogVersion=2`），支持删除、`.trash` 崩溃恢复与旧单文件清单迁移清理；自定义镜像仍按固定逐文件 SHA-256 校验。helper（Swift MLX，arm64 / macOS 14.0+，随包 arm64-only `Cmlx.framework` 与 `libswiftCompatibilitySpan.dylib`）只监听回环 `127.0.0.1` 动态端口（`--port 0`），每次启动随机 token 鉴权（所有请求含 `/health` 需 `X-D3200-Token`，缺失或错误返回 401），自身源码无出站网络调用（传递 SwiftPM 依赖仍链接 Hub 客户端，当前 3 档模型目录经静态审查与离线预检仅走本地目录加载，断网真实权重实测待做），模型加载后先预热再就绪；热词 / 上下文通过每次请求的 multipart `context` 仅对 Qwen3-ASR 生效（上限 2048 UTF-8 字节）；空闲 120 秒自动退出（可配置 30–1800 秒，也可「立即释放」），父进程退出时自停；本地转写音频只在本机回环传输。真实 App 内模型下载、沙箱内 helper 启动、真实 D3200 音频转写质量 / 长时稳定性以及 macOS 14 / 15 实机运行仍待真机确认。
- 「发送测试音频」用 1.5 秒代码合成音按当前弹窗中的协议向当前地址发一次真实上传，只证明服务接受上传并返回响应，不会开启开关，也不证明录音链路或流式模式。
- API Key 默认隐藏并可切换显示；macOS Keychain 不可用时回退到 App 容器内的 0600 文件，仍不可用则只保存在进程内存、重启 App 后需要重新填写。
- 已保存的本地录音也可在详情页「更多操作」或列表右键选择「转写 / 重新转写」，使用同一套 ASR 配置（包括本地引擎 profile；模型未下载时会提示先下载）；未配置服务时没有该入口。
- 自行搭建本地 ASR 可参考 [examples/asr-shims/README.md](../examples/asr-shims/README.md)：whisper.cpp server 可直连原生 `/inference`，`examples/asr-shims/mlx_whisper_shim.py` 为 mlx-whisper 提供 OpenAI 兼容端点（Apple Silicon）。示例不随安装包打包，也不内置模型、权重或运行时。
- 有独立本地引擎时，本地转写只通过回环与 helper 通信，音频不离开本机；使用云端 ASR 时音频会离开本机，受服务商条款约束。本地服务示例默认只绑定回环 `127.0.0.1`，不要公开暴露。

## 单独调试 App 或桥接

**只调试 App（Debug 构建，不生成安装包）**

```bash
cd soundcore-manager
flutter pub get
flutter build macos --debug
```

- 单独 `flutter build` **不会**重编或重新嵌入 `Contents/Resources/pcm2blackhole` 与 `Contents/Resources/pcm2text`（及其 `pcm2text-libs/`），它保留上一次嵌入的二进制（可能是旧版）。
- Debug 构建后如需让内嵌桥接 helper 与 `bridge/` 源码一致，在仓库根目录运行 `./packaging/embed-debug-helper.sh`：脚本用临时目标编译 arm64 桥接 helper（`-target arm64-apple-macos14.0`）、嵌入 Debug 产物、用 `DebugProfile.entitlements` 重签 App，并运行 `packaging/check-embedded-helper.sh` 校验；它不重编本地转写 helper。
- `./packaging/embed-debug-helper.sh --check` 只编译并校验、不修改 App；`--app <path>` 指定 Debug bundle；`--help` 查看用法。脚本拒绝修改 `dist/`、Release 产物与 `/Applications` 下的 App，重嵌前请先退出正在运行的 Debug App；它只用于本机调试，不能替代 Release 打包与验收。

**只调试桥接（不需要启动 App）**

```bash
cd bridge
swiftc -swift-version 5 -target arm64-apple-macos14.0 -o pcm2blackhole main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift \
  -framework AVFoundation -framework CoreAudio
./pcm2blackhole --self-test              # 纯逻辑自检，不需要音频设备
```

**只构建 / 测试本地转写 helper**

```bash
# 构建 Swift MLX pcm2text + pcm2text-libs/{Cmlx.framework,libswiftCompatibilitySpan.dylib}
bash packaging/build-engine.sh
# 离线 Swift 测试（weight-free FakeBackend，不需要模型权重、MLX 运行库或网络；
# 所有子进程只绑定 127.0.0.1:0）
bash engine/tests/run.sh
```

运行桥接写出声卡需要已安装虚拟麦克风驱动；安装步骤见 [INSTALL.md](../INSTALL.md)，本文不安装驱动、不重载 CoreAudio。需要测试音时先生成 2 秒 440 Hz / 48 kHz / 单声道 PCM16（`*.raw` 不入库）：

```bash
ffmpeg -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=2" \
  -ac 1 -ar 48000 -f s16le ./tone48k.raw
ffmpeg -re -f s16le -ar 48000 -ac 1 -i ./tone48k.raw -f s16le - | ./pcm2blackhole
```

- `pcm2blackhole --tcp 127.0.0.1:17890` 是 TCP **客户端**：17890 的监听方是 App 的 PcmTap；App 运行时会自动拉起内置 helper 并写同一个 `soundcore Work`，所以不要在 App 内置 helper 活跃时再启动第二个 helper。
- `--tcp` 只适用于有独立的 17890 数据源、且 App 内置 helper 不写同一设备的场景；否则用上面的 stdin 模式。只装驱动不会产生 17890 数据。
- 不要手动运行 `bridge/start-bridge.sh`（早期基于 `nc` 的方案）：它会与 App 内置桥接争用 17890 与同一输出设备，只保留作兼容/调试参考。
- 更多参数、日志与 readback watchdog 说明见 [bridge/README.md](../bridge/README.md)；部署验收、30 分钟 soak 与回滚见 [packaging/README.md](../packaging/README.md#部署机验收soak-与回滚)。

## 常见失败与排查

| 现象 | 原因与处理 |
|---|---|
| 报缺 `packaging/product.env`、`D3200Mic.icns` 或 `LICENSE`/`NOTICE`/`THIRD-PARTY.md`/`LICENSES/` | 检出或工作树不完整；脚本按 fail-closed 拒绝继续。重新获取完整检出，不要手工补空文件。 |
| `release app not found`，或提示 AOT 缺 `helper args parent-pid` / `--parent-pid` | 尚未构建 Release App，或现有 App 是旧版 App 产物；改用 `./packaging/build-installer.sh --build-app`。 |
| `--build-app` 与显式 `APP_SRC` 同时出现被拒绝 | 两者互斥；去掉 `APP_SRC`，或去掉 `--build-app` 复用该 Release App。 |
| `driver bundle not found`，或提示先运行 `build-driver.sh` | 尚未构建驱动；先执行 `./packaging/build-driver.sh`，再运行 `build-installer.sh --build-app`。 |
| `verify.sh --deployable` 失败 | 脚本已删除 `dist/build-manifest.txt` 与 `dist/SHA256SUMS`，这份 `dist/` 不可安装；按输出修复后从仓库根目录重跑两条构建命令。 |
| Xcode / Swift 版本不足，或 `build-helper.sh` 报固定依赖/校验失败 | 构建 helper 需要 Xcode ≥ 26.4（Swift ≥ 6.3；Swift 6.3 自 Xcode 26.4 起提供，构建机需 macOS 26.2 及以上）；`Cmlx.xcframework` 必须匹配固定的 0.33.1 SHA-256，`mlx-swift` / `mlx-audio-swift` 必须位于固定 tag 的提交。检查 `xcodebuild -version`、`swift --version` 与网络（首次构建需要联网获取固定输入；不需要 CMake，也不需要 Metal Toolchain）。 |
| `flutter build macos` 在 `pod install` 阶段失败 | 检查 CocoaPods 是否已安装、首次构建是否能联网，并用 `flutter --version` 确认是 3.50.0 stable。 |
| Debug App 内嵌 helper 仍是旧行为（例如不认 `--monitor-idle-sleep`） | `flutter build` 不会重嵌 helper；在仓库根目录运行 `./packaging/embed-debug-helper.sh`，Release 走 `--build-app`。 |
| 桥接日志出现 `device not found` | 驱动未安装或未按 INSTALL 完成安装；本文不安装驱动、不重载 CoreAudio，请按 [INSTALL.md](../INSTALL.md) 检查驱动与安装步骤。 |

更完整的验证门禁、无 GUI 环境记为 blocked 的口径、各脚本覆盖范围与手工检查项见 [contributing/verification.md](contributing/verification.md)。

## 构建安全与边界

- 构建脚本只产出文件：不安装驱动或 App、不写入 `/Applications` 或 `/Library/Audio/Plug-Ins/HAL/`、不重载 CoreAudio、不需要 `sudo`。安装、升级、卸载与 Gatekeeper 放行只按 [INSTALL.md](../INSTALL.md) 或 [packaging/README.md](../packaging/README.md) 由你在自己的机器上执行。
- 部署机的真机验收、30 分钟 soak 与回滚步骤见 [packaging/README.md](../packaging/README.md#部署机验收soak-与回滚)；离线构建、静态检查与单元测试不等于真机验收，BLE 配对/连接、设备按键录音、自动删除、Wi-Fi 导出/热点、驱动安装/重载、CoreAudio 实际输出与 30 分钟 soak 均未在构建流程中验证。当前 `v1.5.0` Release 与 `main` 源码为 arm64-only、macOS 14.0+ 构建（legacy `v1.3.0` Release 按其冻结 tag 为 universal、macOS 12.0+）；macOS 14 / 15 实机运行（App、驱动、桥接、`pcm2text` 与 `Cmlx.framework`/`libswiftCompatibilitySpan.dylib` 的分发形态）、真实 D3200 音频与真实权重转写同样未验证。
- 固件边界：03.56+ 的绑定密钥认证未实现，高于 04.92 基线未验证；构建成功不代表设备协议在所有固件上可用。
- 发布边界：发布资产由 GitHub Actions 从冻结 tag/SHA 构建，先上传 Draft，再由维护者人工发布；App 与驱动为 ad-hoc 签名，pkg 未签名、未公证，没有 Apple Developer ID。不要为了安装或调试关闭 SIP 或 Gatekeeper，也不要手工把本机 `dist/` 上传为 Release。
- 许可边界：本项目自有代码与文档采用 MIT（`Copyright (c) 2026 Lionelsy`）；上游 `soundcore-manager/` 保持 MIT（保留 `Copyright (c) 2026 Rocky Shi`）；`blackhole-src/` 中可构建驱动的代码与构建文件按 GPL-3.0-only 授权，该目录中的上游文档与品牌素材不由本项目重新许可，而 `blackhole-src/README.md` 是本项目重写的驱动说明、按 MIT 授权、不属于“上游文档与品牌素材不重新许可”之列；App 图标、App 内产品图、驱动图标与 BlackHole/Apple 图片不在本项目 MIT 或 GPL-3.0-only 的授予范围内，权利归各自权利人。
- 分发驱动二进制时，须按 GPLv3 §6 随包提供对应源码或书面 offer；项目的二进制 Release 在同一 Release 随附固定 tag 源码归档、`LICENSE`、`NOTICE`、`THIRD-PARTY.md` 与 `LICENSES.tar.gz`。直接许可链接见 [soundcore-manager/LICENSE](../soundcore-manager/LICENSE)、[blackhole-src/LICENSE](../blackhole-src/LICENSE)、[blackhole-src/NOTICE](../blackhole-src/NOTICE)。
- **全部软件依赖均采用 OSI 认可的开源许可**：当前依赖树中的全部软件依赖均采用 OSI 认可的开源许可，不含自定义许可、非商业许可或来源许可限制的组件。该句只陈述当前软件依赖树（`soundcore-manager/pubspec.lock`、`LICENSES/pub-dependencies.tsv` 与原生依赖 `LICENSES/native-dependencies.tsv` 记录的 `engine/Package.resolved` SwiftPM 依赖，以及官方预编译 `Cmlx.xcframework` 内组件）；BLE 由 App 内原生 Swift 层直接使用系统框架 CoreBluetooth，不引入第三方 BLE 组件；`swift-crypto` 内 vendored 的 XKCP（CC0，公有领域）未被链接进 helper（符号数为 0）；Material Icons（CC BY 4.0 字体素材）、图片与品牌素材以及 `blackhole-src/` 中保留的上游文档与素材不在该句范围内。完整第三方清单见 [THIRD-PARTY.md](../THIRD-PARTY.md) 与 [NOTICE](../NOTICE)。

## 相关文档

- [INSTALL.md](../INSTALL.md)：安装、首次配置、升级与迁移、Gatekeeper 放行与卸载。
- [项目总览](../README.md) 与 [文档索引](README.md)：快速开始与全部公开文档目录。
- [architecture.md](architecture.md)：音频链路、内置 helper、桥接健康与状态机细节。
- [INSTALL.md](../INSTALL.md)：安装、升级与旧预览版迁移提示。
- [CONTRIBUTING.md](../CONTRIBUTING.md)：贡献流程、开发环境与硬性约定。
- [contributing/verification.md](contributing/verification.md)：验证门禁、离线检查与真机检查口径。
- [packaging/README.md](../packaging/README.md) 与 [docs/RELEASING.md](RELEASING.md)：打包脚本、产物结构、部署验收、发布与回滚。
- [bridge/README.md](../bridge/README.md)：桥接参数、自测、readback watchdog 与 30 分钟 soak。
- [examples/asr-shims/README.md](../examples/asr-shims/README.md)：可选本地 ASR 示例（whisper.cpp 直连原生 `/inference` 与 mlx-whisper shim）；不随安装包打包。
- [RELEASING.md](RELEASING.md)：未签名二进制 Release 的构建、Draft 上传与人工发布流程。
