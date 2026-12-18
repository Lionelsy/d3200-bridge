# D3200 Bridge — for soundcore Work（D3200）

把飞书版安克 AI 录音豆（蓝牙广播名 **`soundcore Work`**，型号 **D3200**）变成 macOS 上
可用的麦克风。录音豆经 BLE 连接到一个 Flutter 客户端，客户端把实时音频解码为
**48 kHz / 16-bit / 单声道 PCM**，通过本机回环 TCP 送到一个小的 Swift 桥接，桥接再写入
名为 **`soundcore Work`** 的虚拟声卡。Typeless 等应用把它当普通输入设备即可。

[English README](README.en.md) · [安装说明](INSTALL.md) · [部署与验收](DEPLOYMENT.md) ·
[发布流程](docs/RELEASING.md) · [贡献](CONTRIBUTING.md)

> **发布状态**：首个公开版本是 **1.1.5**（`soundcore-manager/pubspec.yaml` 为
> `1.1.5+7`），当时只发布源码。当前版本 **`1.2.1+13`** 已发布为 tag **`v1.2.1`**：
> GitHub Releases 的二进制资产由 GitHub Actions 从冻结 tag/SHA 构建，属于**未签名、
> 未公证**的 macOS universal 安装包（App 与驱动为 ad-hoc 签名，没有 Apple Developer
> ID）；下载与校验见 [Releases](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.2.1)
> 与 [INSTALL.md](INSTALL.md)，构建、Draft 上传、校验与人工发布流程见
> [docs/RELEASING.md](docs/RELEASING.md)。如果 Release 资产不可用，仍可按
> [INSTALL.md](INSTALL.md) 从源码构建。
> 仓库地址：<https://github.com/lionelsy/d3200-bridge>。
> 许可边界：自有代码 MIT；`blackhole-src/` 中可构建驱动的代码与构建文件为
> GPL-3.0-only，上游文档与品牌素材不重新许可；上游
> `soundcore-manager/` 代码保持 MIT。`flutter_blue_plus` 2.3.10 不是 OSI 开源许可，
> 本项目按非商业项目维护，详见下文与 [THIRD-PARTY.md](THIRD-PARTY.md)。

## 非官方声明

本项目是第三方、非官方项目，与 Anker Innovations、soundcore、飞书 / Lark 均无关联，
未获其背书、赞助或授权。设备协议来自社区逆向与上游开源项目；固件升级后协议可能失效。
「soundcore Work」「Anker」等名称仅用于说明兼容的设备与软件，权利归各自权利人。
本仓库不包含厂商固件、厂商私钥或官方 App 的代码。

**图片权利**：仓库保留的 App 图标、App 内产品图与驱动图标（`D3200Mic.icns`）呈现的是
Anker / soundcore 产品与品牌，权利归 Anker Innovations / soundcore 或其权利人；
`blackhole-src/Images/` 等目录含 BlackHole 品牌素材与 Apple 系统截图，权利归
Existential Audio Inc. 与 Apple。这些图片仅用于说明本项目兼容的硬件与界面，**不在本
项目的 MIT 或 GPL-3.0-only 许可授予范围内**；本项目未获授权再许可这些素材。除图片外的第三方
商标与产品名称同样归各自权利人；本仓库自有的文档与代码按 MIT 授权（见下文）。

## FlutterBluePlus 许可（非商业）

本项目的 BLE 客户端依赖 **`flutter_blue_plus` 2.3.10**，它使用 **FlutterBluePlus
License 1.5**，**不是 OSI 认证的开源许可**：

- 个人、非营利与经认证的教育机构免费；
- 任何营利使用（包括个人的商业使用、以及营利组织内的使用）都需要向权利人取得商业
  许可，且不得再许可；
- 该许可允许个人与非营利组织按许可条件分发源码或二进制，但这不是开源许可，也不能
  被当成 MIT / BSD 一类许可使用。

**本项目按非商业项目维护，不提供商业授权。** 如果你要在营利场景使用、分发或再发布
本项目，请先自行取得 FlutterBluePlus 的商业许可。完整条款与第三方组件清单见
[THIRD-PARTY.md](THIRD-PARTY.md) 与 [LICENSES/](LICENSES/)。

## 这是什么

- **一个 macOS App**：显示名 **D3200 Bridge**，bundle ID
  **`io.github.lionelsy.d3200bridge`**（`soundcore-manager/`，Flutter）。它扫描并连接
  录音豆、控制录音、管理本地录音库，并把实时音频镜像到本机端口。
- **一个虚拟声卡驱动**：bundle 文件 **`D3200Mic.driver`**，bundle ID
  **`io.github.lionelsy.d3200mic.driver`**，内部可执行文件 `D3200Mic`，图标
  `D3200Mic.icns`；设备**显示名是 `soundcore Work`**。它基于 BlackHole 0.7.1
  （GPL-3.0-only）源码修改并改名编译，安装到
  `/Library/Audio/Plug-Ins/HAL/`。
- **一个桥接进程**：`pcm2blackhole`（`bridge/`），App 内置并在启动时自动拉起，
  把 17890 端口的 PCM 写入虚拟声卡 `soundcore Work`，带队列闭环控制与断流恢复。

三者合起来，Typeless 等只认普通麦克风的应用就能直接使用录音豆。

## 两个同名的 soundcore Work

改名后有两样不同的东西都叫 `soundcore Work`，文档与排查时必须按上下文区分：

