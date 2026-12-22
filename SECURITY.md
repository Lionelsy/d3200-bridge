# 安全策略（Security Policy）

> **非官方声明**：本项目是第三方、非官方项目，与 Anker Innovations、soundcore
> 及字节跳动 / 飞书（Lark）没有隶属、赞助、授权或背书关系；「Anker」「soundcore」「飞书」
> 等名称与商标归各自权利人所有。项目是社区驱动的本地互操作工具，由个人维护、按原样提供
> （AS IS），不承诺安全响应时限或修复时间。

## 支持的版本

| 版本 | 支持状态 |
|---|---|
| `1.3.x`（当前源码 `1.3.0+14`，`soundcore-manager/pubspec.yaml` 的 `version`） | 接收安全修复 |
| 更早的版本 | 不提供安全修复，请先升级 |

本文件只描述当前状态，不构成对未来版本的承诺。

## 如何报告

1. **不要开公开 Issue。** 公开讨论会让所有使用者暴露在风险中。
2. **通过 GitHub Security Advisories 私下报告：**
   <https://github.com/lionelsy/d3200-bridge/security/advisories/new>
   （仓库的 Security → Report a vulnerability）。不要在公开 Issue 或讨论区披露细节。
3. 如果该渠道暂时不可用，请先保留一份脱敏后的最小复现，等渠道恢复后再提交；不要为了
   “先报出去”而公开漏洞细节。

报告里请包含：

- 受影响的版本/commit 与 macOS 版本、芯片架构；
- 复现步骤或最小 PoC；
- 影响判断（能读到什么、能改什么、需要什么前提）；
- **脱敏后的**日志或截图。

维护者会在方便时尽快查看，但不承诺具体时限，也不承诺一定修复。

## 日志与附件脱敏

提交任何日志前，请删除或替换：

- API Key、Bearer token、`Authorization` 头、Cookie、本地引擎的 `X-D3200-Token` 与随机 token；
- Wi-Fi 密码与 SSID（导出用的热点凭据由 App 用本地毫秒时间戳生成，不是设备派生，仍按凭据处理）；
- 设备序列号、MAC 地址、配对/解密材料（`keys.json` 等）；
- 含用户名的本机绝对路径（保留 `~/…` 形式即可）；
- 真实录音、导出文件与听写文本。需要复现时请用合成音频或占位字符串。

App 的桥接日志在沙箱容器的 `Library/Logs/soundcore-bridge.log`
（`soundcore-manager/lib/platform/bridge_service.dart` 的日志路径；超过 1 MB 时旧内容
轮转到同目录的 `soundcore-bridge.log.1`，提交日志时请把两份都按日志处理）。日志本身只写
状态行（profile、设备名/ID、采样率、队列毫秒、重启原因、TCP 端点、parent PID），不写
PCM 内容，但仍可能包含设备标识与路径。

## 已知设计限制（请知情）

以下行为是当前实现的已知取舍。它们不是“已在真机验证通过”的结论，而是代码事实；如要改变，
请按 [CONTRIBUTING.md](CONTRIBUTING.md) 提方案。

1. **`127.0.0.1:17890` 没有鉴权。** `RecorderController` 在 `main.dart` 中构造时就启动
   PcmTap（`soundcore-manager/lib/audio/pcm_tap.dart` 的 `defaultPort` 为 17890），监听只
   bind 回环（`pcm_tap.dart` 的 `InternetAddress.loopbackIPv4`）；也就是说 App 每次启动都会
   监听，与是否已连接设备无关。任何能连本机回环端口的进程在设备正在录音时都能收到实时
   PCM。威胁模型假设**单用户 Mac**；多用户或不可信本机进程环境下请自行隔离（例如单独的
   用户账户/虚拟机）。
