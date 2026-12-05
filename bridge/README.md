# pcm2blackhole：录音豆 → Typeless 桥接

把 `soundcore Work`（D3200）的实时音频，经 macOS App 解码后，送进名为 **`soundcore Work`**
的虚拟麦克风，作为 Typeless 等应用的输入。

这是第三方、非官方项目，与 Anker Innovations、soundcore、飞书 / Lark 无关联。
项目总览见 **[../README.md](../README.md)**，安装见 **[../INSTALL.md](../INSTALL.md)**。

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
- 桥接每 0.5 s 轮询 `audio_profile.json`（App 只负责写文件并把路径传给 `--profile-file`），
  热切换声场 DSP，不重启桥接。
- 输出设备固定在 HAL 插件 `io.github.lionelsy.d3200mic.driver`（`D3200Mic.driver`）的设备
  列表内按名称查找，默认名为 `soundcore Work`；插件未安装或插件内没有该名称的设备时直接
  打印 `device not found` 并以 1 退出，同名旧驱动只会额外提示，不会回退到插件外。也可以
  把设备名作为位置参数传入，但位置参数只覆盖名称，不改变插件过滤。

## 构建

正常安装不需要手动编译：`../packaging/build-installer.sh --build-app` 会把 arm64 与
x86_64 两个 slice 编译好，`lipo` 成 universal，放进 App 内部。

只在调试时手动编译：

```bash
cd bridge
swiftc -swift-version 5 -o pcm2blackhole main.swift AudioProcessor.swift DriftResampler.swift \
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
| `--profile far\|shirt\|close` | 初始声场模式 |
| `--profile-file <path>` | 轮询该 JSON 热切换声场模式 |
| `--parent-pid <pid>` | 父进程退出时自动退出 |
| `--self-test` | 运行不依赖 CoreAudio 的决策逻辑测试 |

正常启动日志：

```
pcm2blackhole ready: soundcore Work id=… out=48000.0Hz/2ch
[Bridge] connected to 127.0.0.1:17890
[Bridge] monitor listening on soundcore Work 48000.0Hz/2ch
```

## 队列与延迟

- 桥接按播放器的真实播放位置计算积压：`已调度帧数 − 已播放帧数`（`playerTime.sampleTime`）。
  目标 **120 ms**；连续超过 **320 ms** 才丢弃陈旧积压并跳到实时边缘，正常 BLE 抖动不会触发。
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
每次运行写自己的日志 `bridge/soak-30m-<UTC>-<DURATION>s[-force].log`；`bridge/soak-30m.log`
只是指向最近一次的符号链接。默认 1800 s 里有一段 300 s 的 1.0006× 漂移窗口，判定窗口内
队列 80–200 ms（最后 ≥140 ms）。出现 `no-hear`、`drop stale backlog`、`restart engine`、
`queue=` 最大值 > 320 ms、漂移窗口越界或队列遥测停滞即判 FAIL。结论有四态：
`RESULT: ACCEPTED`（唯一验收态）、`SHORT SOAK PASSED`（`--duration < 1800` 的 smoke）、
`BENCH ONLY`（`--force`）、`FAILED`。`--verify-log DIR` 可以在无设备机器上离线回放已有
`run.log`/`qcounts`。

> soak 属于部署机验收步骤；没有在部署机上跑过，就不能声称“已验证”。

## 故障排查

| 现象 | 处理 |
|---|---|
| 声卡电平没波动 | 先看 App 容器内的 `Library/Logs/soundcore-bridge.log`：有 `no-hear` 说明曾断流且已自动恢复；没有日志先确认设备是否在录音。仍无声就完全退出再打开 App |
| `[PcmTap] bind failed` / 端口被占用 | `lsof -nP -iTCP:17890`，结束占用进程 |
| 端口在监听但没数据 | 确认设备正在录音、App 内实时流已建立 |
| Typeless 收不到声音 | 确认 Typeless 输入是 `soundcore Work`（虚拟麦克风）；确认桥接进程还活着 |
| `device not found: soundcore Work` | 驱动没装好、CoreAudio 没重载，或安装/改名后没有重启 App；仍不行重装 `dist/D3200Mic-Driver.pkg`。如果系统里有历史遗留驱动，按 INSTALL 的「升级与迁移」核对 bundle 文件名与 ID，不要按显示名判断 |
| 连接录音豆失败 | 关闭手机蓝牙/飞书；必要时解绑后重试 |

不要手动跑 `./start-bridge.sh`：它是早期基于 `nc` 的方案，会和 App 内置桥接抢 17890 和
同一输出设备，只保留作兼容/调试参考。

## 虚拟声卡说明

`D3200Mic.driver` 基于 BlackHole 0.7.1（GPL-3.0-only）源码构建：在本仓库中改名为
`soundcore Work`（设备显示名），bundle ID 为
`io.github.lionelsy.d3200mic.driver`，并包含少量输入读取相关修改（不是“只改名字”）。
源码与完整许可见 [../blackhole-src/](../blackhole-src/) 与
[../blackhole-src/LICENSE](../blackhole-src/LICENSE)。`blackhole-src/` 中可构建驱动的
代码与构建文件按 GPL-3.0-only 授权；该目录的上游文档、BlackHole 品牌素材与 Apple
截图不在该授权范围内。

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