| 对象 | 名字 | 它是什么 | 在哪里看到 |
|---|---|---|---|
| **蓝牙设备** | `soundcore Work` | 录音豆自己广播的 BLE 名称；App 靠它发现并连接设备 | App 的设备页 / 蓝牙扫描列表 |
| **虚拟麦克风** | `soundcore Work` | `D3200Mic.driver` 提供的 HAL 音频设备；桥接把 PCM 写进它 | 系统「声音 → 输入」、Typeless 的麦克风列表 |

两者同名是刻意的，但它们没有从属关系：前者是硬件，后者是本机驱动。App 连不上录音豆
与虚拟麦克风是否存在无关；系统输入里看不到麦克风也与蓝牙连接无关。

## 产品身份

| 项 | 值 |
|---|---|
| App 显示名 | `D3200 Bridge` |
| App bundle ID | `io.github.lionelsy.d3200bridge` |
| 仓库 | <https://github.com/lionelsy/d3200-bridge> |
| 一键安装包 | `D3200Bridge-Installer.pkg` |
| 独立驱动包 | `D3200Mic-Driver.pkg` |
| 驱动 bundle | `D3200Mic.driver` |
| 驱动 bundle ID | `io.github.lionelsy.d3200mic.driver` |
| 驱动可执行文件 / 图标 | `D3200Mic` / `D3200Mic.icns` |
| 驱动 `CFBundleName` | `D3200 Mic`（内部值，不是虚拟麦克风的显示名） |
| 虚拟麦克风显示名 | `soundcore Work` |
| 蓝牙设备名 | `soundcore Work`（设备广播名，保持不变） |
| 版本 | `1.2.1+13`（发布为 `v1.2.1`）；首个公开版本记为 `1.1.5` |
| 版权 | Copyright (c) 2026 Lionelsy |
| 安全报告 | [GitHub Security Advisories](https://github.com/lionelsy/d3200-bridge/security/advisories/new) |

## 当前状态

- **发布形态。** 仓库始终包含构建所需的全部输入（`packaging/product.env`、驱动图标、
  根许可材料与测试夹具）；`dist/` 不随仓库跟踪。`v1.2.1` 的 GitHub Release 二进制资产
  由 `.github/workflows/release-build.yml` 从冻结 tag/SHA 构建，先上传到
  Draft，经人工复核后发布（见 [docs/RELEASING.md](docs/RELEASING.md)）；这些资产是
  ad-hoc/未签名/未公证的，不能替代真机验收。未使用 Release 时按
  [INSTALL.md](INSTALL.md) 在 macOS 构建机上本机构建。
- 源码可以在**没有真实录音豆**的 Mac 上完成构建；构建过程需要联网获取 Flutter / Dart
  依赖与 CocoaPods 依赖。
- 真机相关路径（BLE 配对与连接、电量、设备按键录音、自动删除、Wi-Fi 批量导出与断点续传、
  热点自动加入、30 分钟 soak）尚未在发布流程中逐项回归，**不能视为已验证**。
- 应用内提醒（含主窗口横幅及其原生主窗口可见性信号）、菜单栏面板里的「最近提醒」与设置页
  开关（提醒 7 项、录音保留里的「同时保留 WAV 副本」`autoGenerateWav`、默认输入守卫
  `autoRestoreDefaultInput`、回读监听空闲休眠 `monitorSleepWhenIdle`、热点自动加入
  `autoJoinSoftAp`）、诊断包导出与设备副本复核入口，以及工作台分栏拖拽与宽度记忆
  `listPaneWidth`、录音库搜索 / 排序 / 多选与列表键盘操作、Wi-Fi 导出续传横幅与热点引导
  弹窗等能力由离线测试与代码事实支撑；上述设置开关已在设置页提供（热点自动连接开关仅在
  系统支持自动加入时显示），分栏把手在三栏工作台（窗口宽 ≥900 pt）中提供。真实硬件上的
  端到端行为（真实蓝牙耳机切换、提示音、热点关联（含等待超时后平台迟到成功落地时的自动
  切回原网络）、回读监听休眠唤醒、真机 Wi-Fi 续传与取消 / 丢弃竞态、主窗口关闭隐藏 /
  菜单栏重开 / 静默启动 / 最小化时的原生可见性推送与横幅清空 / 恢复不补弹等）仍需真机
  验收。`autoGenerateWav`、`autoRestoreDefaultInput` 与 `autoJoinSoftAp` 默认关闭，
  `monitorSleepWhenIdle` 默认开启，提醒开关默认开启；Wi-Fi 断点续传
  不是开关，列表顶部横幅提供未完成批次的继续 / 丢弃入口，热点引导弹窗在单次有界等待
  （每 1.5 s 轮询，最长 2 min，可取消）到设备热点后自动继续一次。
- 离线门禁脚本（`packaging/verify-offline.sh`）与单元测试在仓库内，便于贡献者自查。
  发布提交已在干净检出上通过发布签收门禁
  `packaging/verify-publish-snapshot.sh --head-only --strict-hygiene`（依赖解析、静态分析、
  全量测试、debug 构建、桥接编译、驱动与安装包构建）；真机相关门禁不在其中，见上一条。
- 本地基线是上游 `tacshi/Soundcore` 的 `d296a1c`。上游后续为 firmware 03.56+ 增加的
  绑定密钥认证**不在**本仓库中，与这类固件的兼容性未验证。

## 架构

```
录音豆 soundcore Work (D3200)          ← 蓝牙设备
        │  BLE（FlutterBluePlus）
        ▼
D3200 Bridge（macOS App，Flutter）
        │  实时 Opus 解码 → PCM 48 kHz / 16-bit / mono
        ▼
127.0.0.1:17890（仅本机回环 TCP）
        ▼
pcm2blackhole（App 内置 Swift 桥接，随 App 自动启动）
        ▼
soundcore Work（虚拟麦克风，D3200Mic.driver，改名的 BlackHole 0.7.1）  ← 音频设备
        ▼
Typeless 等应用
```

关键约束（不要改动）：

- 全链路固定 **48 kHz / PCM16 / 单声道**；设备实时流约 160 B / 20 ms。
- 蓝牙设备与虚拟麦克风都叫 **`soundcore Work`**；HAL 驱动 bundle 是
  **`D3200Mic.driver`**（bundle ID `io.github.lionelsy.d3200mic.driver`）。两者同名但
  不是同一个对象。
- 不使用聚合设备（Aggregate Device）；直接使用改名后的 HAL 驱动。
- 桥接按播放器真实播放位置做队列闭环控制：目标 120 ms，连续超过 320 ms 才丢弃陈旧
  积压并跳到实时边缘；readback watchdog 负责识别「引擎在跑但声卡没声」。
- App 对录音状态的通知节流为 150 ms，且必须有尾随补发；菜单栏快照保持 25 个顶层键。

## 功能

- **设备连接**：BLE 扫描、连接、解绑；设备电量和录音状态。已绑定但离线时主按钮显示
  「重新连接已绑定设备」（页面挂载时不自动扫描；点击后打开扫描页并立即重置退避、开始
  扫描）；连接引导、解绑确认等弹窗在矮窗口下可滚动。
- **录音控制**：开始 / 暂停 / 继续 / 结束；菜单栏可直接开始录音、暂停、继续和结束。
- **实时麦克风**：录音进行中把解码后的 PCM 镜像到 `127.0.0.1:17890`，供桥接和可选的
  ASR 客户端各自读取。
- **实时电平与试音自检**：录音时主窗口 live hero 按 10 Hz 显示设备输入电平（5 根
  3×12 电平条；无数据或开启「减弱动态效果」时保持静态）。设置 → 诊断可录 3 秒做
  「试音自检」，给出太轻 / 削波等判定，并显示实测 RMS / 峰值（dBFS）与参考推荐声场，
  可一键切换到推荐声场；电平取自设备输入，不含声场处理。
- **内置桥接**：App 自动启动并监督 `pcm2blackhole`，崩溃自动重启，日志写入 App 容器。
  桥接健康分 engine / TCP / readback 三轴判定，只有三轴都为 up 才显示「正常」；回读轴
  空闲时显示「正常（空闲）」，同样视为端到端就绪。
- **断流恢复**：第二路输入流读回虚拟声卡内容；判定输出无声时自动重建播放引擎。配置键
  `monitorSleepWhenIdle`（默认开启；设置 → 诊断「空闲时暂停回读监听」可开关；下一次启动
  helper 时生效，需重编/重嵌 helper）；为真时 helper 追加 `--monitor-idle-sleep`，回读监听
  在空闲 20 s 后停止并释放监听引擎（让菜单栏麦克风指示灯熄灭）、来音频时重建并唤醒，此时
  App 显示「正常（空闲）」；该模式的唤醒时序仍需真机验证。
- **默认输入守卫（默认关闭，设置页可开关）**：`autoRestoreDefaultInput`
  在系统默认输入原为 `soundcore Work`、且因蓝牙耳机接入/拔出等设备变化被切走时尝试自动切回；
  手动切换输入时通常不会自动切回，实际表现取决于系统如何触发切换；10 s 内切回超过 3 次会暂停守卫 60 s 并发应用内提醒
  （标题「默认输入守护已暂停」，正文说明自动切回已暂停 60 秒并提示可在设置中关闭
  「自动切回默认输入」）。设置 → 音频链路提供「防止蓝牙耳机抢走麦克风」
  开关，并在系统输入行下方常驻「设为默认输入」按钮（只尝试一次，失败回退打开系统设置）。
  真实蓝牙耳机切换效果仍需真机验收。
- **声场模式**：`远端` / `衣领` / `贴嘴` / `原声` 四档，可通过设置页、菜单栏或桥接的
  `--profile` 热切换。前三档是软件 DSP（高通、AGC、噪声门、2 ms 前瞻限幅）；`原声`
  关闭软件声场处理，直接输出设备原始解码音频。只影响虚拟麦克风输出，不改变设备内的
  原始录音。
- **工作台三栏与分栏拖拽**：窗口宽 ≥900 pt 时显示三栏工作台（左侧导航、中间录音库、
  右侧详情），录音库与详情间的 8 pt 把手可拖动（1:1 实时预览，松手才写入），聚焦后也可
  用 ← / → 每次调整 8 pt；宽度范围 300–440 pt、默认 320 pt，窄窗按可用宽夹紧（900 pt 窗
  最大 348 pt、1120 pt 窗最大 432 pt），夹紧不覆盖偏好；宽度持久化为配置键
  `listPaneWidth`，启动时恢复。跨 900 pt 断点保留标签页、搜索词、排序与多选状态。Shell
  底部活动录音条每秒刷新已录时长（局部计时，高频重绘不重置）。
- **本地录音库**：浏览、播放、重命名、批量选择、分享、删除；支持搜索与排序。本地 / 设备
  标签页切换会隔离隐藏页焦点；排序按钮在正常字号且可用宽 ≥420 pt 时显示当前排序状态
  文字（如「按时间 · 新→旧」），更窄或大字号时收起为带「排序：…」Tooltip 的图标按钮；
  多选数量徽章与「其中 N 项不在当前搜索结果中（已一并选中）」提示在不同字号下保持可读，
  列表头部滚动区按 Tab 与搜索行高度预留（最多占窗口高度 45%）。本地列表支持 Esc 退出
  选择、⌘A 选择当前筛选下全部可选行、Delete / Backspace 删除所选，以及行焦点下的
  Space（播放 / 切换选择）、Enter（重命名 / 切换选择）、⌘↓ 打开详情与菜单键 / ⇧F10
  右键菜单。录音默认只保留原始 `.opus`；设置 → 录音保留的「同时保留 WAV 副本」
  （配置键 `autoGenerateWav`，默认关闭）开启后只为之后完成的录音额外生成 WAV，不回填历史；
  播放与分享按需生成 `.ogg`，单条录音可在详情页「更多操作 → 导出为 WAV」显式转换（不受该
  开关限制），历史 WAV 副本仍可用「清理 WAV 副本」删除（清理候选行高至少 56 pt，区块留
  8 pt 间距）。
- **录音详情与批量重命名**：详情页支持空格播放 / 暂停、← / → 后退 / 前进 5 秒（输入框、
  按钮、滑块或文本选区中不拦截）；「…」菜单提供「在 Finder 中显示」与「删除…」；头部
  meta 追加录音时长，录音中 live hero 的暂停 / 结束按钮为 32×32 并带 Tooltip，计时在标题
  最小宽 120 pt 下等比缩放、1 Hz 更新。长标题、设备删除状态行与本地转写标签提供 Tooltip；
  长内容弹窗均可滚动；「减弱动态效果」下不确定进度与加载动画改为静态，列表刷新与行内
  加载改用静态指示。批量重命名对话框提供模板变量胶囊（`{原名称}` / `{序号}` / `{序号:02}` /
  `{日期}` / `{时间}`）与「重置」，模板框默认聚焦；内容宽 <320 pt 时模板区与 <300 pt 时
  操作按钮纵向堆叠，逐项预览溢出时显示完整 Tooltip。
- **Wi-Fi 批量导出**：连接设备 SoftAP 后按协议拉取并解密录音，导出为本地 `.opus`；
  解密或完整性校验失败会放弃本次导出，不会把密文写成可播放文件。导出服务后端带断点
  日志（`wifi_export_journal.json`）：向同一目标目录再次导出同一批文件时，可跳过已提交
  文件继续未完成部分。存在未完成批次时，录音库顶部显示「上次导出未完成」横幅（继续 /
  丢弃；继续会重新开启设备热点并传输剩余文件，丢弃不会删除已导出的文件；传输中可取消）。
  热点引导弹窗改为单次有界等待设备热点（每 1.5 s 轮询，最长 2 min，可取消），等待到
  热点后自动继续导出一次；超时、失败或异常回退到手动凭证
  步骤（打开 Wi-Fi 设置、复制全部凭证或逐项复制 SSID / 密码 / 端点）。
  设置 → 传输在系统支持自动加入时显示「导出时自动连接设备热点」开关（配置键
  `autoJoinSoftAp`，默认关闭，下次导出生效）：为真时代码会在系统支持时尝试自动加入
  隐藏的 SoftAP，结束后恢复原网络，失败则回退为手动连接；等待关联超时返回失败后，若
  平台关联稍后仍以成功落地且原网络记录仍属本次尝试，会自动尝试切回原网络一次（切回
  失败时保留记录供后续重试，不自行重试）；热点关联的真机行为仍需验收。
- **自动删除设备录音**：仅对 App 自己开始、自己结束且本地副本完整的实时会话生效；
  设备按键开始/停止、暂停、断连的录音一律保留（fail-closed）。
- **可选实时转写**：App 是纯客户端，只连接**用户自行配置或自建**的 OpenAI 兼容 ASR
  服务（本地或云端）；默认关闭，不配置时不影响麦克风链路。ASR 服务本身不在本仓库。
  已保存的本地录音也可在详情页「更多操作」或列表右键选择「转写 / 重新转写」；未配置
  ASR 服务时没有该入口。转写直接从 `.opus` 解码，不依赖 WAV。设置页 API Key 默认隐藏
  并可切换显示，表单相对已保存值有改动时显示未保存提示。
- **应用内提醒**：不使用系统通知中心，而是在应用内用提示音、状态栏未读红点、菜单栏面板
  「最近提醒」与主窗口顶部提醒横幅提醒（录音意外断开、电量低、桥接异常、后台转写完成、
  默认输入守卫暂停）。主窗口同一时刻显示一条、额外 FIFO 最多排队 8 条（超出丢最旧），
  5 s 自动收起并可手动关闭；标题最多 2 行、正文最多 3 行并提供完整 Tooltip。主窗口可见性
  由原生主窗口可见性信号（关闭窗口隐藏到菜单栏、静默启动、最小化时为不可见）与
  `AppLifecycleState` 共同决定：原生可见性为 false 或应用进入后台 / 暂停 / 脱离时清空当前
  与队列并忽略新事件，恢复后不补弹；原生可见性未知（通道不可用）时回退应用生命周期判断。
  横幅是顶部浮层，不改变头部与列表布局，只在主窗口内容区渲染，不显示或激活窗口。提醒事件
  只读广播流 `SystemNotifications.events` 仅在投递成功后发射，横幅局部订阅不走全局刷新。「最近提醒」
  只保留本次运行最近 20 条，打开 popover 即标为已读。设置 → 提醒提供总开关「启用提醒」、
  五类分类开关与「提示音」开关，默认全开（关闭总开关时子项置灰并保留各自设置）。设置 →
  诊断提供「导出诊断包…」（自动脱敏，不包含 App 版本号）、「打开隔离
  目录」与「重新校验并删除设备副本」（仅对已保留或状态未知的录音，重新校验通过后才请求
  删除）。
- **菜单栏模式**：App 以 `LSUIElement` 运行，关闭窗口只是隐藏，录音与桥接继续。点击
  状态栏图标打开可滚动面板，包含连接/电量、错误行、录音控制、声场四档、默认输入三态
  与「设为默认输入」、最近提醒，以及「更多…」与「打开工作台」入口。

## 系统要求

**运行（目标机器）**

| 项 | 要求 |
|---|---|
| macOS | **12 及以上**（App、驱动和桥接的部署目标均为 12.0；macOS 12 的系统入口叫「系统偏好设置」，13+ 叫「系统设置」） |
| 架构 | Apple Silicon 与 Intel 均可（驱动与桥接为 universal） |
| 权限 | 安装/卸载驱动需要管理员密码；首次运行需要蓝牙、麦克风权限；Wi-Fi 导出需要本地网络权限 |
| 开发环境 | 使用已构建的 pkg（GitHub Release 或本机构建）时不需要；只能从源码构建时，需要安装下面的 Xcode 与 Flutter |

**构建（构建机）**

| 项 | 要求 |
|---|---|
| macOS | **13.5 及以上**（Xcode 15 的最低宿主；用更高版本 Xcode 时以 Apple 的要求为准） |
| Xcode | **15 或更新**（含 `xcodebuild` 与 Command Line Tools；Flutter 3.50 工具链的最低检查是 Xcode 15） |
| Flutter | **3.50.0 stable**；`pubspec.lock` 只要求 Flutter ≥3.47.0 / Dart ≥3.13.0，**3.47–3.49 未在本项目验证**。安装见 <https://docs.flutter.dev/get-started/install/macos>，用 `flutter --version` 核对 |
| 其他 | CocoaPods（`flutter build macos` 会触发 `pod install`）；`swiftc`、`pkgbuild`、`productbuild`、`codesign`；可选 `ffmpeg`（桥接自测） |
| 网络 | 首次构建需要访问 pub.dev 与 CocoaPods 源 |

运行只需要 macOS 12+ 与管理员权限（安装驱动）。**如果使用已构建的 pkg**，目标机不需要
开发环境；若当前 tag 的 GitHub Release 已发布二进制资产，可直接下载未签名/未公证的
universal 安装包并按 [INSTALL.md](INSTALL.md) 校验安装；如果只能从源码构建，或有发布
限制，则在本机安装 Xcode 15+、Flutter 3.50.0 与 CocoaPods，并按「从源码构建」操作。
构建还需要网络访问 pub.dev 与 CocoaPods 源。**不支持 Windows / Linux**：本项目只提供
macOS 实现。

## 安装

如果对应 tag 的 GitHub Release 已发布资产，下载同一 Release 的
`D3200Bridge-Installer.pkg` 与 `SHA256SUMS.txt`，校验 `shasum -a 256 -c SHA256SUMS.txt`
全 `OK` 后按 [INSTALL.md](INSTALL.md) 的「方式 A」安装（未签名/未公证，Gatekeeper 放行
见 INSTALL）。若尚无 Release 资产，先按下一节在本机构建安装包；`dist/` 里的文件（如果
本机构建过）只是构建产物，由 Release 工作流单独生成发布资产，不会直接上传本机 `dist/`。

`D3200Bridge-Installer.pkg` 会同时安装 App 与驱动。安装与首次配置的
完整步骤、Gatekeeper 放行、卸载和迁移见 [INSTALL.md](INSTALL.md)。摘要：

1. 先退出菜单栏里正在运行的旧版本 App（旧进程可能占用 17890 或指向旧设备名）。
2. 运行 `sudo installer -pkg "D3200Bridge-Installer.pkg" -target /`，或在 Finder 里
   双击并输入管理员密码；未签名/未公证的包会被 Gatekeeper 拦截，按 INSTALL 的说明放行。
3. 打开 `D3200 Bridge`，允许**蓝牙**与**麦克风**权限；Wi-Fi 导出首次需要**本地网络**权限。
4. **系统设置（macOS 12 为系统偏好设置）→ 声音 → 输入**选择 **`soundcore Work`**（虚拟麦克风）。
5. Typeless 的麦克风选择 **`Auto-detect (soundcore Work)`** 或 **`soundcore Work`**；
   Typeless 自身也需要麦克风权限（部分版本还需要辅助功能权限）才能出字。

从第二代 `AnkerMic.driver` 升级的用户必须重新选择输入/输出与 Typeless 麦克风，原因见
[INSTALL.md 的「升级与迁移」](INSTALL.md#升级与迁移)。

## 从源码构建

在仓库根目录依次执行（构建本身不需要 `sudo`）：

```bash
./packaging/build-driver.sh
./packaging/build-installer.sh --build-app
```

公开树包含构建所需的全部输入：`packaging/product.env`、驱动图标
`blackhole-src/BlackHole/D3200Mic.icns`，以及根 `LICENSE`、`NOTICE`、
`THIRD-PARTY.md`、`LICENSES/`。打包脚本在缺少这些输入时会 fail-closed；源码树不需要
再打任何补丁，也不依赖未公开的历史文件。

- 第一条构建 universal 驱动，产物在 `dist/r4/`（`D3200Mic.driver` 与
  `D3200Mic-Driver.pkg`）。
- 第二条用 `--build-app` 先做一次 Flutter release 构建，再编译 universal 桥接、嵌入、
  重签 App，最后打包驱动与 App，输出到 `dist/`。
- **不要**先手动 `cd soundcore-manager && flutter build macos --release` 再跑
  `build-installer.sh`：`--build-app` 会重新构建一次，而手动 `flutter build` 不会重嵌
  helper，容易得到「新 helper + 旧 App」或重复构建。
- 末尾会自动运行 `packaging/verify-r4.sh --require-deployable`；失败时这份 `dist/`
  不可安装。

细节与卸载见 [INSTALL.md](INSTALL.md)，打包脚本说明见 [packaging/README.md](packaging/README.md)。

## 使用

1. 给录音豆开机/唤醒，确认它没有连在手机上；关闭手机蓝牙（或至少关闭飞书），避免
   录音豆被手机占用。设备不在可发现状态时，App 扫描不到它。
2. 打开 App，在「设备」页扫描并连接 `soundcore Work`（蓝牙设备）。
3. 在 App 里点录音，或按录音豆上的按键开始录音。只有设备处于录音状态时才会推送实时流。
4. 对录音豆说话，Typeless 应开始出字。若 Typeless 没反应，先确认系统输入和 Typeless
   麦克风都选了 `soundcore Work`（虚拟麦克风），再确认 Typeless 有麦克风权限。
5. 结束后可在 App 的本地录音库里播放、重命名或分享；「用完删除设备录音」默认开启时，
   满足完整性判据的本次会话会从设备删除。Wi-Fi 批量导出还需要 macOS 的「本地网络」
   权限，首次导出时按系统提示允许。

## 已知限制

- **端到端有约 1–1.5 s 固有延迟**：来自设备固件 / BLE 流水线，桥接无法消除。说完稍等
  再按结束键，或改用设备录音后转写。
- **不要使用聚合设备**：把只含虚拟声卡的聚合设备设为默认输入会让环回静音；请直接使用
  `soundcore Work`（虚拟麦克风）。
- **虚拟麦克风与蓝牙设备同名**：两者都叫 `soundcore Work`，排查时先确认你操作的是系统
  输入里的音频设备，还是蓝牙扫描列表里的硬件。
- **本机回环端口无鉴权**：App 启动时就会监听（bind）`127.0.0.1:17890`（与是否连接设备
  无关），但只有设备处于录音状态时才会有 PCM 数据；空闲时连接不会收到音频。同机其它
  进程可以连接并读取录音期间的 PCM。这是本机威胁模型的一部分，详见
  [SECURITY.md](SECURITY.md)。
- **pkg 未签名、未公证**：App 与驱动为 ad-hoc 签名，首次打开会被 Gatekeeper 提示；
  没有 Developer ID 无法消除该提示，但可右键 pkg/App → **打开**（或到「安全性与隐私
  （macOS 12）/ 隐私与安全性（macOS 13+）」点 **仍要打开**）放行本次安装。
- **实时流只存在于录音状态**：设备不在录音时 17890 端口没有数据，不代表桥接损坏。
- **不要与官方 BlackHole 混用**：`BlackHole2ch.driver` 可以与本项目的驱动共存，但系统
  输入与 Typeless 不要选错设备，也不要建聚合设备。
- **固件兼容性未穷举**：协议在固件升级后可能变化；当前基线不含 firmware 03.56+ 的绑定
  密钥认证。App 会在设备页、首次连接引导与连接/绑定失败提示里给出固件版本提示
  （03.56+ 可能要求绑定密钥认证、高于已验证基线 04.92 的固件兼容性未验证），只提示，
  不改变绑定与录音行为。
- **依赖许可限制**：`flutter_blue_plus` 2.3.10 对营利使用要求商业许可，且禁止再许可；
  本项目不改变该限制，也不提供商业授权。
- **仅 macOS**：没有 Windows 或 Linux 实现；桥接依赖 CoreAudio / AVFoundation，驱动是
  macOS HAL 插件。
- **新增能力的真机与界面状态**：应用内提醒（含主窗口横幅及其原生可见性信号）、默认输入
  守卫、桥接回读监听空闲休眠、Wi-Fi 导出断点记录与热点自动加入、WAV 副本开关的离线测试
  已覆盖，设置页已提供提醒 7 个开关、「同时保留 WAV 副本」「防止蓝牙耳机抢走麦克风」
  「空闲时暂停回读监听」「导出时自动连接设备热点」以及诊断操作入口；录音库顶部续传横幅、
  Wi-Fi 热点引导弹窗、工作台分栏拖拽与 `listPaneWidth` 宽度记忆、主窗口提醒横幅与录音库
  列表键盘操作已提供界面入口。但真实蓝牙耳机切换、提示音、热点关联（含等待超时后平台
  迟到成功落地时的自动切回原网络）、真机 Wi-Fi 续传 / 自动继续（含忙碌或准备窗口拒绝
  重复开始、取消 / 丢弃使准备中的续传失效的竞态）、回读监听休眠唤醒，以及主窗口关闭
  隐藏 / 菜单栏重开 / 静默启动 / 最小化时的原生可见性推送与横幅清空 / 恢复不补弹仍需在
  真机上逐项验收。默认关闭的是 `autoGenerateWav`（同时保留 WAV 副本）、
  `autoRestoreDefaultInput`（默认输入守卫）与 `autoJoinSoftAp`（热点自动加入）；
  `monitorSleepWhenIdle`（回读监听空闲休眠）与提醒相关开关默认开启，Wi-Fi 断点续传不是开关。

## 术语

| 术语 | 在本文档里的意思 |
|---|---|
| **PCM** | 未压缩的音频采样。本项目固定 48 kHz、16-bit、单声道、小端。 |
| **helper / 桥接** | `pcm2blackhole` 进程：把 17890 的 PCM 写入虚拟麦克风 `soundcore Work`。它由 App 启动并监督。 |
| **engine / TCP / readback 三轴** | 桥接健康的三条独立证据：播放引擎在跑、已连上 17890、第二路输入流能从声卡读回声音。三轴都为 up 才显示「正常」；配置键 `monitorSleepWhenIdle` 开启（默认）并处于休眠时回读轴为 idle，显示「正常（空闲）」（非故障）。 |
| **readback watchdog** | 第二路输入流读回虚拟声卡内容；发现「引擎在跑但没声」时自动重建引擎。 |
| **fail-closed** | 无法确认安全/完整时选择「不删除、不继续、不输出」，而不是猜测放行。例如自动删除设备录音只删能证明归属和本地副本完整的 take。 |
| **take** | 设备端的一次录音文件及其归属/完整性元数据；同一 `fileId` 可能对应多次 take。 |
| **SoftAP** | 录音豆自己开的热点。App 连接它做 Wi-Fi 批量导出；SSID/密码由设备时间戳派生。 |
| **HAL / 虚拟声卡** | macOS 的音频驱动层。本项目安装的 `D3200Mic.driver` 在系统里显示为 `soundcore Work`。 |
| **聚合设备（Aggregate Device）** | macOS 把多个音频设备组合成一个的逻辑设备。本项目明确不使用；它会让环回静音。 |
| **AGC / 噪声门 / 2 ms 前瞻限幅** | 桥接的软件 DSP：自动增益、低于阈值的底噪压掉、用 2 ms 未来样本防止削波。只影响虚拟麦克风输出。 |

## 可选：实时转写

App 的「实时转写」是可选功能，默认关闭：

- App 只作为客户端连接**用户自行配置或自建**的 OpenAI 兼容 ASR 服务（本地或云端），
  不安装模型、不启动本地 ASR 运行时、不下载权重。
- **ASR 服务的实现与部署材料不在本仓库中**；本仓库只保留 App 侧的客户端功能代码。
  它是可选功能，不是麦克风链路的必需部分。
- 在 App 设置页填写服务根地址（不要带 `/v1`）、模型与语言，保存后按需开启。设置页
  内置三条 OpenAI 兼容快速预设（OpenAI / Groq / 本地服务；地址一律不带 `/v1`），选中
  后自动填地址、模型与推荐的传输模式，仍可手动修改任意字段。API Key 默认隐藏并可切换
  显示，表单相对已保存值有改动时显示未保存提示。
- 「发送测试音频」用 1.5 秒代码合成音向当前表单地址发一次真实上传，只证明「服务接受
  上传并返回响应」，不证明录音链路，也不证明流式模式。whisper.cpp / mlx-whisper 这类
  本地服务需要先写一个 OpenAI 兼容的 shim，仓库不含 shim。
- 已保存的本地录音也可在详情页「更多操作」或列表右键选择「转写 / 重新转写」，使用同一套
  ASR 配置；未配置服务时没有该入口，实时开关关闭时同样可用（会把该录音上传到配置的
  服务）。
- 使用云端 ASR 时音频会离开本机，受服务商条款约束；只用 `soundcore Work` 虚拟麦克风
  + Typeless 时，音频只在本机回环内流动。

## 目录结构

| 路径 | 说明 |
|---|---|
| `soundcore-manager/` | Flutter macOS App：BLE、录音、PCM 镜像、本地库、可选 ASR 客户端 |
| `bridge/` | Swift 桥接 `pcm2blackhole`（App 内置；也可独立调试） |
| `blackhole-src/` | 虚拟声卡源码（BlackHole 0.7.1 的修改版；可构建驱动的代码与构建文件按 GPL-3.0-only 授权） |
| `packaging/` | 驱动、App、安装包的构建脚本，校验、卸载与离线门禁 |
| `docs/` | 补充说明、设计规格与验证门禁 |

`dist/` 是本机构建产物目录，不随仓库跟踪；发布资产由 Release 工作流在 GitHub Actions
从冻结 tag 生成，不来自本机 `dist/`。

## 文档

- [INSTALL.md](INSTALL.md)：安装（Release 未签名 pkg 或本机构建）、首次配置、升级与迁移、卸载、常见问题。
- [docs/RELEASING.md](docs/RELEASING.md)：未签名二进制 Release 的构建、Draft 上传、校验、人工发布与许可/验收清单。
- [DEPLOYMENT.md](DEPLOYMENT.md)：部署机验收、30 分钟 soak、看门狗验收与回滚。
- [bridge/README.md](bridge/README.md)：桥接原理、调试与自测。
- [packaging/README.md](packaging/README.md)：打包、校验与安装包结构。
- [soundcore-manager/README.md](soundcore-manager/README.md)：App 的结构、构建与测试。
- [docs/audio-input-independence.md](docs/audio-input-independence.md)：虚拟声卡输入与
  输出静音/音量解耦的根因与验证状态。
- [docs/contributing/verification.md](docs/contributing/verification.md)：各门禁覆盖
  什么、什么才算通过、什么必须记为 blocked。
- [docs/ui/design-technical-spec.md](docs/ui/design-technical-spec.md)：菜单栏、多选与
  分阶段实施的交互与技术规格。
- [docs/ui/design-visual-spec.md](docs/ui/design-visual-spec.md)：音频工作台的视觉设计
  规格。
- [CONTRIBUTING.md](CONTRIBUTING.md)：开发约定、硬性技术约束与验证要求。
- [SECURITY.md](SECURITY.md)：威胁模型、漏洞报告渠道与已知风险。

## 贡献

欢迎 issue 与 pull request。提交前请：

1. 阅读 [CONTRIBUTING.md](CONTRIBUTING.md) 与
   [docs/contributing/verification.md](docs/contributing/verification.md)。
2. 保持音频链路为 48 kHz / PCM16 / 单声道；保持蓝牙设备与虚拟麦克风都叫
   `soundcore Work`，驱动身份只按 bundle 文件名与 bundle ID 判断。
3. 至少运行相关的 `flutter analyze` 与定向 `flutter test`；涉及桥接时说明验证方式。
4. 不要在 PR 中提交构建产物、真实录音、密钥或厂商固件。

## 安全

漏洞与隐私问题请按 [SECURITY.md](SECURITY.md) 的方式，通过
[GitHub Security Advisories](https://github.com/lionelsy/d3200-bridge/security/advisories/new)
私下报告，不要先公开 issue。威胁模型与已知风险（本机 17890 回环、可选云端 ASR、
SoftAP 导出）见该文件。

## 许可证与第三方内容

- **自有代码采用 MIT**：`bridge/`、`packaging/`、文档，以及 `soundcore-manager/` 的
  本地修改与新增部分，版权为 **Copyright (c) 2026 Lionelsy**。根 [LICENSE](LICENSE)
  是 MIT 全文加适用范围说明；[NOTICE](NOTICE) 记录归因、图片权利与排除项。
- **`blackhole-src/` 中可构建驱动的代码与构建文件按 GPL-3.0-only 授权**：它是
  BlackHole 0.7.1 的修改版；GPL 范围包括 `BlackHole/` 下的 C 源码与 plist、
  Xcode 工程及其 workspace/scheme、`BlackHoleTests/`、`Installer/` 与
  `Uninstaller/` 下的安装/卸载脚本，并带修改声明；完整许可见
  [blackhole-src/LICENSE](blackhole-src/LICENSE)。该目录中的上游文档与品牌素材
  （如 `CHANGELOG.md`、`VERSION`、`Images/`、`BlackHole.icns`）不由本项目重新许可，
  权利归各自权利人。
- **`blackhole-src/README.md`** 是本项目重写的驱动说明，不是上游 README，作为仓库
  文档按 MIT 授权。
- **`soundcore-manager/` 上游代码保持 MIT**：来自
  [tacshi/Soundcore](https://github.com/tacshi/Soundcore)
  （Copyright (c) 2026 Rocky Shi）；上游版权与许可全文原样保留在
  [soundcore-manager/LICENSE](soundcore-manager/LICENSE)。
- **图片不在本项目许可授予范围内**：App 图标、App 内产品图与驱动图标呈现
  Anker / soundcore 产品与品牌；`blackhole-src/Images/` 含 BlackHole 品牌素材与 Apple
  系统截图。权利归各自权利人，本项目未获授权再许可。
- **FlutterBluePlus 2.3.10**：FlutterBluePlus License 1.5（非 OSI）。个人、非营利与
  经认证的教育机构免费；任何营利使用（含个人商业使用）需要商业许可，且禁止再许可。
  本项目按非商业项目维护。
- **其余第三方组件**：libopus（BSD-3-Clause）、Flutter/Dart（BSD-3-Clause）、
  Material Icons（Google，CC BY 4.0，署名与许可链接见 [NOTICE](NOTICE)）、
  pointycastle / scrypt（MIT + Apache-2.0）等依赖的完整声明见
  [THIRD-PARTY.md](THIRD-PARTY.md) 与 [LICENSES/](LICENSES/)。
- **分发驱动二进制时**：按 GPL-3.0-only 随包提供对应源码或书面 offer，见
  [THIRD-PARTY.md](THIRD-PARTY.md) 的 GPL 章节。GitHub Release 工作流会把固定 tag 的
  源码归档、`LICENSE`、`NOTICE`、`THIRD-PARTY.md` 与 `LICENSES.tar.gz` 与驱动二进制放在
  同一 Release 中；详见 [docs/RELEASING.md](docs/RELEASING.md)。

以上是事实与许可范围说明，不构成法律意见；对外分发前建议咨询律师。

## 上游与致谢

- [tacshi/Soundcore](https://github.com/tacshi/Soundcore)：上游的 Flutter 客户端与协议笔记
  （MIT）。本仓库的 `soundcore-manager/` 是其衍生作品。
- [ExistentialAudio/BlackHole](https://github.com/ExistentialAudio/BlackHole)：HAL 虚拟
  声卡（GPL-3.0-only）。
- 以及 Flutter、Dart、FlutterBluePlus、just_audio、flutter_opus 等第三方依赖的作者。