2. **导出用 SoftAP 凭据可预测。** SSID 为 `WiFi-{毫秒时间戳}`、密码为同一时间戳，
   由 App 用本地毫秒时间戳生成（`soundcore-manager/lib/wifi/wifi_export_service.dart` 的
   `WiFi-$ms` 生成处），不是设备派生。它只用于近场导出，不是通用 Wi-Fi 安全边界；
   一键导出结束会自动通过 BLE 关闭设备热点并断开 Wi-Fi；若仍显示连接着设备热点，首页与
   录音库横幅会提供「再试一次」与「打开 Wi-Fi 设置」，菜单栏只显示错误文本。密码不写入
   会话 journal（`wifi_hotspot_session.json` 只保存目标 SSID、设备 IP、原网络类型/名称、阶段
   与开始时间）；导出服务日志只记录 SSID（不含密码），但 BLE 调试日志缓冲会记录含 `1A05`
   凭据的原始帧十六进制（Release 构建的 Dart `debugPrint` 为空操作，凭据又为每次导出唯一的
   毫秒时间戳，实际暴露有限）。回退路径会把凭据作为参数传给系统
   `/usr/sbin/networksetup -setairportnetwork`，同用户进程可能短暂看到该子进程参数，威胁模型
   仍按单用户 Mac。
3. **Wi-Fi 导出接受任意 TLS 证书。** 客户端对设备的自签名证书不做校验
   （`soundcore-manager/lib/wifi/wifi_export_service.dart` 中
   `badCertificateCallback` 恒返回 true）。请只在设备自建的 SoftAP 上使用导出功能，不要在
   公共网络或已被他人控制的热点上导出。
4. **App 以 ad-hoc 签名分发，未公证（not notarized）。** 仓库源码始终公开；GitHub Releases
   的预构建安装包由 GitHub Actions 从冻结 tag/SHA 构建（先上传 Draft，再由维护者人工
   发布），没有 Apple Developer ID，属于未签名、未公证的构建（App 与驱动为 ad-hoc 签名，
   pkg 未签名）。请只从官方仓库的 Release 下载，并先按 [INSTALL.md](INSTALL.md) 核对同一
   Release 的 `SHA256SUMS.txt`：把该 Release 的全部 14 个资产（13 个被校验文件 +
   `SHA256SUMS.txt` 本身）放在同一目录执行 `shasum -a 256 -c SHA256SUMS.txt`，全部 `OK`
   才继续，任何 `FAIL`（含缺失文件）都不要安装；只校验部分已下载文件时必须改用
   `shasum -a 256 -c --ignore-missing SHA256SUMS.txt`，它只证明已下载文件未损坏、不证明
   资产集或 Release 完整。也可按 [docs/install-from-source.md](docs/install-from-source.md)
   从源码自行构建；文档入口见 [docs/README.md](docs/README.md)。
   校验和只证明文件与清单一致，不能替代来源验证；不要关闭 SIP 或 Gatekeeper。
5. **本地转写 helper 的随机 token 经 stdin 管道传递。** `pcm2text` 每次启动由 App 生成新的
   256-bit 随机 token，只通过 `--token-stdin` 从 stdin 读取一行（随后关闭 stdin）传给
   helper，不出现在进程参数中；命令行 token 选项（如 `--token`）会被拒绝，token 至少
   32 个可打印 ASCII 字节。所有请求（含 `/health`）需携带 `X-D3200-Token`，缺失或错误
   返回 401。token 只存在于 App 进程内存与本次 helper 进程内存 / stdin 管道中，不写入
   配置文件、不写入日志；同一用户进程仍可能读取该 helper 的 stdin 或内存，威胁模型同样
   假设 **单用户 Mac**，不要在多用户或不可信本机进程环境下依赖该 token 作为隔离边界。
6. **Wi-Fi 一键导出不申请定位权限，也不修改 Wi-Fi 电源；不主动移除或编辑系统「已知网络」。**
   原生层以 CoreWLAN（`CWWiFiClient.shared().interface()`）为主读取能力、关联态并尝试加入
   设备热点，失败回退 `/usr/sbin/networksetup -setairportnetwork`；不使用
   NEHotspotConfiguration，不开启或关闭 Wi-Fi 电源，也不执行移除/编辑首选网络等需要管理员
   授权的操作（回退命令 `-setairportnetwork` 在真实 macOS 上是否改变系统已知网络记录尚未
   在真机验收，不能保证绝无副作用）。读不到 SSID 且关联态为未命名时，以设备子网探测区分：
   探针明确为假视为已离开且不调用 `disassociate()`，探针为真或无法判定才调用幂等
   `disassociate()`；关联态未知或读取失败按 fail-safe 尝试 `disassociate()`，恢复遇到未知
   或读取失败保留 journal 与记录、不做清空。一次性会话 journal 只有目标 SSID、设备 IP、原
   网络记录、阶段与开始时间，不含密码；热点扫描结果不写入日志，导出服务日志记录 SSID，BLE
   调试日志缓冲会记录含 `1A05` 凭据的原始帧十六进制（Release 下 Dart `debugPrint` 为空
   操作）。离开或恢复失败时保留 journal 并进入 attention 状态，由首页/录音库横幅的「再试
   一次」或手动处理；正常退出钩子在总预算内 best-effort 尝试一次快速断开（能力读取 400 ms
   超时或队列忙时可能不发送），异常退出后下次启动按 journal 恢复。该流程不新增后台看护进程
   或独立二进制。

