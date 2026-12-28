# 架构与关键实现

[English](architecture.en.md) · [文档索引](README.md) · [项目总览](../README.md) · [安装说明](../INSTALL.md)

本文面向开发者与维护者，说明 D3200 Bridge 的组件边界、音频链路、关键状态机与发布约束。事实以仓库源码与脚本为准；文中用符号名与文件名定位，不写会漂移的行号。本项目是第三方、非官方项目，与 Anker Innovations、soundcore 及字节跳动 / 飞书（Lark）没有隶属、赞助、授权或背书关系。

## 组件与数据流

一句话总览：录音豆通过 BLE 把实时 Opus 流交给 App，App 解码为 48 kHz / 16-bit / 单声道 PCM 并在本机回环 TCP 广播，内置 Swift 桥接把 PCM 写入名为 `soundcore Work` 的虚拟麦克风，Typeless 等应用把它当普通输入设备使用。

```text
录音豆 soundcore Work（蓝牙设备，BLE 广播名）
  │ BLE，实时 Opus 160 B / 20 ms
  ▼
D3200 Bridge（macOS App，Flutter）
  │ 实时 Opus 解码 → PCM 48 kHz / 16-bit / 单声道
  ▼
127.0.0.1:17890（PcmTap 广播，仅本机回环 TCP，无鉴权）
  ├──▶ pcm2blackhole（App 内置 Swift 桥接，随 App 启动；队列闭环 / 声场 DSP / readback watchdog）
  │      ▼
  │    soundcore Work（虚拟麦克风，D3200Mic.driver，改名的 BlackHole 0.7.1）
  │      ▼
  │    Typeless 等输入应用
  └──▶ 可选：ASR 客户端（App 内独立回环客户端）→ pcm2text（本地引擎，默认不启动）或用户配置的 ASR 服务
```

- **D3200 Bridge（App，`soundcore-manager/`）**：Flutter macOS 应用，负责 BLE 扫描/连接/绑定、录音控制（`0x18/0x82`：`01` 开始、`02` 暂停、`00` 结束）、实时 Opus 解码与 PcmTap 广播、本地录音库、Wi-Fi 批量导出、可选 ASR 客户端、菜单栏、设置与应用内提醒；目录说明见 [soundcore-manager/README.md](../soundcore-manager/README.md)。
- **PcmTap（`lib/audio/pcm_tap.dart`）**：只绑定 IPv4 回环 `127.0.0.1:17890`；App 启动即监听（与是否连接设备无关），只有设备处于录音状态时才广播 PCM。它是多客户端广播：内置桥接与启用的 ASR 客户端各自建立独立回环 TCP 连接读取自己的副本；连续 10 次 1 Hz 采样都高于 128 KiB 发送高水位且完全不消费的慢客户端会被断开（`SO_NWRITE` 读取失败时 fail-open）。
- **pcm2blackhole（`bridge/`）**：App 内置在 `Contents/Resources/pcm2blackhole` 的 arm64 Swift helper（`-target arm64-apple-macos14.0`，仅 Apple Silicon、macOS 14.0+），由 App 启动并监督（退出按退避重试）。支持 `--tcp host:port` 或 stdin 输入；输出设备只在 HAL 插件 `io.github.lionelsy.d3200mic.driver` 的设备列表内按名称查找，默认 `soundcore Work`，插件未装或无该设备时打印 `device not found` 并以 1 退出，不回退到插件外同名设备；命令行与 soak 说明见 [bridge/README.md](../bridge/README.md)。
- **pcm2text（`engine/`，本地转写 helper，可选）**：App 内置在 `Contents/Resources/pcm2text` 的 arm64 Swift MLX helper（SwiftPM 包，Swift tools 6.3，macOS 14.0+），动态链接随包分发的 `Contents/Resources/pcm2text-libs/Cmlx.framework`（官方预编译 `Cmlx.xcframework`，仅保留 arm64 切片）与 `libswiftCompatibilitySpan.dylib`；由 `TranscriptionEngineService` 按需启动并监督，默认不启动、不下载模型权重。它用 MLX Swift 加载本地模型目录（`--model <dir>`）把 16 kHz 单声道 PCM16 WAV 转为文本，只监听回环 `127.0.0.1` 的动态端口（`--port 0`），每次启动生成随机 token 并经 stdin 管道以 `--token-stdin` 传给 helper（不出现在进程参数中），所有请求（含 `/health`）要求 `X-D3200-Token`；helper 自身源码不发起出站网络调用，但传递 SwiftPM 依赖仍链接 Network.framework / HubApi；当前 3 档精选模型目录仅通过本地目录加载属静态审查与离线预检结论（断网真实权重实测待做）；加载后先做一次静音预热再发 `ready`；空闲 120 秒（可配置 30–1800 秒）或父进程退出时自停；接口、模型家族、stderr 标记与构建方式见 [engine/README.md](../engine/README.md)。
- **D3200Mic.driver（`blackhole-src/`）**：基于 BlackHole 0.7.1 修改并改名编译的 macOS HAL 虚拟声卡，arm64-only、macOS 14.0+、ad-hoc 签名，安装到 `/Library/Audio/Plug-Ins/HAL/`；在系统「声音 → 输入」与 Typeless 麦克风列表中显示为 `soundcore Work`。它同时包含 GPL-3.0-only 的可构建代码与构建文件（见「许可边界」）；驱动说明见 [blackhole-src/README.md](../blackhole-src/README.md)；输入读路径已与输出 mute/volume 共享全局量解耦（见下文「输入/输出控制解耦」）。
- **可选 ASR 客户端**：App 以多服务配置中心（`asr_profiles.json`，schema 2）管理本地与云端转写服务配置；作为独立 TCP 客户端读取 PcmTap 的 48 kHz PCM 副本，经当前启用 profile 对应的 provider adapter 转发到用户配置的服务（OpenAI 兼容、原生 `/inference` 与火山 / 讯飞云端适配器），本地引擎 profile（`p_local_engine`）则在需要时由独立监督器启动 `pcm2text` 并只通过回环端点访问。除内置本地 helper `pcm2text` 外，仓库与安装包不内置云端 ASR 服务端或模型权重（`*.safetensors` 权重文件不入库、不随源码归档分发），模型目录由用户在 App 内按需下载到沙箱容器；可选示例见 [examples/asr-shims/README.md](../examples/asr-shims/README.md)，移除转写不影响麦克风链路。
- **不使用的方案**：绝不引入聚合设备（Aggregate Device）；把只含虚拟声卡的聚合设备设为默认输入会让环回静音。蓝牙设备与虚拟麦克风同名但不是同一个对象，排查时按上下文区分。
- **运行与构建前提**：当前 `1.7.1+19` / `v1.7.1` 与 `main` 源码运行需 macOS 14.0+ 与 Apple Silicon（arm64），不支持 Intel Mac（legacy `v1.3.0` 为 universal / macOS 12.0+）；App、驱动、桥接、`pcm2text` 与 `Cmlx.framework` / `libswiftCompatibilitySpan.dylib` 均为 arm64-only。构建机需 Apple Silicon 上的 macOS 26.2+、Xcode ≥ 26.4（Swift ≥ 6.3）、Flutter 3.50.0 stable 与 CocoaPods，无需 CMake 或 Metal Toolchain；详见 [install-from-source.md](install-from-source.md)。
- **版本锁步**：App（AOT 中的 parent-pid 绑定）、helper（`--parent-pid`）、Release entitlements、顶层驱动包与一键包里的驱动二进制必须来自同一次构建；`packaging/build-installer.sh --build-app` 负责重编 App、编译 arm64 桥接与 `pcm2text` helper（含 `pcm2text-libs/{Cmlx.framework,libswiftCompatibilitySpan.dylib}` sidecar）、嵌入并重签，末尾运行 `packaging/verify.sh --deployable`，而单独 `flutter build` 不会重嵌 helper（`pcm2blackhole` 与 `pcm2text` 均保留旧版）。打包脚本细节见 [packaging/README.md](../packaging/README.md)。

## 产品身份与命名

| 项 | 值 |
|---|---|
| App 显示名 | `D3200 Bridge` |
| App bundle ID | `io.github.lionelsy.d3200bridge` |
| 一键安装包 / 独立驱动包 | `D3200Bridge-Installer.pkg` / `D3200Mic-Driver.pkg` |
| 驱动 bundle / bundle ID | `D3200Mic.driver` / `io.github.lionelsy.d3200mic.driver` |
| 驱动可执行文件 / 图标 | `D3200Mic` / `D3200Mic.icns` |
| 驱动 `CFBundleName` | `D3200 Mic`（内部值，不是虚拟麦克风的显示名） |
| 虚拟麦克风显示名 | `soundcore Work`（`D3200Mic.driver` 提供的 HAL 设备） |
| 蓝牙设备名 | `soundcore Work`（录音豆自己广播的 BLE 名称） |
| 版本 / tag | 当前源码 `1.7.1+19`（准备发布 **`v1.7.1`**，arm64-only / macOS 14.0+；直接取代未发布的冻结 tag `v1.7.0`）；历史已发布版本 `v1.6.0`（`42d5f6eb`）、`v1.5.0`（`dfade6b`）、`v1.4.0`（`a30abf7`）与 legacy `v1.3.0`（`f3fab08`，universal / macOS 12.0+）均不可移动 |
| 版权 | `Copyright (c) 2026 Lionelsy` |

- **两个同名不同对象**：蓝牙设备是录音豆硬件，虚拟麦克风是本机 `D3200Mic.driver` 提供的 HAL 音频设备；两者都叫 `soundcore Work`，不得改动任一显示名，App 连不上录音豆与虚拟麦克风是否存在无关。
- **历史遗留驱动**：只按 bundle 文件名 + `CFBundleIdentifier` 两对判定，绝不按显示名、`CFBundleName` 或 UID 判断（当前驱动与最早一代同名，UID 也由名字派生而相同）；旧 bundle 不随公开树发布，三代表与判定规则见 [packaging/driver/DEPRECATED.md](../packaging/driver/DEPRECATED.md)。
- **内部标识**：目录名 `AnkerRecorder` 与 Dart 包名 `anker_recorder` 是历史内部标识，为数据兼容保留，不属于产品身份；显示名、bundle ID、驱动身份与安装包文件名不得改回旧名。
- **选择依据**：桥接输出设备选择、默认输入探测与健康状态判定都以 HAL 插件 bundle ID 为准，不按显示名匹配；驱动 bundle 的 `CFBundleName` 是内部值 `D3200 Mic`。

## 音频格式与边界

全链路约束固定为 48 kHz / 16-bit / 单声道，但格式在不同边界并不相同，不能把 PCM16 单声道套到 HAL 内部 ring：

| 边界 | 格式 |
|---|---|
| App → PcmTap → bridge | 48 kHz / PCM16 LE / 单声道，固定；TCP `127.0.0.1:17890` |
| 设备实时流 | 48 kHz 单声道 Opus，160 B / 20 ms（约 64 kbps） |
| bridge → 输出设备 | 播放器输入为 48 kHz PCM16 单声道；`AVAudioEngine` 混音器按输出设备原生格式输出（日志 `out=48000.0Hz/2ch`） |
| HAL 驱动内部 | `Float32`、2 声道 ring（`kNumber_Of_Channels=2`、`kBits_Per_Channel=32`） |

- **实时流解码**：设备只按 160 B / 20 ms 的 Opus 帧推送实时流（约 64 kbps，48 kHz 单声道）；`OpusPcmDecoder` 输出 48 kHz PCM16 LE 单声道。没有 file key 时必须直接丢弃切片，绝不把 160-B 密文当 Opus 解码；暂停/恢复按 fileId 持久化并校验 file key，文件头 fileId 不一致的切片丢弃。
- **桥接输入与输出**：helper 播放器输入固定 `AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 1, interleaved: true)`；`engine.outputNode.outputFormat(forBus: 0)` 是输出设备原生格式，主混音器负责重采样/上混，正常日志形如 `pcm2blackhole ready: soundcore Work id=… out=48000.0Hz/2ch`。
- **驱动内部**：`kNumber_Of_Channels=2`、`kBits_Per_Channel=32`（Float32 双声道 ring），默认采样率 48000，公开采样率列表不含 8000/16000；输出 scope 上 `CanBeDefaultDevice` 与 `CanBeDefaultSystemDevice` 返回 0（能作默认输入，不可作默认输出或系统声音输出）。
- **输入/输出控制解耦**：驱动读输入路径不再读取输出 mute/volume 共享全局量，也不再把输出音量乘到输入采样上；系统输出静音或音量为 0 不会让虚拟麦克风输入消失。`ReadInput` 仅保留“无 app 写 ring buffer 时静音”的 freshness 保护，`WriteMix`、输出控制 getter/setter 及 48 kHz / PCM16 / 单声道链路未变；输入 scope 的 mute/volume 对采集同样变为 no-op，将来若需独立输入增益应新增 input-only 状态。已知边界：若 HAL 在插件输出静音时停止调用 `WriteMix`，freshness 保护仍会让输入静音；输出 mute 与音量 0 两条路径须在部署机实测，离线测试通过不等于已验证。
- **回环边界**：`127.0.0.1:17890` 仅绑定 IPv4 回环、无鉴权；App 每次启动都会 bind，但设备不录音时连接收不到 PCM，设备录音期间同机任意进程都可连上读取。威胁模型假设单用户 Mac，详见 [SECURITY.md](../SECURITY.md)。
- **PcmTap 连接管理**：accept 后立即 `socket.listen` 回收空闲或半关闭对端的 EOF，避免 CLOSE_WAIT 客户端残留；广播直接 `socket.add()`，不每帧 `flush()`（会触发 `StreamSink is bound to a stream` 并丢客户端）；`dispose` 先做 250 ms 优雅关闭再强制销毁。测试不得指向真实 17890，使用系统分配端口（`port 0`）。

## BLE 层（原生 CoreBluetooth）

BLE 由 App 内原生 Swift 层直接使用系统框架 CoreBluetooth 实现，不引入第三方 BLE 插件。分层与调用路径：

```text
BleService（Dart 编排：扫描轮次、连接代次、重试、特征选择、帧重组）
  │ 依赖端口
  ▼
BleTransport（lib/ble/transport/ble_transport.dart；生产 MethodChannelBleTransport，测试 FakeBleTransport）
  │ soundcore/ble (MethodChannel) + soundcore/ble/notifications (EventChannel)
  ▼
BleChannel（macos/Runner/Ble/BleChannel.swift：参数校验、主线程投递）
  │ BLE 专用串行队列（io.github.lionelsy.d3200bridge.ble，QoS .userInitiated）
  ▼
BleCentralService（macos/Runner/Ble/BleCentralService.swift：扫描/连接/待决请求/超时/清理状态机，不 import CoreBluetooth）
  │ BleRadio 协议端口
  ▼
CoreBluetoothRadio（macos/Runner/Ble/CoreBluetoothRadio.swift：唯一 import CoreBluetooth 的文件，持有 CBCentralManager/CBPeripheral）
  ▼
CBCentralManager / CBPeripheral
```

