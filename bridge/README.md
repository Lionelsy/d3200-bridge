# pcm2blackhole：录音豆 → Typeless 桥接

把 `soundcore Work`（D3200）的实时音频经 macOS App 解码后，送入名为 **`soundcore Work`** 的虚拟麦克风，供 Typeless 等应用使用。本项目是第三方、非官方项目，与 Anker Innovations、soundcore 及字节跳动 / 飞书（Lark）没有隶属、赞助、授权或背书关系。项目总览见 [../README.md](../README.md)，安装见 [../INSTALL.md](../INSTALL.md)，从源码构建见 [../docs/install-from-source.md](../docs/install-from-source.md)，架构与术语见 [../docs/architecture.md](../docs/architecture.md)，文档索引见 [../docs/README.md](../docs/README.md)。

```
soundcore Work --BLE--> macOS App --PCM 48k/16bit/mono--> 127.0.0.1:17890
        --> pcm2blackhole（App 内置，自动启动）--> soundcore Work（虚拟麦克风）--> Typeless
```

正式安装时桥接是 App 自带的 `Contents/Resources/pcm2blackhole`，由 App 启动和监督，不需要终端。蓝牙设备与虚拟麦克风同名但无关；排查时先确认操作对象，不要创建聚合设备。

## 运行机制

- 输入：`--tcp 127.0.0.1:17890`（App 的 PcmTap 广播）或 stdin 原始 PCM；固定 48 kHz / PCM16 / 单声道。
- 输出：只查找 HAL 插件 `io.github.lionelsy.d3200mic.driver`（`D3200Mic.driver`）内名为 `soundcore Work` 的设备；插件未装或无该设备时打印 `device not found` 并以 1 退出，不回退到插件外同名设备。位置参数只覆盖名称，不改变插件过滤。
- `--parent-pid <pid>`：父进程消失时 helper 自行退出，避免占用虚拟设备。
- `--profile far|shirt|close|off`：初始声场模式；`off` 旁路 DSP。`--profile-file <path>` 监听 JSON 所在目录的写入/改名/删除事件（约 50 ms 合并、≤15 s 兜底轮询）热切换声场，不重启桥接；写入方须用同目录临时文件 + rename 原子替换。
- `--monitor-idle-sleep`：可选；App 默认传入（配置键 `monitorSleepWhenIdle` 默认开启，可在设置 → 存储与诊断 → 音频桥接与诊断 →「空闲时暂停音频监听」关闭）。空闲 20 s 后暂停回读监听并释放 `AVAudioEngine`，来音频时重建唤醒，唤醒失败则本进程余下时间禁用休眠；独立运行默认不传，保持常开。
- `--self-test`：不依赖 CoreAudio 的逻辑自检（含队列、休眠、预卷、DSP facade 与漏读脉冲追踪器）。

## 构建与调试

正常安装无需手动编译；`../packaging/build-installer.sh --build-app` 会以 `swiftc -O -swift-version 5 -target arm64-apple-macos14.0` 编译 arm64-only helper（macOS 14.0+）并嵌入 App。调试可手动编译：

```bash
cd bridge
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 -o pcm2blackhole main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift \
  -framework AVFoundation -framework CoreAudio
./pcm2blackhole --self-test
./pcm2blackhole --tcp 127.0.0.1:17890   # 或读取 stdin
```

独立 `--tcp` 仅适用于有独立 17890 数据源且 App 内置 helper 未写同一设备的场景。生成 2 秒 440 Hz / 48 kHz 测试音并实时喂入：

```bash
ffmpeg -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=2" -ac 1 -ar 48000 -f s16le ./tone48k.raw
ffmpeg -re -f s16le -ar 48000 -ac 1 -i ./tone48k.raw -f s16le - | ./pcm2blackhole
ffmpeg -f avfoundation -i ":soundcore Work" -t 3 /tmp/scw.wav && ffmpeg -i /tmp/scw.wav -af volumedetect -f null -
```

正常日志包含 `pcm2blackhole ready: soundcore Work ...`、`[Bridge] connected to 127.0.0.1:17890`、`[Bridge] monitor listening on soundcore Work ...`；重启用 `[Bridge] engine restart succeeded (elapsed=<n>ms)` / `engine restart failed ...` 记录。健康判定按行前缀匹配，不受 `elapsed=` 影响。

## 队列与延迟

- 真实积压 = `scheduledTotal − playerTime.sampleTime`（已调度减已渲染），目标 **120 ms**；1 Hz 评估，连续两次 >320 ms 才丢弃陈旧积压跳到实时边缘，仍不降则重启引擎。`DriftResampler` 用约 ±2% 步进吸收设备与 Mac 时钟偏差。
- 不要把队列压到几十毫秒：BLE 数据突发到达，压得太低会欠载断音。设备固件/蓝牙流水线还有约 1–1.5 s 固有延迟，桥接无法消除。
- 实时流是 48 kHz 单声道 Opus（约 160 B / 20 ms，约 64 kbps），适合听写而非高保真录音。

## 断流保护（readback watchdog）

桥接另开一路输入流读回声卡内容；AVAudioEngine 报 `isRunning=true`、渲染进度也在走但实际无声时，会自动重启播放引擎，仍无效则连同监控引擎一起重建。**不要删除或弱化这段恢复逻辑。** App 沙箱必须有麦克风权限，否则 monitor 读不到回声会周期性误判重启。