## 可选的 ASR 功能

App 保留可选的 ASR（语音转写）功能代码，支持**内置本地引擎**（独立 Swift MLX helper
`pcm2text` + 用户按需下载的 5 档 OSI 开源模型目录）、本地 OpenAI 兼容 / 原生 `/inference`
服务与多家云端服务商适配器（火山引擎豆包流式、科大讯飞语音听写 / 录音文件 / 实时语音转写、
阿里云百炼实时 / 批量、Deepgram、ElevenLabs、Together 实时转写）；**除内置本地 helper
`pcm2text` 外，本仓库与安装包不内置云端 ASR 服务端或模型权重**（`*.safetensors`、`*.gguf`、
`*.bin`、`*.onnx` 等权重文件不入库、不随源码归档或安装包分发），本地引擎的 helper 是
`engine/` 下的 Swift MLX SwiftPM 包，构建后随 App 分发到 `Contents/Resources/pcm2text` 与
`Contents/Resources/pcm2text-libs/{Cmlx.framework, libswiftCompatibilitySpan.dylib}` 两个
arm64-only sidecar，模型权重只在用户明确操作时按清单逐文件下载并校验到 App 沙箱容器。
实时转写默认关闭，它不参与 `PcmTap → pcm2blackhole → soundcore Work` 麦克风链路。启用时
请注意：

- 多服务配置保存在 `asr_profiles.json`（schema 2），只存服务地址、模型、语言、选项与
  `secretRef` 引用，不写入明文凭据；旧版 `asr_settings.json` 只在首次加载时只读迁移一次，
  不删除或改写，迁移结果写入失败时当次只读展示并在下次启动重试。本地引擎 profile 的
  `options` 只持久化 `engine=pcm2text`、`modelId`、`idleTimeoutSeconds`、可选
  `mirrorUrl` 与可选 `context`（仅 Qwen3-ASR 生效）；运行时回环端点与随机 token 只存在
  内存副本，不写回配置、不写入日志。
- 每个服务的凭据按 profile 隔离保存在系统 Keychain（service
  `io.github.lionelsy.d3200bridge.asr`，account `profile.<profileId>`）；Keychain 不可用时
  回退到 App 容器内 0600 文件 `Library/Application Support/AnkerRecorder/asr_secrets/<profileId>.json`
  或内存。不要跨 profile 复制凭据，也不要把旧版只读迁移引用当作新服务凭据使用。
- **按需联网、无后台出站**：默认不下载模型权重，未启用本地引擎时不启动 `pcm2text`；只有
  用户在「设置 → 实时转写 → 本地引擎」主动点击下载 / 续传模型或启用本地引擎后才启动
  helper，模型下载只在你主动点击下载 / 续传时连接模型来源（或自定义镜像）。未开启实时转写
  且不点击测试、转写或「重新检查服务」时，App 不会向任何 ASR 服务发起请求，没有后台轮询或
  自动上传。只有用户主动发送测试音频、点击「重新检查服务」、对已保存录音发起转写、开启
  实时转写（触发一次探测）、在实时转写已开启时切换启用服务，或录音且实时转写开启时，音频
  才会发送到当前启用的 profile 所指向的服务；使用云端服务时音频会离开本机并受服务商条款
  与隐私政策约束，请先核对服务地址与对应隐私政策；使用本地引擎时音频只在本机回环传输，
  不离开本机。