- **通道与事件**：`soundcore/ble`（MethodChannel）承载 `getAdapterState`、`subscribe`/`unsubscribe`、`startScan`/`stopScan`、`getSystemDevices`、`connect`/`disconnect`、`discoverServices`、`setNotifyValue`、`writeCharacteristic`，原生→Dart 推送 `adapterStateChanged`、`scanStateChanged`、`scanResult`、`connectionStateChanged`。`soundcore/ble/notifications`（EventChannel）只承载通知数据：按到达顺序合批，每个主线程 turn 至多一条消息，保留每条通知边界、不拼接字节，无监听者时丢弃；载荷为 `List<Map>`，每项键精确为 `remote_id`（`String`）、`service_uuid` 与 `characteristic_uuid`（`String`）、`value`（`FlutterStandardTypedData`）。该 `List<Map>` 条目形状是定稿契约，取代早期草案的 `List<Uint8List>`，Dart 与 Swift 两侧按此对齐。
- **线程与生命周期**：CoreBluetooth 回调与 `BleCentralService` 状态只在专用串行队列 `io.github.lionelsy.d3200bridge.ble`（QoS `.userInitiated`）上访问，无锁；`BleChannel` 是唯一把 Flutter 调用/回调投递到主线程的文件（私有 `deliverOnMain`），`BleCentralService` 与 `CoreBluetoothRadio` 不出现 `DispatchQueue.main`。`BleChannel.install(messenger:)` 只注册两个通道，不创建 service/central；首个合法方法调用或通知 EventChannel `listen` 才通过可注入的 `radioFactory` 创建一次（未知方法、`bad_args` 与未创建前的 `unsubscribe` 不创建），`unsubscribe`/`onCancel` 后延迟 1 s 复查，无订阅者且无监听者时停扫、断开并清理。
- **标识与 UUID 线格式**：`remoteId`/`remote_id` 原样使用 `CBPeripheral.identifier.uuidString`（大写 8-4-4-4-12）；服务、特征与服务数据 UUID 的线格式统一为小写带连字符 128-bit（`0000xxxx-0000-1000-8000-00805f9b34fb`），输入解析大小写不敏感并接受 32 位无连字符，规范化后再匹配；Dart `Guid.str128` 同样输出小写。日志不记录特征值、写入内容或通知数据。
- **状态回放与状态恢复**：状态回放不走 EventChannel；原生在 `subscribe` 应答之后（主线程顺序排在应答后）推送当前 `adapterStateChanged`，并对每个当前 connected 会话（含 `willRestoreState` 恢复的 connected 会话）推送 `connectionStateChanged(connected)`，扫描中可再推 `scanStateChanged`；已 connected 的 `connect` 请求幂等成功。状态恢复不依赖 CoreBluetooth state restoration：macOS 上是否实际触发未核实，系统已连接设备的查询主路径是 `getSystemDevices`；`willRestoreState` 恢复的非 connected peripheral 只保留在 `knownPeers`、不自动重连，会话终结后释放。
- **测试与验证边界**：Dart 侧以 `FakeBleTransport` 覆盖扫描轮次（旧 `scan_id` 结果丢弃）、连接代次、通知订阅与状态镜像；RunnerTests 的 `BleCentralServiceTests` 用可注入的 `BleTestRadio`、`BleChannelTests` 用 `BleChannelFakeRadio` 与自建 `BleRecordingMessenger` 覆盖状态机与通道编解码，`BleCentralTypesTests` 只做 `BleCentralTypes` 的 UUID 规范化、状态映射与 payload 线协议（纯类型编解码）检查；三者都不创建真实 `CBCentralManager`、不触发蓝牙权限；`test/tooling/ble_native_source_test.dart` 守卫通道名、线程规则、pbxproj 注册与依赖移除。离线测试与 CI 不等于真机验收：真实 BLE 配对/连接、通知合批时序、权限提示、前后台与状态恢复行为仍需真机确认，未执行项保持未验证。

## 桥接队列与自愈

桥接的核心不是“把声卡写满”，而是把播放器队列稳定控制在实时边缘；纯决策策略与门控（`RestartPolicy`、`QueueDecision`、`RenderQueueAccounting`、`MonitorSleepState`、`PrerollGate` 等）在 `bridge/BridgePolicy.swift`，入口、运行时以及运行时的时间参数与阈值（如 `probeThreshold`、队列日志 5 s 节拍、漂移校正增益与限幅、1 Hz 检查定时器、tap stale 2 s）在 `bridge/main.swift`，`--self-test` 可在无音频设备的机器上运行 `bridge/BridgeSelfTest.swift` 的纯决策自测。

- **闭环积压**：真实积压按 `RenderQueueAccounting` 计算为 `scheduledTotal − renderedTotal`，`renderedTotal` 由 `playerTime.sampleTime` 增量折入；只承认已调度帧的渲染，播放器空转造成的时间线前进是未调度的静音，不能透支为后续缓冲额度。目标积压 120 ms，`queue=` 日志约每 5 s 一条（完全静音超过 10 s 后不再打印 `queue=0ms`）。
- **积压丢弃**：1 Hz 评估；`queueMs > 320` 连续 2 次才判定陈旧积压，执行 `player.stop()` + `player.play()` + `resetQueueAccounting()` + `resampler.reset()`，日志为 `queue <n>ms -> drop stale backlog (generation <n>)`。`player.stop()` 会把 `playerTime.sampleTime` 归零，因此重置已调度/已渲染/最后采样位置与 buffer 代次必须同时发生，否则会反复误判积压。
- **丢弃校验与升级**：每次 drop 后 2 s 校验；队列仍 > 256 ms 或旧代 buffer 仍未完成，或 30 s 内再次 drop，直接重启引擎；连续 60 s 低于 200 ms 清空 drop 历史；重启成功也清空历史。重启日志保留前缀 `engine restart succeeded (elapsed=<n>ms)` / `engine restart failed (...)`。
- **重启退避与恢复**：`RestartPolicy` 的重试间隔为 0.5 / 1 / 2 / 2 / 2 s，连续 5 次失败写 `engine restart failed 5 times; exiting` 并退出（由 App 按自身退避重新拉起 helper）；已有重启在途或处于失败退避时 `requestRestart` 返回 false，不重复发起；配置变化若发生在重启在途期间，只记录一次 `restartAgain` 并在成功后补一次重启。重启成功会重置失败计数、重新 `player.play()`、清零队列计数、重置 `DriftResampler` 与 DSP 历史（清 2 ms 前瞻/滤波/AGC，避免停摆前音频重放），并补建与设备 ID 不一致的监控绑定。
- **渲染 watchdog**：引擎未运行、无 `lastRenderTime`，或 `playerTime.sampleTime` 连续 2 次检查（约 4 s）不前进，均触发引擎重启；重启时若原设备 ID 启动失败，会按 HAL 插件 bundle ID 重新解析设备后重试。
- **漂移吸收（`DriftResampler`）**：对 PCM16 单声道做流式线性插值重采样；比例误差 `clamp(queueMs − 120, ±250 ms) × 1.5e-5`，所以桥接实际请求的最大步进偏差约 ±0.375%，重采样器自身把 `step` 夹在 0.98–1.02（±2%）；`DriftResampler.swift` 文件头“±0.2%”是旧注释，实际 clamp 以代码为准。代码注释记录的设备与 Mac 时钟差约 63 ppm（1.000063），长期漂移靠微调吸收，不靠加大缓冲。
- **端到端延迟**：设备→App 还有约 1–1.5 s 固有延迟，来自设备固件/BLE 流水线（镜像 `.opus` 与 PcmTap 同步，落后设备时钟），桥接无法消除；队列留 60–200 ms 属正常 BLE 突发缓冲，不要压到几十毫秒，否则会欠载断音。
- **回读检测**：桥接另建一个 `AVAudioEngine` 输入 tap 读回同一虚拟声卡；`probeThreshold` 约 −40 dBFS，连续响亮输出窗口 0.7 s、宽限 1.5 s，若响亮音频在送但读到静音，日志 `watchdog: output silent at device -> restart` 并重启引擎；tap 超过 2 s 无回调记为 `monitor tap stale`；连续 2 次 no-hear 会 `rebindMonitor()` 重建监控引擎。
- **watchdog 权限依赖**：App 沙箱缺 `com.apple.security.device.audio-input` 或 `NSMicrophoneUsageDescription` 时 monitor tap 会静音，watchdog 每 2 s 误判并重启（现象是 Typeless 每 2–4 s 顿一下），因此 readback 监控引擎与权限都不可删除或弱化。

## 日志与健康信号

App 与 helper 共用同一个串行异步日志写入器，文件为 `~/Library/Containers/io.github.lionelsy.d3200bridge/Data/Library/Logs/soundcore-bridge.log`；写入前文件已超过 1 MB 时先原子改名为同目录 `soundcore-bridge.log.1`，再继续追加，排查时两份都要保留。设置页「复制最近 50 行」读取当前日志尾部。

| 轴 | up 证据 | 含义 |
|---|---|---|
| engine | `pcm2blackhole ready:` | 输出引擎已绑定设备并启动 |
| TCP | `[Bridge] connected to` | helper 已连上 `127.0.0.1:17890` |
| readback | `[Bridge] monitor listening on` | 第二路输入 tap 已送达；休眠时由 `monitor sleeping` 置 idle |

- **端到端就绪**：`BridgeHealth.endToEndReady` 要求 `state == ready` 且 engine、TCP 都 up，readback 为 up 或 idle；只有三轴全 up 才显示「正常」，回读有意休眠显示「正常（空闲）」，就绪但回读降级显示「正常（受限）」，未知轴按 fail-closed 处理，单条 `ready` 行不等于正常。
- **异常与降级信号**：`device not found`、`engine start failed`、`engine restart failed`、`helper exited`、`could not connect to` 等进入异常/未就绪；`monitor start failed` 是「回读降级、输出仍就绪」的 degraded ready；`engine restart succeeded` 恢复引擎轴，并恢复由 output-silent / tap-stale watchdog 引发的回读降级；`monitor listening on` 清除非权限类回读降级（权限降级保持 sticky）。
- **进程边界**：App 每次拉起 helper 前写 `[Bridge] profile=<id>`，解析到该行即回到「启动中」并清空旧进程的三轴证据；helper 自己的初始行是 `[Bridge] audio profile=<mode>`（无 `(live)`），热切换行为 `[Bridge] audio profile=<mode> (live)`，后者不改变健康状态；旧进程失败后重现无 `(live)` 的初始行代表新进程启动并清除旧失败。
- **失败原因保留**：驱动未找到、`setDeviceID`/引擎启动失败、TCP 连接失败等具体原因会跨随后通用的 `helper exited` 保留为 `reason`/`nextStep`，只追加「正在重试」；麦克风权限导致的回读降级在同一 helper 进程内保持 sticky，只有下一次进程边界才重新询问 TCC。
- **父进程 watchdog**：App 通过 `--parent-pid` 传自身 PID；helper 每 2 s 调 `kill(pid, 0)`，`ESRCH` 时写 `[Bridge] parent <pid> gone; exiting` 并立即退出，避免遗留 helper 占用虚拟设备；`EPERM` 按存活处理并提示「watchdog may be inert under sandbox」。
- **诊断行不改健康**：`monitor pre-roll …`、`monitor wake …`、`monitor idle self-check …`、`queue …`、`no-hear` 等属于诊断输出；只有上述确定标记与三轴证据行驱动 UI 状态。设置页、首页工作台提示与菜单栏错误行在失败或需要解释时共用同一 `reason`/`nextStep`。
- **日志内容边界**：日志只写状态行（profile、设备名/ID、采样率、队列毫秒、重启原因、TCP 端点、parent PID），不写 PCM 内容，但仍可能含设备标识与本机路径；提交日志或诊断包前按 [SECURITY.md](../SECURITY.md) 脱敏，诊断包导出本身也会对日志尾部做自动脱敏。

## 回读监听与空闲休眠

- **默认与开关**：独立运行 helper 不传 `--monitor-idle-sleep` 时回读监听常开、行为与新增日志都不变；App 的配置键 `monitorSleepWhenIdle` 默认 `true`，设置 → 诊断 →「空闲时暂停回读监听」可切换。
- **启动参数**：App 每次启动 helper 前读一次该设置；为 true 时在固定 8 个参数后追加第 9 个无值参数 `--monitor-idle-sleep`，只有从可读设置文件读到显式 false 才回到 8 个参数（关闭休眠、回读监听常开）；设置文件损坏、不可读或不是普通文件时按默认值 true 处理（仍追加该参数，原文件不改写），只有设置加载器本身抛异常时才不追加该参数、回读监听常开。
- **进入休眠**：即使启用，也必须同时满足：本进程已证明回读过、输入源仍存活（TCP 已连或 stdin 未关）、距最后 PCM 块 ≥ 20 s、播放队列已排空、输出引擎在运行、无重启在途；满足后写一行 `[Bridge] monitor sleeping`，停止并释放 `AVAudioEngine` 实例及配置观察者，让系统撤销本进程的麦克风占用（菜单栏橙色指示灯可熄灭）。App 仅在已证明三轴就绪后接受该行并把回读轴置 idle，显示「正常（空闲）」。
- **唤醒与预卷**：任何 PCM 块到达或 1 Hz 兜底发现仍有排队帧都会唤醒 monitor；唤醒时新 tap 首次送达前，开头音频暂存在预卷门中，上限 300 ms 或 28,800 B（先到者决定放行时机）；放行时只交付最近 200 ms（19,200 B）音频，更早缓存丢弃并写诊断行 `[Bridge] monitor pre-roll dropped <ms>ms`。唤醒成功沿用既有就绪行 `[Bridge] monitor listening on`，回读轴恢复 up。
- **失败熔断**：唤醒失败写 `[Bridge] monitor wake failed; sleep disabled for this helper`，超过 2 s 仍未完成写 `[Bridge] monitor wake timed out; sleep disabled for this helper`；此后该 helper 进程余下时间禁用休眠（回到常开），由既有重试路径恢复。
- **空闲自检**：休眠期间遇到音频设备或默认输入/输出变化时，会做一次 1 s 有界自检（5 s 限流），输出 `monitor idle self-check: readback ok` 或 `monitor idle self-check: no tap callback` 等诊断行；tap 未送达时交由常开路径恢复，避免把一个未证明的回读误报为健康。
- **生效时机**：该配置不热改正在运行的 helper，只在**下一次 helper 启动**时生效；旧版 helper 不认识 `--monitor-idle-sleep` 会直接退出，启用前必须用 `packaging/build-installer.sh --build-app` 重编并重嵌 helper（单独 `flutter build` 不会重嵌 helper）。

## 声场处理

| 模式 id | App 显示名 | 用途与参数概要 |
|---|---|---|
| `far` | 远端 / Distant | 桌面/房间另一端；高通 90 Hz、presence shelf 2500 Hz +1.5 dB、目标 RMS −20 dBFS、增益范围 −20…+26 dB、噪声门 −58 dB / 1.5:1 |
| `shirt` | 衣领 / Collar | 默认档（领口/胸前）；高通 130 Hz、目标 RMS −20 dBFS、增益范围 −20…+16 dB、噪声门 −62 dB / 1.25:1 |
| `close` | 贴嘴 / Close | 离嘴 10 cm 内；高通 170 Hz、目标 RMS −20 dBFS、增益范围 −30…+2 dB、不启用 expander（比例 1）、限幅防爆音 |
| `off` | 原声 / Original | 全旁路软件声场处理，直接输出设备原始解码音频 |

- **默认与参数来源**：App 默认声场为 `shirt`；独立运行 Swift 桥接且未给 `--profile` 时默认 `off`，非法值也回退 `off`。若同时给 `--profile` 与可读的 `--profile-file`，启动初值以文件内容为准。
- **DSP 链**：前三档按「高通 →（仅 `far` 有非零增益的）presence shelf 2500 Hz +1.5 dB → 慢 AGC（目标 −20 dBFS，30 ms 首音斜坡）→ 软 expander / 噪声门 → 2 ms 前瞻限幅（−3 dBFS）」处理；AGC 与 expander 每 4 个样本计算一次线性增益并在块内插值，2 ms 前瞻限幅与 30 ms 斜坡逐样本运行。`off` 完全旁路 DSP，并保留奇数字节跨块拼接对齐；跨越 `off` 边界的切换会重置滤波与前瞻状态，其它档位切换用 30 ms 斜坡避免可闻跳变。
- **处理位置与输出影响**：DSP 必须在 `schedule()` 之前执行，watchdog 判定「有响亮输出」（`outgoingLoud`）也基于处理后的 PCM；声场只影响虚拟麦克风输出，不改变设备内原始录音，设备协议也没有硬件声场命令。
- **热切换**：`--profile` 只是启动初值，不是热切换参数；App 通过原子写 `audio_profile.json`（临时文件 + 同目录 rename）并只经 `--profile-file` 所在目录的文件事件热切换（写/改名/删除事件，约 50 ms 合并，≤15 s 兜底轮询；目录不存在时每 2 s 重试安装监听并重读）。写入方必须用同目录临时文件 + rename 原子替换；文件缺失或不可读时保持上一次已应用档位，成功切换写 `[Bridge] audio profile=<mode> (live)`，不重启桥接。

