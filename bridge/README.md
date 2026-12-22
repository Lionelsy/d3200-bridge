# pcm2blackhole：录音豆 → Typeless 桥接

把 `soundcore Work`（D3200）的实时音频，经 macOS App 解码后，送进名为 **`soundcore Work`**
的虚拟麦克风，作为 Typeless 等应用的输入。

本项目是第三方、非官方项目，与 Anker Innovations、soundcore 及字节跳动 / 飞书（Lark）没有隶属、赞助、授权或背书关系。
项目总览见 **[../README.md](../README.md)**，安装见 **[../INSTALL.md](../INSTALL.md)**，从源码构建见 **[../docs/install-from-source.md](../docs/install-from-source.md)**，架构与术语见 **[../docs/architecture.md](../docs/architecture.md)**，公开文档索引见 **[../docs/README.md](../docs/README.md)**。

```
soundcore Work --BLE--> macOS App --PCM 48k/16bit/mono--> 127.0.0.1:17890
        --> pcm2blackhole（App 内置，自动启动）--> soundcore Work（虚拟麦克风）--> Typeless
```

正式安装时桥接是 App 自带的（`Contents/Resources/pcm2blackhole`），App 启动时自动拉起，
不需要终端。本目录保留源码、单机调试和 soak 脚本。

蓝牙设备与虚拟麦克风都叫 `soundcore Work`：前者是录音豆广播的硬件名，后者是
`D3200Mic.driver`（bundle ID `io.github.lionelsy.d3200mic.driver`）提供的音频设备。
两者同名但无关；排查时先确认你操作的是哪一个。不需要「聚合设备」。

## 在本项目中的位置

- App 通过 `--tcp 127.0.0.1:17890` 连接 App 内部的 PCM 广播；也支持从 stdin 读原始 PCM。
- App 会传 `--parent-pid <pid>`：父进程消失时 helper 自行退出，避免继续占用虚拟设备。
- `--profile-file` 指向 `audio_profile.json` 时，桥接监听该文件所在目录的写入 / 改名 /
  删除事件（约 50 ms 合并），用不超过 15 s 的兜底轮询捕捉丢失的事件；目录尚不存在时
  每 2 s 重试安装监听并重读。写入方必须以同目录临时文件 + rename 原子替换文件（App 与
  soak 脚本都这样做），热切换声场 DSP，不重启桥接并记录一行
  `[Bridge] audio profile=<模式> (live)`。
- 可选的 `--monitor-idle-sleep` 让回读监听在空闲 20 s 后休眠并释放监听引擎、来音频时
  重建并唤醒；独立运行时不传该参数，行为与原先完全一致。App 默认追加该参数（配置键
  `monitorSleepWhenIdle` 默认开启，可在设置中关闭），详见下文「回读监听空闲休眠」。
- 输出设备固定在 HAL 插件 `io.github.lionelsy.d3200mic.driver`（`D3200Mic.driver`）的设备
  列表内按名称查找，默认名为 `soundcore Work`；插件未安装或插件内没有该名称的设备时直接
  打印 `device not found` 并以 1 退出，同名旧驱动只会额外提示，不会回退到插件外。也可以
  把设备名作为位置参数传入，但位置参数只覆盖名称，不改变插件过滤。

## 构建

正常安装不需要手动编译：`../packaging/build-installer.sh --build-app` 会用
`swiftc -O -swift-version 5 -target arm64-apple-macos14.0` 编译 arm64-only 的桥接
（目标 macOS 14.0+，仅 Apple Silicon），放进 App 内部。

只在调试时手动编译：

```bash
cd bridge
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 -o pcm2blackhole main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift \
  -framework AVFoundation -framework CoreAudio
```

## 运行

```bash
./pcm2blackhole --tcp 127.0.0.1:17890    # 或从 stdin 读 PCM
./pcm2blackhole --self-test              # 纯逻辑自检，不需要音频设备
```

`--tcp` 是 TCP 客户端：17890 的监听方是 App 的 PcmTap。App 启动时也会拉起内置 helper
并写同一个 `soundcore Work`，所以独立 `--tcp` 调试只适用于有**独立的** 17890 数据源、
且 App 内置 helper 不写同一设备的场景；否则用 stdin（自测命令见下文）。只装驱动不会
产生 17890 数据。