- **内置本地引擎边界**：`pcm2text` 是单一 Swift MLX 引擎（固定版本 `mlx-swift` 0.33.1 /
  `mlx-audio-swift` v0.2.2 与官方预编译 `Cmlx.xcframework`），只绑定 IPv4 回环
  `127.0.0.1` 的动态端口（`--port 0`），拒绝非回环 `--host`；helper 自身源码不含出站网络
  调用（离线引擎测试会扫描源码中的出站网络原语），但传递 SwiftPM 依赖仍链接
  `Network.framework` 与 Hub 客户端（`HubApi`），不能据此断言发布二进制在任意输入下绝不出站。
  当前 5 档模型目录由静态审查与离线加载预检（含 Whisper 的本地 `tokenizer.json` 预检）限制为
  仅通过本地目录加载、不访问 Hugging Face hub；断网环境下的真实权重加载与转写尚未实测。每次启动
  生成 256-bit 随机 token（仅内存
  保存，经 stdin 管道以 `--token-stdin` 传给同机 helper，命令行 token 选项被拒绝，不出现在
  进程参数中），所有请求包括 `/health` 都要求 `X-D3200-Token`，缺失或错误在路由与读取请求体
  之前返回 401（不等待或读取未鉴权的请求体）；`--parent-pid` 父进程消失时自停，空闲 120 秒
  （可配置 30–1800 秒）自动退出，也可在设置页「立即释放」；停止时先 SIGTERM，等待 300 ms 后
  仍未退出才 SIGKILL。`--model` 必须是已校验的本地模型目录，helper 读取 `config.json` 的
  `model_type` 选择实现（`qwen3_asr` / `glmasr` / `cohere_asr_v2` / `whisper`），未知类型以
  `pcm2text failed {"reason":"unsupported-model-type"}` 退出；模型加载后记录
  `model-loaded`（`family` / `quant` / `source:"mlx"` / `context`）并用 1 秒静音做一次预热，
  预热失败以 `failed {"reason":"warmup-failed"}` 退出；Cohere Transcribe 2 仅接受 ISO 语言码
  （`ar de el en es fr it ja ko nl pl pt vi zh` 与 `auto`），非法值在 helper 内先返回 HTTP 400、
  绝不送入模型层；热词 / 上下文由 App 每次请求以 multipart `context` 随请求发送（UTF-8 上限 2048 字节，不进入启动参数或 `ps`，修改热词不重启 helper），仅 Qwen3-ASR 生效；
  Cohere / Whisper 的中文半角标点后处理可在请求中关闭。helper 不记录 token、音频或转写文本；
  请求体上限 256 MiB，连接 socket 为非阻塞并带请求头（未鉴权连接 1 秒）、请求体与响应写超时；
  HTTP 服务使用有界工作线程池（16 线程、队列 64，超载时拒绝新连接），推理由互斥量串行处理，
  因此慢连接 / 未鉴权请求不会无限占用或饿死正常请求，未读取的大响应也不会阻塞空闲退出或
  SIGTERM。helper 作为 App 子进程运行在 App 沙盒内；沙盒内 MLX Metal 推理仅在当前开发机
  （macOS 27.2）的离线探针与测试中验证，真实 App 内的模型下载、沙盒内 helper 启动与
  macOS 14/15 实机运行尚未验收。安全边界仍按**单用户 Mac**：同用户进程仍可能读取同一 helper
  的 stdin 或内存，本地转写也不提供对同用户恶意进程的隔离。
- **模型下载与校验**：模型目录是纯数据（5 档 `mlx-community/` 的 MLX safetensors 多文件
  目录：Cohere Transcribe 2.0 Nano 8-bit、Qwen3-ASR-0.6B 8-bit（默认）、Qwen3-ASR-1.7B
  8-bit、GLM-ASR-Nano-2512 4-bit、Whisper large-v3-turbo 8-bit；Apache-2.0 / MIT，体积约
  0.57–2.47 GB；每条固定到上游 commit 修订并逐文件固定相对路径、字节数与 SHA-256）；下载前
  检查可用空间不少于模型体积的 1.2 倍，逐文件先写到固定
  `<modelId>/.staging/<相对路径>.part`（逐文件最多重试 3 次；取消或瞬时失败保留暂存分片并上报已暂存字节，支持续传），完成后核对固定字节数与 SHA-256，
  再做目录结构校验（`config.json` 可解析且 `model_type` 在允许集合内并与目录家族一致、
  `model.safetensors` 或其分片索引中的每个分片存在、家族必需文件齐全、Cohere 的
  `alignment_tokenizer/` 存在），全部通过后原子 `rename` 为 `model/` 目录并写入 schema 2 /
  catalogVersion 2 的 `manifest.json`；取消、磁盘或瞬时网络失败保留已提交的
  `model/` 与已校验暂存分片，仅在字节数、Content-Length、SHA-256、非法 206 范围或结构校验不符时
  丢弃对应 `.part` 或暂存目录；`model/` 缺失时先从 `.trash/` 恢复再清理；响应头超时 30 秒、
  响应体空闲超时 30 秒，续传前按剩余字节 × 1.2 检查磁盘空间；下载相对路径按段校验并拒绝
  `..`、绝对路径、空段与反斜杠；自定义镜像为根 URL、拒绝包含 userinfo 的 URL，仍按目录中
  固定的逐文件 SHA-256 校验，不因镜像来源放宽校验；模型写入 App 沙箱容器
  `Library/Application Support/AnkerRecorder/transcription-models/<modelId>/model/<相对路径>`，
  旧版单文件清单在启动刷新时迁移清理。模型权重来自公开源，本项目未对权重做独立法律核验，
  也不对权重再许可；模型文件只按固定校验和与结构校验，不承诺对恶意构造模型的内容安全审计，
  请只从你信任的目录来源 / 镜像下载。