## 配置键与默认值

设置保存在 App 容器的 `Documents/AnkerRecorder/app_settings.json`（沙箱内即 `~/Library/Containers/io.github.lionelsy.d3200bridge/Data/Documents/AnkerRecorder/app_settings.json`）。`autoRealtime`、`audioProfile` 与 `autoDeleteDeviceRecordings` 三个键总是写入，其余键只写非默认值（`autoDeleteNoticeSeen` 仅在为 true 时写、`pendingDeviceDeletes` 仅在非空时写），缺省键按默认值读取；读取/解析失败或路径不是普通文件时**不改写原文件**，尽量复制为 `app_settings.json.corrupt.bak`，并返回 fail-closed 基线；含未知旧键（含旧明文 API Key）时先复制为 `.legacy.bak` 再原子重写为允许键。单键更新经串行队列执行 `load → mutate → 原子写`；严格模式下写入失败由 UI 回滚开关并提示「保存失败：无法写入设置」。

| 界面路径 | 配置键 | 默认 | 生效时机与行为 |
|---|---|---|---|
| 设置 → 提醒 →「启用提醒」 | `systemNotificationsEnabled` | 开 | 每条提醒触发时读取；关闭时分类与提示音子开关置灰并保留各自值 |
| 设置 → 提醒 → 五类分类 | `notifyRecordingDisconnected`、`notifyLowBattery`、`notifyBridgeUnhealthy`、`notifyTranscriptionDone`、`notifyInputGuardPaused` | 均为开 | 每条提醒触发时读取；只抑制对应类别，投递失败不伪造成功 |
| 设置 → 提醒 →「提示音」 | `alertSoundEnabled` | 开 | 下一条提醒生效；两次提示音至少间隔 2 s |
| 设置 → 录音保留 →「同时保留 WAV 副本」 | `autoGenerateWav` | 关 | 只对之后完成的录音生效，不回填历史；详情页显式「导出为 WAV」不受此开关限制 |
| 设置 → 音频链路 →「防止蓝牙耳机抢走麦克风」 | `autoRestoreDefaultInput` | 关 | 启动载入并立即推给原生；只在前一稳定默认输入是 `soundcore Work` 且有系统设备变化时尝试自动切回；10 s 内第 4 次切回会暂停守卫 60 s 并发应用内提醒「默认输入守护已暂停」 |
| 设置 → 诊断 →「空闲时暂停回读监听」 | `monitorSleepWhenIdle` | 开 | 下一次 helper 启动时生效（需已重编/重嵌 helper）；为 true 追加 `--monitor-idle-sleep`；设置文件损坏/不可读时按默认 true 处理，仅设置加载器抛异常时回退常开 |
| 设置 → 传输 →「加入设备热点的方式」 | `wifiJoinMode` | `auto`（默认不落盘） | `auto`（优先 CoreWLAN、失败回退 `networksetup`）/ `manual`（仅手动加入）；下次开始或继续 Wi-Fi 导出时读取；损坏或不可读设置文件 fail-closed 为 `manual`；不再读取旧键 `autoJoinSoftAp` |
| 设置 → 传输 →「自动传输」 | `autoRealtime` | 开 | 控制自动下载/补齐设备端已完成但未导出的历史录音（关闭时仍会为待删除校验拉取确切的 finalize 尾文件）；导出索引（`export_provenance.json`）加载失败时后台自动传输不启动（显式下载不受影响）；当前录音始终实时流式传输，不受此开关控制；它不是实时转写开关 |
| 设置 → 语音转文字（主配置 `asr_profiles.json`，schema 2） | `profiles` / `activeProfileId` | 无 profile / `activeProfileId=null`（关闭） | 语音转文字配置中心（关闭 / 本地模型 / 云端自定义三档模式）；每个 profile 含 `label`、`provider`、`baseUrl`、`model`、`language`、`mode`、`chunkSeconds`、`timeoutMs`、`options`、`secretRef`、`verifiedAt`；`baseUrl` 为空表示使用该服务商的默认端点（按已配置处理）；切换启用项写入 `activeProfileId`，实时转写已开启时会探测并重启；旧版 `asr_settings.json` 仅在 `asr_profiles.json` 不存在时只读迁移一次，不删除/改写旧文件；写入失败时当次只读展示并在下次启动重试 |
| 设置 → 语音转文字 → 本地模型 | `asr_profiles.json` 的 `p_local_engine` profile `options`（`engine=pcm2text`、`modelId`、`offlineModelId`、`idleTimeoutSeconds`、`downloadSource`、`mirrorUrl`）与容器内 `transcription-models/` 文件 | 无本地 profile / 未下载模型 | 固定 profile id `p_local_engine`，provider 为 `inference`；`idleTimeoutSeconds` 默认 120、范围 30–1800；可选 `offlineModelId` 供已保存录音的离线整段转写使用（实时录音进行中保持当前实时模型不变）；运行时 `baseUrl` 与随机 `localEngineToken` 只存在内存副本，不写回配置、不写入日志；模型支持 ModelScope 与 Hugging Face 双源固定 revision 或自定义镜像，按需下载到 `Library/Application Support/AnkerRecorder/transcription-models/<modelId>/model/<相对路径>`（含 `manifest.json`、固定 `.staging/<相对路径>.part` 与 `.trash/`），下载前检查可用空间 ≥1.2×，逐文件按固定字节数与 SHA-256 校验后整体提交并写入 schema 2 / `catalogVersion=2` 的 `manifest.json`；默认不下载权重、未启用不启动 `pcm2text` |
| 旧版 `asr_settings.json`（只读兼容输入） | 旧版 `enabled` 等键 | 不写入 | 只在一次性迁移时读取；损坏或不完整的旧文件不会迁移为空配置；迁移后的 profile 通过只读 legacy 引用读取旧凭据 |
| 设置 → 录音保留 →「用完删除设备录音」 | `autoDeleteDeviceRecordings` | 开 | 启动时从设置文件载入到内存；界面切换即时生效并取消已排队但未发送的删除；每次删除候选判定使用当前内存开关值（运行中外部修改设置文件不会被热读取，需重启 App 重新载入）；设置文件损坏/不可读/非普通文件时启动加载走 fail-closed（本项为关）；合法 JSON 中该键存在但不是 `true` 也视为关 |
| 一次性提示标记（无独立设置项） | `autoDeleteNoticeSeen` | 关 | 只有真实 JSON `true` 才视为已读；缺省或损坏值保持提示可显示，与删除开关相反方向 fail-closed |
| 三栏工作台 8 pt 把手 | `listPaneWidth` | 未设置（默认 320） | 启动时异步恢复，非法值忽略并夹紧到 300–440；拖动松手（仅宽度变化）或键盘/语义步进按单键写入；窄窗夹紧（900 pt 窗最大 348、1120 pt 窗最大 432）不覆盖偏好 |
| 设置 → 启动与窗口 →「静默启动」/「关闭窗口时隐藏到菜单栏」 | `silentStart` / `hideOnClose` | 关 / 开 | 静默启动在下次启动生效；关窗行为由原生窗口按缓存偏好执行，写入失败回滚内存值 |
| 设置 → 录音声场 | `audioProfile` | `shirt` | 启动时作为 `--profile` 初值并写 profile 文件；之后切换经 profile 文件热切换 |
| 设置 → 语言 | `appLocale` | `system` | ASCII 值 `system` / `zh` / `en`；默认 `system` 不落盘，显式设置才写入；未知或损坏值回退 `system` 且不改写原文件；选择后界面即时切换并落盘，写失败回滚并提示保存失败 |

- **不跨进程的待删队列**：`pendingDeviceDeletes` 启动时清空内存候选并写回，旧进程遗留待删队列绝不恢复；关闭「用完删除设备录音」会同时取消已排队但未发送的删除与只读状态展示。
- **损坏设置的 fail-closed**：`_failClosed` 只把 `autoDeleteDeviceRecordings` 与 `autoDeleteNoticeSeen` 置 false，其它项取默认；`update()` 遇到损坏文件也先备份 `.corrupt.bak` 再从 fail-closed 基线起步，不会因一次偏好保存重新启用删除。
- **声场文件位置**：`audio_profile.json` 位于容器内 `Library/Application Support/AnkerRecorder/`（沙箱内 `~/Library/Containers/io.github.lionelsy.d3200bridge/Data/Library/Application Support/AnkerRecorder/audio_profile.json`），由 App 每次切换声场时原子写入。

## 本地库、Wi-Fi 与转写

### 录音控制与自动删除

- **控制帧与 finalize**：录音控制走 `0x18/0x82`：`01` 开始、`02` 暂停、`00` 结束。`00` 会让设备 finalize 当前文件并上报 status 0（带时长）；自动删除只认随后的 `1A0A` `done`，status 0 本身不入队。实时切片按 160 B 帧解密写入 `<fileId>.opus`；暂停/恢复窗口只在同一 take token 且 policy 允许 resume 时保留哈希窗口与序号，换文件必须清空。
- **同一 fileId 不追加旧导出**：take 身份由 `take_identity.dart` 决策并由容器内 `Library/Application Support/AnkerRecorder/take_identity.json`（原子写 + `.bak`，损坏 fail-closed）持久化；fresh 时把同 id 旧 `.opus`/`.wav` 与 file key 移入 `exports/.quarantine`，canonical `<fileId>.opus` 从 0 写，旧字节不得删除。App 显式 pause/resume 可 append；device/background take 只有 `liveObserved=true` 且同 fileId + duration 连续才可长暂停 append，首次 live 前暂停一律 fail-closed fresh。实时路径同样写入导出索引：全新打开分配新 `identity`，暂停后恢复沿用已有记录（重启后经 `adoptResumedTake` 沿用），恢复后的首个新帧推进 `sourceVersion`（见下文「导出身份与版本模型」与「WAV 派生版本」）。
- **自动删除判据**：设置 → 录音保留 →「用完删除设备录音」（默认开）只针对 App 实时麦克风会话：必须先探测确认设备空闲并由 App 自己 start、自己 stop、无暂停、无断连/中断、take token 与 exact path 绑定且设备清单同一连接代次；实时 final 为 `done`、本地 `.opus` 长度精确等于 `bytesReceived`、切片序号连续无缺口、未 resume、无完整性疑点（`integritySuspect`/`identityUnproven`/`fileIdWasPreExisting` 均落选），且设备 manifest `payloadBytes` 精确相等。设备按键开始/停止、暂停、断连、探测超时的 take 一律保留，非 App take 没有删除所有权。
- **fail-closed 与 pre-start drain**：设备忙、实时流仍活跃或 manifest 未到时候选 hold 重试；不满足硬条件则 drop 并保留设备文件。设备 finalize 可能带实时流未覆盖的短尾（manifest > opusLength），需一次 offline pull 补齐后重新验证，绝不跳过本地完整性。pre-start drain 默认 1500 ms 软预算、只在 probe 明确空闲时运行并复用同一 policy；`0x18/82 01` 成功后旧候选按 `supersededByNewTake` 退役。`DeviceDeleteStatus` 是只读决策快照，`null` 只是「无决策」，不能当「已确认」或删除输入。

### 本地库与导出