连续检测（`noHearShouldFire`）只看连续响亮输出；间歇短句（如 400 ms 响亮 + 1.6 s 停顿）由同一 1 Hz 检查里的 `NoHearPulseTracker` 补上：响亮段开始时记为待定，在新响亮段开始或 0.7 s 无新响亮块时确认，只有该段开始后没有真实回读才计一次漏读，30 s 窗口内累计 6 次即走与 `outputSilent` / `monitorTapStale` 相同的恢复路径（同一 `noHearRestarts` 计数、同一 `output silent at device` 日志行、第二次 `rebindMonitor()` 与 `requestRestart()`）；真实回读会立即清空已累计的漏读。连续判定、常量（0.7 s / 1.5 s / 0.5 s）、tap 缓冲（4096）与所有阈值不变；真机上的间歇短句行为仍需部署机验收。

启用 `--monitor-idle-sleep` 且空闲休眠时记录 `[Bridge] monitor sleeping`，唤醒成功重新输出 `monitor listening on`；唤醒失败/超时记录 `monitor wake failed; sleep disabled for this helper` 或 `monitor wake timed out; sleep disabled for this helper`，并回到常开。休眠期间设备变化会做有界自检（`monitor idle self-check: readback ok|no tap callback`）。该模式时序仍需真机验收。

## 离线自测与 soak

- `bridge/tests/run-dsp-equivalence-tests.sh`：对照 `bridge/tests/dsp/` 参考实现逐样本验证声场 DSP（含 240 例步进扫描），并验证 soak/start-bridge 脚本行为。
- `bridge/tests/run-queue-boundary-tests.sh`：提取生产队列状态机，覆盖静音空闲后的突发积压、320 ms 边界、drop/verify/恢复/重启与 `--self-test`。
- `bridge/tests/run-watchdog-pulse-tests.sh`：漏读脉冲恢复的离线回归——编译真实 `NoHearPulseTracker` 验证 400 ms 响亮 / 1600 ms 停顿在多种 tick 频率与相位下可靠触发、健康回读与纯静音不触发、30 s 窗口与 6 次阈值、真实回读立即清零与 reset，并断言 `bridge/main.swift` / `bridge/BridgePolicy.swift` 的源码锚点（`probeLock` 下的访问与各重置点、每 tick 至多一次 `observe`，以及连续判定、常量、tap 缓冲与阈值未变）。
- `bridge/tests/run-watchdog-pulse-after-readback-tests.sh`：真实回读之后的漏读累积——先有健康回读、再出现未被读回的短句时仍能在有界窗口内触发恢复；被读回过的响亮段不得把追踪器钉住导致之后永远早退；并含健康回读一分钟不触发与从未读回时矩阵值不变的负对照。
- `bridge/tests/main.swift` 与 `bridge/tests/dsp/`：可直接编译的 DSP/resampler 行为探针。
- 30 分钟 soak（部署机手动）：先退出 App、终端有麦克风权限、ffmpeg 支持 `-readrate`/`-readrate_initial_burst`，`./soak-30m.sh --check` 通过后运行 `./soak-30m.sh`。运行中每 5 s 采样队列与日志，三段输入含 300 s 的 1.0006× 漂移窗口，热切换 profile 验证目录事件；结论四态 `RESULT: ACCEPTED`（唯一验收态）、`SHORT SOAK PASSED`（`--duration < 1800` smoke）、`BENCH ONLY`（`--force`）、`FAILED`。`--verify-log DIR` 可离线回放 run log；日志末尾写 `run-meta: elapsed=... audio_seconds=...`，`qcounts` 记录队列样本。部署机验收、看门狗与回滚摘要见 [../packaging/README.md](../packaging/README.md#部署机验收soak-与回滚)。
- 没有在部署机跑过的 soak 或真机检查不能声称“已验证”。

## 故障排查

| 现象 | 处理 |
|---|---|
| 声卡电平没波动 | 查 App 容器 `Library/Logs/soundcore-bridge.log`；`no-hear` 表示曾断流并恢复；确认设备正在录音；仍无声则重启 App |
| `[PcmTap] bind failed` / 端口被占用 | App 会按 500 ms → 5 s 有界退避自动重试，恢复后记录 `[PcmTap] bind recovered`；监听就绪前桥接保持停止（`[Bridge] listener not bound; stopping helper`）。也可用 `lsof -nP -iTCP:17890` 结束占用进程 |
| Typeless 收不到声音 | 确认输入选 `soundcore Work`（虚拟麦克风）且桥接进程存活 |
| `device not found: soundcore Work` | 驱动未装好、CoreAudio 未重载或安装后未重启 App；重装 `D3200Mic-Driver.pkg`；旧驱动按 [../packaging/driver/DEPRECATED.md](../packaging/driver/DEPRECATED.md) 的 bundle 文件名 + ID 判定，不按显示名 |
| 连接录音豆失败 | 关闭手机蓝牙/飞书；必要时解绑重试 |

不要手动运行 `./start-bridge.sh`：它是早期基于 `nc` 的方案，会与 App 内置桥接争抢 17890 和输出设备；现为单写者，检测到其他 `pcm2blackhole` 进程会拒绝或停掉自己的 helper，只留作兼容/调试。

## 驱动与许可

`D3200Mic.driver` 基于 BlackHole 0.7.1（GPL-3.0-only）改名并修改输入读取路径（见 [../blackhole-src/README.md](../blackhole-src/README.md) 与 [../blackhole-src/LICENSE](../blackhole-src/LICENSE)）。该目录可构建代码与构建文件按 GPL-3.0-only 授权；上游文档、BlackHole 品牌素材与 Apple 截图不重新许可；`blackhole-src/README.md` 为本项目重写、按 MIT。构建/安装见 [../packaging/README.md](../packaging/README.md)。手机与 Mac 不能同时占用录音豆，使用时关闭手机蓝牙。