- 除内置本地 helper `pcm2text` 外，仓库与安装包不含云端 ASR 服务端或模型权重；`examples/asr-shims/` 只提供不随安装包打包的
  可选示例（按项目 MIT 许可），其中 `mlx_whisper_shim.py` 仅使用 Python 3 标准库并在转写时
  惰性调用你自行安装的第三方运行时，不内置模型、权重或运行时。如需启用，请自行部署服务，
  并逐项核对所用依赖与模型权重的许可与安全边界。
- 外部服务由使用者自行配置监听地址、鉴权与 TLS；**不要**把未加鉴权的明文服务暴露到公网或
  不可信局域网。`examples/asr-shims/mlx_whisper_shim.py` 默认无鉴权且只绑定
  `127.0.0.1:8390`。
- ASR 的 API Key / Access Token / APISecret 等凭据不要写进命令行参数（会出现在同机其他
  用户的 `ps` 输出里）或提交到仓库；用 App 内的 profile 凭据存储或环境变量。日志与错误
  信息会对常见凭据形式脱敏，但脱敏不能替代人工检查，公开前请再次核对。本地引擎的随机
  token 由 App 生成并经 stdin 管道以 `--token-stdin` 传给同机 helper，不出现在进程参数中，但不能当作跨用户隔离凭据。
- 云端适配器只通过本地假服务完成离线契约测试，未使用真实服务账号或真实网络做端到端
  验证；服务商接口、模型可用性、配额与计费以官方为准。本地引擎的 Swift 离线测试覆盖
  回环鉴权、父进程 / 空闲退出、协议与生命周期及模型配置，模型存储测试覆盖逐文件校验与
  错误路径，但当前开发与离线验证环境为 macOS 27.2（Apple Silicon），**离线测试通过不等于
  macOS 14/15 实机运行或真实 D3200 音频已验证**：真实 App 内的 5 档模型下载与校验、沙盒内
  helper 启动、真实语音转写质量 / 速度 / 内存、长音频与 30 分钟 soak、自定义镜像、真实
  D3200 音频与 macOS 14 / 15 实机运行均尚未完成真机验收，离线测试不能替代真机确认。

## 构建与供应链