- **导出目录与格式**：本地导出目录是 `<Documents>/AnkerRecorder/exports`（沙箱内 `~/Library/Containers/io.github.lionelsy.d3200bridge/Data/Documents/AnkerRecorder/exports`）；默认只保留 `.opus`（设备原始 160 B Opus 帧串）。`autoGenerateWav` 默认关闭，开启后只为之后完成的录音额外生成 48 kHz WAV，不回填历史；播放与分享按需把 `.opus` 封装成 `.ogg` sidecar，详情页「导出为 WAV」显式转换不受开关限制；`.opus.bin` 是设备密文，拒绝播放或封装；可疑的实时导出会改名 `.opus.incomplete`，不让可疑 take 留在完整 `.opus` 名下。
- **导出身份与版本模型**：本地导出文件由 `export_provenance.json` 描述：`identity` 是同一 `fileId` 的录音代次（`0` 为升级前认领的历史遗留），`sourceVersion` 与 `sourceBytes` 是文件本身（`.opus`）或它派生来源的版本与字节数；记录还含角色（`opus` / `wav` / `raw`）、来源（`live` / `ble` / `wifi` / `legacy`）、来源录音机 `deviceId` 与文件指纹（长度、`modifiedUs` / `changedUs`、32 位十六进制采样摘要 `sampleDigest`）。`identity` 单调分配、不复用：新录音或内容不同的新文件获得新 `identity`；同一设备上字节完全相同的重复发布沿用原 `identity` 与 `sourceVersion`（认领来的 `identity 0` 也保留）；同一设备把严格前缀的较短片段补全为完整文件时沿用 `identity`、`sourceVersion + 1`（历史遗留的 `0` 升级为新 `identity`、版本 1）。每条录音在列表、播放、分享与转写中使用其偏好副本（`localPathsByFileId` 投影自按排名排序的 `exportedPaths`）：排名为记录 `identity`，越高越优先；`identity >= 1` 的 WAV 记录仅在存在同一 `identity` 的 `.opus` 记录且 `sourceVersion`、`sourceBytes` 都相同时才保持该排名（与 `.opus` 同分时仍按既有规则 WAV 优先），否则排名为 0、立即让给 `.opus`；`identity 0` 与未记录路径同分并沿用既有排序（WAV > 非 raw > 字典序大者）。
- **统一发布入口（`local_export_publish.dart`）**：BLE 与 Wi-Fi 的离线导出在长度与完整性/解密校验通过后都经 `LocalExportPublisher` 发布到 `<fileId>.opus`，不再由各传输自行 rename。发布先异步校验暂存文件（长度等于期望字节数的普通非符号链接文件，否则 `verifyFailed`；目标为符号链接/目录则 `targetUnsafe`），并按目标内容分类：目标不存在 → `created`；字节完全相同 → `replacedIdentical`，原地替换、不隔离（同一 `deviceId` 沿用原 `identity` 与 `sourceVersion`，否则换新 `identity`）；目标是同 `deviceId` 记录的严格前缀且更短 → `repairedFragment`（沿用 `identity`、`sourceVersion + 1`，历史遗留 `identity 0` 升级为新 `identity`、版本 1）；其余 → `preservedThenCreated`。真正提交是一个不含 `await` 的同步回合：调用方 `stillValid` 守卫（失败抛 `LocalExportPublishCancelled`，目标与暂存均不动）→ 复核目标快照未变化且仍为普通文件（否则 `targetChanged` / `targetUnsafe`）→ 必要时保留旧文件 → rename 暂存为目标（失败则回滚，旧字节不变）→ 写 provenance 记录 → 同步调用 `onPublished` 钩子（防抛错）。rename 成功后不回滚。BLE 发布失败映射为 `BleError(BleFailureKind.publishFailed, bleErrorPublishFailed)`（保留暂存为 `<id>.opus.part`），取消映射为 `BleFilePullCancelled`；Wi-Fi 发布失败为 `wifiErrorPublishFailed`，取消进入取消态，catch 只删本次 `.part`，旧目标不动。
- **冲突保留与转写归属**：`preservedThenCreated` 先把内容不同的旧 `<fileId>.opus` 移入 `exports/.quarantine/`，并移走同目录的 `<fileId>.wav`（`created` 时若存在遗留的 `<fileId>.wav` 也一并移走）；隔离名为 `<stem>.quarantined-legacy-<micros><后缀>`，重名时递增 `micros`，从不覆盖或删除。控制器钩子把路径键的转写文本、分段、说话人别名、时长、文件事实与录音会话跟随被搬走的文件改键到隔离路径；建立新 `identity` 时把 id 键的转写/分段/别名迁到保留或幸存的旧路径，并清除 `file:<id>` 的元数据与翻译（转写加载未完成时写墓碑），随后按排名重建目录并尽力持久化——因此旧字节与其转写一起保存在隔离目录，新字节不会继承旧转写。保留阶段或 rename 失败时按相反顺序尽力回滚（只删除本次新建且为空的 `.quarantine`），旧文件恢复原样；若回滚 rename 本身失败，旧字节留在 `exports/.quarantine/`、绝不删除。
- **历史文件认领与所有权**：升级后首次启动时导出索引为空。只有索引未加载失败且已加载完成、持久化设备已确定、当前设备非空、已知录音机集合恰好只含当前设备时，才会认领 `exports/` 中尚未记录的受支持文件：记为 `identity 0`、`origin legacy`、`deviceId` 为当前设备、`sourceVersion 1`、`sourceBytes` 等于文件长度并采集文件指纹；首次扫描的批量认领每 32 个路径让出一次事件循环；符号链接或无法取指纹的文件永不认领（fail closed）。已知录音机只来自当前活动设备、上次已知设备与索引中记录的 `deviceId`，从不来自扫描结果。只有记录属于当前设备且磁盘字节仍与记录一致（长度 + `modifiedUs` 快路径，否则按记录长度重算采样摘要；活跃实时 take 可在已接收字节数内继续增长）的文件才算是当前录音机的本地副本；无当前设备时沿用旧行为，记录 `deviceId` 为空、索引加载失败/未完成或设备未确定时一律拒绝。使用两台录音机时存在已知残余：升级后首次启动、第二台尚未出现之前，历史认领会把未记录的文件都记到当前设备名下（包括另一台的录音）；等另一台连接后会自动纠正——所有权复核拒绝其副本、字节相同的文件原地替换、同 `fileId` 内容不同的文件先移入 `.quarantine/` 再写入；在那之前，同 `fileId` 同长度的另一台录音会被显示为已下载。反过来，如果升级后首次启动时已同时知道两台录音机（活动设备与上次已知设备），则不认领任何文件，两台都会把库视为未下载并重新下载（字节相同原地替换，不同则先隔离）。
- **本地文件事实索引与设备页副本判定**：设备页构建时不再逐个同步 `stat` 本地文件。导出目录的事实（每个文件的长度、`modifiedUs`、WAV 时长）与每个目录一份条目表由后台异步扫描维护；App 自己的写入、发布、删除与转码在内存里精确更新，不等扫描。设备页读取三态视图：`exact`（存在当前录音机的精确副本）、`missing`（没有精确副本）、`unknown`（尚未判定：单次读的 256 次同步校验预算已用完，或目录读取出错）。`unknown` 行不显示副本标记，也不提供下载与转写入口，后台调和（单飞、至多一次尾随、只在所示状态变化时通知一次）判定后自动更新。外部改动：目录时间戳变化（新建、删除、改名）由下一次读同步重列一次、当帧生效；原位截断或原位覆盖不改变目录时间戳，由后台调和发现（列表显示期间距上次调和约 5 s 时触发）。进入 Wi-Fi 导出前对待导出的文件（选中项，未选中时为全部）逐个从磁盘重新读取事实并校验归属，缓存命中不会阻止修复被截断的文件。需要靠采样摘要判定的归属，显示路径按「同一记录 + 同一长度与 `modifiedUs`」记住结论，记录或文件事实变化后重新计算。缓存事实只用于显示：发布、设备端删除及删除前的确认仍每次独立读盘并取指纹，符号链接永远不算精确副本。
- **删除独立性**：显式删除按 `identity` 筛选同一 `fileId` 下的候选：总是保留所选路径及其同 stem 的全部派生物与临时文件（`.wav`、`.ogg`、`.ogg.tmp*`、`.opus.part`、`.opus.part.<n>`、`.wav.part`、`.wav.part.<n>`、`.opus.incomplete` 等）；其他 stem 的同 id 文件只有在自身记录的 `identity` 与所选路径相同时才一并删除（覆盖 canonical 名、带标签的 `<id>_<label>.*` 与 `.ogg` 缓存）。因此同一 `fileId` 的新旧两份版本删除其中一份不会删掉另一份：幸存的同 id 路径重新成为该 id 的行，id 键的转写与元数据在仍有不同 `identity` 的幸存者时保留、否则才清除；任一选中路径删除失败时该 id 的状态与其余行全部保留。移除的每个路径都被索引遗忘；设备端删除声明的撤销规则不变。
- **BLE 拉取：临时文件、短头与重传**：BLE 离线拉取从不为写入打开已存在的临时文件：开始前记录目录中已有的普通文件 `<id>.opus.part` / `<id>.opus.part.<n>`，再用 `File.create(exclusive: true)` 依次预约 `<id>.opus.part`、`.part.1`、`.part.2`……并只写本次自己的临时文件。成功发布后删除开始前已存在的陈旧临时文件；`keepPart` 失败（不完整、截断、未知大小、帧不连续、长度不符、`publishFailed`）把本次临时文件改名覆盖规范诊断名 `<id>.opus.part`，取消与非 `keepPart` 失败只删本次临时文件。`.opus.part.<n>` 与 `.wav.part.<n>` 被 `LocalExportDerivatives` 识别为归属该 id 的部分文件并剥到所属 stem，`WavCleanup.entries` 归类为 `incompleteOpus` / `partialWav` 并可由部分清理删除。头校验：头长 ≥13 字节时读取字节 9..13 的文件 id，与请求的 `fileId` 不一致即以 `unexpectedFile` 失败（先于任何切片被接受，旧 `<fileId>.opus` 不变）；声明的传输大小只在头长 ≥17 字节时读取字节 13..17，13–16 字节的头只带 id 并沿用清单大小，10 字节旧头两者都跳过，97 字节加密头路径不变。重传：按到达顺序保留最近 4096 个已接受切片（解密或明文校验后的完整 160 B 块，≤640 KiB，存字节而非哈希），窗口内同序号字节相同则幂等去重（不写、不改覆盖与窗口，按写队列顺序回报一次不变的进度），窗口内同序号字节不同则以 `sliceConflict` 中止本次拉取（不写进度、删本次临时文件、旧文件不变），已覆盖但滑出窗口的迟到副本计数并丢弃（不致命、不写、不回报进度，写队列排空后汇总记一行日志），越界序号照旧忽略。
- **WAV 派生版本**：每次成功的 WAV 转换（开关自动生成或详情页显式导出，含 `register: false`）都写入绑定来源的 `wav` 派生记录（来源字节数 ≤0 或产物无法取指纹时跳过，不写无效记录）。转换在第一个 `await` 前捕获来源 `.opus` 记录的 `(identity, sourceVersion, sourceBytes)`（无记录时为 `identity 0`、版本 1、当前文件长度）以及实时 fresh-open epoch 与 take token，完成后重读当前记录校验：已记录来源（`identity >= 1`）必须 `identity`、`sourceVersion`、`sourceBytes` 全部不变，`identity 0` 来源只要求当前仍无记录或仍为 0。来源在转换期间变化（同长度替换、恢复追加、换 take）时，产物移入 `exports/.quarantine/`（不写派生记录、不进目录、返回 `.opus` 路径；显式导出走既有 fail-closed 路径报错）。恢复的实时 take 在恢复后的首个新帧（`bytesReceived > sourceBytes`）把 `sourceVersion` 加 1，同一活跃段只加一次，每次非活跃边沿与全新开始清除计数；重启后恢复的 take 先经 `adoptResumedTake` 沿用已有记录（含扫描时认领的历史记录），版本照常推进。版本推进只按排名重建目录、不移动文件：同一 take 的旧 `<id>.wav` 立即从偏好副本降为排名 0、`.opus` 成为偏好副本，WAV 留在磁盘上，下次转换经 `.wav.part` → rename 原子覆盖并刷新记录。对于 `identity >= 1` 的 WAV，重启后只要索引健康，陈旧记录仍在且排名为 0，偏好副本仍是 `.opus`；索引损坏或缺失时无法区分陈旧 WAV 与真正的历史 WAV 对：索引加载失败的文件没有记录，索引缺失时则按历史遗留（`identity 0`）认领，两种情况下都沿用既有 WAV 优先规则（`identity 0` 的 WAV 不参与陈旧性降级）。失败的转换不改动索引（不隔离、不遗忘），陈旧 WAV 记录仍在、排名仍为 0。
- **WAV 清理**：历史 WAV 副本通过「清理 WAV 副本」删除；清理只把有对应 `.opus` 且首尾指纹匹配的 WAV 作为候选，缺少可靠对应副本或部分文件不会进入候选，标记与证明存于 `exports/.wav-cleanup/`，避免误删唯一录音；`.opus.part` / `.opus.part.<n>` 归类为 `incompleteOpus`，`.wav.part` / `.wav.part.<n>` 归类为 `partialWav`，可由部分清理删除，成功的清理删除会同步遗忘对应导出索引记录。
- **本地试音自检**：设置 → 诊断的「试音自检」录 3 s 测量窗，按 RMS/峰值阈值给出太轻、削波等判定，显示实测 RMS/峰值（dBFS）与参考推荐声场并可一键切换；电平取设备原始输入，不含声场处理，也不改变虚拟麦克风输出。
- **诊断动作**：设置 → 诊断提供「导出诊断包…」（对日志尾部与路径自动脱敏）、「打开隔离目录」（`exports/.quarantine`）与「重新校验并删除设备副本」（仅对已保留或状态未知的录音，重新校验通过后才请求删除）。
- **持久文件布局**：实时文件密钥、take 记录与导出索引位于容器 `Library/Application Support/AnkerRecorder/`（`realtime_file_keys.json`、`take_identity.json`、`export_provenance.json` 及其 `.bak` 备份与加载自愈产生的 `.corrupt[.n]`）；`app_settings.json`、`asr_profiles.json`、只读兼容的旧版 `asr_settings.json` 与 `wifi_export_journal.json` 位于 `Documents/AnkerRecorder/`；一次性热点会话 journal `wifi_hotspot_session.json`（目标 SSID、设备 IP、原网络类型/名称、阶段与开始时间，不含密码）、ASR 凭据写入标记 `asr_secret_save.json`、Keychain 不可用时的逐 profile 凭据文件 `asr_secrets/<profileId>.json` 与本地模型目录 `transcription-models/<modelId>/model/`（同级 `manifest.json`、下载中的 `.staging/<相对路径>.part`（跨取消/瞬时失败保留并可续传）与删除/迁移暂存 `.trash/`）位于 `Library/Application Support/AnkerRecorder/`；`AnkerRecorder` 目录名为兼容保留。
- **导出索引的加载与自愈**：`export_provenance.json` 只保存上述元数据（`fileId`、路径、角色、来源、`identity`、`sourceVersion`、`sourceBytes`、`deviceId`、长度、`modifiedUs` / `changedUs`、`sampleDigest`、`liveToken`），从不保存音频或转写文本。内存为准；写入串行合并并原子落盘：先写 `<file>.tmp`，把当前主文件复制为 `<file>.bak`，再 rename 为主文件（从 `.bak` 恢复后的首次写入把新主文件复制为 `.bak`）；写入失败只记日志，内存继续可用。加载先读主文件再读 `.bak`，首个合法文档胜出（从 `.bak` 恢复后照常使用）；若没有合法文档且至少存在一个候选则 fail-closed：索引为空、`loadFailed = true`，本进程此后绝不写索引文件。失败加载在返回前自愈：对每个存在、可读且对本 schema 确定不合法（字节不是 JSON 对象，或 JSON 对象 `version` 为 `1`／无整数 `version` 且校验失败）的候选，改名移开为 `<file>.corrupt`，该名已占用时依次尝试 `.corrupt.1`、`.corrupt.2`……取首个空名；绝不覆盖或删除任何文件。整数 `version` 不是 `1` 的候选（可能由另一构建写出，需留其可读）与不可读候选（I/O 错误、目录、权限）原地保留；搬移失败只记日志，不改变其他状态。本次加载结果仍为 fail-closed 且不重新读取；被移开的非法文件不再参与下次启动，若没有其他保留候选，下次启动按正常首次运行处理；加载成功（含从 `.bak` 恢复）时不移动任何文件，`close()` 也从不移动。索引加载失败期间后台自动传输不启动（`_scheduleAutoTransferMissing` 与 `_autoTransferMissingFiles` 提前返回并只记一行日志）；显式用户下载不受影响，记录留在内存且不因索引错误抛错。

### Wi-Fi 导出与断点续传

