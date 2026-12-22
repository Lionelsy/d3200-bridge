# 虚拟麦克风 soundcore Work：输入与输出静音/音量解耦

[项目总览](../README.md) · [公开文档索引](README.md) · [架构](architecture.md) · [安装与常见问题](../INSTALL.md#常见问题) · [部署文档](../DEPLOYMENT.md) · [旧版迁移](migrate-from-preview.md)

状态：源码修改已实现；验证步骤见第 5 节，本轮未重新执行、没有本轮验证记录；
**部署机验证待执行**。
范围：只改虚拟声卡的输入读路径、验证脚本和本文。未改 `packaging/verify-r4.sh`、
[DEPLOYMENT.md](../DEPLOYMENT.md)、[INSTALL.md](../INSTALL.md)、`soundcore-manager/lib`。

## 1. 现象

系统输出关闭、音量为 0 或静音时，虚拟麦克风 `soundcore Work` 的输入消失，Typeless
收不到声音；恢复输出音量/取消静音后输入恢复。触发时 `soundcore Work` 常常不是默认
输出（默认输出是 EarPods 之类的物理设备），而是 **默认系统输出（sOut）**。

## 2. 根因

`blackhole-src/BlackHole/BlackHole.c` 的 `BlackHole_DoIOOperation` 在
`kAudioServerPlugInIOOperationReadInput` 分支里直接复用了输出侧的 master 控制：

- `ReadInput` 分支在修复前先判断 `gMute_Master_Value`：
  `if (gMute_Master_Value || lastOutputSampleTime - ... < ...mInputTime.mSampleTime)`。
  输出静音会把整个输入 buffer `vDSP_vclr` 成 0。
- 同一分支随后执行 `vDSP_vsmul(ioMainBuffer, ..., &gVolume_Master_Value, ...)`。
  输出音量为 0 时把环回输入乘成 0。
- `gVolume_Master_Value` / `gMute_Master_Value` 是输入/输出控制**共用**的全局量。输入
  和输出各有 control 对象，但 getter 和 setter 都落到同一对全局量上。因此系统对输出
  scope 的 mute/音量 0 会同时改变读输入路径的行为。

这不是 BLE、PCM tap、桥接队列或 readback watchdog 的问题。桥接把 PCM 写入 `WriteMix`
后，数据已经在 ring buffer 里；零值是在之后的 `ReadInput` 里产生的，下游增益/重试无法
恢复。

## 3. 修复

只改读输入路径，保留“没有 app 写 ring buffer 时输入应为静音”的保护：

1. 删除 `gMute_Master_Value ||`，读输入的唯一静音条件变成
   `lastOutputSampleTime - inIOBufferFrameSize < inIOCycleInfo->mInputTime.mSampleTime`。
2. 删除 `kEnableVolumeControl` 包裹的
   `vDSP_vsmul(..., &gVolume_Master_Value, ...)`，换成说明性注释：输出音量故意不作用于
   输入。
3. 未改：`WriteMix`（仍 memcpy 进 `gRingBuffer` 并更新 `lastOutputSampleTime` /
   `isBufferClear`）、`StartIO`/`StopIO`、ring/clock 计算、输出控制 switch、
   getter/setter、对象表、`kNumber_Of_Channels 2`、ring 大小、`gDevice_SampleRate
   48000.0`、驱动名 `soundcore Work`。

`#define kEnableVolumeControl true` **有意保留**：读路径已不用它，删掉会扩大 diff；
不要把它改写成输入 gain 开关。

为什么与 dOut/sOut 角色无关：`ReadInput` 分支没有 dOut/sOut 判断，修复后也不再读取
共享的输出全局量。不论设备当前是默认输出、默认系统输出，还是 app 直接写 output-scope
控制，输入都不再被 gate。

### 3.1 构建输入

修复直接落在 `blackhole-src/BlackHole/BlackHole.c` 的源码里；`packaging/build-driver.sh`
**没有 patch 步骤**，构建输入就是已修改的源码。不需要、也不应该再对 `blackhole-src/`
应用任何历史补丁。

## 4. 行为变化

- 虚拟麦克风 `soundcore Work` 的 **output scope** mute/volume 控制不再影响输入采集。
  系统音量 UI、Audio MIDI Setup、coreaudiod 仍可读写这些控制，getter/setter 保持正常；
  只是读输入不再消费它们。
- 由于输入/输出 control 对象共用同一对全局量，input scope 的 mute/volume 也不再能
  让采集静音。这是有意的：麦克风不应被“输出静音/音量为 0”或“输入滑块”误关。
  如果将来需要独立输入 gain，应新增 input-only 状态，而不是恢复共享全局量。
- 播放到虚拟麦克风的路径不变：`WriteMix` 从不读这两个全局量。
- 链路不变：48 kHz / PCM16 / 单声道；`kNumber_Of_Channels` 仍是 2（设备内部立体声
  ring）；桥接、DSP、队列闭环、DriftResampler、readback watchdog、BLE 名
  `soundcore Work`、驱动显示名 `soundcore Work` 均未改。

## 5. 本地验证（不碰音频、不装驱动）

```bash
# 在仓库根目录执行
cd "$(git rev-parse --show-toplevel)"

# 1) 语法
bash -n packaging/verify-input-mute.sh

# 2) 只读源码/脚本审计（不会调用 ffmpeg/osascript/swiftc）
bash packaging/verify-input-mute.sh --source-only

# 3) 检查器自身的负向自测：注入 mute/volume/删掉 freshness 必须失败
bash packaging/verify-input-mute.sh --self-test

# 4) 构建驱动（只构建，不安装；需要完整 Xcode）
./packaging/build-driver.sh

# 5) 驱动 arm64-only / 名称断言（可执行文件名以 Info.plist 为准）
DRIVER_EXEC="$(plutil -extract CFBundleExecutable raw -o - dist/r4/D3200Mic.driver/Contents/Info.plist)"
lipo -archs "dist/r4/D3200Mic.driver/Contents/MacOS/$DRIVER_EXEC"
vtool -show-build "dist/r4/D3200Mic.driver/Contents/MacOS/$DRIVER_EXEC" | grep -E 'minos[[:space:]]+14\.0'
strings -a "dist/r4/D3200Mic.driver/Contents/MacOS/$DRIVER_EXEC" | grep -F 'soundcore Work'
# 期望：lipo -archs 恰为 arm64（不含 x86_64）、minos 为 14.0；strings 含 "soundcore Work"，
# 不含第二代驱动的 `Anker Mic` 设备名。
```

`--source-only` 的通过条件（全部满足）：`ReadInput` 块非空且花括号平衡；
`lastOutputSampleTime` 仍在且与 `mInputTime` 是真比较；块内
`gMute_Master_Value`/`gVolume_Master_Value`/`vDSP_vsmul`/`kEnableVolumeControl`
为 0（先剥注释，避免说明性注释误报）；`memcpy`、`vDSP_vclr` 仍在；`WriteMix`
仍恰好赋值一次 `lastOutputSampleTime`；驱动名/通道数/采样率/ring 大小/输出控制对象
不变；源码树与固定断言一致；脚本自身没有提权/安装/写 HAL/重载 coreaudiod 的命令，
且有 root 拒绝、`--yes`、restore trap、17890 并发检查和 `chmod 600` 状态文件。

退出码：`0` 通过；`1` 源码/自测失败；`2` 环境/前置条件/用法无效；`3` 恢复失败；
`130`/`143`/`129` 表示被 INT/TERM/HUP 中断（先尝试恢复；恢复失败仍为 `3`）。
被信号中断的 `--run` **不会以 0 退出**，自动化包装器不会把超时/中断当成 PASS。
`2` 与 `1` 分开是刻意的：测试本身无效时不能被读成产品通过。

## 6. 部署机验证（唯一能证明修复的路径）

前提：

- 操作者已用正常打包流程构建并安装新的 `D3200Mic.driver`
  （`packaging/build-driver.sh` 构建/签名/出包；安装与重启 coreaudiod 是操作者步骤，
  本脚本不安装、不提权、不写 HAL、不重载 coreaudiod）。
- 安装器的 postinstall 会尝试重启 coreaudiod；如果 `soundcore Work` 虚拟麦克风仍未
  出现，由操作者手动执行 `sudo killall coreaudiod` 或重新登录；否则旧设备/旧 UID 可能
  仍在。
- 退出 App、`pcm2blackhole`、Typeless，释放 TCP 17890。`--run` 对以下任一命中都会
  硬拒绝（没有 `--force`）：17890 监听、`pcm2blackhole`、`D3200 Bridge`（旧名
  `Soundcore Manager` / `安克录音豆`）、Typeless。两个 writer 同时存在时任何 PASS/FAIL
  都无意义。
- 运行终端需要有 **麦克风权限**（系统设置 → 隐私与安全性 → 麦克风）。被拒绝时
  ffmpeg 采集是静音，P1 会判 INVALID（退出 2），不会误判为通过。

只读预检（不改任何状态）：

```bash
bash packaging/verify-input-mute.sh --check
# 期望：恰好一个 "soundcore Work" 音频设备、installed bundle id =
#       io.github.lionelsy.d3200mic.driver、ffmpeg 列出该设备、--driver 可解析
#       （默认优先已 ad-hoc 签名的 dist/r4/D3200Mic.driver）、P5 能找到另一个非 target 的输出
#       设备；osascript 只读当前音量/静音；打印将要保存/修改/恢复的完整计划。
# 不可运行时退出 2，并说明缺哪一项。
```

`--check` 也会打印 `--run` 会临时改什么（默认输出、必要时默认系统输出、目标控制、
原输出音量/静音），以及恢复顺序。它不会改动任何状态。`--check` 不要求退出
App/helper，但会把并发 writer 列为警告；`--run` 会为此硬拒绝。

修复验收：

```bash
# 1) 精确安装包/驱动的哈希：--driver 必须指向“实际安装的那个 bundle”，
#    否则 installed sha != --driver sha，脚本退出 2（不会静默接受）。
bash packaging/verify-input-mute.sh --run --yes --driver /path/to/D3200Mic.driver
# 期望：P0 无 writer 静音；P1 100/unmuted 有信号；P2 output mute 有信号；
#       P3 volume 0 有信号；P4 恢复 100/unmuted 有信号；
#       P5（dOut 是另一个输出设备、target 仅是 sOut，直接写 target 自己的
#       output mute/volume）P5a 基线有信号、P5b/P5c 仍有信号、P5d 恢复后有信号；
#       退出 0。若机器上没有第二个输出设备，fixed --run 退出 2，不会给 PASS。

# 2) 让 sOut 覆盖成为硬要求（没有 P5 的 dOut!=target 拓扑就退出 2）
bash packaging/verify-input-mute.sh --run --yes --require-sout \
  --driver /path/to/D3200Mic.driver
```

说明：

- xcodebuild 的未签名中间产物（`build-packaging-r4/Release/BlackHole.driver`）的
  Info.plist 的 CFBundleName 仍是 `BlackHole`，但 bundle id 已是
  `io.github.lionelsy.d3200mic.driver`。`packaging/build-driver.sh` 会把它复制成
  `dist/r4/D3200Mic.driver`、修正 Info.plist 并 ad-hoc 签名。**默认的 `--driver` 现在是
  已 ad-hoc 签名的 `dist/r4/D3200Mic.driver`**；只有 dist 不存在时才回退到未签名 build 产物。
  安装的是哪一个，就把哪一个传给 `--driver`；ad-hoc 签名会改变可执行文件哈希，拿未/链接器
  签名的中间产物去比对已 ad-hoc 签名的驱动 bundle 会得到 2，这是预期的保护。
  `packaging/build-installer.sh` 默认打包 `dist/r4`，并会拒绝打包比
  `BlackHole.c` 更旧的 driver，避免把修复前二进制装回部署机。
- `--run` 约 30–45 秒内会把默认输出临时切到目标虚拟设备（普通应用声音不再从物理
  扬声器出来），并对目标设备静音/调 0；P5 再把 dOut 切到另一个输出设备、把 target
  留在 sOut。必须显式传 `--yes`。
- 任何修改系统状态的模式（`--run`/`--restore`）都在 `$TMPDIR/r7-input-mute.lock`
  上持锁；第二个实例会退出 2，而不是把对方改过的状态当作“原始状态”保存。`kill -9`
  留下的锁会按 PID + 命令行识别为 stale 后清理。
- 状态在任何修改之前写入 `$TMPDIR/r7-input-mute.state`（`chmod 600`），trap 覆盖
  EXIT/INT/TERM/HUP。状态文件初始为 `completed=0`；只有恢复并通过校验后才标记
  `completed=1`。若上次运行被 `kill -9`（或恢复失败），默认路径上存在
  `completed=0` 的文件时，新 `--run` 会拒绝覆盖并提示先执行
  `bash packaging/verify-input-mute.sh --restore <state-file>`。
  恢复顺序：原默认输出 → 原默认系统输出（若改过）→ 原输出的 osascript 音量/静音 →
  目标自身 out_vol/out_mute/in_vol/in_mute。目标控制最后写，是因为 osascript 只接受
  整数百分比；若 target 就是原默认输出，先写 osascript 再写 6 位小数的目标控制，
  才不会把 `0.812500` 变成 `0.81` 并误报恢复失败。
- P2/P3 的判定 gate 是**目标设备自己的** `kAudioDevicePropertyVolumeScalar`（`volm`）
  与 `kAudioDevicePropertyMute`（`mute`），由脚本内嵌的 CoreAudio helper 按 UID 读写；
  `osascript get volume settings` 只用于保存/恢复**原默认输出**的设置，绝不用作
  P2/P3/P5 的断言。每次静音/调 0 之前都会读回
  `kAudioHardwarePropertyDefaultOutputDevice`，确认目标确实是当前默认输出（P5 则确认
  目标只是 sOut、dOut 是另一个设备），否则在修改前退出 2——避免把原设备静音、
  却让未修复的驱动“通过”。
- 阈值：440 Hz、幅度 0.5、48 kHz/2ch、`bandpass=f=440:width_type=h:w=40`；
  `max_volume > -30 dB` 记为 signal，`<= -70 dB` 记为 silence，中间值一律 INVALID
  （退出 2），不做猜测。
- 安装前想对旧驱动做根因复现的工具分支已不再保留在本文流程中；验收只针对修复后的
  驱动。历史 bundle 的识别只看 bundle 文件名与 bundle ID，不看显示名。

## 7. sOut / dOut 拓扑覆盖

用户报告的真实触发场景是虚拟麦克风处于 **sOut**，dOut 是 EarPods 之类的物理输出。
P2/P3 只覆盖“target 是 dOut”的配置；仅把 target 同时设成 dOut 和 sOut 也不能证明
sOut-only 场景，因为 `osascript set volume` 作用的是 dOut，不是 sOut。

P5 专门构造该拓扑：

1. 选择一个非 target 的输出设备作为 dOut。优先用运行前读到的原默认输出；若原 dOut
   就是 target，则通过 `kAudioDevicePropertyStreamConfiguration` 找一个有输出通道的
   其他设备。
2. 把 target 设为 sOut，读回确认 `default_out != target` 且
   `default_sout == target`；否则在改目标控制前退出 2。
3. 用内嵌 CoreAudio helper 直接写 target 自己的 output mute/volume（这与系统/app
   写虚拟设备控制时走的共享 `gMute_Master_Value`/`gVolume_Master_Value` 相同），
   不经过 osascript。
4. P5a（100/unmuted）必须有信号；P5b（target out_mute=1）与 P5c（target
   out_vol=0.0）对 fixed 驱动必须仍有信号；P5d 恢复后必须有信号。fixed 模式把这四段
   都算进 PASS 条件。

限制：

- fixed `--run` 若找不到第二个输出设备，退出 2（INVALID），不打印 PASS——因为
  无法证明用户报告的拓扑。`--require-sout` 只是把这一点显式化。
- 如果 OS 拒绝设置 `kAudioHardwarePropertyDefaultSystemOutputDevice`，P5 无法构造
  拓扑，同样退出 2；这不等于“已验证 sOut”。操作者可先在系统设置里手工把虚拟麦克风
  `soundcore Work` 设为系统输出，再运行 `--run --require-sout`。
- 若脚本能设置/读回 sOut 但 P5 不能把 dOut 切到另一个设备，仍不是 sOut-only 证明，
  fixed 模式不会给 PASS。
- 实际链路（桥接/Typeless）的手工验证仍可作为补充，但报告里不要把 dOut-only
  的结果写成 sOut-only 覆盖。

## 8. 已知限制与风险

1. **HAL 可能在插件输出静音时停止调用 `WriteMix`**。如果这样，
   `lastOutputSampleTime` 会变旧，freshness 保护仍会让输入静音，即使读路径已不再看
   mute。P2 会区分：target `out_mute` readback = 1、writer 仍活、采集静音 → 要么读路径
   仍有 gate（源码检查已排除），要么 HAL 停了 `WriteMix`；后者需要另一个修复。
   这正是 `--run` 必须上部署机执行的原因。
2. **音量 0 路径缺现场证据**：历史 CoreAudio 日志只看到输出 mute 变化，没有 `lcsv`
   音量变化。P3 用 target `out_vol == 0.0` readback 作为决定性测试；如果 HAL 在更上游
   应用音量，删掉驱动的 `vDSP_vsmul` 可能仍不够，P3 会暴露。
3. **sOut API 依赖 OS 状态**：见第 7 节；构造不了 `dOut!=target, sOut=target` 时
   fixed `--run` 退出 2，不会拿 dOut-only 结果冒充 sOut 覆盖。
4. **驱动代际与 UID**：新驱动的设备 UID 是 `soundcore Work_UID`。从最早
   `soundcoreWork.driver` 升级时 UID 不变（它当年的显示名就是 `soundcore Work`）；
   从第二代 `AnkerMic.driver` 升级时 UID 会变化。安装后默认输入可能回落到别的设备；
   `--check` 会打印 default input，Typeless 必须选 `soundcore Work` 或
   `Auto-detect (soundcore Work)`，并确认系统默认输入没有被切走。App 也会在首页
   （桥接端到端就绪且已连接/录音时显示横幅）与菜单栏 popover 检测系统默认输入并在不是
   `soundcore Work` 时引导切换（只尝试一次，失败会打开系统设置 → 声音 → 输入）；设置页
   「音频链路」在系统输入等状态信息下方也提供常驻的「设为默认输入」按钮（三态均显示，
   只尝试一次，失败会给出手动路径提示）。
   **不要用显示名判断装的是哪一代驱动**，只按 bundle 文件名与 bundle ID 判断。
5. **Typeless Auto-detect 会跟随默认输入**：它可能切到 EarPods 麦克风，表现也是
   “没声音”，但原因不同；本修复不能阻止 app 侧切换。
6. **输出/输入 mute/音量控制对采集变成 no-op**：有意的行为变化，已写入第 4 节。
7. **终端麦克风 TCC**：被拒绝时所有采集都是静音；P1 判 INVALID（2），不会通过。
8. **阈值/格式敏感**：设备采样率转换、通道布局、恰好 440 Hz 的系统提示音都可能
   移动 `max_volume`；P0（无 writer 必须静音）与 target 自身 readback 用于防止误通过，
   -70..-30 dB 之间一律 INVALID。
9. **脚本会读取已安装 HAL bundle 做身份/哈希校验**（`plutil`/`shasum`/`strings`），
   但静态审计拒绝 sudo、安装器、`pkgutil --install`、`launchctl`、写入/重定向到
   HAL 目录；只有只读检查被允许。
10. **`--run` 会短暂改变系统音频状态**：需要 `--yes`、修改前写状态、trap 恢复、
    `--restore` 兜底；恢复校验失败退出 3。`--run`/`--restore` 用
    `$TMPDIR/r7-input-mute.lock` 串行化，第二个实例退出 2；未完成（`completed=0`）
    的默认状态文件会阻止新 `--run`，必须先恢复。`kill -9` 后直接重跑不会再把
    已修改状态当成原始状态。
11. **P0 非静音一律 INVALID（退出 2），不是产品失败**：可能来自刚退出的桥接残留
    （已等待 2.0 s，ring 为 65536/48000 = 1.3653 s）、路由到目标设备的系统提示音，
    或另一个未知 writer。脚本会打印 lsof/pgrep/默认输出诊断并恢复，不会把它算作
    “修复失败”。
12. **默认输入守卫配置键（`autoRestoreDefaultInput`，默认关闭；设置 → 音频链路
    「防止蓝牙耳机抢走麦克风」可开关）**：
    App 的可选后端守卫。启用后（打开设置页开关或把配置键设为 true，按单键写入，保存失败
    回滚并提示），仅当前一个稳定默认输入是 `soundcore Work`、且近期发生设备列表变化或出现
    新的默认设备（例如蓝牙耳机接入/拔出）时，才尝试自动切回虚拟麦克风；用户手动选择的其它输入
    被视为有意选择，通常不会被自动切回（实际表现取决于系统如何触发切换），并撤销后续自动恢复资格。10 s 内第 4 次切回会暂停守卫
    60 s 并发应用内提醒（标题「默认输入守护已暂停」，正文说明自动切回已暂停 60 秒并提示
    可在设置中关闭「自动切回默认输入」）。它不改变驱动层的解耦修复，
    真实蓝牙耳机切换行为仍需真机验收；默认关闭时只保留首页、菜单栏 popover 与设置页的
    检测及手动「设为默认输入」引导。

## 9. 回滚

- 代码层：本修复已经包含在 `blackhole-src/` 的源码里。需要回到修复前行为时，回滚
  对应源码修改并重新构建；构建不会自动应用任何补丁，必须重新构建源码。不要在仓库里
  恢复或引用历史补丁文件。
- 部署层：通过正常打包/安装流程恢复上一版驱动 bundle，重启 coreaudiod，再确认
  默认输出/输入。不要手工 `cp` 到 HAL 目录，也不要跳过签名。
- 数据层：本修复不写设备/本地录音文件，无需数据回滚。

## 10. 与部署文档的关系

`packaging/verify-r4.sh`、[DEPLOYMENT.md](../DEPLOYMENT.md)、[INSTALL.md](../INSTALL.md)
由部署/打包流程维护；公开文档入口见 [docs/README.md](README.md)，术语与架构见
[architecture.md](architecture.md)，旧版驱动代际与迁移见
[migrate-from-preview.md](migrate-from-preview.md)。
本文和 `packaging/verify-input-mute.sh` 是独立文件。第 6 节的部署步骤由
[DEPLOYMENT.md](../DEPLOYMENT.md) 的部署与回滚章节覆盖；
[INSTALL.md 的「常见问题」](../INSTALL.md#常见问题) 可补充“输出静音不影响输入”这条
行为变化（必须注明**部署机验证待执行**，不得写成已验证）。合并进面向用户的文档时，
必须保留第 7 节的 sOut 限制和第 8 节的风险描述，不要把它们简化成“已完全验证”。