常用参数：

| 参数 | 说明 |
|---|---|
| `--tcp host:port` | 从本机 TCP 读取 PCM，替代 stdin |
| `--profile far\|shirt\|close\|off` | 初始声场模式；`off` 直通，不做软件声场处理 |
| `--profile-file <path>` | 监听该 JSON 所在目录的文件事件热切换声场模式（约 50 ms 合并，另有 ≤15 s 兜底轮询；目录缺失时每 2 s 重试） |
| `--parent-pid <pid>` | 父进程退出时自动退出 |
| `--monitor-idle-sleep` | 无值布尔；独立运行默认不传（回读监听常开）。传入后允许回读监听在空闲 20 s 后休眠并释放监听引擎、来音频时重建并唤醒；App 默认追加此参数，仅当配置键 `monitorSleepWhenIdle` 为 false 时不追加（默认开启；设置 → 诊断的「空闲时暂停回读监听」开关可切换，下一次 helper 启动时生效） |
| `--self-test` | 运行不依赖 CoreAudio 的决策逻辑测试 |

正常启动日志：

```
pcm2blackhole ready: soundcore Work id=… out=48000.0Hz/2ch
[Bridge] connected to 127.0.0.1:17890
[Bridge] monitor listening on soundcore Work 48000.0Hz/2ch
```

启用 `--monitor-idle-sleep` 且空闲休眠后会出现 `[Bridge] monitor sleeping`；唤醒成功重新输出
上面的 `monitor listening on` 行。引擎重启的结果行保留原前缀并追加耗时：

```
[Bridge] engine restart succeeded (elapsed=<n>ms)
[Bridge] engine restart failed (stage=… domain=… code=…) elapsed=<n>ms
```

健康判定与 soak 的 FAIL 子串都按原前缀匹配，不受 `elapsed=` 后缀影响。

## 队列与延迟

- 桥接按播放器的真实播放位置计算积压：`已调度帧数 − 已播放帧数`（`scheduledTotal − renderedTotal`，
  后者由 `playerTime.sampleTime` 增量折入）。目标 **120 ms**；1 Hz 评估，连续 2 次超过 **320 ms**
  才丢弃陈旧积压并跳到实时边缘，正常 BLE 抖动不会触发。
- 不要为了“更低延迟”把队列压到几十毫秒：BLE 数据是突发的，偶尔成批到达，欠载会断音。
- 端到端还有约 **1–1.5 s** 固定延迟，来自设备固件 / 蓝牙流水线（本地录音文件与实时流都
  落后设备时钟）。这部分在 Mac 之外，桥接无法消除。
- 实时流是 48 kHz 单声道 Opus（约 160 B / 20 ms，约 64 kbps），适合听写，不适合高保真录音。

## 断流保护（readback watchdog）

桥接会再开一路输入流，把写进声卡的音频读回来比对。系统默认输入切换、驱动重装、声音
设置改动后，AVAudioEngine 可能「看起来在播、实际没有输出」；这时只看 `isRunning` 或
渲染进度发现不了。

```
[Bridge] watchdog: output silent at device -> restart (no-hear #1)
```

检测到「在送响亮音频，但声卡里连续读回静音」时，桥接会自动重启播放引擎；仍无效会连同
监控引擎一起重建。App 沙箱必须有麦克风权限（`com.apple.security.device.audio-input` 与
`NSMicrophoneUsageDescription`），否则 monitor 读不到回声，会周期性误判并重启。

**不要删除或弱化这段恢复逻辑。**

### 回读监听空闲休眠（可选）

独立运行默认**不启用**：不传 `--monitor-idle-sleep` 时 monitor 常驻，行为与新增日志均不变。
App 默认传入该参数（配置键 `monitorSleepWhenIdle` 默认开启），可在设置 → 诊断关闭。
传入该参数后，只有同时满足「本进程已证明回读过、输入源仍存活（TCP 已连接或 stdin 未关）、
距最后一个 PCM 块 ≥20 s、队列已排空、输出引擎在运行、无重启在途」等条件时，桥接才会在
空闲 20 s 后暂停回读监听，释放 `AVAudioEngine` 实例并移除配置观察者，让 macOS 撤销本进程的
麦克风输入占用（菜单栏橙色指示灯熄灭；仅 `stop()` 而保留 engine 时系统仍可能保持占用）。
每个休眠回合记录一行：