- 驱动从 `blackhole-src/` 源码构建（`packaging/build-driver.sh`，产物 arm64-only、
  macOS 14.0 的 `dist/r4/D3200Mic.driver`），App 从 `soundcore-manager/` 构建（arm64、
  部署目标 macOS 14.0）；桥接从 `bridge/` 源码以 `-target arm64-apple-macos14.0` 构建，
  不下载预编译 helper。本地转写 helper 是 `engine/` 下的 Swift MLX SwiftPM 包（Swift tools
  6.3，macOS 14 最低），由 `packaging/build-engine.sh` 调用 `engine/build-helper.sh` 构建：
  在 `engine/.build/` 准备固定提交的 `mlx-swift` 0.33.1
  （`4838dd67987ffb10bfa75005cdf5f8766171d3e8`）与 `mlx-audio-swift` v0.2.2
  （`ea001a1087a813abd1d73d7267fb9f807bddb319`）检出并应用 `engine/patches/` 的两处上游
  清单补丁（把 `Cmlx` 源码 target 换成官方预编译 binaryTarget、让 `mlx-audio-swift` 指向本地
  `mlx-swift`），用 `curl --noproxy '*'` 下载官方预编译 `Cmlx.xcframework.zip`（0.33.1，
  SHA-256 `096f91a34e760cf1b255a9c9bcad4131f9a6b856bb2ea0b460ce353d4610531d`）并校验到
  `engine/.build/` 本地缓存，再以 `swift build --force-resolved-versions` 按入库的
  `Package.resolved`（10 个远程 SwiftPM 包）构建；**不调用 `xcrun metal` / Metal Toolchain，
  不编译 Metal 着色器，也不需要 CMake**。产物为 `dist/r4/pcm2text`（arm64、minos 14.0）与
  `dist/r4/pcm2text-libs/{Cmlx.framework, libswiftCompatibilitySpan.dylib}`（两个 sidecar 均为
  arm64-only，Span 由工具链通用 dylib 以 `lipo -thin arm64` 瘦身），对 `pcm2text` 执行
  `strip -x` 移除构建机 STAB 路径，清理指向构建机的绝对 rpath、ad-hoc 签名并校验架构 / minos /
  动态库依赖 / rpath / 标记 / 符号表（含无构建机绝对符号路径与 XKCP / Keccak / Kangaroo /
  FIPS202 符号数为 0）；不下载模型权重，不安装任何东西、不调用
  `sudo`。首次构建需要联网获取这些固定输入（固定提交的检出、预编译 `Cmlx` 与按
  `Package.resolved` 解析的 SwiftPM 依赖），`build-installer.sh` 每次调用它、嵌入
  `Contents/Resources/pcm2text` 与 `Contents/Resources/pcm2text-libs/` 两个 sidecar 并
  ad-hoc 重签。CI 与未签名 Release 构建在 `macos-15` runner 上运行（Flutter 使用镜像默认
  Xcode 16.4）；仅 Swift MLX helper 的构建与离线测试步骤通过
  `DEVELOPER_DIR=/Applications/Xcode_26.3.app/Contents/Developer` 使用 Xcode 26.3，并在
  步骤内以只读版本门禁校验 Xcode ≥ 26.3 / Swift ≥ 6.3。`Package.resolved` 由维护者显式生成
  并入库，CI 不做
  `swift package resolve`。
- BLE 由 App 内原生 Swift 层（`soundcore-manager/macos/Runner/Ble/`）直接使用系统框架
  CoreBluetooth，不再经过第三方 BLE 插件。
- `flutter build` 会通过 CocoaPods 拉取 pod 源码，版本由已入库的
  `soundcore-manager/macos/Podfile.lock` 锁定。
- 仓库里的构建脚本使用 ad-hoc 签名（`packaging/build-driver.sh`、
  `packaging/build-installer.sh`；说明见 `packaging/README.md`），不需要也不使用开发者
  证书。
- 安装驱动会写 `/Library/Audio/Plug-Ins/HAL/` 并让 `coreaudiod` 重新加载；这是用户在自己
  机器上的显式操作，贡献者与 CI 都不应自动执行。

## ASR 配置与凭据存储

多服务配置保存在 `asr_profiles.json`，每个 profile 的敏感凭据按 profile 隔离保存在
Keychain（service `io.github.lionelsy.d3200bridge.asr`，account `profile.<profileId>`）或
容器内 0600 文件 / 内存；旧版 `asr_settings.json` 与旧凭据只读迁移、不删除，迁移写入
失败时只读展示并在下次启动重试。凭据不会写入配置 JSON；删除 profile 只删除该 profile
自己的凭据，不会删除旧版只读引用或其它 profile 的数据。本地引擎 profile 只持久化模型
id、空闲时长、可选镜像地址与可选上下文（仅 Qwen3-ASR），随机 token 与回环端点不写入
配置 JSON、不写入日志。日志与错误信息会脱敏，但不要将真实密钥或本地引擎 token 写入
命令行、仓库或公开 issue。

## 不在范围内

- Anker / 飞书官方 App、设备固件与云服务本身的问题；
- 第三方 ASR 服务及其凭据管理；
- 需要物理接触、社会工程或已取得管理员权限才能利用的问题，除非它额外破坏了本项目的安全
  边界（本机任意进程读取 `17890` 音频属于上面的已知限制，不再重复计入）；
- 第三方依赖的上游漏洞：欢迎告知，但请同时报告给上游项目。