- **SoftAP 流程**：App 通过 BLE `1A05` 下发**本地毫秒时间戳**生成的凭证 `WiFi-{ms}` / `{ms}`（由 App 生成，不是设备派生），设备回 `1A05` 给出 IP:port；加入热点后经 WebSocket `ws/wss://ip:port` 与 UDP keepalive `:32003` 传输，每文件 `1A07` 请求/头 → `1A08` 切片 → `1A0A` done，结束发 `FINISH` 与 BLE `1A02` 关闭。
- **一键连接、离开与恢复**：默认「通过 Wi-Fi 下载全部」点击即走一键流程（设置可改手动）。原生 `soundcore/wifi` 能力快照 v2 提供 `associated`、`ssidState`（`known`/`unnamed`/`notAssociated`/`unknown`）、`canDisassociate` 与 `backend`；原生层以 `CWWiFiClient.shared().interface()` 的 CoreWLAN 为主（定向扫描最长 4 s、关联最长 12 s；单次 `joinHidden` 共享约 20 s 总预算，关联超时后不再并行回退），扫描或关联失败才回退 `/usr/sbin/networksetup -setairportnetwork`，并提供 `disassociate()`；读取失败保持 `unknown` 而不是折叠为 `notAssociated`，加入准入为 `supported && poweredOn && canDisassociate && ssidState != unknown`，不申请定位权限，不修改 Wi-Fi 电源开关。初始态分为 S1（已关联且 SSID 可读）、S2（已关联但 SSID 被隐藏）、S3（未关联）；离开过程 L 固定顺序：停 WebSocket/UDP → BLE 在 8 s 预算内重连并发送 `closeWifiMode`（`1A/02`）→ `disassociate()` → 每 0.5 s 子网探测最长 6 s → 仍连接时以 1 s 间隔重试最多 3 次，同时后台每 5 s 重试 BLE 关热点最长 60 s → 仍失败进入 `attention`。恢复过程 R 非阻塞：S3 确认未关联即 `left`；S2 等最多 8 s 回到任意非热点网络；S1 等最多 8 s 自动回连，否则 `associateSaved(previous)` 并以子网与 SSID 复核，失败进入 `attention`。未命名关联加子网探针明确为假时视为已离开且不调用 `disassociate()`；关联态未知或读取失败按 fail-safe 尝试断开，恢复遇到未知时保留记录与 journal。会话 journal `wifi_hotspot_session.json` 在 prepare 时原子写入、L+R 完成后删除；损坏 journal 启动时先做子网探测，探针明确为假仅清理不调用平台，探针为真或无法判定才执行一次 fail-safe `disassociate()`。退出钩子在 `AppShutdownCoordinator` 总预算内 best-effort 尝试快速 `disassociate()`（能力读取 400 ms 超时或队列忙时可能不发送），崩溃后下次启动按 journal 恢复执行 L 与 R。
- **提交与保护**：传输先写 `.part`，长度与完整性/解密校验通过后计算整文件内容摘要、记录 rename 前目标文件 stat（若目标存在且为普通非符号链接文件），并把该条目标记为 `written` 写入 journal（写入失败即 fail-closed：删除本次 `.part`，不发布）；随后经统一发布入口（见「统一发布入口」）同步提交 rename，成功后尽力把该条目标记为 `published`。失败/取消只删本次的 `.part`，已提交文件不回滚。热点探测每 1.5 s 轮询、最长 2 min、可取消；取消、传输失败与设备提前关闭热点进入离开流程；普通加入失败转手动引导而不立即执行 L+R（会话结束或取消时仍按已准备会话清理）。只有等待关联超时后平台迟到成功且原网络记录仍属本次尝试，才执行一次 L+R（含 BLE 关闭热点），切回失败保留记录供后续重试。
- **断点续传**：`Documents/AnkerRecorder/wifi_export_journal.json` 保持 schema 1（只增字段），`WifiExportJournalStore` 存 `version`、`updatedAt` 与计划 `{targetDir, items, deviceId?}`（`deviceId` 只在已知且非空时写出）。每条记录含 `fileId`、`payloadBytes`、`committedBytes`、显式 `state`（`written` / `published`；`pending` 不写 `state`，旧 journal 无 `state` 的条目视为 `legacyPublished` 且永不作为 `state` 写出）、32 位小写十六进制整文件摘要 `contentDigest`（128-bit，两条 64-bit FNV-1a lane 混合文件长度）、成对的 `targetModifiedUs` / `targetChangedUs`（rename 前目标 stat，仅目标为普通文件时记录）；`published` 另可带成对的 `identity` / `sourceVersion`（≥1）。`written` 表示 `.part` 已完整写出并记录字节与摘要但尚未证明目标已提交；只有 `published`（或未绑定设备时的 `legacyPublished`）且 `committedBytes == payloadBytes` 才算已提交，再次导出同批文件跳过已提交项。单文件成功在磁盘上只写 seed 与 `written` 两次随后清空 journal；多文件批次把已完成的非末项写为 `published`，后续中断时它仍算已提交。恢复/续传对账（`reconcileWifiExportItem`）要求目标是普通非符号链接文件且长度等于 `committedBytes` 与 `payloadBytes`：`published` 还要求重算整文件摘要等于 `contentDigest`，`written` 要求摘要匹配且（若记录了 rename 前 stat）目标当前 `modifiedUs` 或 `changedUs` 已与记录不同——两者都相同时说明该次 rename 并未发生，不得提升，满足时提升为 `published` 并保留摘要与 identity/sourceVersion；旧版无 `state` 条目在未绑定设备时只按长度判断。设备绑定：服务在每次 `pendingBatch`、`openSoftAp`、`transferFiles` 与 `continuePendingBatch` 前取控制器当前设备为 `deviceId`；已有 journal 仅在目标目录相同且 `deviceId` 相同才复用，并只复用经对账仍已提交、`payloadBytes` 相同的条目（其余重建为 pending）；绑定到另一设备的 journal 不可续传（返回空且不清空、不改写）；无 `deviceId` 的旧 journal 在未绑定设备时仍可续传、旧条目按长度规则，一旦已知设备，其仅按长度的旧条目一律按 pending 处理（无法证明同长度文件属于哪台录音机，fail-closed），带摘要的 `written` / `published` 条目照常对账，且因 `deviceId` 不一致不再复用已提交项。损坏、版本不匹配或目标目录不匹配的 journal 按可再生的缓存丢弃，批次重新开始；journal 不保存热点凭证、IP 或端口。续传不是设置开关：存在未完成批次时录音库顶部显示「上次导出未完成」横幅（继续/丢弃/传输中取消）；取消靠单调 epoch 与每次 attempt 自有的 `.part` 防止旧协程覆盖已提交文件。

### 可选实时转写

- **客户端与出站边界**：实时转写默认关闭，未配置服务不影响麦克风链路。云端/外部服务仍是纯客户端：ASR 客户端本身不直接启动外部进程、不安装模型、不下载权重；可选的本地引擎由 App 的独立监督器在该 profile 被使用且模型就绪时按需启动内置 helper `pcm2text`，默认不启动、不下载权重。除内置本地 helper `pcm2text` 外，仓库与安装包不内置云端 ASR 服务端或模型权重（`*.safetensors` 权重文件不入库、不随源码归档分发），`examples/asr-shims/` 提供不随安装包打包的可选示例（whisper.cpp server 直连说明与 mlx-whisper 的 OpenAI 兼容 shim）。没有后台轮询或自动上传：未开启实时转写且不执行测试、转写或「重新检查服务」时不会向任何 ASR 服务发出请求；只有用户主动发送测试音频、点击「重新检查服务」、对已保存录音发起转写、开启实时转写（触发一次探测）、在实时转写已开启时切换启用服务，或录音且实时转写开启时，App 才会连接配置的服务（服务从不直接连接 `17890`，实时录音由 App 另开一条 PcmTap 回环客户端读取自己的 PCM 副本）。使用云端服务时音频离开本机；使用本地引擎或本地服务时音频只在本机回环传输。
- **本地引擎与模型下载**：固定 profile id `p_local_engine`，provider 为 `inference`，持久化 `options` 只含 `engine=pcm2text`、`modelId`、可选 `offlineModelId`、`idleTimeoutSeconds`（默认 120，范围 30–1800）、可选 `downloadSource`（`auto` / `modelscope` / `huggingface` / `mirror`）、可选 `mirrorUrl` 与可选 `context`（仅 Qwen3-ASR 生效）；运行时端点与 token 只存在内存副本。模型目录（`TranscriptionModelCatalog`，`catalogVersion = '2'`）是纯数据：3 档 OSI 许可的多文件 MLX safetensors 模型目录，全部来自 `mlx-community/` 并同时固定 Hugging Face 与 ModelScope 的完整提交修订与逐文件字节数 / SHA-256——`qwen3-asr-0.6b-8bit`（默认 zh / zh-en，Apache-2.0，9 文件，约 1.01 GB）、`qwen3-asr-1.7b-8bit`（旗舰 zh / zh-en，Apache-2.0，9 文件，约 2.47 GB）与 `whisper-large-v3-asr-8bit`（多语言，6bit 量化，MIT，12 文件，约 1.27 GB）；单档体积约 1.01–2.47 GB。模型下载目录采用多文件布局：`<modelId>/model/<相对路径>` 是原子提交后的只读模型目录，`manifest.json`（schema 2）是提交凭证，同级的固定 `.staging/<相对路径>.part` 存放下载中的分片，`.trash/` 用于删除/迁移暂存（`model/` 缺失时先恢复再清理）；`catalogVersion != '2'` 的旧单文件清单视为未安装并触发迁移清理。用户点击下载 / 续传时才联网按固定修订或自定义镜像把每个文件写入 `.staging`，逐文件最多重试 3 次并指数退避；下载前检查可用空间 ≥1.2×；每个文件完成后按固定字节数、SHA-256 校验，整目录通过后原子提交为 `model/` 并写入 `manifest.json`；取消、磁盘或瞬时网络失败保留已提交的 `model/` 与已校验的暂存分片不动，`refresh()` 上报已暂存字节供续传界面显示，仅在字节数 / Content-Length / SHA-256 / 非法 206 范围不符时丢弃对应 `.part` 或暂存目录；`mirrorUrl` 同样按固定逐文件 SHA-256 校验。Qwen 家族加载时可能在模型目录内就地生成派生 `tokenizer.json`（清单允许该派生文件，校验跳过、删除时一并清理）。helper（`Contents/Resources/pcm2text`，arm64 / macOS 14.0+，随包 Cmlx.framework 与 libswiftCompatibilitySpan.dylib）只监听回环 `127.0.0.1` 的动态端口（`--port 0`）；helper 自身源码不发起出站网络调用，但传递 SwiftPM 依赖仍链接 Network.framework / HubApi；当前 3 档精选模型目录仅通过本地目录加载属静态审查与离线预检结论（断网真实权重实测待做）；每次启动生成 256-bit 随机 token，只保存在进程内存并经 stdin 管道以 `--token-stdin` 传给 helper（不落盘、不写入日志，不出现在进程参数中；同机同用户进程仍可能读取 stdin 或内存），所有请求（含 `/health`）要求 `X-D3200-Token`，缺失或错误返回 401；加载后先做一次 1 秒静音预热再进入 ready（首次推理的一次性开销不落在用户首条请求上），模型切换 = 发送 SIGTERM 后以新 `--model` 目录重启 helper；启动参数（`modelId` / `language` / `idleTimeoutSeconds`）变化才重启，热词 / 上下文（`context`，UTF-8 上限 2048 字节）由 App 每次请求以 multipart `context` 字段发送，不进入启动参数，修改热词不重启 helper，仅 Qwen3-ASR 生效；空闲 120 秒自动退出，可「立即释放」，父进程退出时也会自停。
- **多服务配置中心（`asr_profiles.json`，schema 2）**：文档结构为 `{schema, activeProfileId, autoTranscribe, profiles[]}`；`activeProfileId == null` 表示「关闭」，否则必须是已有 profile id；可选布尔字段 `autoTranscribe` 与 `activeProfileId` 解耦，关闭自动转写时不清除已选服务，也不阻断已保存或设备端录音的整段离线转写（录音中途关闭前先提交当前草稿、重开后拼接已有前缀，避免丢字）。每个 profile 字段为 `id`（持久化 `p_...`）、`label`、`provider`、`baseUrl`、`model`、`language`、`mode`、`chunkSeconds`、`timeoutMs`、`options`（非敏感适配器选项）、`secretRef`、`verifiedAt`。`provider` 与 `secretRef` 的线值属于持久数据，不得改名；`baseUrl` 为空表示使用该服务商默认端点，按已配置处理。未知 `options` 键原样保留；文件损坏、schema 不受支持、行字段非法或 `secretRef` 指向其他 profile 时 fail-closed。设置页「语音转文字」提供互斥的三档模式「关闭 / 本地模型 / 云端 / 自定义」：关闭写入 `activeProfileId = null` 并安全关闭 `asrEnabled`；本地模型启用 / 指向固定 id `p_local_engine` 的 profile，只展示紧凑模型面板与引擎状态，管理模型弹窗列出全部 3 档模型卡片；云端 / 自定义只展示已保存服务列表（单选启用、状态、测试、编辑、删除）与「添加服务」。添加 / 编辑服务在独立弹窗中从 13 条预设（OpenAI 兼容、原生 `/inference`、火山与讯飞云端服务）一键填入并允许修改，表单默认只展示名称、凭据与模型 / 地址等必填项，其余字段收进可折叠的高级设置，底部统一「发送测试音频」与「保存」。旧版裸表单与双保存按钮已移除，启动时仍只读迁移旧 `asr_settings.json`。
- **旧版迁移与只读降级**：仅当 `asr_profiles.json` 不存在且旧版 `asr_settings.json` 是普通文件时执行一次性迁移：旧协议 `inference` 映射为 `inference`，否则映射为 `openAi`；旧 Key 引用映射为只读 legacy 引用；旧 `enabled` 为真时选中迁移出的 profile。旧文件损坏或存在未完成的旧版保存标记时不迁移为空配置；迁移写入失败时，迁移结果仅在内存中只读展示，旧文件与旧凭据保持可读，下次启动重试，不丢失原配置。迁移从不删除或改写 `asr_settings.json` 与旧凭据；删除已迁移 profile 也不会删除 legacy 引用。旧版 Keychain 两个 legacy service 按「预览版优先」顺序只读迁移到当前 service 的默认 account，至多迁移首个存在的条目；旧条目与旧版 `asr_settings.json` 永不删除或改写。
- **事务与恢复**：profile 保存、清除凭据、删除 profile 走固定顺序的日志事务（标记 → 写配置 → 写/清凭据 → 清标记），写入 `asr_profiles.json.corrupt` 备份与临时文件原子替换；任一步未确认时保留 `asr_secret_save.json` 标记，后续准备 / 测试 / 保存 / 启动保持 fail-closed 阻塞，直到用户重试或丢弃并按记录中的 `targetRef` 恢复，避免崩溃或密钥写入失败后永久锁死。
- **凭据存储与隔离**：每个 profile 的敏感字段保存在 `AsrSecretBundle`（字段由 provider 的 secret schema 决定，例如 API Key，或 App ID + APISecret / Access Token）；`secretRef` 只允许指向该 profile 自己的作用域引用（`keychain:<profileId>` / `file0600:<profileId>` / `memory:<profileId>`）或两条只读 legacy 引用，不能跨 profile 读取。Keychain 主路径使用 service `io.github.lionelsy.d3200bridge.asr`、account `profile.<profileId>`；Keychain 不可用时回退到 0600 文件 `asr_secrets/<profileId>.json`（先设权限再写），再回退内存。敏感值不写入 `asr_profiles.json`，日志与错误信息脱敏，服务端原始响应体不回显。
- **Provider 适配器**：内置 6 个 provider adapter（`openAi`、`inference`、`doubaoStream`、`xfyunIat`、`xfyunLfasr`、`xfyunRtasr`），由注册表统一暴露能力（批量 / 流式 / 文件经流式）与准备计划（`healthAndModels` / `health` / `none`）：
  - **本地与通用协议**：`openAi` 批量走 `POST /v1/audio/transcriptions`，可选流式 `/v1/stream`；按 `options.fieldProfile` 处理服务商差异（如 `languages[]` 字段、`minimal` 仅发送文件与模型、`together` 显式 `auto`、`mistral` 省略 `response_format`）；本地免 Key 服务常驻 `options.authMode='none'`，不发送 `Authorization`。`inference` 原生 `/inference` 只以 `GET /health` 探测、固定批量 `POST /inference`，multipart 字段顺序固定，可选匿名访问；本地引擎 profile 复用 `inference` 适配器，运行时 profile 带上内存中的 `localEngineToken` 时所有请求（含 `/health`）附加 `X-D3200-Token`，端点由 `TranscriptionEngineService.ensureReady` 提供的 `http://127.0.0.1:<动态端口>` 注入，不写回配置。`openAi` / `inference` 的 `options` 在 profile 编辑弹窗与预设中保留。阿里云百炼等 OpenAI 兼容服务通过 `openAi` 预设（`baseUrl=https://dashscope.aliyuncs.com/compatible-mode`、`model=qwen3-asr-flash`）配置。
  - **常用云端服务**：`doubaoStream` 走二进制 WebSocket（默认 `resourceId=volc.seedasr.sauc.duration`），快速推送按静音切段并支持取消与进度；`xfyunIat` 走 WebSocket 语音听写，60 s 会话轮换，`wpgs` 结果按闭区间 `rg` 与 `sn` 合并；`xfyunLfasr` 走上传 + 轮询，`fileMode=auto` 在 ≤55 s 时优先 IAT，10105/11200 等场景按适配器规则回退并给出用户提示。
  - **扩展云端服务**：`xfyunRtasr` 为 URL 签名的原始 16 kHz PCM WebSocket（`appid`/`ts`/`signa`，关闭发送 `{"end":true}`，解析 `type=0/1` JSON 字符串结果）。旧配置中已移除的服务商 id 不会导致加载崩溃：列表标为「不再支持的旧服务（可删除）」，不可测试 / 编辑 / 启用，可在运行时安全删除，失败关闭。