```
[Bridge] monitor sleeping
```

任何 PCM 块到达（或新的输入源 / 1 Hz 兜底发现仍有排队帧）都会唤醒 monitor；唤醒成功沿用
已有的就绪行，App 据此把回读轴从空闲恢复为 up：

```
[Bridge] monitor listening on soundcore Work 48000.0Hz/2ch
```

唤醒过程中会短暂缓存开头音频（上限 300 ms 或 28,800 B，先到者决定何时放行），放行时只交付
最近 200 ms 以内的音频，更早的缓存丢弃并写一行诊断日志（数字与单位相连）：

```
[Bridge] monitor pre-roll dropped <毫秒>ms
[Bridge] monitor pre-roll timeout; releasing buffered audio
[Bridge] monitor pre-roll cap reached; releasing buffered audio
```

唤醒失败或超过 2 s 超时会在本 helper 进程余下时间禁用休眠（回到常开），随后由既有重试
路径恢复。唤醒失败时通常先出现既有的 `monitor start failed`（`startMonitor` 启动失败时），
再追加 `monitor wake failed`；2 s 音频队列预卷超时则可以直接写 `monitor wake timed out`，
不保证前面有 `monitor start failed`：

```
[Bridge] monitor wake failed; sleep disabled for this helper
[Bridge] monitor wake timed out; sleep disabled for this helper
```

