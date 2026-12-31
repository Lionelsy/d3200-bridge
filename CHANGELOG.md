# Changelog

本文件记录本项目值得注意的变更。格式参考
[Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，版本号遵循
[语义化版本](https://semver.org/lang/zh-CN/)。

> **非官方声明**：本项目是非官方、社区驱动的本地互操作工具，与 Anker Innovations、soundcore
> 及字节跳动 / 飞书（Lark）没有隶属、赞助、授权或背书关系；「Anker」「soundcore」「飞书」
> 等名称与商标归各自权利人所有。固件或服务端升级后，本项目依赖的设备协议可能失效。

版本号事实（可在仓库内核对）：

- 首个公开版本是 **1.1.5**，源码版本 `1.1.5+7`（`soundcore-manager/pubspec.yaml` 的
  `version`）。
- 当前源码版本是 **`1.10.0+22`**（准备发布为 **`v1.10.0`**，目标平台为 Apple Silicon（arm64）与
  macOS 14.0+）；此前已发布的最新版本为 `v1.9.0`（源码 `1.9.0+21`，提交 `997b61d`，2026-12-30
  发布为 Latest，14/14 资产）。
- 更早的已发布版本：`v1.8.0`（`1.8.0+20`，提交 `61a1ebc8`）、`v1.7.1`（`1.7.1+19`，提交 `b13d924b`）、
  `v1.6.0`（`1.6.0+17`，提交 `42d5f6eb`）、`v1.5.0`（`1.5.0+16`，提交 `dfade6b`）、`v1.4.0`
  （`1.4.0+15`，提交 `a30abf7`，均 arm64 / macOS 14.0+）以及面向 Intel Mac 与 macOS 12/13 的
  legacy 版本 `v1.3.0`（`1.3.0+14`，提交 `f3fab08`，universal / macOS 12.0+，不含 `pcm2text`）。
  已发布 tag 均不可移动。
- 公开历史从全新的单一根提交开始；此前只在本地出现过的版本与构建记录不在公开历史中，
  所以不列旧版本条目或提交号。
- 本文件只记录代码与构建层面的变化。涉及 BLE 配对/电量、设备按键录音、自动删除、驱动重载
  等硬件行为的变化，在真机验收前不会写成“已验证”。

## [Unreleased]

## [1.10.0+22] — 2026-12-31

`1.10.0+22` 准备发布为 tag `v1.10.0`（目标平台为 Apple Silicon（arm64）与 macOS 14.0+）。本版本完成原生 macOS 菜单栏弹出面板的 **Linen Cobalt** 全面重构、主界面桌面质感精修，并落齐真机验收提出的物理按键录音只读保护、设置页两张统一卡片重构、登录项自动刷新与录音期 WAV 统计修复，新增 132 项 Flutter 回归测试与 11 项原生菜单栏 XCTest（全量 Flutter 测试达 4,836 项通过 / 0 失败 / 0 跳过，原生 `RunnerTests` 545/545 通过）。

### Added & Changed

- **原生 macOS 菜单栏弹出面板 Linen Cobalt 改版**：
  - 全面重构菜单栏 Popover 视觉与交互，对齐主工作台的暖亚麻浅色 / 暖炭亚麻深色与钴蓝体系并同步应用内主题偏好（跟随系统 / 浅色 / 深色）；
  - 录音实时卡片接入 100 ms 真实电平条与计时状态、独立四档声场胶囊（远端 / 衣领 / 贴嘴 / 原声）、默认输入状态行、紧凑「更多…」底部菜单与完整无障碍标识符体系；
  - 从弹出面板打开「更多… >」时自动隐藏重复的「声场模式 >」及其前置分隔线，右键菜单栏图标仍保留完整传统菜单。
- **主工作台 Linen Cobalt 桌面精修**：
  - 进一步精修桌面端字阶、自定义图标比例、开关/分段/音频控件质感与实时录音 Live Hero 布局对齐，与菜单栏弹出面板形成一致的 macOS 视觉语言。
- **设置页「存储与诊断」两卡片重构与双语文案精简**：
  - 合并原三张零散卡片为两张统一布局的 macOS 分组卡片：**录音存储与保留**（用完自动清理设备录音、额外保存 WAV 副本、本地录音目录 / 隔离目录、清理设备残留录音）与 **音频桥接与诊断**（空闲时暂停音频监听、桥接日志、故障诊断包）；
  - 引入按实测按钮宽度自适应换行的 `_SettingsActionRow`，常规字号保持左右并排、窄宽或大字号自动右对齐换行；同步精简中英 ARB 文案并移除内部技术术语。
- **设置 → 启动与窗口自动同步登录项状态**：
  - 移除手动「刷新状态」按钮，监听应用回到前台（`AppLifecycleState.resumed`）静默自动刷新系统登录项状态，刷新期间不闪烁进度行也不阻塞开关点击；常规已开启/未开启状态下隐藏冗余单行状态文本。

### Fixed

- **物理按键发起录音严格只读保护与 Hero 防截断提示**：
  - 在 `RecorderController` 层以 fail-closed 方式拦截由录音豆物理按键发起或所有权未证实的活动录音上的暂停 / 继续 / 结束控制帧（含快捷键与退出 App 清理流程），补齐跨文件长暂停 memo 复用与接管边界防护；
  - 主窗口 `EmbeddedLiveHero`、设备页、详情页与菜单栏（严格维持 `MenuBarSnapshot` 25+4 键与 `MenuBarStrings` 58 键冻结契约）统一置灰录音控制按钮并展示明确说明；`EmbeddedLiveHero` 原空白计时区填充「设备按键发起 / 请在录音豆上按键结束，设备原文件自动保留」，按真实字体度量与 0.5% 步进自适应缩放避免窄窗与大字号省略号截断。
- **录音期间左侧存储条 `WAV N · 可清理约 0 B` 修复**：
  - 拆分存储条统计扫描与清理面板安全闸门：录音或传输期间左侧存储条正常显示真实可清理 WAV 字节数且不被空计划覆写缓存，同时完整保留清理面板与全部删除入口的录音期拦截保护。

验证边界：本轮已通过 `flutter gen-l10n` 新鲜度、`flutter analyze`（0 issues）、全量 `flutter test --concurrency=3`（4,836 项通过 / 0 失败 / 0 跳过）、亮屏解锁下的全量原生 `RunnerTests`（545 项通过 / 0 失败，含 32 项 `MenuBarLayoutTests`）、`packaging/verify.sh --require-shellcheck`（60/60 PASS）及本地完整安装包 `packaging/verify.sh --deployable`（169/169 PASS），并在真机上完成本轮界面与菜单栏验收；全机型长时间 30 分钟稳定性（soak）与多版本系统边界仍以实机环境为准。

## [1.9.0+21] — 2026-12-30

`1.9.0+21` 准备发布为 tag `v1.9.0`（目标平台为 Apple Silicon（arm64）与 macOS 14.0+）。本版本解决真机反馈的 Wi-Fi 导出归属误报、分段控件错位与排版失衡、批量删除反馈不显眼等核心体验问题，将桌面端视觉整体升级至 **Linen Cobalt（亚麻与钴蓝）** 浅/深双模式主题，并新增 391 项自动化回归测试（全量 Flutter 测试达 4,704 项通过 / 0 失败 / 0 跳过）。

### Fixed

- **Wi-Fi 导出归属稳定化与校验时序**：
  - 录音归属键改为硬件 MAC 地址（`mac:<address>`，未知 MAC 时暂回退 BLE ID），在启动、绑定设备 UUID 轮换广播、验证重连与会话中学到 MAC 时原地迁移来源索引、take 记录与 Wi-Fi 续传计划，不同录音豆严格隔离永不串并；
  - 彻底修复 macOS 退出录音豆 SoftAP 后 CoreBluetooth 轮换外设 UUID 导致全部完好导出文件误报「未通过完整性校验」的问题；文件校验改为在关闭设备热点与 BLE 重连之前执行（续传链路一致）；
  - 同步修补 WAV 派生与预启动空闲探测期间学到 MAC 的两处边界，自动删除闸门额外校验来源归属与盘面文件一致；
  - 重构 Wi-Fi 导出结果弹窗为分阶段结论视图（区分完整性、WAV 转换、归属与缺失/不可用原因，明细折叠并支持复制诊断），录音库横幅在校验期间展示明确「校验中」状态。
- **分段控件几何对齐与设置页下拉框排版**：
  - 重构 `AdaptiveSegmented<T>` 并与录音库 `_LibraryTabs` 共享统一轨道/滑块坐标系（36 pt 轨道 / 32 pt 滑块，Fill 与 Fit 两种宽度模式，相邻未选中项间 1 px 细分隔线，2.0× 缩放与英文长标签自动降级），彻底消除滑块错位、文字挤左、高度虚高与深色滑块发暗问题；
  - 修复设置页 ASR 等全部 `DropdownButton` / `DropdownButtonFormField` 继承 `titleMedium (15/600)` 粗黑字体的问题，显式收敛至 `13/19 w400` 常规字重，并在宽卡片（≥ 480 pt 常规缩放）启用左标签 + 右控件两栏 macOS 表单布局；设置分类内容区统一顶端对齐防止切换跳动。

### Changed & Added

- **Linen Cobalt（亚麻与钴蓝）双模式视觉与全局 macOS 排版**：
  - 全 App 迁移至暖亚麻浅色与暖炭亚麻深色双模式调色板，采用钴蓝主强调色与独立阅读高亮色（小号红字采用满足 WCAG ≥ 4.5:1 的深红语义色，正文对比度浅色 10.99:1 / 深色 12.29:1）；统一精致线条图标、34×34 pt 声波列表图标底、平整沙色分组卡片（Paper → Card → Control 三层秩序）与紧凑钴蓝播放条；
  - 全新实时录音 Live Hero 卡片由真实 `RecorderController.liveInputLevel`（100 ms PCM 窗口、80 格 8 秒环形历史缓冲）驱动钴蓝电平柱状图，无假随机波形且局部重绘不拖累主界面；
  - 全局 `AppType` 规范收敛至 `w400` / `w500` / `w600` 并清理业务界面散落硬编码字号；详情页文字稿统一为 `16/26 pt` 舒适排版与 `8 pt` 段距，去掉时间戳常态灰底胶囊（Hover / 播放高亮钴蓝，当前播放段柔和底色）。
- **统一内联批量任务进度条与强化「选择 / 完成」胶囊**：
  - 在录音库两个页签列表上方固定 48 pt 内联 `BatchTaskStrip`，统一承载设备批量删除、本地批量删除、BLE 批量下载与本地批量转写；其生命周期独立于选择模式与列表是否为空（中途点「完成」或删空列表后仍完整可见）；
  - 设备批量删除严格按两阶段呈现（逐条发令 `index / total` → 清单核对不确定态进度条 → 按 `DeviceDeleteBatchOutcome` 展示结果；全部成功停留 4 秒淡出，部分未确认保留原位「重试」且严格仅与失败快照交集，绝不误删后选条目，不渲染假停止按钮），删除后显式刷新设备容量；批量结果不再占用顶栏状态行；
  - 搜索栏旁「选择 / 完成」升级为清晰浅蓝胶囊（`13/18 w500`、28 pt 视觉高 / 40 pt 点击区 / 2 pt 焦点环，任务进行中悬停提示「退出选择，任务将继续」）。
- **逐条语音转文字分段独立复制按钮**：
  - 详情页每个分段行最右侧固定预留 32 pt 操作列，鼠标 Hover 或键盘 Tab 聚焦时淡入 28×28 pt 复制按钮（对齐正文首行，显隐零折行跳动；未显现时屏蔽指针误触并保持无障碍可激活）；
  - 仅复制该段纯文本（不含时间戳与序号），剪贴板写入成功后局部切换绿色对勾 1.2 秒（切录音/重载/文本变动立即重置），同时用 `SelectionContainer.disabled` 完整保护外层 `SelectionArea` 跨段拖选与键盘播放快捷键。

验证边界：本轮已通过 `flutter gen-l10n` 新鲜度、`flutter analyze`（0 issues）、全量 `flutter test --concurrency=3`（4,704 项通过 / 0 失败 / 0 跳过）、Swift 桥接全部 4 套离线测试、`engine/tests/run.sh`（全部离线测试 + 26 项 `build-helper` 检出测试）、`packaging/verify.sh --require-shellcheck`（60/60 PASS）及本地完整安装包 `packaging/verify.sh --deployable`（169/169 PASS）。真机蓝牙/UUID 轮换、Wi-Fi 热点、BLE 批量删除、系统剪贴板与 VoiceOver 仍按实机验收边界处理。

## [1.8.0+20] — 2026-12-29

`1.8.0+20` 准备发布为 tag `v1.8.0`（目标平台为 Apple Silicon（arm64）与 macOS 14.0+）。本版本完成全链路深度安全、数据完整性、性能与工程门禁加固，新增超过 1,000 条回归与性能测试（全量 Flutter 测试达 4,313 项通过 / 0 失败 / 0 跳过）。

### Fixed

- **自动删除安全与发包前复核**：
  - 普通自动删除、预启动排空与失败重试统一读取本次 `done` 之后发起的完整可信设备清单（`DeviceDeletePermit`），忽略无代次旧清单页，大小矛盾直接撤销授权；
  - 在真正交付 BLE 发送的同步守卫中再次核验开关、连接、录音令牌、设备空闲态及本地文件指纹（`LocalFileFingerprint`），本地文件在抽样或排队期间消失/篡改/替换时零删除写入。
- **录音身份、原子发布、传输校验与 WAV 版本一致**：
  - 为本地离线导出登记来源设备、录音身份与文件版本（`ExportProvenanceIndex`、`ExportIdentity`），跨设备同编号或碰撞时不误认、不静默覆盖旧字节；
  - BLE 离线拉取拆开校验短头 `fileId` 与长度字段，检测冲突重传并保底旧副本，单文件取消在重命名前复查代次与所有权；
  - Wi-Fi 续传记录区分临时写入与正式发布完成，防止同长度旧文件误消续传计划；
  - 暂停 >2 s 后继续录音时旧 WAV 立即退出首选，仅当转码输入匹配最终源版本才发布，避免首选音频缺失后半段。
- **转写隐私安全、冷启动兜底与截断透传**：
  - 批量转写与设备端「下载并转写」启动时锁定目的地身份（服务、协议、主机/路径、模型与凭据版本）；中途切换或修改配置/关闭服务立即暂停余项并弹窗明确展示新目的地，用户同意前零未授权请求；
  - 本地录音删除成功后同步撤销该录音及对应 take token 的全部转写写入权，迟到 `final`/`partial` 无法在内存或磁盘双索引复活已删文字稿；
  - 短录音早于本地 MLX 引擎冷启动就绪前停止时，在有界等待窗口（默认 10 s）内等待引擎就绪并交付缓存音频，不再静默吐出空终稿；启动失败或超时明确提示可从详情页重转写；
  - 本地引擎返回的 `truncated=true` 与 `notice` 贯通离线、实时、批量统计、界面与落盘，且离线重转写得到截断结果时保留已有完整旧稿。
- **热词词典与 ASR 配置编辑器并发保护**：
  - 热词管理弹窗在首轮异步读盘完成前禁用全部写入与导出并保留输入，损坏/不可读文件呈现显式失败态与恢复操作；`HotwordStore` 增加串行队列与 `revision` 冲突校验，杜绝加载期或并发编辑静默覆写；
  - ASR 配置编辑器每次配置/密钥改动递增编辑版本并立即清除旧测试结果、丢弃过期测试响应、保存期间锁定全部输入；草稿测试与磁盘 `verifiedAt` / 全局健康严格隔离，仅在配置与凭据与已存项完全一致时才落盘 `verifiedAt`。
- **音频桥接监听前提、间歇短句恢复与解码器复位**：
  - `PcmTap` 暴露监听绑定状态并支持 500 ms–5 s 封顶退避重试；`BridgeService` 在本实例监听未绑定时不启动/停止 helper 并上报 `tcpBind` 失败（含中英文案），流式 ASR 连接前核验本实例监听已绑定；
  - `pcm2blackhole` 新增 `NoHearPulseTracker`（30 s 窗口累计 6 次应读回未听到脉冲触发恢复，真实回读即清零、纯静音不误触），保留既有连续检测与缓冲；
  - 新录音首帧前同步调用 `OpusPcmDecoder.reset()` 清除跨段残余能量，同会话暂停续录保持连续，解码异常自动重建。
- **安装器回滚、增量构建校验与 CI / 发布门禁**：
  - 驱动 `preinstall` 改为两阶段校验（全部固定路径校验通过后才原子移位暂存与删除，失败自动回滚）；
  - `packaging/verify.sh` 将 `preinstall` / `postinstall` 纳入 ShellCheck，并在 `--deployable` 与 `--driver-scripts` 中校验驱动包与一键包内脚本挂载、权限与逐字节一致性（绝不执行）；
  - `engine/build-helper.sh` 按固定提交 + 补丁逐文件精确核对缓存检出，发现漂移时保留开发者目录改用干净镜像构建；
  - `.github/workflows/ci.yml` 新增无签名 `app-build`（`macOS app compile`：`flutter build macos --debug` + `xcodebuild build-for-testing`）；`.github/workflows/release.yml` 新增首个 `ci-gate` 作业，要求冻结提交上存在全部四个必需 CI 作业均 `success` 的 `push`/`workflow_dispatch` 运行（路径跳过不算通过），继续严守 Draft-only 与人工 Publish 红线；
  - `test/audio/ogg_opus_test.dart` 移除对维护者本机样本路径的依赖，改用确定性合成 Opus 夹具。

### Performance

- **本地文件异步事实索引与分组批量删除**：引入异步目录事实索引（`local_facts_scan.dart`）与有界同步读取（256 项预算 + 三态视图 + 后台对账 + 导出动作入口盘面复核），消除设备页冷读阻塞 UI 并在目录时间不变时发现原位截断；本地批量删除按父目录分组仅列举一次（600 项同目录删除从 ~1.9 s 降至 ~0.6 s）；移除 `ExportProvenanceIndex` 中的二次线性扫描。
- **长音频有界分段解码与 Isolate 封包**：离线转写改为按段流式解码与发送（5/30/120 分钟本地流式主线程最大阻塞 2.7–8.0 ms），大块 WAV/multipart 封包移入工作 isolate，同时保持取消响应与时间戳偏移准确。

验证边界：本轮已通过 `flutter analyze`（0 issues）、全量 `flutter test --concurrency=3`
（4,313 项通过 / 0 失败 / 0 跳过）、`engine/tests/run.sh`（37 项 Swift 离线测试 / 2,809 checks
+ 26 项 `build-helper` 检出测试）、桥接 `--self-test` 及全部离线 runner（含 72 + 14 项间歇脉冲
看门狗测试与 DSP 等价测试）、驱动宿主与 ASan 测试（各 541 checks）、`packaging/verify.sh
--require-shellcheck`（60/60 PASS）及本地完整安装包 `packaging/verify.sh --deployable`。
真机硬件行为与云端新 CI 作业首次运行仍按实机/云端边界处理。

## [1.7.1+19] — 2026-12-26

`1.7.1+19` 准备发布为 tag `v1.7.1`（目标平台为 Apple Silicon（arm64）与 macOS 14.0+；
直接取代已冻结但未公开发布的 tag `v1.7.0`）。在包含 `1.7.0+18` 全部新特性的基础上，
本版本完成了全代码库 5 视角深度审查所定位的全部 **50 项（7 P0 / 28 P1 / 15 P2）**
缺陷与使用逻辑加固修复，并新增 86 项回归单测。

### Fixed

- **macOS 统一透明标题栏与原生窗口体验**：
  - 补齐 `soundcore/window` 原生 `startWindowDrag` 与 `titlebarDoubleClick`（遵循系统
    `AppleActionOnDoubleClick`）及 Flutter `WindowDragArea`，修复透明标题栏下主窗口无法
    鼠标拖拽移动与双击缩放；
  - 将中窗 `AppNavigationRail` 拓宽至 80 pt 避让红黄绿交通灯，顶部提醒横幅下移避开标题栏，
    全屏模式下关窗改为先退出全屏再隐藏，消除空黑屏 Space；`WindowPreferencesController.orderFront`
    补齐离屏窗口坐标恢复；菜单栏弹窗固定底部「更多…」「打开工作台」不再被多条提醒顶出视口。
- **实时/离线 ASR 防丢字、防覆盖与模型商店加固**：
  - 修复录音暂停 >2 s 后点停止 / 关转写 / BLE 断连导致清空并丢失整段实时文稿及永久泄漏
    `_localEngineKeepReadyCount` 的问题，暂停时同步冲刷本地分段器；
  - 本地 MLX 整段离线或全部分块失败时不再用 `"[转写失败]"` 覆盖原有好文稿、不再向批量转写
    误报成功，且批量结果完整上报未写盘与部分提示；
  - 录音中途恢复转写改按音频时间轴（`bytesReceived ~/ 8` ms）计算时间戳偏移，修复按键录音
    时间戳归零与长暂停后时间戳越界；
  - 修复本地模型开启自动转写触发双重冷加载、实时录音强杀正在推理的独立离线模型、录音中途修改
    非重启选项打断缓存语音、以及 `autoTranscribe` 探测失败后设置页死胡同（恢复内联「重新检查
    服务」并支持测试成功后复位失败态）；
  - 启动时自动清理从 v1.6 升级遗留的已退役 `whisper-large-v3-turbo-asr-8bit`（约 870 MB）；
    修复 PAC/SOCKS5 代理下载误关重试与 HTTP `416` 卡死续传；修复模型管理弹窗自定义镜像落盘、
    未下载模型误显删除/设为当前及缺失独立离线模型提示；Whisper 语言映射 `fa`/`sw` 改传规范
    ISO 代码。
- **BLE、音频桥接、自动删除与 Wi-Fi 热点可靠性**：
  - `pcm2blackhole` 在 `connectTCP` 后设置 `O_NONBLOCK`，彻底消除 `DispatchSourceRead` 与
    轮询定时器竞态导致的串行音频队列死锁；分离真实回读与重启宽限时间戳避免饿死 `rebindMonitor`；
    修复 `QueueDecision.evaluate` 30 s 重复丢积压升级重启不可达；平滑声场 `.close` 切回
    `.shirt`/`.far` 的噪声门斜坡消除爆音；沙盒下父进程看门狗新增 `getppid()` 兜底；
  - 修复 Wi-Fi 续传早退滞留离线热点、重试覆盖原家庭 Wi-Fi 快照、离开热点失败仍删恢复记录、
    导出互斥守卫缺口、`ExportPhase.leaving` 遗漏与 journal 清理并发竞态；
  - 修复解绑设备被扫描广播重新标绑并自动抢连、重连 SN 核验竞态、自动删除清单 `unusable`
    误清 `deleteWritten`、2 s 内暂停恢复误杀实时流、加密 take 缺失密钥漏帧、CoreBluetooth
    `.cancelling` 永久死锁、`notifyingRefs` 失步丢包与无响应写入 FIFO 乱序。
- **隐私脱敏、持久化防损坏、工作台细节与安装保护**：
  - 设置页「复制最近 50 行」接入 `redactDiagnosticsText` 自动脱敏；补齐 URL 账密、带引号
    JSON 密钥、讯飞 `appId`、镜像认证参数、任意 `Authorization` scheme 与 WebSocket 异常脱敏；
  - 修复 ad-hoc 签名下 Keychain `-34018` 删除/清空失败导致 `asr_secret_save.json` 无法丢弃
    并锁死全部 ASR 的问题（同时为既有作用域保存补齐 `file0600` 回退）；
  - `AppSettingsStore`、`TranscriptStore` 与 `HotwordStore` 补齐非法 UTF-8、`EACCES` 权限错误
    fail-closed 保护、损坏备份与并发串行；
  - 放宽热词/模型/云服务三个宽弹窗宽度上限（600/640/560 pt），修复详情页「下载并转写」吞
    提示、热词启用计数滞后、窄窗自动返回闪退、长录音 `h:mm:ss` 时间戳换行、窄列多选计数截断、
    设备端转写进度与状态徽章/Wi-Fi 提示对比度；
  - 独立驱动包 `D3200Mic-Driver.pkg` 改用 `productbuild` Distribution XML 并在 `preinstall`
    强制校验 `arm64` 与 `macOS 14.0+`，防止 Intel / macOS 12–13 老用户误装覆盖旧驱动；沙盒
    `LoginItemService` 改用 `getpwuid` 解析真实 `~/Applications`。

验证边界：本轮已通过 `flutter analyze`（0 issues）、全量 `flutter test --concurrency=3`
（3,308 项通过 / 0 失败）、`engine/tests/run.sh`（37 项 / 2,809 checks）、桥接自检与 299 项
DSP 等价测试、原生 `xcodebuild test` RunnerTests（496 项通过 / 0 失败）、`packaging/verify.sh
--require-shellcheck`（60/60 PASS）及本地完整安装包 `packaging/verify.sh --deployable`。
真机硬件行为仍按硬件验证边界处理。

## [1.7.0+18] — 2026-12-25

`1.7.0+18` 已冻结为 tag `v1.7.0`（提交 `a0ce300`，未对外公开发布，由 `v1.7.1` 接续发布；
目标平台为 Apple Silicon（arm64）与 macOS 14.0+）。
本轮聚焦 ModelScope + Hugging Face 双源模型下载、`Whisper large-v3` 替换升级与可选独立
离线模型、历史/批量/设备端整段离线转写工作流、语音转文字开关解耦与中途开关零丢字修复，
以及参考 Apple macOS 设计语言的工作台全面界面焕新。

### Added

- **ModelScope（魔搭）+ Hugging Face 双源下载与下载源偏好**：为 3 档内置 MLX 模型目录
  固定 ModelScope 与 Hugging Face 双源提交修订与逐文件字节数 / SHA-256；设置页与模型管理
  弹窗新增下载源选择（自动 / 魔搭 ModelScope / Hugging Face / 自定义镜像），默认自动按网络
  可达性回退并支持代理回退与 `HTTP 200` + `Content-Range` 断点续传校验。
- **独立「离线转写模型」配置**：本地模型模式新增可选 `offlineModelId`（默认跟随实时模型），
  允许在实时录音使用轻量模型的同时，为已保存录音的整段离线转写指定更高精度模型（例如
  `Whisper large-v3` 或 `Qwen3-ASR-1.7B`）；实时录音进行中自动保护当前实时模型不被抢占。
- **整段离线与批量/设备端转写工作流**：
  - 录音详情页无文稿空态新增显著的「转写这段录音」按钮，阅读工具栏新增「重新转写」入口，
    直观显示当前生效的离线转写服务与模型；
  - 本地录音库多选新增串行批量转写（`BatchProgressKind.localTranscribe`），提供顶部进度条、
    随时停止、默认跳过已有文稿或选择覆盖重转，以及失败重试；
  - 设备端录音列表与详情新增「下载并转写」，自动将录音豆文件拉取到本地后衔接整段离线转写。

### Changed

- **精选本地模型目录升级为 `Whisper large-v3`**：将 3 档精选模型中的多语言档位由旧
  `Whisper large-v3-turbo`（~0.87 GB）升级替换为 **`Whisper large-v3`**（`mlx-community/whisper-large-v3-asr-8bit`，
  上游 `config.json` 6-bit 量化，MIT，12 文件约 1.27 GB），与 `Qwen3-ASR-0.6B`（8-bit，
  ~1.01 GB，Apache-2.0）、`Qwen3-ASR-1.7B`（8-bit，~2.47 GB，Apache-2.0）组成 3 档精选目录
  （单档体积约 1.01–2.47 GB）；旧目录或旧配置中的 `whisper-large-v3-turbo-asr-8bit` 安全降级并
  提示升级，不干扰现有模型。
- **Apple macOS 设计语言工作台界面焕新**：
  - 主窗口启用原生统一透明标题栏（`.fullSizeContentView`、`titleVisibility = .hidden`、
    `titlebarAppearsTransparent = true`）并全界面对齐左上角交通灯安全区；
  - 语义主题升级为 Apple macOS 中性浅色（`#F5F5F7` / `#ECECEF` / `#FFFFFF` + System Blue
    `#0066CC` / System Red `#D70015`）与深色 Aqua（`#1C1C1E` / `#242426` / `#2C2C2E` +
    `#52A9FF` / `#FF5E57`，零纯黑），全量浅/深色文字与表面组合满足 WCAG AA ≥ 4.5:1；
  - 左侧导航升级为 macOS Source List 风格与底部可点击设备状态卡，去除冗余状态胶囊；设置页改用
    Grouped Inset 分组卡片、macOS 凹陷分段控件与苹果胶囊开关；录音列表、实时录音 hero、文稿
    阅读页与播放器同步精修；原生菜单栏面板（`MenuBarPopover`）保持不变。
- **语音转文字开关与已选服务解耦**：`asr_profiles.json`（schema 2）新增向后兼容的可选字段
  `autoTranscribe`；关闭「录音时自动转写」不再清除 `activeProfileId`，也不阻断历史录音与
  设备端录音的手动/批量离线转写。

### Fixed

- **录音中途关闭/重开语音转文字不丢历史文字**：实时录音中关闭语音转文字前，先将当前已产出
  的实时草稿与分段完整提交落盘；同一段录音中途重新开启后，自动承接已保存文稿前缀并只拼接
  后续增量转写结果，彻底消除关闭再开导致的文字丢失。

验证边界：本地已通过 `flutter analyze`（0 issues）、`flutter test --concurrency=3`（3,222
项通过 / 0 失败）、原生 `xcodebuild test`（RunnerTests 通过）、`packaging/verify.sh
--require-shellcheck`（60/60 PASS）及全量本地安装包 `packaging/verify.sh --deployable`
（125/125 PASS）。涉及具体硬件行为（BLE 绑定/电量、设备按键录音、自动删除、Wi-Fi 导出/热点、
驱动安装/重载、30 分钟 soak、macOS 14/15 实机与真实模型下载转写）仍按硬件验证边界处理。

## [1.6.0+17] — 2026-12-25

`1.6.0+17` 已发布为 tag `v1.6.0`（提交 `42d5f6eb`，2026-12-25 发布为 Latest；目标平台为
Apple Silicon（arm64）与 macOS 14.0+）。本轮汇总转写时间戳与文字分段、自定义热词词典与
CSV 导入导出、Warm Editorial & Obsidian Studio 语义主题与暗色模式、四分组设置页与界面
细节打磨、多设备 BLE 绑定安全与详情页导航修复，以及 `packaging/` 与 GitHub Actions 精简。

### Added

- **转写时间戳与文字分段**：实时流式转写与 `pcm2text` 离线转写新增停顿切分与带时间戳的
  JSON 分段输出（离线请求 `timestamps=1`）；新增 `TranscriptSegment` 模型与兼容既有
  `transcripts.json` 的可选分段存储（旧记录无分段时仍按普通文本段落展示，不丢文字）；
  录音详情页新增按时间轴排版的分段视图、点击时间戳跳转播放、当前播放片段高亮与带时间戳
  复制等模式。
- **自定义热词词典与 CSV 导入/导出**：新增持久化 `hotwords.json` 与热词管理对话框（支持
  添加、编辑、删除、启用开关、搜索、批量粘贴与 UTF-8 2048 字节预算条）；提供 UTF-8 BOM、
  RFC-4180 兼容 CSV 导入、导出与“导出 CSV 模板”（写入 `HotwordCsv.sampleTemplate()`）；
  启用热词无缝接入实时与离线 Qwen3-ASR 的 `context`。
- **Warm Editorial & Obsidian Studio 暗色模式**：新增 `ThemeExtension<AppThemeColors>`
  语义主题扩展与 `context.appColors`，保留全部浅色 Warm Editorial 值并新增暖灰无纯黑的
  Warm Obsidian Studio 深色调色板；新增 `appThemeMode`（`system`/`light`/`dark`）偏好持久化
  （默认 `system` 不落盘，未知或损坏值回退 `system`），由 `RecorderController.themeMode`
  接入 `MaterialApp(theme/darkTheme/themeMode)`，设置页提供“跟随系统 / 浅色 / 深色”分段
  选择器；全站界面、对话框、底部弹层、菜单与输入控件统一为语义色并满足暗色对比度要求，
  新增主题持久化、回退、暗色渲染与 WCAG 对比度测试。

### Changed

- **设置页四分组重构**：设置页分为「通用与外观 / 音频与设备 / 语音转文字与热词 / 存储与
  诊断」四类；宽窗（≥720 pt）使用约 180 pt 左侧分类栏，窄窗使用顶部分类胶囊条，右侧内容
  列最大 660 pt 并独立滚动，分类切换采用 120 ms 过渡并遵循 `disableAnimations`；语音
  自检移入音频分组、传输选项归入音频与设备、录音保留/本地存储/诊断归入存储与诊断；
  短数字输入框收紧为紧凑宽度。
- **默认窗口与界面细节打磨**：默认窗口尺寸扩为 `980×660`；录音库列表改为柔和的内嵌圆角
  选中态、细微悬浮反馈与更柔和的选中/分隔线；实时录音 hero 改为主题化柔和底色与底部细边
  框、克制的呼吸红点（遵循 reduced motion）、更干净的波形与操作按钮；文稿阅读列收敛至
  680–720 pt、段落间距与时间戳胶囊更克制；侧栏、对话框、底部弹层、菜单、按钮与输入框
  统一高度、圆角与暗色表面。
- **`packaging/` 与 GitHub Actions 深度精简**：以单一 `packaging/verify.sh`（静态模式含
  许可与 `pubspec.lock`/`LICENSES/pub-dependencies.tsv` 覆盖及 OSI 白名单、公开树卫生、
  l10n 源码与 ARB 规则、`killall coreaudiod` 位置、产品身份/版本同步、`shellcheck`；
  `--deployable` 校验 App/驱动/帮助器架构与 minos、entitlements、`pcm2text` sidecar 与 XKCP、
  manifest/SHA256SUMS 与安装包 Distribution 身份）替代旧 `verify-*` 脚本与冗余测试；
  `.github/workflows/ci.yml` 收敛为 `hygiene`、`changes` 路径分流、`flutter` 与 `native`
  job；发布流程合并为单一 Draft-only `.github/workflows/release.yml`（`build` 只读构建候选
  artifact，`upload-draft` 校验后自动创建或更新 Draft 并上传 14 个资产，绝不自动 Publish）。
  `packaging/` 与 `.github/` 净减 9,315 行；同步保留脚本引用、`hygiene-allowlist.txt`、
  工具测试与许可说明。
- **公开文档与发布说明同步**：记录 `v1.5.0`（`1.5.0+16`，提交 `dfade6b`，2026-12-24
  发布为 Latest）的发布状态、CI 运行与 14/14 资产；将安装、构建、架构、贡献、安全、第三方
  许可与发布文档统一到精简后的打包/CI/release 流程与当前依赖清单；本次 `1.6.0+17` 版本
  准备同步所有公开文档与脚本中的当前源码版本引用，README 下载链接与徽章在 `v1.6.0` 正式
  发布前仍指向上一已发布版本 `v1.5.0`，不编造 `v1.6.0` 提交 SHA。

### Fixed

- **多设备 BLE 绑定安全加固**：本机没有已保存绑定设备时，App 不再静默认领周边广播
  `isBoundAdvertised` 的设备（已保存设备仍按 ID 或非空 MAC 刷新与自动重连）；
  `ScanDevicesSheet` 仅匹配本机已保存设备，按 MAC 尾号或 ID 尾号、RSSI 排序与 dBm 展示
  状态标签（本机已绑定 / 未配对 / 他人已绑定），连接他人已绑定设备前要求显式二次确认；
  重连时核验设备回报的序列号 SN，与本机保存的非空 SN 不一致时安全断开、记录日志、显示
  本地化错误并恢复已保存身份与信息。
- **详情页单栈防堆叠与导航收敛**：详情路由栈深恒定不超过 1 层，避免窄屏重复推入堆叠；
  宽屏跨 Tab 开始或外部触发新录音时切回三栏主工作台并内嵌实时 take，不推详情路由；窄屏
  自动打开的实时详情页在录音与转写均结束且无待完成 live final、无本地/实时转写或播放任务
  后自动返回主界面，手动打开的详情页保持原位。

验证边界：云端 `macOS CI` Run `51642907425`（4/4，9m25s，含 3,177 项 Flutter 测试、37 项
引擎测试、桥接/驱动宿主测试与 `verify.sh --require-shellcheck` 60/60）及一键 Draft
`release.yml` Run `51644923528`（2/2，13m32s，14/14 资产，`D3200Bridge-Installer.pkg`
23,823,626 字节）均已全绿通过并由维护者人工 Publish。涉及具体硬件行为（BLE 绑定/电量、
设备按键录音、自动删除、Wi-Fi 导出/热点、驱动安装/重载、30 分钟 soak、macOS 14/15
实机）仍按硬件验证边界处理。

## [1.5.0+16] — 2026-12-24

`1.5.0+16` 已发布为 tag `v1.5.0`（提交 `dfade6b`，2026-12-24 发布为 Latest；`macOS CI`
Run `51542066046`、候选构建 Run `51545978606`（13m26s）、Draft 上传 Run `51548520184`
均通过，14/14 资产，`D3200Bridge-Installer.pkg` 23,724,180 字节）：
`soundcore-manager/pubspec.yaml` 为 `1.5.0+16`，
目标平台为 Apple Silicon（arm64）与 macOS 14.0+。本轮围绕本地 MLX 实时 VAD 流式转写与
优先级调度、语音转文字设置三层模式重构、精选模型与云端适配器收敛、设备物理按键录音的
实时转写隔离，以及模型下载重定向修复、重复实时开始竞态修复与 CI/发布流水线精简。以下
只记录代码、测试与构建层面的变化；已验证范围与待验证边界见文末。

### Added

- **本地 MLX VAD 流式转写**：App 侧纯 Dart 流式分段器对 16 kHz PCM16 做自适应噪声底
  RMS VAD（默认 `rmsThreshold=0.0025`、`minSpeechMs=300`，非语音帧按 EMA 缓慢抬高噪声底，
  阈值取静态阈值与 `noiseFloor * 2.2` 的较大值），配合自然停顿切段、软截断、停止时冲刷
  尾段与单槽 latest-wins 渐进草稿，降低首字延迟；对本地引擎低音量输入做温和峰值归一化
  （峰值在 `0.002`–`0.35` 之间时目标 `0.5`、最大增益 10×，静音与高音量不变，仅用于本地
  MLX 实时与草稿 WAV）；Qwen3-ASR 分段间延续 `context` 上下文，并以 RTF EMA 做背压。
- **`pcm2text` 三级优先级调度**：转写请求支持 `X-D3200-Priority`（`live` > `draft` >
  `offline`），实时优先于草稿、草稿优先于离线任务，离线任务在分块间隙主动让出，草稿在
  忙碌时快速拒绝以避免阻塞实时流；推理 worker 由 16 减为 4，并在空闲/卸载时释放 Metal
  缓存。
- **设备物理按键录音实时转写**：支持设备侧非零（负值）take token 的实时 ASR 会话，按
  单调序号统一排序 App 与设备 take 的文件归属、草稿下限与 final 归属，跨 take 复用
  同一 fileId/token 时保持隔离；设备按键开始/停止的 take 一律不进入自动删除判定
  （`device_delete.dart` / `device_delete_policy.dart` 未改动）。录音中途开启实时转写会
  立即绑定当前活动 take 的 token 与 fileId；详情页空记录提示新增中文 / 英文 ARB 文案
  「正在监听并实时转写，停顿后显示文字…」「正在加载本地语音模型…」，并接入引擎健康状态
  监听测试缝。
- **高频通知隔离**：设置页、Shell、导航栏、工作台头部与侧栏快照改用精确订阅（`Selector`
  与快照比较），避免非相关状态变化触发大范围重建，并新增通知隔离回归测试。

### Changed

- **语音转文字设置重构**：设置 → 语音转文字改为「关闭 / 本地模型 / 云端与自定义」三个
  顶层模式；本地模型栏显示推荐下载或已就绪模型、引擎状态与「管理模型（已下载 X/3）」弹窗；
  云端/自定义栏显示已保存服务列表（单选启用、状态、测试、编辑、删除）与独立的「添加服务」
  弹窗；「录音时自动转写」改为独立开关（服务未就绪时禁用并说明原因）；移除旧版裸表单
  双界面。保留 `asr_profiles.json`（schema 2）与旧 `asr_settings.json` 首次只读迁移。
- **内置 MLX 模型目录收敛为 3 档**：只保留 Qwen3-ASR-0.6B 8-bit（默认推荐，约 1.01 GB，
  Apache-2.0）、Qwen3-ASR-1.7B 8-bit（旗舰，约 2.47 GB，Apache-2.0）与 Whisper
  large-v3-turbo 8-bit（多语言，约 0.87 GB，MIT），固定 `mlx-community/` 多文件
  safetensors 修订、逐文件字节数与 SHA-256；同步清理 `engine/` 中已不在目录内的 GLM-ASR /
  Cohere Transcribe 模型分支与相关语言/参数死代码，保留 3 档模型的固定元数据。
- **云端适配器收敛**：接入方式统一为内置 MLX、火山引擎豆包流式、科大讯飞（语音听写 /
  录音文件 / 实时语音转写）、通用 OpenAI 兼容（含阿里云百炼兼容预设与本地免 Key 预设）
  与 `whisper.cpp` 原生 `/inference`，合并重复预设表为 13 条预设；移除 DashScope
  Paraformer、DashScope Qwen ASR、Deepgram Nova、ElevenLabs Scribe、Together Realtime
  5 个长尾适配器。旧配置中已移除的服务商保持可见、标记为不再支持并失败关闭，可手动删除。
- **CI 与发布流水线精简**：`.github/workflows/release-build.yml` 拆为并行的
  `static-checks` 与 `build`（均为编号 `macos-26`）以及仅在两者成功后运行的
  `upload-candidate`（`ubuntu-24.04`）三个 job：静态 job 不装 Flutter，运行离线门禁与
  `engine/tests/run.sh`；构建 job 先跑快速 `verify-license.sh` / 静态 `verify-r4.sh` /
  `check-deps-license.sh`，再用 `verify-publish-snapshot.sh --head-only --strict-hygiene
  --hygiene-only` 只物化 `git archive HEAD` 并做 strict 卫生/allowlist 与私有路径检查（不再
  重复 v1.4.0 实跑中耗时约 32 分钟的 `flutter test`/analyze/debug App/驱动快照路径），并用固定
  SHA 的 `actions/cache` 恢复 SwiftPM 仓库缓存与 `engine/.build/Cmlx.xcframework.zip`；构建
  job 只上传中间 `release-staging` artifact，`upload-candidate` 重新校验后上传唯一
  `release-candidate` artifact，保留 `verify-r4.sh --require-deployable`、
  `release-assets.sh stage/verify`、只读权限与冻结 tag/SHA 校验。
  `.github/workflows/ci.yml` 的 `flutter test` 显式使用 `--concurrency=3`（3 核 `macos-26`
  runner 上 package:test 默认并发为 `numberOfProcessors ~/ 2 = 1`），并在 helper 构建前用固定
  SHA 的 `actions/cache` 恢复 `~/Library/Caches/org.swift.swiftpm` 与
  `engine/.build/Cmlx.xcframework.zip`（`engine/build-helper.sh` 仍按固定 SHA-256 校验，缓存
  缺失或被篡改时重新下载）；`.github/dependabot.yml` 移除无法同步许可清单的定时 `pub` 更新，
  `github-actions` 改为每月一次分组 minor/patch 更新（GitHub Dependabot 安全告警/安全更新不受
  影响）。工作流契约测试同步更新（含 `actions/cache@v6.1.0` 与
  `actions/download-artifact@v8.0.2` pin、dependabot 配置、并发参数与无 Flutter 的 hygiene-only
  用例）。按 v1.4.0 Run `51323086459` 分步耗时推算 `release-build.yml` 墙钟约 13–14 分钟；
  这些 CI 改动已随 `v1.5.0` 发布验证通过（候选构建 Run `51545978606` 实际 13m26s），
  `v1.4.0` 已发布 tag 与 Release 资产不变。
- **文档、打包与测试精简**：公开文档压缩并移除已被替代的部署、预览迁移、UI 设计与音频
  独立性文档（要点并入 `INSTALL`、架构、发布、打包与桥接说明），同步更新链接、许可与
  文档门禁；打包脚本与桥接测试去除冗余 harness，Flutter 测试套件收敛重复用例与源码级
  契约测试，并同步更新相关文档、打包、workflow 与测试脚本。

### Fixed

- **Hugging Face 重定向下载误报 `content-length-mismatch`**：模型存储显式跟随重定向并
  在跳转时保留 `Accept-Encoding: identity` 与 `Range`（续传/分片请求），为分块传输与
  gzip 响应提供有界解码回退；仅在字节数确实不符时丢弃 `.part`，不再因重定向响应头差异
  误报失败。
- **并发重复实时开始竞态**：当在途实时开始尝试已退役未证实的 App token 并转由后台 sink
  接管时，同一 attempt 同 fileId 的迟到页不再排队第二次开始，避免 supersede 并隔离当前
  正在打开的 sink；take 身份 journal 写前预算由 150 ms 放宽至 1 s，避免并发磁盘负载下
  无谓放弃。
- **测试时序竞态**：修复工作台分栏与 take 身份测试在并发负载下的时序抖动，未放宽断言。

真机与待验证边界：当前开发与离线验证环境为 macOS 27.2（Apple Silicon），已在真实硬件
macOS 27.2（Apple Silicon）上确认新语音转文字设置界面、Qwen3-ASR-0.6B 下载与校验、
沙箱内 `pcm2text` 加载以及设备按键录音的本地实时转写链路工作。`v1.5.0` 发布验证全绿
（`macOS CI` Run `51542066046`、候选构建 Run `51545978606`、Draft 上传 Run `51548520184`，
14/14 资产，`D3200Bridge-Installer.pkg` 23,724,180 字节），已发布 `v1.4.0` tag 与 Release
资产保持不变；macOS 14/15 实机兼容性、30 分钟 soak、其他模型权重与真实云端 ASR 账号端到端
仍未验证。

## [1.4.0+15] — 2026-12-23

`1.4.0+15` 已发布为 tag `v1.4.0`（提交 `a30abf7`，2026-12-23 发布为 Latest）：
`soundcore-manager/pubspec.yaml` 为 `1.4.0+15`，目标平台为 Apple Silicon（arm64）与
macOS 14.0+。本轮将本地转写引擎改为单一 Swift MLX 实现并升级为 5 档
`mlx-community` 多文件模型目录，新增 Wi-Fi 一键自动连接、离开与恢复，并将 App、驱动、桥接、
helper 与安装包的目标平台收紧为 Apple Silicon（arm64）与 macOS 14.0+（legacy `v1.3.0` tag
不移动，其发布二进制仍为 universal、macOS 12.0+，不含 `pcm2text`）。以下只记录代码、测试
与构建层面的变化。GitHub Actions 发布验证全部通过：`macOS CI` Run `51307652941`（`offline
static checks` 10/10 含 ShellCheck 0.12.0，`analyze, test, debug build, bridge` 12/12 含
Swift MLX `pcm2text`）、`Release build (unsigned macOS candidate)` Run `51323086459`（11/11
步，54m 31s，`macos-26`）、`Release upload (draft only)` Run `51334611100`（12/12 步，
14/14 资产校验并上传），随后维护者人工发布（Draft → Publish；14 个资产，
`D3200Bridge-Installer.pkg` 23,695,352 字节）。更早的 Run `51277807538` 中 `macos` job
已通过、`offline-checks` 仅因 ShellCheck 0.12 SC2337 失败，该问题已在本版本修复。
当前开发与离线验证环境为 macOS 27.2（Apple Silicon），离线检查与单元测试通过不等于真机验收：
macOS 14 / 15 实机运行、真实 D3200 音频的录音链路与真实权重转写、真实 App 内的模型下载与
沙箱内 helper 启动、真实语音转写质量 / 速度 / 内存、长音频与 30 分钟 soak、自定义镜像，以及
Wi-Fi 一键流程的真机与跨 macOS 版本矩阵（macOS 14 / 15 / 26 / 27 上的 CoreWLAN 与
`networksetup` 行为、无定位权限关联、热点记住与防回连、BLE 重连关闭热点、强制退出恢复与
管理员授权）均尚未执行，均不在此标记为已验证。本地引擎与模型管理属于本版本内容，`v1.3.0`
发布二进制不含 `pcm2text` helper 或模型权重。

### Added

- **内置本地转写引擎 `pcm2text`（单一 Swift MLX 实现）**：`engine/` 改为 SwiftPM 包（Swift
  tools 6.3、macOS 14 最低）：固定提交的 `mlx-swift` 0.33.1 与 `mlx-audio-swift` v0.2.2 经
  `engine/patches/` 两处补丁（把 `Cmlx` 源码 target 换成官方预编译 binaryTarget、让
  `mlx-audio-swift` 指向本地 `mlx-swift`）后以 `swift build --force-resolved-versions` 按入库的
  `Package.resolved`（10 个远程 SwiftPM 包）构建；官方预编译 `Cmlx.xcframework` 0.33.1
  （SHA-256 固定）由 `engine/build-helper.sh` 用 `curl --noproxy '*'` 下载并校验到
  `engine/.build/` 本地缓存，不调用 `xcrun metal` / Metal Toolchain、不编译 Metal 着色器；
  `packaging/build-engine.sh` 调用它产出 arm64、minos 14.0 的 `dist/r4/pcm2text` 与
  `dist/r4/pcm2text-libs/{Cmlx.framework, libswiftCompatibilitySpan.dylib}` 两个 sidecar，清理
  构建机绝对 rpath、对 `pcm2text` 执行 `strip -x` 移除构建机 STAB 路径、将 Span sidecar 以
  `lipo -thin arm64` 瘦身、ad-hoc 签名并校验架构 / minos / 动态库依赖 / rpath / 标记 / 符号表
  （含无构建机绝对符号路径与 XKCP / Keccak / Kangaroo / FIPS202 符号数为 0；`nm` 失败或
  no-symbols 时 fail-closed；缓存检出与已解压 `Cmlx.xcframework` 命中时复验；`--verify-only`
  覆盖 x86_64 / foreign rpath / XKCP 拒绝用例），随 App 嵌入 `Contents/Resources/pcm2text`
  与 `Contents/Resources/pcm2text-libs/`。helper 只绑定回环 `127.0.0.1` 的动态端口
  （`--port 0`）；其自身源码不含出站网络调用，但传递 SwiftPM 依赖仍链接 `Network.framework`
  与 Hub 客户端（静态审查与离线预检将 5 档模型目录限制为仅本地目录加载，断网真实权重实测待做）；命令行改为 `--token-stdin --model <dir>`（`--model` 为已校验的
  模型目录），helper 保留可选 `--context` 与 `--max-seconds`，App 不再把热词放进启动参数而是每次
  请求以 multipart `context` 发送（UTF-8 上限 2048 字节，Qwen3-ASR 生效，修改热词不重启 helper）；
  移除 `--threads` 与 `--lib-dir`；每次启动
  生成 256-bit 随机 token（仅内存保存、经 stdin 管道以 `--token-stdin` 传入，命令行 token 选项
  被拒绝），所有请求（含 `/health`）要求 `X-D3200-Token`；支持 `qwen3_asr` / `glmasr` /
  `cohere_asr_v2` / `whisper` 四个模型家族，加载后输出 `model-loaded`（`load_ms` / `family` /
  `quant` / `source:"mlx"` / `context`）并用 1 秒静音预热后才进入 ready，Cohere 仅接受 ISO
  语言码（非法值返回 HTTP 400）、中文半角标点可按请求后处理、`context` 仅 Qwen3-ASR 生效，长
  音频 VAD 切分、256 MiB 请求体上限、401/404/405/503/400/500/408 语义、空闲超时退出与
  `--parent-pid` 自停保持；`engine/tests/run.sh` 改为 Swift 离线测试（纯核心 + 无权重
  FakeBackend、端口 0，覆盖协议、生命周期与模型配置检查，不需要模型权重、MLX 运行时或网络）。
- **本地模型目录与下载管理（多文件 MLX 模型）**：设置 → 实时转写 → 本地引擎提供 5 档 OSI
  开源 MLX 模型目录（`mlx-community/`，均为 safetensors 多文件目录、固定上游 commit 修订并逐
  文件固定相对路径 / 字节数 / SHA-256，体积约 0.57–2.47 GB）：Cohere Transcribe 2.0 Nano
  8-bit（Apache-2.0，约 0.57 GB，轻量 / 快速）、Qwen3-ASR-0.6B 8-bit（Apache-2.0，约
  1.01 GB，默认 / 推荐，支持热词与上下文）、Qwen3-ASR-1.7B 8-bit（Apache-2.0，约 2.47 GB，
  旗舰）、GLM-ASR-Nano-2512 4-bit（MIT，约 1.29 GB，粤语 / 方言）、Whisper large-v3-turbo
  8-bit（MIT，约 0.87 GB，多语言）；默认模型 `qwen3-asr-0.6b-8bit`，`catalogVersion` 升为
  `2`。默认不下载权重、未启用不启动 helper；下载前检查可用空间 ≥1.2×，逐文件（最多 3 个并发，逐文件最多 3 次重试并退避）
  写入固定 `<modelId>/.staging/<相对路径>.part`（取消 / 瞬时失败保留分片并上报已暂存字节，支持续传），
  完成后校验固定字节数与逐文件 SHA-256，再做目录结构校验（`config.json` 的 `model_type`、`model.safetensors` 或分片索引及
  分片、各家族必需文件、Cohere 的 `alignment_tokenizer/`），全部通过后把 staging 目录原子
  `rename` 为 `model/` 并写入 schema 2 / catalogVersion 2 的 `manifest.json`；取消或瞬时失败保留
  已提交的 `model/` 与已校验暂存分片，仅在字节数 / Content-Length / SHA-256 / 非法 206 范围 / 结构校验
  不符时丢弃对应 `.part` 或暂存目录；`model/` 缺失时先从 `.trash/` 恢复再清理，ASR 启动时触发一次
  `refresh()`（新增错误码 `invalid-model-dir`、`missing-file`）；旧版单文件模型目录在启动刷新时迁移
  清理并在设置页提示「本地引擎模型已升级，需要重新下载」；支持删除模型并释放空间；自定义镜像
  为根 URL（拒绝包含 userinfo 的地址），仍按固定 SHA-256 校验。
- **本地引擎监督器与原生通道**：`TranscriptionEngineService` 按需启动
  `pcm2text --token-stdin --model <dir> ...`、解析 `ready {"port":N}` 动态端口（60 秒就绪
  预算）、解析 `model-loaded` 的 `family` / `quant` / `source:"mlx"` / `context`、120 秒可配
  空闲退出（30–1800 秒）与「立即释放」、退避重启、keep-ready 与在途请求保护、防休眠 activity
  与 SIGTERM→300 ms→SIGKILL 停止；切换模型、语言或空闲时长时先 SIGTERM 旧 helper 再以新的
  `--model` 重启；热词 / 上下文仅对支持上下文的模型（Qwen3-ASR）在每次请求以 multipart `context`
  发送（不在启动参数中）并驱动设置页热词 / 上下文输入显隐；`soundcore/modelTransfer` 原生只读通道提供可用磁盘空间、系统代理设置（仅报告显式
  HTTP / HTTPS / SOCKS 与 PAC-only 标记，不解析 PAC 脚本）与防休眠 token，在 `flutterEngine.run`
  前安装；`AsrService` 经仅内存的 runtime profile 接入本地引擎端点与 token（不落盘、不入日志），
  未下载模型 fail-closed。设置页新增本地引擎分组（5 档模型卡片、下载 / 取消 / 续传 / 切换 /
  删除、自定义镜像 URL、空闲时长、立即释放、热词 / 上下文）与双语 ARB 文案。
- **平台目标与打包许可**：App（`ARCHS = arm64`、`MACOSX_DEPLOYMENT_TARGET = 14.0`、`Podfile`
  `platform :osx, '14.0'`）、驱动（`ARCHS="arm64"`、`MACOSX_DEPLOYMENT_TARGET=14.0`）、桥接
  （`swiftc -target arm64-apple-macos14.0`）与 `pcm2text` helper 及其两个 sidecar（`Cmlx.framework` 与瘦身后的 `libswiftCompatibilitySpan.dylib`）全部为 arm64-only、minos 14.0；
  安装包 Distribution 声明 `hostArchitectures="arm64"` 与 `<os-version min="14.0"/>`；
  `packaging/build-installer.sh` 嵌入 `pcm2text` 与两个 sidecar 并写入 manifest 字段
  `pcm2text_sha256` / `pcm2text_source` / `pcm2text_mlx`，`packaging/verify-r4.sh` 断言
  arm64-only、minos 14.0 与闭合 sidecar 集合；发布快照门禁禁止 `*.gguf` / `*.bin` /
  `*.safetensors` / `*.onnx` 权重入库；`LICENSES/` 的本地转写 helper 依赖表按
  `engine/Package.resolved` 更新为 SwiftPM 依赖（MIT / Apache-2.0 / BSD-3-Clause）并登记预编译
  `Cmlx.xcframework` 与 `libswiftCompatibilitySpan.dylib`，`THIRD-PARTY.md`、
  `check-deps-license.sh` 与 `verify-license.sh` 同步（含 XKCP 符号为 0 的校验）；`LICENSES/`
  的 `swift-asn1-NOTICE.txt` 与 `mlx-swift-ACKNOWLEDGMENTS.txt` 逐字节保留上游原文，且 CI 与
  Release 的 helper 构建步骤执行 `cmp`；CI 与 Release 构建工作流运行在编号 `macos-26` runner 上
  （所有步骤使用镜像默认 Xcode 26.6），Swift MLX helper 的构建与离线测试步骤在开头以只读
  版本门禁校验 Xcode ≥ 26.4 / Swift ≥ 6.3，未签名 Release 流程不变。
- **边界测试与公开文档**：`transcription_engine_boundary_test.dart` 的模型红线改为
  `safetensors` 与 `mlx-community/`，转写协议移除测试保留命名红线；公开文档同步单一 Swift MLX
  helper、5 档 `mlx-community` 多文件模型目录、arm64 + macOS 14.0+ 要求、回环专用与本地目录加载边界（并如实说明传递 SwiftPM 依赖仍链接 Hub 客户端），
  并显式披露 macOS 14/15 实机与真实 D3200 音频尚未验证。

- **Wi-Fi 一键自动连接、离开与恢复**：原生 `soundcore/wifi` 能力快照升级为 v2（`associated`、
  `ssidState` 含 `unnamed`、`canDisassociate`、`backend`），新增 `disassociate`，加入结果扩展
  `wifiOff` / `adminRequired` / `notFound`；原生层通过 `CWWiFiClient.shared().interface()` 使用
  CoreWLAN（定向扫描最长 4 s、关联最长 12 s；单次 `joinHidden` 共享约 20 s 总预算，关联超时后
  不再并行发起 CLI 回退），扫描或关联失败才回退 `/usr/sbin/networksetup -setairportnetwork`，
  不申请定位权限、不修改 Wi-Fi 电源，也不新增后台看护进程或独立二进制；会话 journal 不含密码，
  导出服务日志只记录 SSID，BLE 调试日志缓冲会记录含 `1A05` 凭据的原始帧十六进制（Release 构建
  下 Dart `debugPrint` 为空操作，凭据又为每次导出唯一的毫秒时间戳，实际暴露有限）。
  Dart 侧按 S1（已关联且 SSID 可读）/ S2（已关联但 SSID 被隐藏）/ S3（未关联）建模，准入要求
  `supported && poweredOn && canDisassociate && ssidState != unknown`；关联态读取失败保持
  `unknown`，未命名关联加子网探针明确为假时视为已离开且不调用 `disassociate()`；离开过程 L
  固定为停流 → BLE 在 8 s 预算内重连并发送 `closeWifiMode`（`1A/02`）→ `disassociate()` →
  每 0.5 s 子网探测最长 6 s → 仍连接时重试最多 3 次并在后台每 5 s 重试 BLE 关热点最长 60 s →
  进入 `attention`；恢复过程 R 非阻塞（S3 确认未关联为 `left`，S2 等待回到非热点网络，S1 先等
  自动回连再 `associateSaved(previous)` 并复核子网与 SSID，失败进入 `attention`），读取状态
  未知时保留记录与 journal 不做清空。会话 journal `wifi_hotspot_session.json` 在 prepare 时原子
  写入（只含目标 SSID、设备 IP、原网络记录、阶段与开始时间，不含密码），L+R 完成后删除；损坏
  journal 启动时先做子网探测，探针明确为假仅清理不调用平台，探针为真或无法判定才执行一次
  fail-safe `disassociate()`。退出钩子在 `AppShutdownCoordinator` 总预算内 best-effort 尝试快速
  `disassociate()`（能力读取 400 ms 超时或队列忙时可能不发送），下次启动按 journal 恢复。
  弹窗新增正在断开/已恢复/已断开/需要处理状态；首页与录音库横幅在 attention 时提供「再试一次」
  与「打开 Wi-Fi 设置」，菜单栏只显示错误文本；后台持续重试 BLE 关闭设备热点并在 `dispose`
  时停止。离线测试覆盖原生 `WiFiManaging` 假对象、状态机/journal/编排/UI 与设置校验，未触碰
  真实 Wi-Fi/BLE。

### Changed

- 设置 → 传输的「导出时自动连接设备热点」开关改为始终显示的「加入设备热点的方式」分段选择
  `wifiJoinMode`（`auto` 推荐 / `manual`，默认 `auto` 不落盘、`manual` 才写入；损坏或不可读设置文件
  fail-closed 为 `manual`），不再读取旧键 `autoJoinSoftAp`；设置页同时显示当前 Wi-Fi 能力
  提示（已命名 / 未命名 / 未关联 / 未打开 / 未知）。「通过 Wi-Fi 下载全部」默认点击即走
  一键流程，并内嵌导出期间会临时占用 Wi-Fi 且结束后自动恢复的说明。
- **目标平台收紧为 Apple Silicon（arm64）与 macOS 14.0+**：不再支持 Intel Mac 与 macOS 12/13；
  相关兼容分支、安装说明与界面原因码随之清理，安装包与产物为 arm64-only、部署目标 14.0。
- **本地转写引擎替换为单一 Swift MLX 实现**：构建只需 SwiftPM 与官方预编译 `Cmlx.xcframework`，
  模型由 4 档单文件目录改为 5 档 `mlx-community` safetensors 多文件目录，下载校验改为逐文件
  SHA-256 与目录结构校验，旧版模型目录自动迁移清理。
- 实时转写设置页与文档更新本地引擎与模型管理入口（5 档模型、热词 / 上下文、升级提示）；
  `stt_removal_adversarial_test.dart` 仅更新意图说明，保留全部命名红线断言。
- **CI 与 Release 构建的构建机要求**：随 runner 切换到 `macos-26`（见下方 Fixed），从源码构建
  的构建机要求变为 Apple Silicon（arm64）上的 macOS 26.2 及以上与 Xcode ≥ 26.4（Swift ≥ 6.3）；
  运行要求（macOS 14.0 及以上，仅 Apple Silicon）不变。
- **版本号升为 `1.4.0+15` 并发布为 `v1.4.0`**：`soundcore-manager/pubspec.yaml` 的 `version` 由
  `1.3.0+14` 升为 `1.4.0+15`，已发布为 tag `v1.4.0`（提交 `a30abf7`，2026-12-23 发布；
  目标平台为 Apple Silicon（arm64）与 macOS 14.0+）；公开文档当前源码版本、驱动源码头部版本
  说明与构建脚本注释示例同步（构建脚本取短版本 `1.4.0` 与构建号 `15`）。legacy `v1.3.0`
  tag 及其 universal、macOS 12.0+ 的发布二进制不变。

### Fixed

- **CI 与 Release 构建的 macOS runner 与工具链门禁**：`macos-15` 镜像最高只有 Xcode 26.3
  （Swift 6.2.4），无法构建 `swift-tools-version: 6.3` 的 Swift MLX 包，而旧的「Xcode ≥ 26.3」
  门禁会放行它、随后在 helper 构建步骤失败。`.github/workflows/ci.yml`（`macos` /
  `offline-checks` / `publish-snapshot`）与 `.github/workflows/release-build.yml` 的 macOS job
  改为编号 `macos-26` runner（镜像默认 Xcode 26.6），移除
  `DEVELOPER_DIR=/Applications/Xcode_26.3.app/Contents/Developer` 与 `publish-snapshot` 的
  `PCM2TEXT_HELPER_TOOLCHAIN` 覆盖（`packaging/verify-publish-snapshot.sh` 不再提供 helper
  专用工具链开关，Flutter 与 helper 构建使用同一默认工具链），只读门禁改为要求 Xcode ≥ 26.4 且
  Swift ≥ 6.3；工作流契约测试改为断言 `macos-26`、拒绝 `macos-latest` / `macos-15` /
  `Xcode_26.3`，并用假 `xcodebuild` / `swift` 对每处门禁实跑阈值矩阵（拒绝 26.3 / 6.3 与
  26.3 / 6.2，接受 26.4 / 6.3 与 26.6 / 6.3+）。切换后的工作流已在 GitHub Actions
  `macos-26` 实跑：首次 Run 51277807538 中 `macos` job（analyze、全量 `flutter test`、
  debug build、桥接自检与 Swift MLX `pcm2text` helper 构建及 arch/marker 检查）全部通过，
  `offline-checks` job 仅因 ShellCheck 0.12 的 SC2337 一步失败；修复后 Run `51307652941`
  两个 job 全部通过（`offline-checks` 10/10 含 ShellCheck 0.12.0，`macos` 12/12 含 Swift
  MLX `pcm2text` 构建与检查）。
- **`plutil -extract` 失败时不再把错误文本当成取值**：macOS 14 / 15 的 `plutil` 在键缺失时把
  `Could not extract value, error: No value at that key path` 写到 **stdout** 并以非零退出
  （较新系统写到 stderr），`packaging/verify-r4.sh` 的 `check_release_app_minos` 用
  `$(plutil … || true)` 吞掉退出码后把错误文本当成了 `CFBundleExecutable`，把「plist 缺少
  CFBundleExecutable」误报为「主可执行文件缺失」（CI 的 `engine-helper-test.sh` 因此失败，
  而本地较新 macOS 上无法复现）。现在 `packaging/` 与 `bridge/soak-30m.sh` 中所有
  `plutil -extract` 赋值都按退出状态判定（失败即空串）：`verify-r4.sh`、
  `build-installer.sh`、`build-driver.sh`、`embed-debug-helper.sh`、`uninstall.sh` 与
  `verify-input-mute.sh` 的 `bundle_field`；`packaging/tests/engine-helper-test.sh` 用把错误
  打到 stdout 的假 `plutil` 覆盖 `check_release_app_minos`（`embedded-helper-test.sh` 覆盖
  `check_release_app`），并静态禁止脚本里再出现 `plutil -extract … || true`。
- **ShellCheck 0.12 SC2337 全量修复与 `macos` CI job 超时提高**：`macos-26` 镜像的 Homebrew
  ShellCheck 0.12 对 `set -o pipefail` 下的 `| grep -q/-m/-L` 报告 SC2337（本地 0.11 不报）。
  `packaging/ci/check-deps-license.sh`、`packaging/ci/check-helper-arch.sh` 与
  `packaging/tests/engine-helper-test.sh` 的 3 处写法，以及 lint 清单之外
  `packaging/verify-r4.sh`、`packaging/build-installer.sh`、`packaging/build-driver.sh` 与
  `engine/build-helper.sh` 的同类写法（共 41 处）全部改为 here-string / `< <(cmd)` 输入。
  其中 `verify-r4.sh` 的驱动 AppleDouble 检查（`find ... | grep -q .`）在残留文件较多时会
  因 SIGPIPE 漏报，现已由 `packaging/tests/grep-pipefail-test.sh` 回归覆盖；
  `engine-helper-test.sh` 同时静态禁止这些脚本再出现管道接早退 `grep`。
  `.github/workflows/ci.yml` 的 `macos` job `timeout-minutes` 由 45 提高到 60（该 job 在
  `macos-26` 上实测约 41 分钟，原值几乎没有余量）；对应契约测试与
  `docs/contributing/verification.md` 同步。

## [1.3.0+14] — 2026-12-21

对应发布 tag `v1.3.0`（未签名二进制 Release，由 GitHub Actions 从冻结 tag/SHA 构建，上传
Draft 后由维护者人工复核并手动发布）。本轮包含可选 ASR 原生 `/inference` 协议与示例、
原生 CoreBluetooth 与全 OSI 依赖、简体中文 / English 双语与 macOS 界面本地化；以下只记录
代码、测试与构建层面的变化。离线检查与单元测试通过不等于真机硬件验证，涉及真实录音豆、
BLE 配对/连接、设备按键录音、自动删除、Wi‑Fi 导出/热点、驱动重载与 CoreAudio 实际输出、
界面语言切换与系统资源语言等仍须在部署机实测，不在此标记为已验证。

### Added

- 可选实时转写新增原生 `/inference` 协议（如 whisper.cpp server）：设置页可选「OpenAI 兼容 /
  原生 /inference」，原生协议只以 `GET /health` 探测、固定走批量 `POST /inference`
  （multipart 字段为 `file`、`response_format=json`、可选 `language`，不发送 `model`），
  API Key 留空时匿名发送、选择原生协议时传输模式锁定为批量；`asr_settings.json` 缺省或未知
  协议按 `openai` 读取以兼容旧配置。快速预设增加到四条（OpenAI / Groq / 本地服务
  `http://127.0.0.1:8390` / whisper.cpp `http://127.0.0.1:8080`），「发送测试音频」按当前
  协议上传；已保存录音的「转写 / 重新转写」保持可用。
- 新增可选示例 `examples/asr-shims/`：whisper.cpp server 直连原生 `/inference` 的说明，以及
  仅使用 Python 3 标准库、为 mlx-whisper 提供 OpenAI 兼容端点的 `mlx_whisper_shim.py`；示例
  不随安装包打包，示例自身不内置模型、权重或运行时；仓库与安装包不内置云端 ASR 服务端或模型权重。
- App 界面新增简体中文与 English 双语，并在 设置 → 语言 提供「跟随系统 / 简体中文 /
  English」三档选择（`app_settings.json` 的 `appLocale` 键，默认跟随系统，选择后即时切换并
  持久化）。「跟随系统」按 macOS 首选语言列表顺序解析：简体中文（`zh` 且不是 `Hant`、国家码
  不是 `TW` / `HK` / `MO`）→ 中文，`en` → English，其它语言或无匹配 → English；繁体中文有意
  解析为 English（例如 `[fr-FR, zh-CN]` 会继续匹配到 `zh-CN` 并显示中文）。默认「跟随系统」
  意味着：英文系统、繁体中文系统及其它非简体中文系统升级后，界面会从此前固定的中文显示为
  English（主菜单与权限说明随系统语言在启动时生效）。如需保持中文，请在 设置 → 语言 →
  简体中文（Settings → Language → 简体中文）切换。原生菜单栏（状态栏菜单、popover 与解绑弹窗）
  经 `soundcore/menubar` 的 `updateLocalization` 文案表随应用内语言即时切换，登录项状态文案由
  Dart 按原生原因码渲染并随语言刷新；主菜单（`MainMenu.xib`）与权限说明
  （`InfoPlist.strings`）走 macOS 标准资源本地化，随系统语言在启动时生效，不跟随应用内语言
  设置。
- 界面与菜单栏文案以 ARB 为唯一可维护来源（`soundcore-manager/lib/l10n/app_zh.arb` /
  `app_en.arb`，`flutter gen-l10n` 生成的 `lib/l10n/generated/` 入库）；原生菜单栏的 Swift
  侧另保留一张与中文 ARB 一致的内置 zh 兜底表，供 Dart 首次推送前与原生测试默认使用；widget
  经 `context.l10n`、非 widget 层经 `AppL10n.current` 取词，非 widget 层按结构化状态投影、
  控制器可重译消息（`UserMessage` / `StatusKind` / `retranslate()`）与一次性结果三类规则
  处理。

### Changed

- 拆分核心 Dart 控制器、页面与服务以及 Swift 桥接源码为按职责拆分的模块，并将 381 个测试按
  领域目录整理；无行为、版本或分发变化。
- BLE 改由 App 内原生 Swift 层直接使用系统框架 CoreBluetooth
  （`soundcore-manager/macos/Runner/Ble/`），不引入第三方 BLE 组件；Dart 侧通过
  `BleTransport` 端口访问原生层。当前依赖树中的全部软件依赖均采用 OSI 认可的开源许可，
  不含自定义许可、非商业许可或来源许可限制的组件。
- 移除 `flutter_blue_plus` 2.3.10 及其连带包（含 `flutter_blue_plus` 自身共 11 个包，
  `pubspec.lock` 由 113 个包减至 102 个；含其传递依赖包与 `bluez`、`dbus`、`xml`、
  `petitparser` 等连带依赖）。
- 原被当作逻辑令牌的中文状态/错误字符串改为枚举、语义标签或消息键：实时流进度节流改用显式
  `messageKey`，播放/列表/录音状态判定读 `StatusKind`，批量重命名失败类型、完整性校验提示
  与错误归一化不再依赖中文子串匹配，英文界面下行为一致。
- 依赖调整：`flutter_localizations`（Flutter SDK）与 `intl`（0.20.3）从传递依赖提升为直接
  依赖（[`soundcore-manager/pubspec.yaml`](soundcore-manager/pubspec.yaml)），供
  `gen-l10n` 生成代码与本地化 delegate 使用；不新增包，二者均为 BSD-3-Clause，当前依赖树
  仍全部为 OSI 认可的开源许可。
- 原生 RunnerTests 新增菜单栏本地化与 bundle 本地化资源用例（需要 GUI 会话，不进 CI）；
  英文布局矩阵、文案长度预算与生成代码检查在离线测试中覆盖。真机界面语言切换、主菜单与
  权限弹窗语言尚未在真机上验收，不在此标记为已验证。
- **版本号升为 `1.3.0+14`**：`soundcore-manager/pubspec.yaml` 的 `version` 由
  `1.2.1+13` 升为 `1.3.0+14`；公开文档当前源码版本、Release tag、驱动源码头部版本说明与
  构建脚本注释示例同步（构建脚本取短版本 `1.3.0` 与构建号 `14`）。

### Removed

- 自本版本起移除 `flutter_blue_plus`；1.2.1 及更早版本的二进制仍包含它，其许可条件不因
  本版本移除而改变。同时删除 `LICENSES/` 中对应的专用许可文件；下方历史条目保留当时的
  记录。

## [1.2.1+13] — 2026-12-18

已发布为 `v1.2.1`（未签名二进制 Release，由 GitHub Actions 从冻结 tag/SHA 构建，上传
Draft 后由维护者人工复核并手动发布）。本轮完成剩余低风险缺陷修复、设置/界面文案一致性、
离线测试加固与 CI Actions 维护；不包含需要产品/设计权衡的项（降级状态黄条、会话索引重构、
WAV 隔离取舍等）。以下只记录代码、测试与构建层面的变化；离线检查与单元测试通过不等于
真机硬件验证，涉及真实录音豆、BLE 配对/连接、设备按键录音、自动删除、Wi‑Fi 导出/热点、
驱动重载与 CoreAudio 实际输出等硬件/系统行为仍须在部署机实测，**不在此标记为已验证**。

### Fixed

- **Wi‑Fi 导出 journal 并发提交与损坏编码处理**：`write()` 的序号检查与 `rename` 放入
  串行提交队列，避免旧写入在较新写入提交后覆盖；`load()` 先读取原始字节再 `utf8.decode`，
  非法 UTF-8 内容按损坏清除日志并返回 null，真实临时 IO 失败仍保留文件供重试
  （`soundcore-manager/lib/wifi/wifi_export_journal.dart`）。
- **设备副本复核不再无超时轮询**：`recheckAndDeleteDeviceCopy` 等待在途删除 flush 改为
  完成信号加单次截止时间（默认 30 s，`deviceDeleteRecheckWaitTimeout` 可注入），等待后
  重新校验连接/录音/导出/take 状态与目标状态，超时或不可用 fail-closed，`dispose`
  会唤醒等待者（`soundcore-manager/lib/state/recorder_controller.dart`）。
- **本地导出目录快照包含保留路径**：导出目录扫描期间由实时流/WAV 转换登记并保留的路径
  同样进入本地目录快照，避免后续本地事实查询误报文件缺失
  （`soundcore-manager/lib/state/recorder_controller.dart`）。
- **实时流 finalize 清理待发进度**：finalize 开始时重置进度节流，丢弃属于已分离会话的
  尾随 active 进度；打开新文件前同步创建路径，避免调用方检查路径时与异步 `openWrite`
  竞态（`soundcore-manager/lib/ble/realtime_stream.dart`）。
- **BLE 扫描超时后的旧结果重放**：平台仍报告正在扫描时，新一轮结果流跳过
  `FlutterBluePlus.onScanResults` 首帧重放缓存，防止上一轮设备污染本轮列表与统计；
  停止等待超时可注入（`soundcore-manager/lib/ble/ble_service.dart`）。
- **桥接健康监听释放**：新增 `BridgeHealthRelease` 持有 `wireBridgeHealth` 返回的释放
  句柄，在停止桥接、应用退出与根组件卸载时幂等释放；保留启动时立即同步 health 的行为，
  延迟 retain 会立即释放，重复 retain 报错避免覆盖（`soundcore-manager/lib/main.dart`、
  `lib/platform/bridge_health_wiring.dart`）。
- **设置页复核与诊断文案**：设备副本复核弹窗有执行结果后不再同时显示打开时的旧状态；
  统一“设备副本”称呼与状态标签；默认输入守卫说明改为“手动切换输入时通常不会自动切回，
  实际表现取决于系统如何触发切换”，不再作绝对承诺；诊断导出/打开隔离目录失败给出可
  操作提示，“编号复用冲突”改为用户可理解的描述
  （`soundcore-manager/lib/ui/screens/settings_screen.dart`）。
- **侧栏与试音文案**：侧栏设备卡电量行被截断时提供完整 Tooltip；试音结果建议行去掉
  双冒号（`soundcore-manager/lib/ui/navigation/app_sidebar.dart`、
  `lib/ui/widgets/self_test_dialog.dart`）。
- **断点切换焦点保护**：窗口跨 900 pt 断点切换时，仅在壳层路由为当前路由且壳层首页位
  于最上层（无详情页、模态弹窗或嵌套 popup 路由）才把焦点复位到 shell anchor，避免抢走
  详情或弹窗的焦点（`soundcore-manager/lib/ui/shell.dart`）。
- **CI 与 Release Actions 升级**：`actions/checkout` 升级并固定到 `v7.0.1`
  （`3d3c42e5…`），`actions/upload-artifact` 升级并固定到 `v7.0.2`（`cf430e03…`），
  `subosito/flutter-action` 保持 `v2.24.0` 固定；CI/Release 工作流契约测试锁定这些
  pin 与版本注释并拒绝已弃用的 Node 20 pin
  （`.github/workflows/ci.yml`、`release-build.yml`、`release-upload.yml`、
  `packaging/ci/tests/run-ci-workflow-tests.sh`、
  `packaging/ci/tests/run-release-workflow-tests.sh`）。

### Added

- **Dart 回归与加固测试**：新增 41 个测试文件与 Wi‑Fi 导出 loopback 测试支撑，覆盖
  控制器/状态（连接守卫、待续传导出、设备删除、转写 fail-closed、自测、take identity、
  设置错误路径）、BLE/协议（广播解析矩阵、连接并发、扫描匹配、帧重同步、命令/模型）、
  实时流与加密（ECDH/HKDF 等价、head 边界、身份 finalize、finalize 节流重置）、Wi‑Fi
  （loopback 导出、取消 epoch、解密协议、journal 并发/中断/健壮性）、UI 交互与布局
  （详情焦点冲突、分栏键盘持久化、提醒横幅键盘关闭、小窗 2x 溢出、右键行操作等）；同时
  加强既有弱断言与硬时间测试（`soundcore-manager/test/`）。
- **原生 Swift 测试**：新增 5 个 RunnerTests 文件并登记到 Xcode 工程，覆盖菜单锚点几何、
  窗口 frame 恢复边界、默认输入守卫边界、通知服务边界与登录项错误域
  （`soundcore-manager/macos/RunnerTests/`、
  `soundcore-manager/macos/Runner.xcodeproj/project.pbxproj`）。
- **桥接 harness**：新增声明提取器、共享支持与空闲休眠/日志队列 harness 及
  `bridge/tests/run-harness-extra-tests.sh`，离线覆盖休眠唤醒/超时熔断/预卷门与日志
  队列背压/限频/SIGPIPE/退出 flush（`bridge/tests/harness/`）。
- **文档同步**：公开文档同步默认输入守卫的准确措辞与断点切换焦点复位条件
  （`README.md`、`README.en.md`、`INSTALL.md`、`INSTALL.en.md`、`DEPLOYMENT.md`、
  `docs/audio-input-independence.md`、`docs/ui/design-technical-spec.md`、
  `docs/ui/design-visual-spec.md`、`CHANGELOG.md`）。

### Changed

- **版本号升为 `1.2.1+13`**：`soundcore-manager/pubspec.yaml` 的 `version` 由
  `1.2.0+12` 升为 `1.2.1+13`；公开文档当前源码版本、驱动源码头部版本说明与构建脚本
  注释示例同步（构建脚本取短版本 `1.2.1` 与构建号 `13`）。

## [1.2.0+12] — 2026-12-18

已发布为 `v1.2.0`（未签名二进制 Release）。该条目对应源码版本为 `1.2.0+12`；本版本新增
由 GitHub Actions 从冻结 tag/SHA 构建的未签名二进制 Release 流程（见下方 Added），资产
经 Draft 构建/上传、校验与复核后由维护者发布。以下只记录代码、测试与构建层面的修复；
离线检查与单元测试通过不等于真机硬件验证，涉及真实录音豆、BLE 配对/连接、设备按键录音、
自动删除、驱动重载与 CoreAudio 实际输出等硬件/系统行为仍须在部署机实测，**不在此标记
为已验证**。

### Added

- **未签名二进制 Release 流程（Draft 上传、不自动发布）**：新增
  `.github/workflows/release-build.yml`（仅 `workflow_dispatch`、`contents: read`，
  校验冻结 tag/SHA 与 dispatch 提交一致，运行离线门禁、`verify-publish-snapshot.sh
  --head-only --strict-hygiene --skip-installer`、release 构建与
  `verify-r4.sh --require-deployable`，上传 `release-candidate` artifact）、
  `.github/workflows/release-upload.yml`（最小权限 `actions: read` + `contents: write`，
  校验构建 run/tag/候选资产/`isDraft` 与全部 SHA-256，写入前复检 Draft 与已有资产集合，绝不
  创建或发布 Release）、`packaging/ci/release-assets.sh`（staging/verify 精确资产集、干净
  工作树与归档 commit id 校验、私有路径防护、源码归档与校验和）、
  `packaging/ci/release-notes-template.md`（未签名/未公证、Gatekeeper、许可、GPL 对应源码
  与硬件未验证披露）与 `packaging/ci/tests/run-release-workflow-tests.sh`（工作流 YAML
  契约、action SHA 固定与资产 staging/verify 负例测试）。release/CI 的 actions 固定到完整
  commit SHA，`verify-r4.sh` 补充 App 主可执行文件 / `App.framework` / FlutterMacOS 的
  universal 架构检查，`SECURITY.md` 与驱动 `NOTICE` 同步新的发布说明。公开文档同步说明
  GitHub Releases 的未签名二进制资产、校验与人工发布流程（[docs/RELEASING.md](docs/RELEASING.md)、
  `README.md`、`README.en.md`、`INSTALL.md`、`INSTALL.en.md`、`DEPLOYMENT.md`、
  `THIRD-PARTY.md`、`CONTRIBUTING.md`、`SECURITY.md`）。仍无 Apple Developer ID，不新增签名
  或公证步骤；release workflow 不读取或上传本机 `dist/`，重跑/校验细节见 `docs/RELEASING.md`。

### Fixed

- **CI 与 Release 工作流改用受支持的 `macos-15` runner**：GitHub 已下线 `macos-14` 镜像，
  请求该标签的任务会在启动前被取消（注解 `The configuration 'macos-14-arm64-us-default'
  is not supported`）；`.github/workflows/ci.yml`、`.github/workflows/release-build.yml`、
  对应 YAML 契约测试与 CI 文档同步改为 `macos-15`（编号镜像，不随 `macos-latest` 漂移）。
- **ShellCheck 0.12 兼容**：macOS runner 的 Homebrew ShellCheck 0.12 对 `set -o pipefail`
  下的 `| grep -q/-m/-L` 报告 SC2337（本地 0.11 不报）；`packaging/ci` 脚本与测试改为
  here-string / 进程替换传输入，行为不变，CI 离线门禁不再因新规则失败。
- **`verify-input-mute.sh` 超时与锁回收不再竞态**：`with_timeout` 在 watcher
  超时后通过标记文件记录超时，即使被终止的子 shell 因后台 `sleep` 结束而返回 0，也会
  在清理整棵进程树后稳定返回 124；watcher 的 TERM trap 同时清理当前所有后台 `sleep`
  子进程，避免在启动宽限 `sleep` 的瞬间收到信号而遗留孤儿进程。获取运行锁时，一旦看到
  尚未写入 pid 的新锁或仍存活/处于宽限期的 reclaim，本次调用只退避并报告占用，不会因
  等待期间时间流逝而把它误判为陈旧锁并夺走；对应 hardening 测试在 macOS 15 runner 上
  稳定通过。
- **mutation 测试兼容 GitHub Actions 测试报告器**：`flutter test` 在 GitHub Actions 下
  默认使用 `github` reporter（失败摘要是 `::error::` 注释而不是 `Some tests failed`），
  `soundcore-manager/test/audio_input_write_guard_mutation_test.dart` 的镜像运行显式指定
  `--reporter compact`，让“移除测试宿主写入保护必须被源测试捕获”的断言在本地与 CI 一致。
- **Release 构建恢复环境相关的 `Podfile.lock` 校验和变化**：`flutter build` 的 `pod install`
  会按当前机器的 pub cache 路径重算本地 pod `flutter_opus` 的 `SPEC CHECKSUM`，导致
  frozen tree 在 staging 前被判定为脏；`release-build.yml` 在构建后恢复已提交的
  `soundcore-manager/macos/Podfile.lock` 再执行 `release-assets.sh stage`，已安装的 Pods
  与签名产物不受影响。
- **安装说明文件改为纯 ASCII 名称 `INSTALL-NOTES.txt`**：GitHub Releases 会剥离/重写非 ASCII
  资产文件名（中文名上传后变成 `default.txt`），导致 Draft 验证失败；`product.env`、
  打包脚本、`release-assets.sh`（新增资产名 ASCII 校验）、安装包、`dist/`、校验和与公开
  文档统一改用 `INSTALL-NOTES.txt`，内容与格式不变。
- **ASR API Key 异常脱敏**：含非法 HTTP 头字符的 API Key 经 `HttpHeaders.set` 抛出的
  `FormatException` 原文不再写入 `healthDetail` 与 `soundcore-asr.log`：发送前先校验 Key
  可安全放入请求头，异常与日志文本也会先脱敏再进入健康详情、日志与界面
  （`soundcore-manager/lib/platform/asr_transport.dart`、
  `lib/platform/asr_service.dart`）。
- **Wi‑Fi 取消后的旧 teardown / catch 按会话隔离**：取消后的旧 teardown 与 catch 只清理
  本次会话自己的 1A05 订阅、临时文件与进度，不再取消新会话的 1A05 订阅或覆盖新会话进度
  （`soundcore-manager/lib/wifi/wifi_export_service.dart`）。
- **待续传导出在共享握手期间保持 busy**：待续传导出在共享握手失败或成功、phase 被复位后
  恢复 busy，1A05 等待期间 `canStartRecording` 不再为真，避免发起录音后又被 `onConfigured`
  断链截断（`soundcore-manager/lib/state/recorder_controller.dart`）。
- **详情页按录音范围判定「录音状态待确认」**：详情页改用按参考录音限定的
  `deviceTakeMayBeOpenFor`，不再把全局 `deviceTakeMayBeOpen` 套用到所有录音；无关历史录音
  不再被误判为「录音状态待确认」，保留播放、删除、时长与快捷键
  （`soundcore-manager/lib/state/recorder_controller.dart`、
  `lib/ui/screens/recording_detail_screen.dart`）。
- **ASR 配置保存与主开关串行执行**：ASR 配置保存事务与 `setEnabled` 共用同一个 FIFO
  队列，并发切换不再覆盖新配置，也不会造成运行态与磁盘 `enabled` 不一致
  （`soundcore-manager/lib/platform/asr_service.dart`）。
- **驱动属性查询与 UID 校验**：修正 `TranslateUID` qualifier 长度校验写反，以及
  `ResourceBundle` 只校验 4 字节却写入 8 字节 `CFStringRef` 的问题；
  `kAudioObjectPropertyOwnedObjects` 不再两次写索引 0，第二项正确初始化并保留 Box
  （`blackhole-src/BlackHole/BlackHole.c`；需重新构建并安装驱动后生效）。
- **桥接队列闭环不再把无调度静音段计入已渲染**：player 时间线推进只按当时已有调度帧折入
  已渲染，无调度静音段被丢弃而不记账；低报积压导致的 320 ms 丢弃与漂移修正恢复生效
  （`bridge/main.swift`）。
- **soak `--verify-log` 离线重放尊重失败证据**：离线重放会识别日志中已有的
  `RESULT: FAILED`、运行期退出码与心跳失败，不再把失败 soak 日志重判为 `ACCEPTED`
  （`bridge/soak-30m.sh`）。
- **内嵌 helper stale 门禁补齐第 9 个参数标记**：门禁检查补入 `--monitor-idle-sleep`，
  默认配置下旧 helper 不再能通过 stale 检查却在运行时立即退出
  （`packaging/check-embedded-helper.sh`）。

### Changed

- **版本号升为 `1.2.0+12`**：`soundcore-manager/pubspec.yaml` 的 `version` 由 `1.2.0+11`
  升为 `1.2.0+12`；公开文档的当前源码版本说明、驱动 NOTICE 与源码头部版本说明以及构建
  脚本注释示例同步（尚未发布、未打 tag；构建脚本取版本主体 `1.2.0` 与构建号 `12`）。

## [1.2.0+11] — 2026-12-16

未发布。只发源码，不提供预编译安装包；该条目对应源码版本为 `1.2.0+11`（未发布、未打 tag）。

### Fixed

- **空闲回读监听休眠后系统麦克风指示灯仍亮**：`pcm2blackhole` 休眠时现在会先移除监听 tap、
  停止并释放 `AVAudioEngine`（同时注销配置观察者，唤醒时再为新建的 engine 注册），而不是只
  调用 `stop()` 后继续持有全局 engine；macOS 要在使用同一虚拟声卡的 engine 全部释放后才会
  撤销进程的麦克风输入占用，因此空闲 20 s 后菜单栏橙色麦克风指示与「正在使用麦克风」列表
  中的 D3200 Bridge 条目会消失，输出引擎保持运行，来音频时重建监听引擎并恢复读回。本地对
  `soundcore Work` 的 CoreAudio 进程输入占用做端到端验证：监听中 input=1，休眠后 input=0
  而 output=1，唤醒恢复 input=1，再次休眠回到 0；实际菜单栏 / 控制中心图标的显示仍以部署机
  实测为准。桥接源码契约测试补充了休眠释放与观察者的断言（`bridge/main.swift`、
  `bridge/tests/run-reset-order-tests.sh`）。

### Changed

- **回读监听空闲休眠改为默认开启**：配置键 `monitorSleepWhenIdle` 默认值改为 true；缺失或
  损坏的值按开启处理，只有显式 JSON `false` 关闭；设置 → 诊断「空闲时暂停回读监听」副标题
  改为默认开启。App 默认向 helper 追加 `--monitor-idle-sleep`（helper 独立运行时不传该参数
  仍保持常开）；设置文件损坏、不可读或不是普通文件时仍按默认开启处理（追加该参数），只有设置加载器本身抛异常时才回退为关闭（不追加该参数、回读监听常开）。相关设置测试、桥接参数测试与文档
  同步（`soundcore-manager/lib/state/app_settings_store.dart`、
  `lib/ui/screens/settings_screen.dart`、`README.md`、`README.en.md`、`INSTALL.md`、
  `INSTALL.en.md`、`bridge/README.md`、`soundcore-manager/README.md`）。
- **版本号升为 `1.2.0+11`**：`soundcore-manager/pubspec.yaml` 的 `version` 由 `1.2.0+10`
  升为 `1.2.0+11`（尚未发布、未打 tag；构建脚本取版本主体 `1.2.0`）。

## [1.2.0+10] — 2026-12-16

未发布。以下只记录代码、测试与文档层面的变化；涉及 BLE 配对/电量、设备按键录音、
自动删除、Wi-Fi 热点关联与断点续传、默认输入守卫、应用内提醒、桥接回读监听空闲休眠等
硬件/系统行为的项仍须真机验收，**不在此标记为已验证**。首发口径不变：只发源码，
不提供预编译安装包。该条目对应源码版本为 `1.2.0+10`（未发布、未打 tag）。

### Added

- **实时电平与试音自检**：录音时主窗口 live hero 按 10 Hz 点亮 5 根 3×12 电平条
  （4800 样本 = 100 ms 一窗，`RecorderController.liveInputLevel` 是只读窄
  `ValueListenable<LiveLevel>`，不走全局通知；Reduce Motion 或无数据时保持 35% 静态
  5 格）。设置 → 诊断新增「试音自检」：录 3 秒并给出太轻 / 削波等判定；完成后显示实测
  RMS / 峰值（1 位小数 dBFS）、参考推荐声场与「切换到推荐声场」按钮（应用后显示已切换
  提示，离开完成态即清理）。电平取自设备输入，不含声场处理
  （`soundcore-manager/lib/audio/live_level_meter.dart`、
  `lib/state/self_test.dart`、`lib/ui/widgets/live_level_bars.dart`、
  `lib/ui/widgets/self_test_dialog.dart`）。
- **声场模式新增「原声」（`off`）**：关闭软件声场处理，旁路高通 / AGC / 噪声门 /
  2 ms 前瞻限幅，直接输出设备原始解码音频。设置页、菜单栏与桥接 `--profile` 都可选
  四档（`远端` / `衣领` / `贴嘴` / `原声`），仍可热切换
  （`bridge/AudioProcessor.swift`、`soundcore-manager/lib/audio/audio_profile.dart`）。
- **离线转写**：已保存的本地录音可在详情页「更多操作」或列表右键选择「转写 /
  重新转写」；未配置 ASR 服务时不渲染该入口；直接从 `.opus` 解码，不依赖 WAV；
  实时转写开关关闭时同样可用
  （`soundcore-manager/lib/platform/asr_local_transcription.dart`）。
- **ASR 快速预设与测试上传**：设置页内置三条 OpenAI 兼容快速预设（OpenAI / Groq /
  本地服务；地址一律不带 `/v1`），选中后自动填地址、模型与推荐传输模式，仍可手动
  修改任意字段；「发送测试音频」用 1.5 秒代码合成音向当前表单地址发一次真实上传，
  只证明「服务接受上传并返回响应」，不证明录音链路，也不证明流式模式。whisper.cpp /
  mlx-whisper 当时需要自行准备 shim（本仓库当时不含示例）
  （`soundcore-manager/lib/platform/transcription_presets.dart`）。注：本条记录
  1.2.0+10 当时的状态；后续版本已支持原生 `/inference`、新增 whisper.cpp 预设（共四条）
  并在 `examples/asr-shims/` 提供可选示例，见当前文档。
- **固件兼容性提示**：设备页、首次连接引导与连接/绑定失败提示会说明 03.56+ 可能要求
  绑定密钥认证（本版本未实现），高于已验证基线 04.92 的固件兼容性未验证；只提示，
  不改变绑定/录音行为（`soundcore-manager/lib/protocol/firmware_compat.dart`）。
- **应用内提醒与菜单栏面板提醒中心**：不使用系统通知中心，改为应用内提示音、状态栏未读
  红点与菜单栏 popover 的「最近提醒」，覆盖录音意外断开、低电量、桥接异常、后台转写完成、
  默认输入守卫暂停五类。设置 → 提醒分组（`settings-notifications-group`）提供 7 个开关：
  「启用提醒」总开关、五类分类开关（录音意外中断 / 设备电量低 / 桥接未就绪 / 后台转写
  完成 / 自动切回暂停）与「提示音」，默认全部开启；总开关关闭时分类与提示音开关置灰并
  保留各自取值。各开关按单个设置键立即写入，失败回滚并提示。「最近提醒」仅保存在内存并
  保留最近 20 条，打开 popover 即标为已读；提示音至少间隔 2 s，`bridgeUnhealthy` 同因
  10 min 去重、降级 60 s 宽限、失败立即提醒、恢复后再重置，后台转写完成仅在非前台且
  耗时严格 >30 s 时提醒；标题/正文限 120/500 Unicode 标量
  （`soundcore-manager/lib/platform/system_notification.dart`、
  `macos/Runner/Notifications/NotificationService.swift`、
  `macos/Runner/AppDelegate.swift`、`lib/ui/screens/settings_screen.dart`）。
- **菜单栏可滚动 popover**：状态栏点击打开面板，包含连接/电量、错误行、录音控制、声场
  四档、默认输入三态与「设为默认输入」、最近提醒、「更多…」旧菜单与「打开工作台」入口；
  菜单锚点重写翻转坐标使「更多…」子菜单向按钮下方展开（`macos/Runner/MenuBar/MenuBarPopover.swift`）。
- **诊断包导出与界面入口**：生成单个 UTF-8 文本文件，固定包含启动摘要、默认输入状态、
  桥接日志与 ASR 日志四个有界小节（每份日志最多 400 行 / 512 KB），原子写入并自动脱敏
  `Authorization` / Bearer / `sk-` / `api_key` / token / secret / password / 密码、
  主目录路径、Wi-Fi SSID/密码与蓝牙地址，不包含 App 版本号。设置 → 诊断的「导出诊断包…」
  先选择目标目录，导出中按钮显示「正在导出…」防重复点击；成功提示文件名、字节数与「已脱敏」，
  写盘失败提示且清理临时文件（`soundcore-manager/lib/platform/diagnostics_export.dart`、
  `lib/ui/screens/settings_screen.dart`）。
- **Wi-Fi 导出断点续传与未完成批次管理**：
  journal 默认保存在 App 文档目录（`Data/Documents/AnkerRecorder/wifi_export_journal.json`，
  不在导出目录 `exports/` 内），且只接受原导出目录作为目标；向同一目标目录再次导出同一批
  文件时会跳过已提交文件并继续未完成部分，提交前重新校验长度并记录后 rename；
  `pendingBatch()` 不抛错且校验磁盘长度，控制器入口支持按 journal 记录的目标目录继续与
  丢弃未完成批次（列表顶部横幅与热点引导弹窗见下条）；
  配置键 `autoJoinSoftAp` 默认关闭；设置 → 传输在系统支持自动加入时显示「导出时自动连接
  设备热点」开关（按单键写入，保存失败回滚并提示，下次导出生效），为 true 时在系统支持时
  尝试加入隐藏 SoftAP，结束恢复原网络，失败回退手动；等待热点可达按 1.5 s 轮询、2 min
  上限并可取消（`soundcore-manager/lib/wifi/wifi_export_journal.dart`、
  `lib/wifi/wifi_export_service.dart`、`lib/state/recorder_controller.dart`、
  `lib/ui/screens/settings_screen.dart`）。
- **默认输入守卫（默认关闭，设置页可开关）**：配置键 `autoRestoreDefaultInput`
  只在原稳定默认输入为 `soundcore Work` 且近期设备列表变化或出现新默认设备时尝试自动切回；
  2 s 归属窗口、2 s 本应用切换回声窗口；用户手动选走的其它输入被视为有意选择，通常不会
  自动切回（实际表现取决于系统如何触发切换），并撤销后续恢复资格；10 s 内第 4 次切回暂停守卫 60 s 并发应用内提醒（标题
  「默认输入守护已暂停」，正文说明自动切回已暂停 60 秒并提示可在设置中关闭「自动切回
  默认输入」）。设置 → 音频链路提供「防止蓝牙耳机抢走麦克风」开关（读写
  `autoRestoreDefaultInput`，写盘期间禁用防双击）；原生侧状态推送加 60 s 兜底轮询
  （`soundcore-manager/lib/platform/audio_input_service.dart`、
  `lib/state/app_settings_store.dart`、`macos/Runner/AudioInput/AudioInputMonitor.swift`）。
- **可选的桥接回读监听空闲休眠（配置键 `monitorSleepWhenIdle`，默认关闭；设置页可开关）**：
  配置键为 true 时 App 向 helper 追加 `--monitor-idle-sleep`；helper 在空闲 20 s
  且队列排空、输入源存活等条件满足后休眠，来音频唤醒，唤醒期最多缓存 300 ms / 28,800 B、
  放行最近 200 ms / 19,200 B，2 s 超时或失败则本次 helper 回到常开；默认不传该参数时
  行为与日志都不变。设置 → 诊断的「空闲时暂停回读监听」开关按单键写入，保存失败回滚并
  提示；该项下次桥接启动后生效，休眠/唤醒时序仍需真机验收
  （`bridge/main.swift`、`soundcore-manager/lib/platform/bridge_service.dart`、
  `lib/ui/screens/settings_screen.dart`）。
- **设置页诊断操作与设备副本复核**：设置 → 诊断分组改为两条 1 pt 分隔线（上下各留
  8 pt），把「试音自检」「导出诊断包…」「打开隔离目录」「重新校验并删除设备副本」统一为
  右对齐、可换行的 32 pt 操作按钮。「打开隔离目录」在目录尚未创建时只提示、不创建，存在
  时交给系统打开。「重新校验并删除设备副本」只列出已保留或状态未知的本地录音（同行去重、
  空态提示），确认后逐项调用设备副本复核并展示已删除 / 保留及原因 / 不可用，复核异常按
  不可用呈现，结果保存在对话框状态中不随全局通知丢失
  （`soundcore-manager/lib/ui/screens/settings_screen.dart`）。
- **桥接健康支持回读空闲态**：健康模型新增 `idle` 轴状态，`endToEndReady` 接受回读轴
  up 或 idle；仍只在三轴都为 up 时显示「正常」，空闲时显示「正常（空闲）」与「回读：空闲」
  且不产生故障原因/下一步；仅当已就绪、engine/TCP up、回读为 up/idle 且无故障原因时
  `monitor sleeping` 才转为空闲，非法或未知事件保持 fail-closed
  （`soundcore-manager/lib/platform/bridge_health.dart`）。
- **soak 与验收脚本增强**：`soak-30m.sh` 每 5 s 的 `qcounts` 在没有新 `queue=` 样本时只写
  两列、有则写三列，不补造 0 ms；真实运行末尾追加
  `run-meta: elapsed=…s audio_seconds=…s`，`--verify-log` 优先以 run-meta 定时长、回退
  `qcounts` 末行并打印来源，判定边界取自 run header，拒绝 `--check`/`--force` 组合，
  漂移窗口只统计三列行；profile 文件改用同目录临时文件 + rename 原子写；`start-bridge.sh`
  改为单写者（启动前、重试前及运行中每 5 s 扫描其它 helper，拒绝启动或停掉自己的
  helper 与 `nc`，用 `kill -0` 轮询代替 wait 管道）并清理 FIFO/`nc`（`bridge/soak-30m.sh`、
  `bridge/start-bridge.sh`）。
- **录音详情页操作、计时与快捷键**：内嵌头部与窄窗 meta 追加录音时长（进行中的 take
  不追加本地时长）；录音中 live hero 以 1 Hz 局部计时显示已录 `mm:ss`（只重建计时叶子，
  不调用全局通知，暂停 / 结束 / 切换 / 销毁即取消定时器，窄宽度下缩放计时而不截断标题）；
  空格播放 / 暂停、← / → 后退 / 前进 5 秒（焦点在按钮、Slider、输入框或文本选区时不拦截）；
  「…」菜单新增「在 Finder 中显示」与「删除…」（二次确认，删除本地副本、伴生文件与
  对应文字稿元数据）；转写取消中显示不确定进度并禁用取消按钮，取消结果显示「已取消转写」
  （`soundcore-manager/lib/ui/screens/recording_detail_screen.dart`、
  `lib/ui/widgets/inline_player.dart`、`lib/ui/recording_presentation.dart`）。
- **批量重命名模板变量胶囊**：模板框下方提供 5 个可点击胶囊（`{原名称}` `{序号}`
  `{序号:02}` `{日期}` `{时间}`，在光标或选区处插入并把光标移到插入文本之后）与「重置」
  （恢复初始空模板，不修改逐项字段、不写盘）；模板框默认获得焦点；胶囊、重置与对话框
  操作按钮在局部作用域支持 Enter / Space 激活，Esc 仍取消；输入框内边距改为 12 / 8，
  错误与预览文字距输入框 4 pt
  （`soundcore-manager/lib/ui/widgets/batch_rename_dialog.dart`）。
- **设备页与连接引导**：已绑定但离线时主按钮与空态显示「重新连接已绑定设备」（页面
  挂载时不自动扫描；点击后打开扫描页并立即重置退避、开始扫描）；解绑确认、恢复出厂、
  扫描错误详情与转写覆盖确认弹窗可滚动；连接引导
  成功步骤的头部提示与底部按钮固定、中部电池卡与读取提示可滚动；设备标题与设备行截断
  文本提供 Tooltip；扫描引导的已见设备计数拆为局部叶子，每秒仅在数值变化时刷新；连接
  失败错误横幅可打开可滚动的「连接失败详情」（全文可选，带「关闭」按钮）
  （`soundcore-manager/lib/ui/screens/device_screen.dart`、
  `lib/ui/widgets/scan_sheet.dart`、`lib/ui/widgets/connect_onboarding.dart`、
  `lib/ui/widgets/transcribe_confirm_dialog.dart`）。
- **设置页输入与本地库细节**：设置 → 音频链路在系统输入行下方常驻 32 pt「设为默认输入」
  按钮（三态均显示、点击中禁用防双击，成功 / 失败给出提示与手动系统设置路径）；ASR 表单
  API Key 默认隐藏并可切换显隐（切换不清空内容、不撤销清除标记、不触发未保存提示，按钮
  高度不变），相对已保存值显示非模态「有未保存的更改」提示（改回原值或保存成功后消失，
  保存失败保留），ASR 字段统一为 6 pt 控件圆角，实测结果改为最大 160 pt 可滚动选择文本
  区域；WAV 清理候选行去掉紧凑密度，行高至少 56 pt 并按 8 pt 补齐区块间距，截断标题与
  副标题提供 Tooltip（`soundcore-manager/lib/ui/screens/settings_screen.dart`、
  `lib/ui/widgets/wav_cleanup_sheet.dart`）。
- **框架与导航键盘可达性**：焦点环组件保持同一子树结构（仅在聚焦时追加环层，切换焦点
  不再重建子树导致焦点丢失），导航 rail 的焦点环内绘避免裁切；主窗口焦点顺序按
  「导航 → 内容 → 底部导航」组织（隐藏焦点锚点不占 Tab 顺序），跨 900 pt 断点切换导航
  形态后仅在壳层页面位于最上层且无详情、模态或嵌套 popup 路由时焦点复位到锚点；侧栏与主窗口顶部的设备名始终包有 Tooltip，顶部状态行仅在文字
  实际截断且与状态词不同时额外提供 Tooltip，状态点始终带 Tooltip；设备标题、离线设备名、
  扫描行、WAV 清理候选行与录音库本地 / 设备行标题的 Tooltip 设置了
  `excludeFromSemantics: true`，侧栏设备名、顶部设备名与状态行、紧凑播放器标题的 Tooltip
  未设置该参数；减弱动态效果下侧栏、rail 与底部导航选中动画时长归零；Shell 底部活动
  录音条上下内边距 6 pt，紧凑播放器标题提供 Tooltip；
  StatusPill 圆角使用全圆角令牌（`soundcore-manager/lib/ui/widgets/widgets.dart`、
  `lib/ui/shell.dart`、`lib/ui/home/workbench_header.dart`、`lib/ui/navigation/`）。
- **录音库搜索栏、排序标签与多选反馈**：本地 / 设备标签页改为 36 pt 高分段式 Tab
  （带底部指示线与 `accentSoft` 选中底色，文字倍率 >18 时按文字增高），标签页切换会立即
  清掉隐藏页的搜索与列表焦点并用 `ExcludeFocus` 隔离；收起为单行搜索框（最小高 34 pt，
  聚焦时边框 1↔2 px 不改变高度，40 pt 清除按钮叠加区），排序按钮在正常字号且可用宽
  ≥420 pt 时显示当前排序状态文字（「按时间 · 新→旧 / 旧→新 / 按名称 / 按时长」），更窄或
  大字号时收起为 40×40 图标按钮并以「排序：…」Tooltip 说明当前状态；多选计数徽章最小宽
  16、高 16、水平 4 pt，并以 `TextScaler.noScaling` 10 pt 显示已选数量；「其中 N 项不在当前搜索结果中（已一并
  选中）」提示最小高 28 pt、允许换行并提供完整 Tooltip；列表头部滚动区与 45% 预算按
  实际 Tab / 搜索行高度预留（`soundcore-manager/lib/ui/screens/files_screen.dart`）。
- **Wi-Fi 导出续传横幅与热点引导自动继续**：存在未完成批次时列表顶部显示「上次导出
  未完成」横幅（继续 / 丢弃；继续会重新开启设备热点并传输剩余文件，丢弃不删除已导出的
  文件），传输或继续过程中提供「取消」；校验、准备、手动等待热点（显示 SSID / 密码）与
  忙碌 / 被拒状态都保留至少一个可操作出口，丢弃在活动会话取消后若待续状态仍在会延后
  重试一次。热点引导弹窗改为通过 `awaitSoftApNetwork()` 做一次有界等待（每 1.5 s 轮询、
  最长 2 min、可取消；不再每 2 s 无限轮询），等待到设备热点后自动继续导出一次，超时、
  失败或异常回退到手动凭证步骤（打开 Wi-Fi 设置、复制全部凭证或逐项复制 SSID / 密码 /
  端点）；步骤状态仅在等待或传输时显示进行中文案，内容宽
  <340 pt 或 `scale(12) > 18` 时按钮纵向堆叠（`soundcore-manager/lib/ui/screens/files_screen.dart`、
  `lib/state/recorder_controller.dart`）。
- **工作台可拖拽分栏与宽度记忆**：窗口宽 ≥900 pt 的三栏工作台使用 8 pt 拖动把手（内绘
  1 pt 分隔线）调整录音库宽度，范围 300–440 pt、默认 320 pt，详情栏至少保留 480 pt；
  可用宽不足时按布局夹紧（900 pt 窗夹到 348 pt，1120 pt 窗夹到 432 pt），布局夹紧不写
  设置。拖动按 1:1 预览、仅在松手且宽度变化时提交，键盘 ← / →（含按住重复）与语义
  增减每次 8 pt；把手提供 `AppFocusRing` 焦点环、滑块语义与 Tooltip「拖动调整录音库宽度，
  方向键左右微调」。宽度变化通过 `AppSettingsStore.update(..., strict: true)` 只写
  `listPaneWidth` 键，启动时异步恢复并忽略非法值 / 夹紧到 300–440 pt；跨 900 pt 断点
  共用同一库体状态（`soundcore-manager/lib/ui/home/workbench_split.dart`、
  `lib/ui/screens/home_screen.dart`、`lib/state/app_settings_store.dart`）。
- **活动录音条 1 Hz 已录计时**：Shell 底部活动录音条的「录音中 mm:ss」由局部叶子
  `RecordingBarLabel` 每秒刷新（仅在实时 take 有已知已录时长且可见时启动幂等定时器，父级
  高频重绘不重置计时，暂停 / 结束 / 未知时长 / 隐藏 / 销毁即取消），时长复用详情页的
  `mm:ss` / `h:mm:ss` 格式（`soundcore-manager/lib/ui/home/recording_elapsed.dart`、
  `lib/ui/shell.dart`、`lib/ui/recording_presentation.dart`）。
- **主窗口应用内提醒横幅、提醒事件流与原生可见性信号**：Shell 内容区顶部浮层显示应用内
  提醒横幅，同一时刻一条、额外 FIFO 排队最多 8 条（超出丢最旧），5 s 自动收起并可手动
  关闭（Tooltip「关闭提醒」）；标题最多 2 行、正文最多 3 行并各自提供完整 Tooltip，显示
  HH:mm 时间并以 live region 播报，浮层不改变头部与列表几何。横幅可见性同时参考应用
  生命周期与原生主窗口可见性（`soundcore/window` 的 `mainWindowVisible` 查询与
  `windowVisibilityChanged` 推送；原生只在主窗口显示 / 隐藏 / 最小化 / 恢复时推送且去重）：
  原生可见性为 false（关闭窗口隐藏到菜单栏、静默启动、最小化）或进入后台 / 暂停 / 脱离时
  清空当前与队列、忽略新事件，恢复后不补弹；原生可见性未知（通道不可用）时回退应用生命周期
  （`resumed` / `inactive` 可见，`paused` / `hidden` / `detached` 不可见）。横幅只在主窗口
  内容区渲染，不显示或激活窗口；窗口隐藏 / 重开时的原生推送与横幅清空行为已由离线测试覆盖，
  真机观感仍需真机确认。`SystemNotifications` 新增只读广播流
  `SystemNotifications.events`，仅在提示音投递成功后发射截断后的标题 / 正文与时间（取消、
  总开关或分类关闭、被门控去重、缺文案、投递失败或异常均不发射；设置读取失败回退默认全开时
  仍照常发射），横幅局部订阅该流而不触发全局通知
  （`soundcore-manager/lib/ui/home/notification_banner.dart`、
  `lib/platform/main_window_visibility.dart`、`macos/Runner/WindowPreferences.swift`、
  `macos/Runner/MainFlutterWindow.swift`、`lib/ui/shell.dart`、
  `lib/platform/system_notification.dart`）。
- **录音库与详情走查的键盘、Tooltip 与布局修正**：本地列表支持 Esc 退出选择、
  Delete / Backspace 删除所选（含隐藏搜索结果中的已选项）、⌘A 选择当前筛选下全部可选行，
  本地行在主焦点下支持 Space 播放 / 切换选择、Enter 重命名 / 切换选择、⌘↓ 打开详情、
  菜单键或 ⇧F10 打开右键菜单，设备列表支持 Esc、Delete / Backspace 与选择态 Space / Enter
  切换、⌘↓ 打开；输入框、保存 / 删除 / 重命名进行中与忙碌态不拦截按键。录音详情 live
  hero 的暂停 / 结束按钮改为 32×32、18 pt 图标并带 Tooltip，计时用 28/32 pt `timer`
  样式在窄宽下等比缩放（标题最小宽 120 pt），三处标题与设备删除状态行、本地转写标签补齐
  Tooltip；复制译文 / 原文分别提示「已复制译文 / 原文」，分享失败提示具体不可导出数量；
  批量重命名模板与操作按钮在窄宽下纵向堆叠、逐项预览溢出时提供 Tooltip；长内容
  `AlertDialog` 统一 `scrollable: true`（`soundcore-manager/lib/ui/screens/files_screen.dart`、
  `lib/ui/screens/recording_detail_screen.dart`、
  `lib/ui/widgets/batch_rename_dialog.dart`、`lib/ui/widgets/inline_player.dart`）。
- **CI 离线校验与开发辅助脚本**：GitHub Actions 新增 `offline-checks` job（macos-15，
  不安装 Flutter、不构建驱动或安装包），依次运行许可与身份校验、`verify-r4.sh` 静态模式、
  `packaging/ci/check-deps-license.sh`（依赖与许可清单一致）、
  `packaging/ci/run-packaging-tests.sh`（`packaging/tests/*.sh` 与
  `packaging/ci/tests/run-*.sh`）、`bridge/tests/run-*.sh` 离线测试、
  `blackhole-src/BlackHoleTests/run-host-tests.sh` 驱动宿主测试与
  `packaging/ci/run-shellcheck.sh --require`（shellcheck 缺失时先尝试安装，安装或检查失败
  都会让 job 失败）；`macos` job 的桥接编译改为分别编译 arm64 与 x86_64、`lipo` 合并后
  ad-hoc 签名，经 `packaging/ci/check-helper-arch.sh` 校验架构并运行 `--self-test`。新增
  `packaging/embed-debug-helper.sh`，在 Debug 构建后重编、嵌入并重签 helper（`--check`
  只编译与校验，不修改 App bundle；脚本拒绝修改 `dist/`、Release 产物与 `/Applications`
  下的 App）；新增离线性能基准 `packaging/ci/run-bench.sh`
  （`soundcore-manager/tool/bench/` 的 Dart 热路径、`bridge/tests/bench/` 的四档声场 DSP、
  热路径分配与日志队列吞吐，共 3 组 15 条基准；关键基准按参考中位数的 5× 余量设回归
  阈值，日志队列吞吐按本机直写基线校准并设绝对下限；离线运行，不触碰音频设备、网络或
  安装器，默认只在私有临时目录生成并打印摘要，`--out-dir` 才写出
  `results.jsonl` / `results.json`），不接入 GitHub CI，自测
  `packaging/ci/tests/run-bench-tests.sh` 不跑完整基准、不要求 Flutter / swiftc / clang，
  随 `run-packaging-tests.sh` 的 `packaging/ci/tests/run-*.sh` 通配运行
  （`.github/workflows/ci.yml`、`packaging/ci/`、`packaging/embed-debug-helper.sh`、
  `soundcore-manager/tool/bench/`、`bridge/tests/bench/`）。
- **平台层与音频离线测试加固**：新增 12 个定向加固测试文件（93 条用例），覆盖 ASR 传输 /
  服务 / 本地转写、诊断包脱敏、应用内提醒事件与去重、桥接健康空闲迁移、日志轮转、PcmTap、
  Ogg 流式封装、WAV 转码、默认输入与主窗口可见性；Ogg 黄金测试的 raw FIFO 用例改用单写端
  描述符与分块重试的夹具（保留原有字节等价断言，连续 25 次运行通过），不再依赖调度时序
  （`soundcore-manager/test/*_hardening_test.dart`、
  `soundcore-manager/test/ogg_opus_golden_test.dart`）。

### Changed

- **打包脚本加固与依赖清理**：构建脚本从 `soundcore-manager/pubspec.yaml` 的 `version`
  解析短版本与构建号（格式非法或缺 `+BUILD` 时直接失败），注入驱动 `Info.plist` 与 pkg
  组件；所有 `pkgbuild` 使用显式 component plist 声明 `BundleIsRelocatable=false`；驱动
  通过 `xcodebuild` 的 `ARCHS="arm64 x86_64"` 构建并在上游输入指纹一致时复用缓存，
  `build-installer.sh` 并行编译桥接双架构后 `lipo` 合并，并输出部署指纹
  `build-manifest.txt`（仅当自检与 `verify-r4.sh --require-deployable` 都通过时保留）；
  `verify-r4.sh` 增加版本一致性、AppleDouble 成对识别与静态加固检查；`verify-license.sh`
  覆盖 `LICENSES/` 全部文件并校验驱动安装脚本的可执行位；同时修复
  `verify-input-mute.sh` 的设备名行尾锚定、状态文件 pending 保护与原子写（0600，失败时
  保留旧文件）、超时递归回收子进程树以及锁与回收竞态（owner / token、原子移出），并让
  `build-driver.sh` 归档旧产物时保留相对 `dist/` 的子路径；新增打包脚本测试覆盖版本同步、
  非重定位声明、AppleDouble 精确判定、许可文件覆盖、`strings` 复用、桥接并行编译、驱动
  缓存复用与 `verify-input-mute.sh` 加固；移除未使用的 `cupertino_icons` 直接依赖并同步
  `pubspec.lock`、`LICENSES/` 与 `THIRD-PARTY.md`（16 个直接依赖、113 个包）；安装说明
  同步旧容器三处迁移路径与发布 tag 口径
  （`packaging/build-driver.sh`、`packaging/build-installer.sh`、`packaging/verify-r4.sh`、
  `packaging/verify-license.sh`、`packaging/verify-input-mute.sh`、`packaging/tests/`、
  `packaging/install-notes.txt`、`soundcore-manager/pubspec.yaml`）。
- **本地录音默认只保留原始 `.opus`**：自动生成 WAV 改由「同时保留 WAV 副本」开关
  控制，默认关闭；播放与分享按需生成 `.ogg`；单条录音仍可在详情页「更多操作 →
  导出为 WAV」显式转换，历史 WAV 副本仍可用「清理 WAV 副本」删除
  （`soundcore-manager/lib/state/app_settings_store.dart`、
  `lib/state/recorder_controller.dart`）。
- **版本号升为 `1.2.0+10`**：`soundcore-manager/pubspec.yaml` 的 `version` 由 `1.1.5+7`
  升为 `1.2.0+10`（尚未发布、未打 tag；构建脚本取版本主体 `1.2.0`）。
- **默认输入检测与引导切换**：首页（桥接端到端就绪且已连接/录音时显示横幅）与菜单栏
  popover 会检测系统默认输入是否是 `soundcore Work`（虚拟麦克风）并提供「设为默认输入」；
  「设为默认输入」只尝试一次，写入后会重新读取系统默认输入确认成功，未确认前不会报告
  成功，失败时打开系统设置 → 声音 → 输入。这是检测 + 引导，不代表沙箱内的一键切换已在
  真机验证（`soundcore-manager/lib/platform/audio_input_service.dart`、
  `macos/Runner/AudioInput/`）。设置页「音频链路」在 7 行状态信息（虚拟麦克风 / 格式 /
  桥接状态 / 目标设备 / 蓝牙设备 / 驱动 / 系统输入）之后也提供「设为默认输入」按钮与
  「防止蓝牙耳机抢走麦克风」开关
  （`soundcore-manager/lib/ui/screens/settings_screen.dart`）。
- **虚拟麦克风不再充当默认输出设备**：驱动对输出方向的「可作默认设备 / 可作默认系统
  提示音设备」返回否，macOS 因此不会把 `soundcore Work` 列为默认输出与提示音输出的
  候选，避免播放或提示音被路由进回环；输入方向保持原行为，仍可设为默认输入，桥接
  按设备 ID 直接写入不受影响。已安装的驱动需重新安装（安装器会重载 `coreaudiod`）
  后生效（`blackhole-src/BlackHole/BlackHole.c`）。
- **共享桥接日志改为串行异步写并按 1 MB 轮转**：`soundcore-bridge.log` 不再在 UI 与
  音频线程逐行同步 flush，超过 1 MB 时旧内容原子改名为
  `soundcore-bridge.log.1`（取代原来的清空截断），干净退出时在停止返回前冲刷最后
  几行（`soundcore-manager/lib/platform/bridge_service.dart`、
  `lib/platform/app_log.dart`）。
- **引擎重启结果行附带耗时**：`engine restart succeeded` / `engine restart failed`
  在保留原有前缀的前提下追加 `elapsed=<n>ms`，便于定位数秒级的引擎重启阻塞
  （`bridge/main.swift`）。
- **macOS 控件恢复标准密度**：主题顶层使用 `VisualDensity.standard`，复选框、列表项、
  分段按钮与文本框不再比设计稿矮 8 pt（`soundcore-manager/lib/theme/app_theme.dart`）。
- **设置页、设备页与本地库的间距与控件细节**：ASR 预设与按钮行按 8 pt 对齐（API Key
  与模型之间 12 pt），「重新检查服务」与其说明之间补 4 pt；设备页「通过 Wi-Fi 下载
  全部」按钮与搜索行之间补间距，保存按钮的加载指示器改用与主色背景对比的前景色
  （`soundcore-manager/lib/ui/screens/settings_screen.dart`、
  `lib/ui/screens/files_screen.dart`）。
- **导航间距与底部导航实际高度**：导航 rail 全宽项最小高 56 pt、项距 4 pt（图标 20 /
  标签 11 / 间距 4，选中左条 3 pt，底部录音圆钮 36 pt）；侧栏项最小高 36 pt、项距 4 pt
  （图标 18 / 间距 8），设备卡最小高 56 pt 且设备名与电量行距 4 pt；底部导航容器最小高
  56 pt（1× 实际高 60 pt，顶部 1 pt 边框从容器上内边距扣除，图标 20 / 标签 11 / 指示条
  2×22 pt），「减弱动态效果」下导航切换动画时长归零
  （`soundcore-manager/lib/ui/navigation/`、
  `soundcore-manager/lib/theme/app_tokens.dart`）。
- **详情页底部播放条更舒展**：播放条与顶部分割线、窗口底边分别留出 10 pt 与 14 pt，进度行与
  控制行间距增至 8 pt；后退 / 前进按钮改为 32 pt 配 20 pt 图标，倍速胶囊升至 32 pt
  （`soundcore-manager/lib/ui/widgets/inline_player.dart`、
  `lib/ui/screens/recording_detail_screen.dart`）。
- **升级与迁移文档按真实路径补齐旧容器目录**：`INSTALL.md`、`INSTALL.en.md` 的「升级与
  迁移」与安装说明明确列出旧沙箱容器内需手动复制的三处路径及各自目标：
  `Data/Documents/AnkerRecorder`（录音、设置、绑定设备、转写）、
  `Data/Library/Application Support/<旧 bundle ID>/AnkerRecorder`（实时文件密钥、
  录音身份记录、ASR 密钥写入标记、Keychain 不可用时的 ASR 密钥副本）与
  `Data/Library/Application Support/AnkerRecorder`（声场设置 `audio_profile.json`）。
  Application Support 下的数据目录由系统追加 bundle ID 一层，所以复制目标是新容器的
  `Application Support/io.github.lionelsy.d3200bridge/AnkerRecorder`；只复制不带 bundle
  ID 的那一层会漏掉文件密钥与录音身份记录。口径仍是「不自动迁移、需手动复制」。
- **安装包与构建脚本加固**：一键安装包的 Distribution 声明最低系统版本 macOS 12，
  更低版本会被 Installer 拒绝；驱动与 App 构建脚本固定 `umask 022` 并对打包内容
  执行 `chmod -R a+rX`，使用 027/077 umask 构建时驱动目录与 payload 仍可读
  （`packaging/build-installer.sh`、`packaging/build-driver.sh`）。
- **卸载与校验脚本加固**：`packaging/uninstall.sh --help` 显示实际脚本名而不是字面量
  `$0`；`verify-r4.sh` 的 Swift 语法检查覆盖桥接的三个源文件，临时检查目录统一在退出
  时清理；离线校验在 Intel Mac 上也会为临时编译的 helper 显式 ad-hoc 签名
  （`packaging/uninstall.sh`、`packaging/verify-r4.sh`、
  `packaging/verify-offline.sh`）。
- **设置改为按部分键串行更新**：App 设置写入只带本次改动的键、缺省键不落盘；损坏的设置
  文件先备份为 `.corrupt.bak` 并按 fail-closed 回退，旧版设置文件迁移前保留
  `.legacy.bak`，控制器更新设置时保留其余设置键
  （`soundcore-manager/lib/state/app_settings_store.dart`、
  `lib/state/recorder_controller.dart`）。
- **BLE 扫描合并与去重计数**：扫描结果按约 250 ms 合并后再通知界面，`adsSeen` 每轮每个
  外设只计一次；无匹配时提示文案改为「已见 N 台 BLE 设备，无匹配 D3200 — 请重启录音豆后
  重试」（`soundcore-manager/lib/ble/ble_service.dart`、
  `lib/state/recorder_controller.dart`、`lib/ui/widgets/scan_sheet.dart`）。
- **桥接声场热切换改用目录文件事件**：`--profile-file` 监听所在目录的写入 / 改名 / 删除
  事件（约 50 ms 合并）并以 ≤15 s 兜底轮询，目录缺失时每 2 s 重试安装监听；写入方必须
  同目录临时文件 + rename 原子替换；不再声称固定 0.5 s 轮询
  （`bridge/main.swift`、`bridge/README.md`）。
- **桥接 AGC 增益按 4 样本计算并线性插值**：在保持逐样本限幅与 30 ms 平滑的前提下减少
  AGC 计算量；`AudioProcessor` 离线冻结参考哈希保持一致（`bridge/AudioProcessor.swift`、
  `bridge/tests/`）。
- **Ogg 封装改为流式写页与查表 CRC-32**：不再为封装整文件 `readAsBytes`，按页增量写出，
  CRC 使用预计算查找表；输出字节与旧实现一致
  （`soundcore-manager/lib/audio/ogg_opus.dart`）。
- **Wi-Fi 导出 AES-CTR 解密复用加密引擎与计数器缓冲**：流式解密不再逐块重建 `AESEngine`
  与 16 B 计数器缓冲，输出逐字节一致（`soundcore-manager/lib/crypto/device_crypto.dart`）。
- **WAV 转换与转写库读写移到 compute isolate**：避免在 UI isolate 上同步读写大文件；
  转写库读取失败后的停止写盘 fail-closed 语义保持不变
  （`soundcore-manager/lib/audio/opus_wave.dart`、
  `lib/state/transcript_store.dart`、`lib/state/recorder_controller.dart`）。
- **同一 take 记录替换无变化时零写盘**：`supersedeOtherAppTakes` 没有实际变化时不写文件、
  不重建索引也不递增修订号（`soundcore-manager/lib/state/take_identity_store.dart`、
  `lib/state/recorder_controller.dart`）。
- **本地文件事实快照减少重复同步 stat**：录音库复用一次本地文件事实快照，保留 WAV 头
  缓存 TTL 与原地复核；提供 `recheckAndDeleteDeviceCopy` 显式复核设备端副本
  （`soundcore-manager/lib/state/recorder_controller.dart`）。
- **驱动采样率与身份修复**：驱动不再广告 8000 / 16000 Hz 采样率，48 kHz 仍为默认；
  盒名改从自己的 `box name` 设置键恢复（不再误读 `box acquired`）；控制列表的尺寸查询与
  填充共用同一 scope/启用过滤、循环按各自对象表设界、镜像设备读自己的表
  （`blackhole-src/BlackHole/BlackHole.c`）。

### Removed

- **移除 `⌘F` 搜索快捷键**：原生菜单里的「查找…」（`⌘F`）与 Flutter 侧的搜索聚焦绑定
  一并删除，仅保留 `⌘W` 关窗；库搜索框仍可用鼠标点击聚焦，文本过滤不变
  （`soundcore-manager/macos/Runner/Base.lproj/MainMenu.xib`）。
- **移除首次连接引导里的「标记重点」页**：它没有对应的产品功能
  （`soundcore-manager/lib/ui/widgets/connect_onboarding.dart`）。
- **移除未使用的 URL Scheme**：`Info.plist` 不再声明 `CFBundleURLTypes`，App 不会再
  被登记为 `d3200bridge://` 链接的处理程序
  （`soundcore-manager/macos/Runner/Info.plist`）。

### Fixed

- **设置页与设备页的溢出、焦点与异步安全**：ASR 模型 / 语言与批量分块 / 请求超时两组
  字段在文字倍率 ≥1.3× 时改为纵向堆叠（正常字号保持同行），字段错误最多 3 行；ASR
  长实测结果改为可滚动区域，保存 / 重新检查 / 发送测试音频的加载指示器在「减弱动态效果」
  下停止动画；设备页解绑确认期间若连接断开，操作会被拦截并提示「请先连接设备」，恢复
  出厂、扫描页连接与自动重连等异步回调补挂载检查，页面销毁后不再更新界面；自检失败的
  断连文案补充下一步提示（重新连接后重试）
  （`soundcore-manager/lib/ui/screens/settings_screen.dart`、
  `lib/ui/screens/device_screen.dart`、`lib/ui/widgets/scan_sheet.dart`、
  `lib/ui/widgets/self_test_dialog.dart`）。
- **扫描引导计数与截断文本可读性**：扫描引导的已见设备计数每秒更新时不再重建整张卡片，
  只刷新计数值叶子；设备标题、离线设备名、扫描行、WAV 清理候选、本机 / 设备录音行标题、
  导出横幅的保存路径与错误文案、隐藏选择提示、详情页设备删除状态行与本地转写标签等
  长文本都提供显示完整内容的 Tooltip；其中设备标题、离线设备名、扫描行、WAV 清理候选、
  本机 / 设备行标题、批量下载进度标题、导出横幅、隐藏选择提示、设备删除状态行与本地
  转写标签设置 `excludeFromSemantics: true`，侧栏设备名、主窗口顶部设备名与状态行、
  紧凑播放器标题的 Tooltip 未设置该参数；侧栏与主窗口顶部的设备名始终包有 Tooltip，
  主窗口顶部状态行仅在文字实际截断且与状态词不同时额外提供 Tooltip
  （`soundcore-manager/lib/ui/widgets/scan_sheet.dart`、
  `lib/ui/widgets/widgets.dart`、`lib/ui/navigation/`、`lib/ui/home/workbench_header.dart`、
  `lib/ui/screens/device_screen.dart`、`lib/ui/screens/files_screen.dart`、
  `lib/ui/screens/recording_detail_screen.dart`、
  `lib/ui/widgets/wav_cleanup_sheet.dart`、`lib/ui/shell.dart`）。
- **切换标签页立即释放隐藏页焦点**：本地 / 设备标签页切换时清掉隐藏页的搜索焦点与列表、
  行焦点，并用 `ExcludeFocus` 包裹隐藏页，隐藏页的快捷键与按键不再响应；本地与设备列表
  的键盘操作（Esc、Delete / Backspace、⌘A、⌘↓、Space / Enter、菜单键、⇧F10）补齐
  路由、输入框编辑态与忙碌 / 保存 / 删除 / 重命名守卫
  （`soundcore-manager/lib/ui/screens/files_screen.dart`）。
- **减弱动态效果、弹窗可滚动与长文本溢出**：全站不确定进度与加载指示器在「减弱动态
  效果」下改为静态（刷新改用 `RefreshIndicator.noSpinner`，行内下载 / 删除 spinner
  换 20×20 静态图标，选择条删除与导出步骤 spinner 换静态沙漏，详情页本地转写进度条用
  `TickerMode` 停止动画；确定进度条保留）；本地 / 设备删除、重命名、扫描错误详情、
  转写确认、Wi-Fi 连接引导、设置复核、试音自检、WAV 清理与连接失败详情等长内容
  `AlertDialog` 统一 `scrollable: true`；隐藏选择提示改为最小高 28 pt、无纵向内边距、
  单行行高 1.0 并允许换行（设备端右栏紧凑布局同样可换行），同时带完整 Tooltip；
  设备端列表头部改为有界滚动区并按两行设备行高度预留，大字号下不再挤出窗口
  （`soundcore-manager/lib/ui/screens/files_screen.dart`、
  `lib/ui/screens/recording_detail_screen.dart`、`lib/ui/screens/settings_screen.dart`、
  `lib/ui/widgets/batch_rename_dialog.dart`、`lib/ui/widgets/self_test_dialog.dart`、
  `lib/ui/widgets/wav_cleanup_sheet.dart`、`lib/ui/widgets/transcribe_confirm_dialog.dart`、
  `lib/ui/widgets/scan_sheet.dart`、`lib/ui/widgets/connect_onboarding.dart`）。
- **焦点环切换不再重建子树**：焦点环组件在聚焦状态变化时保持同一子树结构，InkWell
  的 FocusNode 不再被重新挂载；导航 rail 的焦点环改为内绘，不在窗口边缘裁切
  （`soundcore-manager/lib/ui/widgets/widgets.dart`）。
- **假 ASR 服务器在响应后关闭连接**：keep-alive 会让客户端留下 15 s 空闲连接计时器，
  在 FakeAsync 里活过用例，导致没有代理环境变量的机器上 widget 测试报
  “A Timer is still pending”。测试夹具改为 `persistentConnection = false`
  （`soundcore-manager/test/support/asr_fakes.dart`、`test/asr_settings_screen_test.dart`）。
- **系统默认输入探测与「设为默认输入」不再阻塞界面**：读取系统默认输入与一键切换改在
  专用后台串行队列执行，完成后再回主线程更新菜单栏与设置页，`coreaudiod` 卡顿时界面
  不再冻结。失败后打开声音输入设置时按系统版本选链接：macOS 12 及以下用旧版声音偏好
  面板，macOS 13+ 用 Sound-Settings 扩展
  （`soundcore-manager/macos/Runner/AudioInput/AudioInputMonitor.swift`、
  `macos/Runner/MainFlutterWindow.swift`、`macos/Runner/AppDelegate.swift`）。
- **首次启动窗口居中与位置记忆**：窗口只在从未保存过 frame 时居中（默认 1180×760），
  之后沿用用户上次的位置与尺寸；不再用 `setFrameAutosaveName` 的返回值判断首启（它在
  从未保存时也返回成功）；保存的位置落在已断开或已缩小的显示器上时，启动后窗口会
  移回当前可见屏幕并居中，超出可见区时按需缩小；首次启动先应用 1180×760 默认尺寸，
  再按小屏可用区域收缩
  （`soundcore-manager/macos/Runner/WindowPreferences.swift`、
  `macos/Runner/MainFlutterWindow.swift`）。
- **主菜单与窗口标题显示 `D3200 Bridge`**：关于 / 隐藏 / 退出菜单项与主窗口标题不再
  出现占位应用名（`soundcore-manager/macos/Runner/Base.lproj/MainMenu.xib`）。
- **菜单栏 popover 的重开抑制改用单调时钟**：关闭时刻改记 `ProcessInfo.systemUptime`，
  系统时间被调整时不会误判「刚关又开」；正好 0.2 秒视为窗口外
  （`soundcore-manager/macos/Runner/MenuBar/MenuBarPopover.swift`）。
- **Wi-Fi 导出断链立即失败**：传输中 WebSocket 或设备热点意外断开时，显示「与设备的
  连接已断开，导出没有完成。请确认设备热点仍可连接后重新导出。」并结束导出，不再等
  单文件超时；已完整接收的文件仍会提交，未完成文件的临时副本会被清理，主动取消与正常
  结束不会误报（`soundcore-manager/lib/wifi/wifi_export_service.dart`、
  `lib/wifi/wifi_export_error.dart`）。
- **实时转写（批量模式）待发上传队列有界**：分块上传严格串行（分块窗口默认 6 秒，可在
  设置中调整），尚未开始上传的分块最多积压 8 块（默认约 48 秒音频），超限时丢弃最旧未
  发分块并写日志，已发出的请求不受影响。停止录音时在超时预算内等待在途、已排队分块与
  本地不足一块的尾块上传完成后再发 final，超时用已收文本兜底
  （`soundcore-manager/lib/platform/asr_service.dart`）。
- **PcmTap 启动与监听错误在 Release 可见**：17890 端口被占用（bind 失败，日志带端口号）
  或 loopback accept 出错时写入持久化应用日志，不再只依赖 Release 下为空的 `debugPrint`
  （`soundcore-manager/lib/audio/pcm_tap.dart`）。
- **跨 900 pt 断点保留录音库状态**：宽屏三栏与窄屏单列共用同一个库体，缩放窗口后标签页、
  本地/设备搜索词、排序与多选不再丢失；68 pt 头部与 45% 头部预算不变
  （`soundcore-manager/lib/ui/screens/home_screen.dart`）。
- **批量重命名重试沿用原始行号**：部分失败后重试时，「第 N 项」与重名提示仍按对话框
  打开时的行号；同名文件预检查改为按目录一次性快照，减少输入期逐个同步 `stat`，提交
  仍由控制器的 no-replace 校验兜底
  （`soundcore-manager/lib/ui/widgets/batch_rename_dialog.dart`）。
- **固件提示不再重复**：设备页（在线/离线）与首次连接引导在错误文案已包含同一固件
  兼容性说明时，不再同时显示固件横幅或提示；与固件无关的错误仍保留提示
  （`soundcore-manager/lib/ui/screens/device_screen.dart`、
  `lib/ui/widgets/connect_onboarding.dart`）。
- **转写库读取失败后停止写盘**：启动时读取 `transcripts.json` 失败后，内存表仍可在本次
  运行使用，但转写库的写盘全部停止（严格调用方收到显式失败），避免用未读入的表整体
  覆盖磁盘上已有的转写（`soundcore-manager/lib/state/recorder_controller.dart`）。
- **显式连接恢复自动重连**：用户在扫描页或菜单栏主动发起并通过拒绝门的连接会结束手动
  断连窗口，绑定设备之后可以自动重连；被忙碌或导出拒绝的连接不改变手动断连状态
  （`soundcore-manager/lib/state/recorder_controller.dart`）。
- **播放状态不再被过期请求覆盖**：更快的播放/停止请求或页面销毁会让在途加载失效，旧请求
  不再覆盖播放状态、错误提示或触发通知
  （`soundcore-manager/lib/state/recorder_controller.dart`）。
- **高频事件不再逐次触发全局刷新**：实时传输帧（文件头、切片、切片标记、完成）不再逐包
  通知界面，实时接收的纯字节进度按约 100 ms 合并（语义边沿、完成与取消立即通知）；
  Wi-Fi 导出进度按 150 ms 窗口合并（首个立即、末尾补发），阶段切换、完成与取消立即通知
  并取消挂起的尾随通知。录音状态、电量、绑定、删除等状态帧仍立即通知
  （`soundcore-manager/lib/state/recorder_controller.dart`、
  `lib/ble/realtime_stream.dart`）。
- **菜单栏「更多…」菜单不再遮挡底部按钮**：菜单改为从按钮行下缘弹出，选项列表不会
  盖住「更多…」与「打开工作台」
  （`soundcore-manager/macos/Runner/MenuBar/MenuBarPopover.swift`）。
- **ASR 密钥迁移按「预览版优先于更早版本」**：两个旧 Keychain service 按先预览版、
  后最早版本的顺序只读一次，旧条目不会重复出现在迁移列表中，也不包含当前 service；
  删除密钥时一并清理全部旧条目
  （`soundcore-manager/macos/Runner/MainFlutterWindow.swift`）。
- **登录项错误只在 ServiceManagement 错误域内按语义解释**：只有该错误域的错误才提示
  「需要签名 / 等待批准」等具体原因，其它框架的同号错误走通用提示；「打开登录项设置」
  在 App 不在「应用程序」目录或仍在等待批准时仍可用
  （`soundcore-manager/macos/Runner/LoginItemService.swift`）。
- **BLE 连接按代次隔离**：新的连接或手动断开会让旧的连接尝试失效并被关闭，不再发布
  僵尸链路；握手期间断开或强制断开不会再把状态改回已就绪，连接过程中取到过期结果也
  不会改写状态（`soundcore-manager/lib/ble/ble_service.dart`、
  `lib/state/recorder_controller.dart`）。
- **通知帧在坏帧后重新同步**：帧长设上限，长度或校验失败时逐字节重新扫描，解析缓冲
  只保留必要的尾部并设防御上限，单个坏帧不再卡住后续数据
  （`soundcore-manager/lib/protocol/frame.dart`）。
- **实时流并发恢复与旧会话隔离**：暂停后并发恢复只发送一次重开命令；旧 take 的滞后
  短头不再写进新会话；有新文件接管时不再把旧尝试的失败上报给界面
  （`soundcore-manager/lib/ble/realtime_stream.dart`）。
- **WAV 转换以原子改名发布**：先写 `.wav.part`，完成后一次改名，失败时保留上一份 WAV
  并尽力清理残留，不再先删目标再写
  （`soundcore-manager/lib/audio/opus_wave.dart`）。
- **PcmTap 回收已接受连接的读流**：helper 与 ASR 客户端断开（含半关闭）后连接立即从
  计数与广播列表移除，不再留下 CLOSE_WAIT 连接、`clientCount` 虚高或积压看门狗空转；
  广播路径与慢客户端淘汰行为不变
  （`soundcore-manager/lib/audio/pcm_tap.dart`）。
- **Wi-Fi 导出取消与写入失败不再泄漏资源**：取消代次覆盖 WebSocket 连接阶段；UDP
  保活绑定本次导出，取消后即使 socket 刚完成绑定也会立即关闭，不再留下 2 秒周期
  定时器；热点握手的 1A05 监听在所有退出路径释放；单文件写入失败以通用错误文案结束，
  只清理本次 `.part`，已提交的 `.opus` 保持不动，也不会因 `flush()` 挂起而永不结束
  （`soundcore-manager/lib/wifi/wifi_export_service.dart`）。
- **ASR 设置保存与会话中止更可靠**：并发保存按调用顺序串行写入同一
  `asr_settings.json`，最后一次生效；会话中止后不再补发 partial/final 文本或上传
  批量尾块，`stop()` 立即返回；「发送测试音频」允许向尚未保存的新地址匿名发送，
  已保存的 Key 仍只用于原地址（`soundcore-manager/lib/platform/asr_service.dart`）。
- **容器内 ASR 密钥先以 0600 创建再写入**：Keychain 不可用时的降级文件先创建 0600
  临时文件并确认权限，再写入明文并原子改名，消除短暂的 0644 明文窗口；并发可用性
  探测使用带进程号与序号的唯一临时名，互不删除
  （`soundcore-manager/lib/platform/asr_secret_store.dart`）。
- **退出清理预算调整**：为断开连接、关闭桥接与停止 ASR 预留 1300 ms，等待录音停止
  的阶段不再挤占后续步骤的时间预算
  （`soundcore-manager/lib/platform/app_shutdown.dart`）。
- **桥接 helper 不再因 stderr 管道关闭而退出**：启动即忽略 SIGPIPE，诊断改用
  `write(2)` 输出（`FileHandle` 在 EPIPE 时会抛 Objective-C 异常）；日志经有界串行
  队列异步写入，长期无人读取时丢行并在下一条日志报告积压，显式退出前冲刷
  （`bridge/main.swift`）。
- **回读监视器启动前校验输入格式**：采样率或声道数非法时记录
  `monitor start failed: invalid input format …` 并在后续看门狗周期重试，已安装的 tap
  按当前格式重建；监视器原本在运行、只是未就绪时，恢复后会重新输出
  `monitor listening`，设置页、首页与菜单栏的回读状态可从「未就绪」回到正常
  （`bridge/main.swift`）。
- **启动计时汇总不再恒为 +0ms**：桥接 ready、TCP、回读就绪等分段按传入的 elapsed
  原样记录，不再二次相减，`[Startup]` 汇总能反映真实耗时
  （`soundcore-manager/lib/platform/startup_timeline.dart`）。
- **设置页「桥接日志」行随桥接健康刷新**：helper 启动并生成日志后，「复制最近 50 行 /
  在 Finder 中显示」会自动恢复可用，不再因挂载时一次探测而永久置灰
  （`soundcore-manager/lib/ui/screens/settings_screen.dart`）。
- **本地库批量操作不再卡在「删除中」**：批量删除即使底层抛错也会立即解锁，不会锁住
  列表；「列表未刷新」提示条的重试按钮加大到 44×32 并与提示文字对齐
  （`soundcore-manager/lib/ui/screens/files_screen.dart`）。
- **录音详情页反馈更明确**：重命名失败会显示具体原因；分享、保存与「导出为 WAV」
  在途时重复点击直接返回，结束后复位
  （`soundcore-manager/lib/ui/screens/recording_detail_screen.dart`）。
- **批量重命名与动效、复制细节**：模板 `{原名称}` 始终取打开对话框时的原始名称，
  不受引用编号重排影响；遵循系统「减弱动态效果」，连接引导与扫描页的脉冲指示变为
  静态；Wi-Fi 连接弹窗可分别复制 SSID、密码与端点并提示「已复制」
  （`soundcore-manager/lib/ui/widgets/batch_rename_dialog.dart`、
  `lib/ui/widgets/connect_onboarding.dart`、`lib/ui/widgets/scan_sheet.dart`、
  `lib/ui/screens/files_screen.dart`）。
- **设备按键暂停在进度合并下仍能确认**：暂停确认改用收到暂停状态时的接收字节基线，
  只统计暂停后到达的切片，不再依赖可能被 100 ms 合并掉的进度文案
  （`soundcore-manager/lib/ble/realtime_stream.dart`、
  `lib/state/recorder_controller.dart`）。
- **低电量提醒布防**：电量 ≤20% 时按向下穿越只提醒一次，回到阈值以上或换设备后重新布防，
  首次读取就处于低电量不会漏报
  （`soundcore-manager/lib/state/recorder_controller.dart`）。
- **PcmTap 单客户端广播与有界关闭**：单客户端路径不再复制列表；关闭时最多等待
  250 ms 优雅关闭，对端不配合则 destroy；`dispose` 后才到达的 accept 立即销毁
  （`soundcore-manager/lib/audio/pcm_tap.dart`）。
- **桥接日志读取、stderr 与停止竞态加固**：`readBridgeLogTail` 在窗口内没有换行时最多
  扩展到 4 倍 `maxBytes` 直到遇到行边界（仍无换行则原样返回该长行，非正参数返回空串）；
  helper stderr 用 `allowMalformed` 解码容忍非法 UTF-8；spawn 与 stop 串行化，
  SIGKILL 后立即返回，停止期间才完成的 spawn 会先 SIGTERM 再在 300 ms 后 SIGKILL；
  桥接异常原因去掉重试后缀再比较，避免重试阶梯重复提醒
  （`soundcore-manager/lib/platform/bridge_log.dart`、
  `lib/platform/bridge_service.dart`、`lib/platform/bridge_health_notify.dart`）。
- **桥接健康提醒去重与宽限**：异常原因按规范化文本去重，失败立即提醒，降级有 60 s
  宽限且恢复会取消待发提醒，同一原因在完全恢复前只提醒一次；helper 重新拉起本身不算
  恢复证据（`soundcore-manager/lib/platform/bridge_health_notify.dart`、
  `lib/platform/bridge_health_wiring.dart`）。
- **ASR 传输超时、重试与取消**：每次尝试对建连、写请求、等响应和读响应共享一个总截止
  时间，响应读取另有空闲超时；默认最多 3 次尝试、300 ms 起退避；会话取消会中止在途
  上传并释放重试/提醒定时器，本地转写完成提醒发送失败不影响转写结果
  （`soundcore-manager/lib/platform/asr_transport.dart`、
  `lib/platform/asr_local_transcription.dart`、
  `lib/state/asr_local_notification.dart`）。
- **Wi-Fi 自动关联超时后的迟到自动还原**：隐藏热点关联等待超时返回失败后，若平台关联
  仍在后台继续并迟到以 `joined` 完成、且原网络记录仍属于本次尝试，服务会经既有串行还原链
  自动切回原网络一次，调用方无需再次手动还原（不阻塞超时返回、不轮询；正常在超时前完成、
  失败 / 异常或记录已被取代 / 清除时不触发；切回失败保留记录供后续重试，不自行重试）。
  真实隐藏热点关联超时与迟到落地仍需真机验收
  （`soundcore-manager/lib/platform/wifi_network_service.dart`）。
- **Wi-Fi 导出取消与续传状态一致**：取消递增 epoch 并同步停止接收切片，已提交文件不回滚
  也不会被未收尾协程覆盖；未完成批次在取消或异常后仍可继续（校验磁盘长度并跳过已提交项）
  或丢弃，控制器刷新待续批次状态
  （`soundcore-manager/lib/wifi/wifi_export_service.dart`、
  `lib/state/recorder_controller.dart`）。
- **Wi-Fi 续传控制器的并发与竞态修正**：忙碌或准备窗口期间拒绝再次开始或继续导出（不会
  在准备阶段开启第二个设备热点）；续传入口在任何 await 之前取得 run 令牌，并在每次 await
  后复核，迟到的结果不再改写新状态；取消或丢弃会让准备中的续传立即失效并释放其占用的
  busy 状态，共享加密握手迟到失败时恢复取消 / 丢弃后的结局；刷新待续批次后由最新一次
  启动者胜出，陈旧结果不会恢复已经丢弃的批次。相关行为由离线控制器测试覆盖，真机 Wi-Fi
  续传仍未验证（`soundcore-manager/lib/state/recorder_controller.dart`、
  `soundcore-manager/test/files_screen_pending_export_controller_test.dart`）。

## [1.1.5] — 2026-12-05

首个公开版本。首发只发布源码，不提供预编译安装包。

### Added

- 桥接健康改为 engine / TCP / readback 三轴：只有 `endToEndReady`（三轴全 up）才显示
  「正常」，未知轴按 `unknown` 处理，失败原因跨随后的通用 `helper exited` 保留
  （`soundcore-manager/lib/platform/bridge_health.dart`）。
- 冷启动分段计时，用于定位启动慢在哪一段
  （`soundcore-manager/lib/platform/startup_timeline.dart`）。
- 库页设备端未连接空态的就地扫描入口，以及设备/本地列表的刷新失败条与重试
  （`soundcore-manager/lib/ui/screens/files_screen.dart`）。

### Changed

- **产品身份定稿**：App 显示名 `D3200 Bridge`（文档写作
  「D3200 Bridge — for soundcore Work」），bundle ID 由 `dev.d3200.bridge` 改为
  `io.github.lionelsy.d3200bridge`，安装包名 `D3200Bridge-Installer.pkg`。
- **虚拟麦克风改名**：驱动设备显示名从第二代驱动的显示名改为 `soundcore Work`，与蓝牙
  设备同名。两者是不同对象：`soundcore Work` 蓝牙设备是录音豆本身，`soundcore Work`
  虚拟麦克风是 HAL 驱动提供的音频输入。文档同时说明这一点。
- **驱动改名**：驱动 bundle 由 `AnkerMic.driver` 改为 `D3200Mic.driver`，bundle ID 由
  `com.anker.ankermic.driver` 改为 `io.github.lionelsy.d3200mic.driver`，内部可执行文件
  `D3200Mic`，图标 `D3200Mic.icns`，独立驱动包名 `D3200Mic-Driver.pkg`。
- `soundcore-manager/pubspec.yaml` 由 `1.1.4+6` 升为 `1.1.5+7`。
- 文档与许可定稿：根 `LICENSE` 为 MIT 全文加范围说明（署名 Lionelsy，另含
  Portions Copyright (c) 2026 Rocky Shi）；`soundcore-manager/` 上游保持 MIT，
  `LICENSE.local` 的版权署名为 Lionelsy；`blackhole-src/` 中可构建驱动的
  代码与构建文件为 GPL-3.0-only，上游文档与图片不重新许可；`NOTICE`、`THIRD-PARTY.md`
  重写并补充图片权利声明与 FlutterBluePlus 非商业许可披露；补 pointycastle scrypt 的
  Apache-2.0 文本/署名与 Material Icons 的 CC BY 4.0 署名。
- 文档：README/INSTALL 说明源码构建的必需输入、Gatekeeper 的 pkg 放行路径、完整卸载清单、
  macOS 12 的设置入口与术语表；安装说明不再使用 `rm -rf` 删除 App。

### Removed

- 移除调试用的聚合设备工具 `bridge/mkaggregate.swift`（聚合设备会让环回静音，项目不再
  提供该路径）。
- 移除按旧 App 名查找产物的 `soundcore-manager/scripts/build-dmg.sh`；首发只发源码，不再
  提供 DMG 打包路径。
- 删除已无引用的 `LICENSES/MIT.txt` 通用模板；MIT 正文仍分别保留在根 `LICENSE`、
  `soundcore-manager/LICENSE`（上游声明，原样保留）、
  `soundcore-manager/LICENSE.local`（本地修改与新增声明）与
  `LICENSES/MIT-Soundcore-Manager.txt`（上游副本）。

### Fixed

- Wi-Fi 导出取消改为单调 epoch：入口捕获 `runEpoch`，在 head 校验、flush、length 与 rename
  之前分别检查，取消不再覆盖或截断已提交的 `.opus`
  （`soundcore-manager/lib/wifi/wifi_export_service.dart`）。
- 播放进度 tick 不再触发全局 `notifyListeners`，只更新
  `RecorderController.playbackPosition`，由播放器局部重建
  （`soundcore-manager/lib/state/recorder_controller.dart`）。

### Migration

- 安装与卸载脚本按 **bundle 文件名 + bundle ID** 清理历史遗留的 `soundcoreWork.driver`
  （`com.soundcore.work.driver`）与 `AnkerMic.driver`
  （`com.anker.ankermic.driver`）；判断依据不是设备显示名，因为新的虚拟麦克风显示名
  `soundcore Work` 与最早那代驱动相同。
- App bundle ID 改变后，旧的沙箱容器不会自动迁移（需要保留数据时手动复制，见
  `INSTALL.md` 的「升级与迁移」）。Keychain 里的 ASR 密钥会在新 App 首次读取时从两个旧
  service（`com.anker.ankerRecorder.asr` 与 `dev.d3200.bridge.asr`）只读迁移到
  `io.github.lionelsy.d3200bridge.asr`；删除密钥时会一并清除旧条目。