- **测试与转写入口**：设置 → 语音转文字 的每个已保存服务可单独测试，编辑弹窗显示对应服务商的隐私政策链接（若提供）；「发送测试音频」用 1.5 秒代码合成音（440 Hz + 660 Hz，16 kHz PCM16 单声道）按当前 profile 的模式与适配器能力选择流式或批量上传（支持批量且模式不为 `stream` 时优先批量，纯流式适配器走流式；LFASR 强制走文件转写），只证明服务接受请求并返回响应。已保存录音可在详情页「更多操作」或列表右键「转写 / 重新转写」，直接从 `.opus` 解码一次为 16 kHz PCM：Doubao 静音切段快速推送并保留已完成前缀，IAT 按 ≤55 s 分段（优先静音），LFASR 走 `fileMode=auto` 上传轮询，其他支持 `fileViaStream` 的适配器经流式会话发送，批量适配器按 `chunkSeconds` 分块上传并汇报进度、支持取消；未配置服务时（`asrConfigured` 为假：无 active profile 且 legacy 无地址）没有该入口。
- **验证边界**：云端适配器均通过本地假 HTTP / WebSocket 服务完成离线契约测试，未使用真实服务账号或真实网络做端到端验证；服务商接口、模型可用性与配额以官方为准，首次使用请先发送测试音频核对。本地引擎的离线测试覆盖回环 token 鉴权（缺失 / 错误返回 401）、`--parent-pid` / 空闲退出、纯数据模型目录（3 档、逐文件固定字节数与 SHA-256）、多文件 `.staging` 下载与原子目录提交、迁移清理与错误路径；真实 App 内的模型下载、沙箱内 helper 启动与真实 D3200 音频转写质量 / 速度 / 内存、长音频与 30 分钟 soak、自定义镜像、macOS 14 / 15 实机运行（含 `libswiftCompatibilitySpan.dylib` 与 `Cmlx.framework` 的分发形态）尚未完成真机验收。

## 菜单栏、窗口与提醒

- **菜单栏模式**：App 以 `LSUIElement` 运行，无 Dock 图标；状态栏图标与 popover 在 `MainFlutterWindow.awakeFromNib` 安装（`applicationDidFinishLaunching` 在本项目构建中不触发）。为保证静默启动也能运行 Dart、PcmTap 与通道，使用显式 `FlutterEngine(name:project:)`，先装完全部原生 channel 再 `run(withEntrypoint:)`；不要改回隐式 engine。
- **窗口行为**：关闭主窗口调用 `orderOut` 隐藏（不是退出），蓝牙、录音与桥接继续；`applicationShouldTerminateAfterLastWindowClosed=false`。`awakeFromNib` 与原生可见性推送（`soundcore/window` 的 `mainWindowVisible` 查询与 `windowVisibilityChanged`）共同支持静默启动、最小化与从菜单栏重开。
- **popover 与旧菜单**：左键打开 300 pt 宽 NSPopover（高度 120–360 pt，内容驱动），包含状态头、录音 transport、声场四档、默认输入三态、「最近提醒」、「更多…」与「打开工作台」；右键打开固定的 17 行旧菜单（含连接/绑定/录音/声场/退出等全部命令与 8 个候选设备槽）。交互与视觉细节以当前实现与测试为准，像素细节不在本文重复。
- **快照契约**：`MenuBarSnapshot.toJson()` 冻结 25 个顶层键（另含 `devices` 的设备键约定）的名称/顺序/类型不变；`defaultInputState` 与 `recentAlerts` 是 native-local 字段，不增加快照键或通道方法（界面本地化另经同通道的 `updateLocalization` 旁路方法下发文案表，不改变快照契约，见「界面本地化」）。1 Hz 录音计时心跳在 `MenuBarPresenter`，复用 `status` 键让「已录 mm:ss」刷新，停止/dispose 必须取消，不新增 `updateRecordingClock`，也不把周期调到 ≤200 ms。
- **默认输入三态**：原生 `AudioInputMonitor` 按 HAL 插件 bundle ID `io.github.lionelsy.d3200mic.driver` 定位虚拟麦克风（绝不按显示名），在专用串行 `halQueue` 读 HAL，状态三态（已设为默认 / 非默认 / 未知）fail-closed；首页工作台、菜单栏与设置页共用。「设为默认输入」只尝试一次，写后复核 `isDefault == true`，失败回退打开系统声音设置（`com.apple.Sound-Settings.extension`；部署目标为 macOS 14.0+，不再保留旧版 preference pane 分支）。
- **应用内提醒**：沙盒 + ad-hoc 签名下无法使用系统通知中心，提醒只走应用内：提示音（两次至少间隔 2 s）、状态栏未读角标、「最近提醒」列表与主窗口顶部浮层横幅。五类提醒为录音意外中断、电量低、桥接未就绪、后台转写完成、自动切回暂停；事件经只读广播流 `SystemNotifications.events` 仅在投递成功后发射。
- **保留与展示**：原生 `NotificationService` 保留最近 20 条，popover 只展示最新 5 条；打开 popover 只清未读角标并保留列表；列表为空时不占高度。主窗口横幅同时 1 条、额外 FIFO 最多排队 8 条（超出丢最旧），5 s 自动收起并可手动关闭；标题最多 2 行、正文最多 3 行并提供完整 Tooltip。
- **主窗口可见性**：提醒横幅以 `lifecycleVisible && native != false` 组合可见性；`mainWindowVisible` 查询返回 `{visible: bool}`，`windowVisibilityChanged` 仅在首次查询后外发并去重。原生主窗口不可见或生命周期进入不可见时清空当前与队列、取消 5 s timer 并忽略新事件，恢复后不补弹；原生可见性未知（通道不可用）时回退到生命周期判断（`inactive` 仍视为可见）。
- **窗口 frame 记忆**：`MainFlutterWindow` 先读保存的 `NSWindow Frame soundcore.workbench.b1` 决定首次启动是否居中，再注册 `setFrameAutosaveName`，避免自动保存覆盖首次居中判断。
- **窄信号**：播放位置只写 `RecorderController.playbackPosition`（`ValueListenable<Duration>`）由 `InlinePlayer` 局部重建；实时电平走局部 `ValueListenable`/Stream，不触发全局 `notifyListeners()`；实时状态/进度通知 150 ms leading+trailing 合并，finalize 与状态边沿立即通知，掉线/`forceDisconnect`/dispose 重置节流窗口。

## 界面本地化（中英双语）

App 界面、原生菜单栏与系统资源支持简体中文与 English，默认「跟随系统」。所有用户可见文案以 ARB 为单一来源，生成代码入库；不要把它们重新写回 Dart / Swift 字面量。

- **ARB 单一来源与生成文件**：`soundcore-manager/l10n.yaml` 以 `lib/l10n/app_zh.arb` 为模板（中文值是被替换字面量的逐字节原文），`lib/l10n/app_en.arb` 为英文；`flutter gen-l10n` 生成 `lib/l10n/generated/app_localizations*.dart` 并入库，生成文件不得手改。`flutter test` 不会重新生成，因此 CI 的 `flutter` job 在 analyze 之前重新运行 `flutter gen-l10n`，对 `soundcore-manager/lib/l10n/generated` 全文件生成排序后的 SHA-256 清单并比对生成前后是否一致（CI 另断言该目录在 git status 中无未跟踪或未提交改动）。`lib/l10n/app_l10n.dart` 提供 `AppLocale`（`system` / `zh` / `en`）、`AppLocaleResolver`、`AppL10n` 与 `context.l10n`；`app_messages.dart` 提供 `UserMessage`、`StatusKind`、规范消息目录 `M` 与 `UserFacingException`；`app_locale_binding.dart` 负责根部件语言绑定与启动引导；`menu_bar_localization.dart` 生成原生菜单栏文案表。
- **语言解析与持久化**：语言偏好是 `app_settings.json` 的 `appLocale` 键（ASCII 值 `system` / `zh` / `en`，默认 `system` 且默认值不落盘；未知或损坏值回退 `system` 且不改写原文件）。显式 `zh` / `en` 直接生效；`system` 按 macOS 首选语言列表顺序解析：简体中文（`zh` 且不是 `Hant`、国家码不是 `TW` / `HK` / `MO`）→ 中文，`en` → English，其它语言或无匹配 → English；繁体中文有意解析为 English（与 macOS bundle 回退方向一致）。启动时 `bootstrapAppL10n()` 以 250 ms 预算读取偏好并先应用，避免英文系统首帧闪中文；设置加载完成后由 `AppLocaleBinding` 校正：`AppL10n.apply` → `MaterialApp` 重建 → `RecorderController.retranslate()` 重投控制器状态文案 → 推送原生菜单栏文案表 → 下一帧刷新登录项状态。测试进程在 `test/flutter_test_config.dart` 把「跟随系统」固定为 `zh_CN`，旧测试的中文断言不变。
- **三层取词口**：
  1. widget 层：`context.l10n`。树内有 `AppLocalizations` 时取树内实例（随 `MaterialApp.locale` 重建），否则回退 `AppL10n.current`；只能在 build / 回调里调用。
  2. 非 widget 层：`AppL10n.current`。初值为中文，应用代码中只有 `bootstrapAppL10n` 与 `AppLocaleBinding` 调用 `AppL10n.apply()`；`MaterialApp` 显式设置 `locale`、`supportedLocales: [zh, en]` 与 `AppLocalizations.delegate` + `GlobalMaterialLocalizations.delegates`。`GlobalMaterialLocalizations` 只从 `material_ui` 取，手写代码不得 import `package:flutter_localizations`（只有生成文件可以）。
  3. 原生旁路表：Dart 在 `soundcore/menubar` 通道用 `updateLocalization` 下发 `{locale, strings}`，共 58 个字段，键与 Swift `MenuBarStrings` 的字段一一对应；`{name}` / `{value}` / `{text}` 占位符由 Swift 替换。Swift 只持表，并内置与中文 ARB 一致的中文默认表，供 Dart 首次推送前与原生测试默认使用；同语言不重复推送，失败只记日志不抛错。`MenuBarSnapshot` 的 25 个顶层键契约不变。切换过渡期冻结标签（`正在连接…` / `录音状态待确认`）同时匹配当前表与上一张表；`MenuBarPopoverController` 的 `force` 刷新绕过 context 相等早退并重测高度；`alertTimeFormatter` 随语言更新；原生 `LoginItemService` 只报 ASCII 原因码（`requiresApproval` / `notInApplications` / `invalidSignature` / `operationFailed` / `unavailable`；macOS 14+ 部署目标下旧版 `macos12` 原因码已移除），由 Dart 负责文案并保留兼容 `detail`。
- **非 widget 层的 S / M / E 规则**：
  - **S（结构化状态投影）**：状态对象只存枚举与参数，不存文案；文案是读取时投影的纯函数（可选 `AppLocalizations? l10n` 参数缺省 `AppL10n.current`）。例如 `BridgeHealth.reason` / `nextStep` / `label` / `axisSummary`、`LoginItemState.label` / `localizedDetail`、`AudioProfile.label` / `description`、`AsrMode` / `AsrApiProtocol` 标签、`recording_presentation.dart` 的展示函数与 `SystemNotifications` 的提醒文案表。
  - **M（控制器状态字段）**：`RecorderController.statusMessage` / `errorMessage` 的来源是 `UserMessage`（目录 `M` 与 `StatusKind`），对外仍是同名同类型的 getter / setter，直接赋值的哨兵字符串保持兼容；`retranslate()` 只重投这两个字符串并通知一次，不触碰设备、录音、播放或导出状态；控制流读 `statusKind` 而不是比较中文文案。
  - **E（一次性结果与异常）**：产生时用 `AppL10n.current` 定语言，之后不重投（SnackBar、已完成结果、历史提醒条目保留产生时的语言）。面向用户的异常抛 `UserFacingException(UserMessage)`，`BleError` / `WifiExportStateError` 携带与语言无关的 kind；`bleErrorText` / `wifiExportErrorText` 在英文模式下对未类型化字符串 fail-closed 为通用错误，中文模式保留既有兼容路径。
- **逻辑令牌去字符串化**：控制流不再依赖中文子串匹配。实时流进度节流使用显式 `messageKey`（生产构造点传入 `RealtimeStreamState.progressMessageKey`，旧式中文前缀构造只保留兼容路径）；播放 / 列表 / 录音状态判定读 `StatusKind`；批量重命名失败类型读 `BatchRenameFailureKind`；完整性校验提示读进度快照的 `verifyingIntegrity` 布尔；连接引导的电池图标读 `BatteryPack` 枚举；批量重命名模板令牌改为稳定 id，解析同时接受中文名与英文别名（`{original}` / `{date}` / `{time}` / `{seq}` / `{seq:N}`），显示使用本地化标签。
- **原生与系统资源**：运行期可见的菜单栏 / popover / 解绑弹窗文案走上述 `updateLocalization` 旁路表，登录项状态文案由 Dart 按原生原因码渲染并在语言切换后重新读取，两者均随应用内「语言」设置即时切换。`MainMenu.xib`（Base 为英文源）与 `Info.plist` 权限说明走 macOS 标准 `.lproj` 本地化：`zh-Hans.lproj/MainMenu.strings`（覆盖 xib 每个带标题元素，共 64 项）、`zh-Hans.lproj/InfoPlist.strings`（四条权限说明）、`en.lproj/InfoPlist.strings`；`CFBundleLocalizations` 为 `en` 与 `zh-Hans`。系统资源在启动时按系统语言选定，**不跟随应用内「语言」设置**：应用内强制 English 而系统为简体中文时主菜单仍是中文，权限弹窗语言同样只随系统；这是已知限制。
- **禁译清单**：任何语言下原样保留——产品与设备身份 `D3200 Bridge`、`soundcore Work`、`D3200Mic.driver`、`D3200`、`soundcore`；第三方名称 `Typeless`、`Auto-detect`、`Finder`、`OpenAI`；技术单位与缩写 `WAV`、`Opus`、`Ogg`、`BLE`、`PCM16`、`48 kHz`、`RMS`、`dBFS`、`dBm`、`KB/MB/GB`、`SSID`、`API Key`（不得写 `ApiKey`）、`/inference`、`/v1`；文件名与路径 `.opus`、`.wav`、`.opus.bin`、`.part`、`.incomplete`、`Documents/AnkerRecorder/exports`、`Library/Logs/soundcore-bridge.log`；端口与地址 `17890`、`http://127.0.0.1:8390`、`http://127.0.0.1:8080`；`app_settings.json` 与 `asr_settings.json` 全部键及 store 文件名；通道名、方法名、`MenuBarSnapshot` 25 键、`AppNotificationKind.name`、`LoginItemStatus` 线上串、`AudioProfile.id`、`AsrMode.wireName`、`AsrApiProtocol.wireName` 等线协议值；helper stderr 标记（`pcm2blackhole ready:`、`device not found:`、`[Bridge] connected to` 等）；全部 `ValueKey`；数字格式 `mm:ss`、`h:mm:ss`、`yyyy-MM-dd`、`HH:mm`。日志（`debugPrint` / `NSLog` / `logAppError`）、诊断包里的原始日志、helper stderr、线协议值与配置键不翻译。
- **文案与校验规则**：中文 ARB 值与被替换的原字面量逐字节一致；英文值不得含 CJK 与全角标点（仅 `settingsLanguageTitle` 的 `语言 / Language` 与 `settingsLanguageZh` 的 `简体中文` 两个白名单键），一律使用弯引号 `’` 而非直引号 `'`，不得含禁用 token（本地运行时、模型名或 `ApiKey` 等）；含禁译标识符的中文键，其英文值必须保留同一标识符。`lib/l10n/` 之外的 `lib/**/*.dart` 不得新增中文字符串字面量，源码卫生门禁只白名单既有固定项（如 BLE 广播名匹配的 `'录音'` 与诊断脱敏正则）；原生 Swift 的中文字面量只允许留在 `MenuBarStrings.zh`、`LoginItemMessage`、登录项兼容 `detail`（含错误模板）与冻结标签。测试覆盖：`test/l10n/`（语言解析、设置持久化与切换、ARB 键集 / 占位符 / CJK / 引号 / 禁用 token、生成代码、长度预算）、`test/ui/` 的英文界面用例、`test/tooling/` 的 `native_l10n_source_test.dart`、`menu_bar_localization_test.dart`、`menu_bar_xib_strings_test.dart` 与源码卫生门禁，以及原生 `RunnerTests` 的 `MenuBarLocalizationTests` 与 bundle 本地化资源断言；原生语言切换用例需要 GUI 会话，不进 CI，真机界面验收前不得记为已验证（门禁细节见 [contributing/verification.md](contributing/verification.md)）。

## 发布资产与签名