休眠期间遇到音频设备列表或默认输入 / 输出变化时，会做一次有界（1 s、5 s 限流）自检，
诊断日志为 `[Bridge] monitor idle self-check: readback ok` 或
`[Bridge] monitor idle self-check: no tap callback`（监听器注册失败时为
`[Bridge] idle self-check listener failed: <OSStatus>`）。除 `monitor sleeping` 与
`monitor listening on` 外，上述新行都是诊断行，不影响 App 的健康判定；App 在
`monitor sleeping` 后把桥接显示为「正常（空闲）」（见 [docs/architecture.md 的「术语」](../docs/architecture.md#术语)）。
该模式的唤醒时序与真实蓝牙突发送达仍需真机验收；App 默认开启该设置，可在设置 → 诊断关闭。

## 自测（不接录音豆）

`tone48k.raw` 不入库（`*.raw` 被仓库忽略）；需要时先生成 2 秒 440 Hz / 48 kHz / 单声道
PCM16：

```bash
ffmpeg -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=2" \
  -ac 1 -ar 48000 -f s16le ./tone48k.raw
```

再按实时速度喂给桥接：

```bash
ffmpeg -re -f s16le -ar 48000 -ac 1 -i ./tone48k.raw -f s16le - | ./pcm2blackhole
```

另开一个终端录一段验证：

```bash
ffmpeg -f avfoundation -i ":soundcore Work" -t 3 /tmp/scw.wav
ffmpeg -i /tmp/scw.wav -af volumedetect -f null -
```

30 分钟稳定性验收用 `./soak-30m.sh`（`--check` 只跑前置，不播音、不取锁）。它以发布路径
参数启动 helper：`--profile shirt`、`--profile-file <临时 JSON>`、`--parent-pid $$`。
运行中 watcher 每 5 s 采样，在 DURATION 的三分之一处把 `{"profile":"far"}`、再过 60 s 把
`"shirt"` 通过同目录临时文件 + rename 原子写进 profile 文件，验证目录事件热切换。
每次运行写自己的日志 `bridge/soak-30m-<UTC>-<DURATION>s[-force].log`；`bridge/soak-30m.log`
只是指向最近一次的符号链接。真实运行结束时日志末尾追加
`run-meta: elapsed=<秒>s audio_seconds=<秒>s`；`qcounts` 每行由 watcher 每 5 s 写入，
有新的 `queue=` 样本时写三列 `<elapsed 秒> <queue 行数> <最新 queue ms>`，没有新的
`queue=` 值（含首条样本之前）只写两列 `<elapsed 秒> <queue 行数>`，不补造 0。
默认 1800 s 里有一段 300 s 的 1.0006× 漂移窗口，判定窗口内
队列 80–200 ms（最后 ≥140 ms）。出现 `no-hear`、`drop stale backlog`、`restart engine`、
`queue=` 最大值 > 320 ms、漂移窗口越界或队列遥测停滞即判 FAIL。结论有四态：
`RESULT: ACCEPTED`（唯一验收态）、`SHORT SOAK PASSED`（`--duration < 1800` 的 smoke）、
`BENCH ONLY`（`--force`）、`FAILED`。`--verify-log DIR` 可以在无设备机器上离线回放已有
`run.log`/`qcounts`：时长优先取 `run-meta`，没有该行才回退到 `qcounts` 最后一行第一列，
判定边界取 `run.log` 的 run header（详见 `../DEPLOYMENT.md`）。

> soak 属于部署机验收步骤；没有在部署机上跑过，就不能声称“已验证”。

## 故障排查

| 现象 | 处理 |
|---|---|
| 声卡电平没波动 | 先看 App 容器内的 `Library/Logs/soundcore-bridge.log`：有 `no-hear` 说明曾断流且已自动恢复；没有日志先确认设备是否在录音。仍无声就完全退出再打开 App |
| `[PcmTap] bind failed` / 端口被占用 | `lsof -nP -iTCP:17890`，结束占用进程 |
| 端口在监听但没数据 | 确认设备正在录音、App 内实时流已建立 |
| Typeless 收不到声音 | 确认 Typeless 输入是 `soundcore Work`（虚拟麦克风）；确认桥接进程还活着 |
| `device not found: soundcore Work` | 驱动没装好、CoreAudio 没重载，或安装/改名后没有重启 App；仍不行重装对应 Release 的 `D3200Mic-Driver.pkg` 或本机构建产物。如果系统里有历史遗留驱动，按 [docs/migrate-from-preview.md](../docs/migrate-from-preview.md) 核对 bundle 文件名与 bundle ID，不要按显示名判断 |
| 连接录音豆失败 | 关闭手机蓝牙/飞书；必要时解绑后重试 |

不要手动跑 `./start-bridge.sh`：它是早期基于 `nc` 的方案，会和 App 内置桥接抢 17890 和
同一输出设备，只保留作兼容/调试参考。它现在是单写者：启动前、每次重试前以及运行中每 5 s
都扫描其它 `pcm2blackhole` 进程，发现别的 helper 就拒绝启动或停掉自己的 helper（连同它的
`nc` 客户端）；所以 App 内置 helper 在运行时直接执行它会被拒绝，调试前必须先退出 App。

## 虚拟声卡说明

`D3200Mic.driver` 基于 BlackHole 0.7.1（GPL-3.0-only）源码构建：在本仓库中改名为
`soundcore Work`（设备显示名），bundle ID 为
`io.github.lionelsy.d3200mic.driver`，并包含少量输入读取相关修改（不是“只改名字”）。
源码与完整许可见 [../blackhole-src/](../blackhole-src/) 与
[../blackhole-src/LICENSE](../blackhole-src/LICENSE)。`blackhole-src/` 中可构建驱动的
代码与构建文件按 GPL-3.0-only 授权；该目录的上游文档、BlackHole 品牌素材与 Apple
截图不在该授权范围内，权利归各自权利人；`blackhole-src/README.md` 是本项目重写的驱动
说明，按 MIT 授权，不属于“上游文档与品牌素材不重新许可”之列。

只构建、不安装（以下命令在 `bridge/` 目录执行）：

```bash
../packaging/build-driver.sh
```

产物在仓库根的 `dist/r4/D3200Mic.driver` 与 `dist/r4/D3200Mic-Driver.pkg`。安装优先用一键
安装包（`../packaging/build-installer.sh --build-app` 在仓库根生成的
`dist/D3200Bridge-Installer.pkg`，App 安装为 `/Applications/D3200 Bridge.app`）；只修驱动时
双击仓库根的 `dist/D3200Mic-Driver.pkg`。

## 其他

- 早期的 `mkaggregate.swift`（用聚合设备改名的方案）已删除；本项目不使用聚合设备，
  只使用改名后的 HAL 驱动。
- 手机与 Mac 不能同时占用录音豆，使用时需关闭手机蓝牙。