- **版本与流程**：当前源码 `1.7.1+19` 准备发布 **`v1.7.1`**（arm64 / macOS 14.0+，取代未发布的冻结 tag `v1.7.0`）；此前最新已发布版本 **`v1.6.0`**（`1.6.0+17`，提交 `42d5f6eb`，2026-12-25 发布为 Latest；`macOS CI` Run `51642907425`、`release.yml` Run `51644923528` 均全绿，14/14 资产）；legacy `v1.3.0` 为 universal / macOS 12.0+。二进制资产统一由 `.github/workflows/release.yml` 从冻结 tag/SHA 构建并上传至 Draft（`build` job 只读构建，`upload-draft` job 复验后写入 Draft，绝不自动发布），由维护者人工复核后手动 Publish，步骤见 [RELEASING.md](RELEASING.md)。
- **资产集**：每个 Release 精确包含 13 个被校验文件加 `SHA256SUMS.txt` 自身，共 14 个资产：`D3200Bridge-Installer.pkg`、`D3200Mic-Driver.pkg`、`INSTALL-NOTES.txt`、`uninstall.sh`、`build-manifest.txt`、`LICENSE`、`NOTICE`、`THIRD-PARTY.md`、`LICENSES.tar.gz`、`D3200Bridge-<version>-source.tar.gz`（`v1.7.1` 为 `D3200Bridge-1.7.1-source.tar.gz`）、`SOURCE-SHA.txt`、`RELEASE-INFO.txt`、`RELEASE-NOTES.md` 与 `SHA256SUMS.txt`。
- **校验**：`SHA256SUMS.txt` 精确覆盖除自身外的 13 个资产。必须把本 Release 的全部 14 个资产（13 个被校验文件 + `SHA256SUMS.txt` 本身）下载到同一目录后执行 `shasum -a 256 -c SHA256SUMS.txt`，全部 `OK` 才继续；任何 FAIL（含缺失文件）都不要安装。只校验部分已下载文件必须用 `shasum -a 256 -c --ignore-missing SHA256SUMS.txt`，它只证明已下载文件未损坏，不证明资产集或 Release 完整。
- **源码归档与许可材料**：`D3200Bridge-<version>-source.tar.gz` 由冻结提交的 `git archive` 生成，只含 `D3200Bridge-<version>/` 前缀下的公开文件（无 `dist/`、私有路径或构建产物），并与 `LICENSE`、`NOTICE`、`THIRD-PARTY.md`、`LICENSES.tar.gz` 同 Release 发布；`LICENSES.tar.gz` 只含 `LICENSES/`。`SOURCE-SHA.txt` / `RELEASE-INFO.txt` 记录冻结源提交与版本/构建号，`build-manifest.txt` 记录驱动 SHA-256 与 App 标记。
- **签名事实**：App 与驱动为 **ad-hoc 签名**，`D3200Bridge-Installer.pkg` / `D3200Mic-Driver.pkg` **未签名、未公证**，没有 Apple Developer ID、证书或 notarization 步骤，工作流不持有任何签名 secret；文档与 Release notes 不得把它描述为签名或公证过的构建。Gatekeeper 放行方式见 [INSTALL.md](../INSTALL.md)（右键打开或「仍要打开」），不要关闭 SIP 或 Gatekeeper。
- **工作流加固**：release/CI 的 actions 固定到完整 commit SHA，`flutter pub get` 使用 `--enforce-lockfile`，artifact 上传设置 `overwrite: true`；macOS job 使用编号 runner `macos-26`（arm64；所有步骤使用镜像默认 Xcode 26.6，不覆盖 `DEVELOPER_DIR`、不调用 `xcode-select`；不使用 `macos-latest`，也不使用最高只有 Xcode 26.3 / Swift 6.2.4 的 `macos-15`），Swift MLX helper 的构建与离线测试步骤在开头运行只读工具链守卫，要求 Xcode ≥ 26.4 与 Swift ≥ 6.3（`swift-tools-version: 6.3`）。`release-assets.sh` 还校验 `SOURCE-SHA.txt`、`RELEASE-INFO.txt`、`build-manifest.txt`（`pcm2text_source=mlx-swift`、`pcm2text_mlx=mlx-swift 0.33.1 / mlx-audio-swift v0.2.2`、无已移除的 `pcm2text_backend_mode`）、源码归档前缀与 commit id、`LICENSES.tar.gz` 仅含 `LICENSES/`、目录无多余/缺失文件或符号链接。
- **发布说明渲染**：`RELEASE-NOTES.md` 由 `packaging/ci/release-notes-template.md` 用固定占位符渲染，只使用既有占位符、不硬编码当前版本/tag/SHA；校验器要求正文包含未签名/未公证、Gatekeeper 放行、`SHA256SUMS.txt`、`SOURCE-SHA.txt`、`GPL-3.0-only` 与 `Corresponding Source`、全部软件依赖均采用 OSI 认可的开源许可、`pcm2text`、`MLX`、`safetensors`、`1.01–2.47 GB`、`arm64`、`macOS 14`、模型权重不含在 Release 中、真机验收边界与源码归档名等必备披露且无未替换占位符。
- **卸载脚本**：Release 随附的 `uninstall.sh` 与仓库 `packaging/uninstall.sh` 一样**强制要求 root**，未提权会直接退出；可用形式只有 `sudo bash uninstall.sh` 或 `chmod +x uninstall.sh && sudo ./uninstall.sh`（仓库内为 `sudo ./packaging/uninstall.sh`）。默认只删除当前驱动 `D3200Mic.driver`，`--legacy` 才按 bundle 文件名 + bundle ID 清理历史遗留驱动。
- **构建与运行**：构建机需 Apple Silicon + macOS 26.2+、Xcode ≥ 26.4（Swift ≥ 6.3）、Flutter 3.50.0 stable 与 CocoaPods（无需 CMake 或 Metal Toolchain）。最新 `v1.7.1` 与 `main` 目标机需 Apple Silicon + macOS 14.0+（legacy `v1.3.0` 为 universal / macOS 12.0+）。

## 许可边界

- **本项目自有代码与文档**：`bridge/`、`packaging/`、`examples/`、`engine/`、仓库文档，以及 `soundcore-manager/` 的本地修改与新增，采用 MIT，版权为 `Copyright (c) 2026 Lionelsy`；根 [LICENSE](../LICENSE) 是 MIT 全文加适用范围说明，[NOTICE](../NOTICE) 记录归因、图片权利与排除项；面向用户的完整披露见 [README.md](../README.md) 的许可与第三方内容一节。
- **上游 `soundcore-manager/`**：来自 `tacshi/Soundcore` 的上游代码保持 MIT，`Copyright (c) 2026 Rocky Shi` 原样保留在 [soundcore-manager/LICENSE](../soundcore-manager/LICENSE)；本地修改另见 `soundcore-manager/LICENSE.local`，不替换上游声明。
- **`blackhole-src/` 驱动许可**：该目录中可构建驱动的代码与构建文件——`BlackHole/` 下的 C 源码与 plist、Xcode 工程及其 workspace/scheme、`BlackHoleTests/`、`Installer/` 与 `Uninstaller/` 下的安装/卸载脚本——按 **GPL-3.0-only** 授权，带 GPLv3 §5(a) 修改声明；全文见 [blackhole-src/LICENSE](../blackhole-src/LICENSE)，修改声明见 [blackhole-src/NOTICE](../blackhole-src/NOTICE)。
- **上游文档与品牌素材**：`blackhole-src/` 中的上游 `CHANGELOG.md`、`VERSION`、`Installer/*.html`、`Images/`、`BlackHole.icns` 等文档与品牌素材**不由本项目重新许可**，权利归各自权利人；[blackhole-src/README.md](../blackhole-src/README.md) 是本项目重写的驱动说明，不是上游 README，按 MIT 授权，不属于「上游文档与品牌素材不重新许可」之列。
- **图片与品牌素材**：App 图标、App 内产品图、驱动图标 `D3200Mic.icns`、`blackhole-src/Images/` 中的 BlackHole 素材与 Apple 系统截图不在本项目的 MIT 或 GPL-3.0-only 授予范围内，权利归各自权利人；公开树原有 26 个第三方/品牌图片文件全部保留，`docs/images/workbench-placeholder.svg` 为本项目原创示意图、按 MIT 授权，不计入这 26 个文件，也不改动 NOTICE 的 26 文件声明。
- **GPLv3 §6 对应源码与同 Release 材料**：分发驱动二进制时，必须按 GPLv3 §6 在同一渠道提供对应源码或提供该条款允许的书面 offer；GitHub Release 流程会在同一 Release 随附固定 tag 源码归档 `D3200Bridge-<version>-source.tar.gz`、`LICENSE`、`NOTICE`、`THIRD-PARTY.md` 与 `LICENSES.tar.gz`。驱动 bundle 内同时携带 GPL 全文 `Contents/Resources/LICENSE` 与修改声明 `Contents/Resources/NOTICE`。
- **依赖许可**：当前依赖树中的全部软件依赖均采用 OSI 认可的开源许可，不含自定义许可、非商业许可或来源许可限制的组件。该句只陈述当前软件依赖树（`soundcore-manager/pubspec.lock`、`LICENSES/pub-dependencies.tsv` 与原生依赖 `LICENSES/native-dependencies.tsv`）；BLE 由 App 内原生 Swift 层直接使用系统框架 CoreBluetooth，不引入第三方 BLE 组件；本地转写 helper 的第三方依赖是 `engine/Package.resolved` 固定的 SwiftPM 传递依赖（`mlx-swift` 0.33.1、`mlx-audio-swift` v0.2.2、`swift-transformers`、`swift-huggingface`、`swift-jinja`、`swift-crypto`、`swift-asn1`、`swift-collections`、`swift-numerics`、`EventSource`、`yyjson`、`zstd`，许可 MIT / Apache-2.0 / BSD-3-Clause）与官方预编译 `Cmlx.xcframework`（内含 MLX / mlx-c、{fmt}、nlohmann/json、PocketFFT（MIT / BSD-3-Clause）与 metal-cpp（Apache-2.0）；`swift-crypto` 内的 BoringSSL 源码声明为 Apache-2.0（部分文件 ISC），macOS 构建中 `Crypto` 委托系统 CryptoKit、helper 未链接 BoringSSL 符号）；`swift-crypto` 内 vendored 的 XKCP 声明为 CC0（公有领域，不在 OSI 名单），未被链接进最终 helper（符号数为 0），不计入已链接依赖；随包分发的 `libswiftCompatibilitySpan.dylib` 是 Apple Swift 工具链的运行库兼容库，其许可文本随 `LICENSES/` 收录；Material Icons（CC BY 4.0 字体素材）、图片与品牌素材以及 `blackhole-src/` 中保留的上游文档与素材不在该句范围内。可选下载的 3 档 MLX safetensors 模型目录权重（Apache-2.0 / MIT）不进入仓库、不随仓库捆绑、也不计入依赖树，详见 [THIRD-PARTY.md](../THIRD-PARTY.md) 第 6.1 与 7.1 节。完整清单见 [THIRD-PARTY.md](../THIRD-PARTY.md) 与 [LICENSES/](../LICENSES/)。
- **其余第三方组件与声明**：libopus 1.4（BSD-3-Clause）、Flutter / Dart SDK（BSD-3-Clause）、Material Icons（Google，CC BY 4.0，署名与许可链接见 [NOTICE](../NOTICE)）、pointycastle（MIT，scrypt 子组件 Apache-2.0）等逐项清单与许可全文见 [THIRD-PARTY.md](../THIRD-PARTY.md) 与 [LICENSES/](../LICENSES/)；以上为事实与许可范围说明，不构成法律意见，对外分发前建议咨询律师。

## 验证边界

- **离线门禁不等于真机验收**：仓库的离线门禁（如 `packaging/verify.sh`）、单元测试、桥接 `--self-test`、发布资产校验与离线性能基准只证明代码逻辑与打包契约；它们不能证明设备音频链路、HAL 驱动或真实硬件时序，不能据此声称某项通过了真机验收。门禁分类、通过判定与记录格式见 [contributing/verification.md](contributing/verification.md)。
- **未验收硬件/端到端项**：BLE 配对/连接、设备按键录音、自动删除、Wi-Fi 导出/热点（含断点续传与一键连接/离开/恢复的真实热点行为，以及真机与跨 macOS 14 / 15 / 26 / 27 版本矩阵）、驱动安装/HAL 重载、CoreAudio 实际输出，以及部署机上的 30 分钟 soak；此外回读监听空闲休眠的唤醒时序、默认输入守卫在真实蓝牙耳机切换下的行为、主窗口可见性推送与提醒横幅在真实窗口下的表现等仍需真机确认。原生 CoreBluetooth BLE 层的 RunnerTests 与离线测试只用 `BleTestRadio`/`BleChannelFakeRadio`/`BleRecordingMessenger` 与 `FakeBleTransport` 覆盖状态机与通道契约，不触真实 `CBCentralManager`、蓝牙权限或硬件，不能替代上述真机验收。导出身份与版本、统一发布与冲突保留、Wi-Fi journal 的 `written`/`published` 恢复与 WAV 派生版本同样只由离线测试覆盖，不构成真机验收。未执行的项目必须记为 blocked / 未验证，不能写成通过或已经过硬件验收。
- **本地转写引擎与模型**：离线引擎测试与模型商店测试覆盖回环 token 鉴权、父进程 / 空闲退出、目录纯数据、多文件固定字节数 / SHA-256 校验、`.staging` 续传与原子目录提交、迁移清理与错误路径；真实 App 内的模型下载、沙箱内 helper 启动、真实 D3200 音频转写质量 / 速度 / 内存、长音频与 30 分钟 soak、自定义镜像、macOS 14 / 15 实机运行（含 `Cmlx.framework` 与 `libswiftCompatibilitySpan.dylib` 在真实 App bundle 内的签名与加载）尚未完成真机验收；模型下载依赖外部网络与公开源可用性，离线测试不能替代真机确认。
- **固件边界**：固件基线为 **04.92**，高于 04.92 基线未验证；固件 03.56+ 的绑定密钥认证**未实现**（上游后续改动不在本仓库），App 只在设备页、首次连接引导与连接/绑定失败提示中给出固件版本提示，只提示，不改变绑定与录音行为。协议来自社区逆向，固件升级后可能失效。
- **Soak 与部署验收**：30 分钟 soak 属于部署机手动步骤（`bridge/soak-30m.sh`，含 300 s 漂移窗口与日志四态判定），不能在离线环境或 CI 中替代；部署步骤、看门狗人工验收与回滚见 [packaging/README.md](../packaging/README.md#部署机验收soak-与回滚)。本地测试通过不等于 GitHub Actions 已实跑，未实际运行的 workflow 不得记为 PASS。
- **已知限制**：仅 macOS（无 Windows / Linux 实现）；`127.0.0.1:17890` 回环无鉴权；端到端约 1–1.5 s 固有延迟；`BlackHole2ch.driver` 可与本项目驱动共存，但系统输入与 Typeless 不要选错设备，也不要建聚合设备；仓库不包含厂商固件、厂商私钥或官方 App 代码；不要与官方 BlackHole 混用输入选择；本地转写 helper 的随机 token 经 stdin 管道以 `--token-stdin` 传递，不出现在进程参数中，但同一用户的其他进程仍可能读取该 helper 的 stdin 或内存，威胁模型仍按单用户 Mac。

## 术语

| 术语 | 含义 |
|---|---|
| 蓝牙设备 | 录音豆 D3200 本身，BLE 广播名 `soundcore Work`；App 靠它发现并连接。 |
| 虚拟麦克风 | `D3200Mic.driver`（bundle ID `io.github.lionelsy.d3200mic.driver`）提供的 HAL 音频设备，显示名同样是 `soundcore Work`，与蓝牙设备同名不同对象。 |
| PcmTap | App 内的本机回环 TCP 广播（`127.0.0.1:17890`），输出 48 kHz / PCM16 LE / 单声道实时 PCM；无鉴权，仅设备录音时有数据。 |
| 桥接 / helper | `pcm2blackhole` 进程：由 App 启动监督，把 PcmTap 的 PCM 经声场 DSP、队列闭环控制写入虚拟麦克风。 |
| 三轴健康 | 桥接健康的三条独立证据：engine（`pcm2blackhole ready:`）、TCP（`[Bridge] connected to`）、readback（`[Bridge] monitor listening on`）；全 up 为「正常」，回读有意休眠为「正常（空闲）」。 |
| 回读监听空闲休眠 | 可选行为（App 配置 `monitorSleepWhenIdle` 默认开，独立 helper 默认关闭）：空闲 20 s 后释放回读监听引擎，来音频时重建唤醒。 |
| 声场模式 | 桥接在虚拟麦克风输出前应用的软件 DSP 四档：`far` 远端、`shirt` 衣领、`close` 贴嘴、`off` 原声；只影响虚拟麦克风输出。 |
| ASR | 可选的实时 / 本地录音转写客户端功能：多服务配置中心（`asr_profiles.json`）连接用户配置的本地或云端服务（OpenAI 兼容、原生 `/inference` 与火山 / 讯飞云端 provider 适配器），本地引擎 profile（`p_local_engine`）按需启动 `pcm2text`；除内置本地 helper `pcm2text` 外，仓库与安装包不内置云端 ASR 服务端或模型权重，可选示例见 `examples/asr-shims/`。 |
| 本地转写引擎 / pcm2text | App 内置的可选转写 helper（`Contents/Resources/pcm2text`，Swift MLX，arm64 / macOS 14.0+，随包 `Contents/Resources/pcm2text-libs/{Cmlx.framework,libswiftCompatibilitySpan.dylib}`，由 `TranscriptionEngineService` 监督），只监听回环动态端口、每次启动随机 token 鉴权；helper 自身源码无出站网络调用，传递 SwiftPM 依赖仍链接 Hub 客户端，当前 3 档模型目录经静态审查与离线预检仅走本地目录加载（断网真实权重实测待做）；模型权重由用户按需下载 3 档 `mlx-community` MLX safetensors 模型目录到 App 沙箱容器，按逐文件固定字节数 / SHA-256 校验并整体提交。 |
| SoftAP | 录音豆自己开的 Wi-Fi 热点，用于 Wi-Fi 批量导出；凭证由 App 用本地毫秒时间戳生成（`WiFi-{ms}` / `{ms}`），不是设备派生。 |
| take | 设备端的一次录音文件及其归属/身份/完整性元数据；同一 `fileId` 可对应多次 take，自动删除与导出追加都按 take 身份判定。 |
| 旧驱动 / legacy | 历史遗留的旧 HAL 驱动 bundle，仅按 bundle 文件名 + `CFBundleIdentifier` 两对判定（不按显示名、`CFBundleName` 或 UID）；清理见迁移文档。 |

## 关键源码索引

以下路径均相对仓库根，复核时以符号名/常量名定位（行号会随提交漂移）；子目录入口见 [bridge/README.md](../bridge/README.md)、[soundcore-manager/README.md](../soundcore-manager/README.md)、[packaging/README.md](../packaging/README.md) 与 [blackhole-src/README.md](../blackhole-src/README.md)。

| 文件 | 作用 |
|---|---|
| [bridge/main.swift](../bridge/main.swift) | 命令行参数、按 HAL 插件 ID 选设备、队列闭环与重启、readback watchdog、健康日志行 |
| [bridge/BridgePolicy.swift](../bridge/BridgePolicy.swift) | 纯决策：队列/重启策略、渲染队列记账、no-hear 门控、空闲休眠/预卷状态机、队列日志门、DSP facade、profile 目录监听与 `readProfileFile` |
| [bridge/BridgeSelfTest.swift](../bridge/BridgeSelfTest.swift) | `--self-test` 的离线自检断言（队列、休眠、预卷、DSP facade 等纯决策路径） |
| [bridge/DriftResampler.swift](../bridge/DriftResampler.swift) | PCM16 单声道流式线性插值重采样与 `step` 夹紧 |
| [bridge/AudioProcessor.swift](../bridge/AudioProcessor.swift) | 四档声场 DSP 参数、慢 AGC、expander 与 2 ms 前瞻限幅 |
| [soundcore-manager/lib/audio/pcm_tap.dart](../soundcore-manager/lib/audio/pcm_tap.dart) | `127.0.0.1:17890` 回环广播、慢客户端断开与监听生命周期 |
| [soundcore-manager/lib/l10n/app_l10n.dart](../soundcore-manager/lib/l10n/app_l10n.dart) | `AppLocale`、`AppLocaleResolver`、`AppL10n` 与 `context.l10n` 取词口 |
| [soundcore-manager/lib/l10n/app_messages.dart](../soundcore-manager/lib/l10n/app_messages.dart) | `UserMessage`、`StatusKind`、规范消息目录 `M` 与 `UserFacingException` |
| [soundcore-manager/lib/l10n/menu_bar_localization.dart](../soundcore-manager/lib/l10n/menu_bar_localization.dart) | 原生菜单栏文案表 `MenuBarLocalization.payload` 与 `updateLocalization` 推送 |
| [soundcore-manager/macos/Runner/MenuBar/MenuBarStrings.swift](../soundcore-manager/macos/Runner/MenuBar/MenuBarStrings.swift) | 原生菜单栏文案表结构与内置中文默认表 |
| [soundcore-manager/lib/ble/transport/ble_transport.dart](../soundcore-manager/lib/ble/transport/ble_transport.dart) | Dart BLE 端口 `BleTransport` 与设备/服务/特征接口（测试注入 `FakeBleTransport`） |
| [soundcore-manager/lib/ble/transport/method_channel_ble_transport.dart](../soundcore-manager/lib/ble/transport/method_channel_ble_transport.dart) | 生产 BLE 传输：`soundcore/ble` 与 `soundcore/ble/notifications` 编解码、状态镜像与 `scan_id` 过滤 |
| [soundcore-manager/macos/Runner/Ble/BleChannel.swift](../soundcore-manager/macos/Runner/Ble/BleChannel.swift) | 原生 BLE 通道胶水：两通道注册、按需创建、主线程投递与通知合批 |
| [soundcore-manager/macos/Runner/Ble/BleCentralService.swift](../soundcore-manager/macos/Runner/Ble/BleCentralService.swift) | 原生 BLE 状态机（不 import CoreBluetooth，经 `BleRadio` 端口驱动） |
| [soundcore-manager/macos/Runner/Ble/CoreBluetoothRadio.swift](../soundcore-manager/macos/Runner/Ble/CoreBluetoothRadio.swift) | `BleRadio` 实现：`CBCentralManager`/`CBPeripheral`、UUID 展开与状态恢复处理 |
| [soundcore-manager/lib/platform/bridge_service.dart](../soundcore-manager/lib/platform/bridge_service.dart) | helper 启动参数、退避重启、日志写入与 1 MB 轮转、profile 文件原子写 |
| [soundcore-manager/lib/platform/transcription_engine_service.dart](../soundcore-manager/lib/platform/transcription_engine_service.dart) | 本地转写 helper 监督：启动参数（`--parent-pid` / `--port 0` / 随机 token 经 `--token-stdin` stdin 管道）、回环端点、stderr 标记解析、空闲 / 退出与停止 |
| [soundcore-manager/lib/platform/transcription_model_catalog.dart](../soundcore-manager/lib/platform/transcription_model_catalog.dart) | 本地模型纯数据目录：3 档 OSI 许可的 `mlx-community` 多文件模型、固定修订 / 逐文件字节数与 SHA-256 / 许可、下载来源 |
| [soundcore-manager/lib/platform/transcription_model_store.dart](../soundcore-manager/lib/platform/transcription_model_store.dart) | 多文件模型下载、`.staging` 续传与原子目录提交、逐文件字节数 / SHA-256 校验、`manifest.json`、迁移清理与删除 |
| [soundcore-manager/lib/platform/model_transfer.dart](../soundcore-manager/lib/platform/model_transfer.dart) | 原生 `soundcore/modelTransfer` 通道封装（可用空间查询、系统代理、防休眠活动），不直接做文件或进程 I/O |
| [soundcore-manager/lib/platform/app_paths.dart](../soundcore-manager/lib/platform/app_paths.dart) | App 容器目录与文件路径的唯一所有者（含 `transcription-models/`） |
| [soundcore-manager/lib/platform/bridge_health.dart](../soundcore-manager/lib/platform/bridge_health.dart) | 三轴健康解析、失败原因保留、`正常`/`正常（空闲）` 标签与 `endToEndReady` |
| [soundcore-manager/lib/state/app_settings_store.dart](../soundcore-manager/lib/state/app_settings_store.dart) | 配置默认值、损坏文件 fail-closed、`.corrupt.bak`/`.legacy.bak` 与单键原子更新 |
| [soundcore-manager/lib/state/device_delete_policy.dart](../soundcore-manager/lib/state/device_delete_policy.dart) | 自动删除归属、本地完整性与 manifest 精确匹配的纯决策 |
| [soundcore-manager/lib/audio/audio_profile.dart](../soundcore-manager/lib/audio/audio_profile.dart) | 四档声场 id/中文标签/说明与试音推荐规则 |
| [soundcore-manager/lib/state/take_identity_store.dart](../soundcore-manager/lib/state/take_identity_store.dart) | take 身份 journal 的原子写、`.bak` 与损坏 fail-closed |
| [soundcore-manager/lib/state/export_provenance.dart](../soundcore-manager/lib/state/export_provenance.dart) | 导出身份/版本索引：`identity`、`sourceVersion` / `sourceBytes`、来源录音机与文件指纹的原子持久化、`.bak` 恢复与损坏文件移开自愈 |
| [soundcore-manager/lib/state/local_export_publish.dart](../soundcore-manager/lib/state/local_export_publish.dart) | BLE / Wi-Fi 共用的导出发布入口：暂存校验、目标分类、冲突旧字节与同名 `.wav` 隔离到 `.quarantine/`、同步提交守卫与 provenance 记录 |
| [soundcore-manager/lib/platform/audio_input_service.dart](../soundcore-manager/lib/platform/audio_input_service.dart) | 默认输入三态模型、自动还原开关缓存与暂停提醒入口 |
| [soundcore-manager/lib/state/recorder_controller.dart](../soundcore-manager/lib/state/recorder_controller.dart) | 录音状态机、实时解码与 PcmTap 镜像、take 身份、自动删除编排与新体验层状态 |
| [soundcore-manager/lib/wifi/wifi_export_digest.dart](../soundcore-manager/lib/wifi/wifi_export_digest.dart) | Wi-Fi journal 的 128-bit 全内容摘要（32 位小写十六进制），用于 `written` / `published` 恢复校验 |
| [soundcore-manager/lib/wifi/wifi_export_service.dart](../soundcore-manager/lib/wifi/wifi_export_service.dart) | SoftAP `1A05` 凭证生成、WebSocket 传输、`.part` 暂存与经统一发布入口提交、`written`/`published` journal 与一键热点编排（离开/恢复/attention） |
| [soundcore-manager/lib/platform/wifi_network_service.dart](../soundcore-manager/lib/platform/wifi_network_service.dart) | `soundcore/wifi` 通道能力 v2、加入准入、离开过程 L、恢复过程 R 与会话 journal 原子存取（不新增后台看护进程） |
| [soundcore-manager/lib/platform/asr_secret_store.dart](../soundcore-manager/lib/platform/asr_secret_store.dart) | ASR Keychain 新 service、0600 文件 fallback 与密钥后端选择 |
| [soundcore-manager/lib/platform/asr_secret_bundle_store.dart](../soundcore-manager/lib/platform/asr_secret_bundle_store.dart) | 逐 profile 凭据 bundle 的 Keychain / 0600 文件存储与 `exists` 查询 |
| [soundcore-manager/lib/platform/asr_profile.dart](../soundcore-manager/lib/platform/asr_profile.dart) | 多服务 profile 模型、provider id、schema 2 文档与 `secretRef` 作用域校验 |
| [soundcore-manager/lib/state/asr_profile_store.dart](../soundcore-manager/lib/state/asr_profile_store.dart) | `asr_profiles.json` 原子存取、损坏/unsupported fail-closed 与只读 legacy 迁移 |
| [soundcore-manager/lib/state/asr_profile_transaction.dart](../soundcore-manager/lib/state/asr_profile_transaction.dart) | profile 保存 / 清凭据 / 删除的日志事务与崩溃恢复 |
| [soundcore-manager/lib/platform/asr_provider_adapter.dart](../soundcore-manager/lib/platform/asr_provider_adapter.dart) | provider 适配器协议、能力、错误分类与错误键 |
| [soundcore-manager/lib/platform/asr_provider_registry.dart](../soundcore-manager/lib/platform/asr_provider_registry.dart) | 内置 provider 适配器注册表 |
| [soundcore-manager/lib/platform/transcription_provider_catalog.dart](../soundcore-manager/lib/platform/transcription_provider_catalog.dart) | 13 条服务预设（本地 / 自定义 / 云端）与隐私政策链接 |
| [soundcore-manager/lib/platform/asr_config.dart](../soundcore-manager/lib/platform/asr_config.dart) | 旧版 ASR 协议（`openai` / `inference`）、模式、端点推导与 legacy 设置 JSON 模型 |
| [soundcore-manager/lib/platform/asr_transport.dart](../soundcore-manager/lib/platform/asr_transport.dart) | ASR HTTP/WS 客户端：批量上传、原生 `/inference`、超时/取消/鉴权分类 |
| [soundcore-manager/lib/platform/asr_service/adapters/](../soundcore-manager/lib/platform/asr_service/adapters/) | 内置 provider adapter 实现（OpenAI 兼容、原生 `/inference` 与云端流式/批量协议） |
| [soundcore-manager/lib/platform/asr_service/profile_local_engine.dart](../soundcore-manager/lib/platform/asr_service/profile_local_engine.dart) | 本地引擎 profile 解析：`p_local_engine` 选项、就绪模型查询、内存 token 注入与不落盘剥离 |
| [examples/asr-shims/mlx_whisper_shim.py](../examples/asr-shims/mlx_whisper_shim.py) | 可选示例：mlx-whisper 的 OpenAI 兼容本地 shim（不随安装包打包） |
| [engine/README.md](../engine/README.md) | `pcm2text`（Swift MLX）接口、鉴权、生命周期标记、模型家族、VAD 分段、分发/构建与离线测试说明 |
| [blackhole-src/BlackHole/BlackHole.c](../blackhole-src/BlackHole/BlackHole.c) | 驱动名/插件 ID、Float32 双声道 ring、输入输出控制解耦、默认输出 scope 关闭 |
| [packaging/product.env](../packaging/product.env) | App/驱动/安装包/旧驱动身份变量 |
| [soundcore-manager/lib/state/hotword_store.dart](../soundcore-manager/lib/state/hotword_store.dart) | `hotwords.json` 热词词典持久化与 2048 字节 UTF-8 预算合成 |
| [soundcore-manager/lib/state/hotword_csv.dart](../soundcore-manager/lib/state/hotword_csv.dart) | RFC-4180 / UTF-8 BOM CSV 导入导出与模板生成 |
| [soundcore-manager/lib/state/transcript_store.dart](../soundcore-manager/lib/state/transcript_store.dart) | 文字稿与可选 `TranscriptSegment` 时间戳分段兼容持久化 |
| [soundcore-manager/lib/theme/app_theme.dart](../soundcore-manager/lib/theme/app_theme.dart) | `ThemeExtension<AppThemeColors>` Apple macOS 中性浅色与深色 Aqua 语义主题 |
| [packaging/ci/release-assets.sh](../packaging/ci/release-assets.sh) | Release 精确资产集 staging 与 verify |
