# 交互与技术方案规格：Menu Bar NSPopover、多选整理、分阶段实施

[项目总览](../../README.md) · [公开文档索引](../README.md) · [架构](../architecture.md) · [图片说明](../images/README.md)

> 说明：面向用户的 README 不再重复像素与布局规格；本文保留为设计与实现规格，文首的修改与规格更新记录反映当前代码行为。

> 版本：v1.0（2026-11-19）
> 状态：**设计规格**。本文只描述目标、契约、文件级改动与验收方式，**不包含也不要求任何生产代码修改**。
> 输入：源码、现有测试与既有源码调研，以及本文 §0.2 列出的源码与检查。
> 行号口径：基于编写时的源码。实现时请用符号名复核；拆分文件后行号必然漂移。
> 后续变更（2026-11-23）：popover 内解绑 sheet 与 4 个无发送方 action 已从生产代码删除；
> §2.13 与 §2.14 中“popover 内解绑”仅作为历史设计保留，当前只有 legacy 右键菜单解绑路径。
> **实现更新（2026-12-03，桥接健康 / 库页刷新空态 / 播放位置）**：以下为当前树已落地的契约增量，不替换下文历史设计。
> - **桥接健康**：`BridgeHealth` 由 `starting/ready/failed` 扩为 engine/TCP/readback 三轴；`endToEndReady` 要求 engine 与 TCP up 且 readback 为 up 或 idle（三轴全 up 显示「正常」，回读空闲休眠显示「正常（空闲）」，两者都视为端到端就绪），未知轴一律 fail-closed 为 `unknown`。设置页在 `needsExplanation` 时依次显示轴摘要/原因/下一步（`settings-bridge-axes|reason|next-step`）；Home 在设备已连接、非 `starting`、非全绿时，把唯一 `workbench-bridge-notice` 放入库页 45% 可滚动头部（`FilesBody.headerNotice`），failed 时 live take 副标题让位；菜单栏复用 `error` 键输出「桥接异常/未就绪：reason；nextStep」，25 键、`can*` 与 popover 单行 error 结构不变。`WorkbenchHeader` 以 `MediaQuery.withClampedTextScaling(maxScaleFactor: 1.14)` 保 2× 下仍为 68 pt（`workbench_header.dart:107`）；真实 2× 可读性未验。`FilesBody.headerNotice` 落点与 `maxScaleFactor: 1.14` 豁免已由实现与测试固定（提示不在 1.14 缩放子树内，保留系统字号）。
> - **库页刷新 / 空态**：设备端未连接空态新增就地 `device-empty-scan`（高 `AppLayout.controlMd`，仅 `connecting` 禁用、`scanning` 可用，页面挂载时不自动扫描；点击调用 `showScanDevicesSheet`，立即重置扫描退避并在未扫描/未连接时开始扫描）；设备 Tab 在已连接、列表非空且刷新失败/重试中时，于 TabBar 与列表之间显示 `device-list-stale`（本地对应 `local-list-stale`），重试与下拉共用 `_refreshDeviceList`；`!connected` 不渲染缓存行或条，空列表失败仍走「无法获取录音列表」+`retry-device-list`。
> - **播放位置**：position tick 不再全局 `notifyListeners`，只写 `RecorderController.playbackPosition`（`ValueListenable<Duration>`），由 `InlinePlayer` 的 `ValueListenableBuilder` 重建 68 pt transport（进度行 20 + 间距 8 + 控制行 40；详情页底部条另含上 10 / 下 14 pt 内边距）；播放/暂停、duration、completed、seek 失败、stop、缺失文件仍走全局通知，录音 150 ms 节流不变。新增 UI 不要靠全局通知画播放进度，否则库页/Shell 会在每个 tick 重算筛选、排序与 `recordingView`。
>
> **规格更新（2026-12-15，体验层）**：以下为本轮落地后的当前代码行为（均已落地）：
> - **布局令牌（已落地）**：向 `AppLayout` 追加且仅追加 16 个令牌（不改既有值，不新增 `AppSpacing` 成员）：`tokenChipMinHeight=24`、`fieldPaddingV=8`、`fieldPaddingH=12`、`fieldCaptionGap=4`、`detailHeaderBottomGap=6`、`tabBarHeight=36`、`searchFieldMinHeight=34`、`searchFieldVerticalPadding=6`、`selectionBadgeMinWidth=16`、`navItemMinHeight=36`、`listPaneMinWidth=300`、`listPaneMaxWidth=440`、`listPaneHandleWidth=8`、`activeRecordingBarVerticalPadding=6`、`resultScrollMaxHeight=160`、`dialogContentMaxHeightFactor=0.4`。16 个令牌均已落地并被代码消费（`app_tokens.dart` 及详情、试音、错误详情、活动录音条、批量重命名、录音库、导航、分栏等消费方）。
> - **搜索栏、Tab 与选择徽章（已落地）**：库搜索框最小高 34（`searchFieldMinHeight`）、内容上下 6 pt（`searchFieldVerticalPadding`）、提示与输入字号 13（`AppType.body`），聚焦边框在 1↔2 px 间切换且不改变高度，外层 40 pt 清除按钮叠加区；排序按钮在正常字号且可用宽 ≥420 pt 时显示 18 pt 图标 + 当前排序状态文字（`按时间 · 新→旧` / `按时间 · 旧→新` / `按名称` / `按时长`；Tooltip「排序」），更窄或 `scale(13) > 18` 时收成 40×40 图标按钮（Tooltip「排序：…」），切换即时更新；TabBar 1× 高 36（`tabBarHeight`，文字倍率 >18 时随文字增高）、底部有分割线、选中指示器距底 4；非当前 Tab 的多选计数徽章最小宽 16（`selectionBadgeMinWidth`）、高 16、水平 4 pt 的胶囊、`TextScaler.noScaling` 10 pt；隐藏选择提示最小高 28、无纵向内边距、字号 11/行高 1.0、允许换行并带完整 Tooltip；列表头部滚动区（`files-header-scroll`）按实际 Tab 与搜索行高度预留并受 45% 窗口高预算约束。消费方测试与代码引用 `AppLayout.*` 令牌。
> - **弹窗与滚动（已落地）**：设备解绑/恢复出厂、扫描错误详情、转写覆盖确认、连接引导错误详情、录音库与详情页的删除 / 重命名 / 删除所选 / 蓝牙逐个下载 / 错误详情、设置复核与 WAV 清理、试音自检等长内容 `AlertDialog` 使用 `scrollable: true`，错误详情内容最大高为窗口高 × `dialogContentMaxHeightFactor`（0.4）；连接引导成功步骤中部可滚动、头部提示与底部按钮固定。批量重命名使用 `Dialog` 内含 `SingleChildScrollView`；模板区内容宽 <320 pt 纵向堆叠，操作按钮内容宽 <300 pt 纵向堆叠。
> - **可拖拽分栏（已落地）**：宽/中窗（窗口宽 ≥900 pt）左栏宽度 300–440 pt（`listPaneMinWidth` / `listPaneMaxWidth`）、默认 320（`AppLayout.listWidth`），左栏与详情间 8 pt 拖拽把手（`listPaneHandleWidth`，内绘 1 pt 分隔线），拖动按 1:1 本地预览、仅在松手且宽度变化时以 `AppSettingsStore.update((current) => current.copyWith(listPaneWidth: newWidth), strict: true)` 只写该键；聚焦把手后 ←/→（含按住重复）与语义增减每次 8 pt 提交；启动时异步恢复该键并忽略非有限/非正值、夹紧到 300–440；窄于 900 pt 不渲染把手；窗口较窄时按可用宽度夹紧（可用宽度扣除把手与导航后详情至少保留 480 pt：900 pt 窗最大 348 pt、1120 pt 窗最大 432 pt），布局夹紧不覆写偏好；跨 900 pt 断点继续经稳定 `GlobalKey` 共用同一 `FilesBody` 并保留标签页、搜索词、排序与多选。拖动过程中不得重建列表数据或丢选中/筛选/排序/播放状态。
> - **设置新增分组与入口（已落地）**：新增「提醒」分组（`settings-notifications-group`）：渲染前 `await SystemNotifications.instance.ensureLoaded()`；7 个开关（总开关 `systemNotificationsEnabled`、五类分类 `notifyRecordingDisconnected` / `notifyLowBattery` / `notifyBridgeUnhealthy` / `notifyTranscriptionDone` / `notifyInputGuardPaused`、提示音 `alertSoundEnabled`，默认全开；总开关关闭时子项置灰并保留各自取值），逐键按 `AppSettingsStore.update(..., strict: true)` 写入，失败回滚并提示。传输组新增「导出时自动连接设备热点」（仅 `WifiNetworkService.instance.canAutoJoin` 为 true 时渲染，按单键写 `autoJoinSoftAp`，首次可见/重新可见时惰性探测）；音频链路提供 32 pt「设为默认输入」按钮（点击中禁用防双击）与「防止蓝牙耳机抢走麦克风」开关（控制器透传 `autoRestoreDefaultInput`）；诊断组新增「空闲时暂停回读监听」（`monitorSleepWhenIdle`）、导出诊断包…（写盘失败清理临时文件并提示）、打开隔离目录（目录不存在不创建且提示）、重新校验并删除设备副本（仅列 `kept` / `unknown` 候选，复核异常按不可用呈现，结果保存在对话框状态）；WAV 清理候选行去掉 `dense`、行高至少 56 pt 并按 8 pt 补齐区块间距；试音结果展示 RMS / 峰值（1 位小数 dBFS）与推荐声场并支持一键切换。
> - **主窗口提醒横幅与原生可见性（已落地）**：`SystemNotifications` 提供只读广播流 `events`（事件字段 `kind/title/body/time`，由内部 `StreamController.broadcast()` 发出；仅在 `notify` 成功投递后发射截断后的文案与时间，取消、总开关关、分类关、门控/去重拦截、投递失败或抛异常时不发射；无监听者时不缓存、不重放；设置读取失败回退默认全开时仍照常投递与发射；不改变既有文案、门控、去重、`isCancelled` 语义与日志）。主窗口顶部 `NotificationBannerHost` 经局部 `StreamSubscription` 订阅：同一时间最多显示 1 条，额外 FIFO 最多排队 8 条（超出丢最旧），5 s 自动收起并可手动关闭（Tooltip「关闭提醒」）；标题最多 2 行、正文最多 3 行并各自提供完整 Tooltip，显示 `HH:mm` 时间与 `liveRegion` 语义；顶部 `Positioned` 浮层不改变头部与列表几何；可见性为「生命周期可见 ∧ 原生主窗口可见性不为 false」：原生主窗口可见性来自 `soundcore/window` 的 `mainWindowVisible` 查询与 `windowVisibilityChanged` 推送；原生为 false（关闭窗口隐藏到菜单栏、静默启动、最小化）时清空当前与队列并忽略新事件，恢复后不补弹；原生为 true 不覆盖 `paused` / `hidden` / `detached` 生命周期判断；原生未知（通道不可用）时回退为仅按生命周期判断（`resumed` / `inactive` 可见）。主窗口不可见时不弹出窗口、不堆积历史横幅，横幅只在主窗口内容区渲染；不走全局 `notifyListeners`，不改 `MenuBarSnapshot` 25 键；窗口隐藏 / 重开的原生推送与横幅行为仍需真机确认。
> - **主窗口可见性原生通道（已落地）**：复用 `soundcore/window`；方法 `mainWindowVisible` 返回 `{visible: bool}`，推送 `windowVisibilityChanged` 携带 `{visible: bool}`；原生侧弱引用观察主窗口，在 `orderOut` / `makeKeyAndOrderFront` 及最小化 / 恢复通知后发布，非主线程经主队列切回主线程；首次 Dart 查询后才开启推送并建立去重基线，同一可见性不连续推送；Dart 端 `MainWindowVisibility` 在首个调用方 attach 时注册处理器、最后一个 detach 时移除并清空信号；`read()` 在通道缺失（`MissingPluginException`）、查询异常（`PlatformException` 或其它）或返回非布尔值时返回上一次已知值（仅首次成功查询前或 attach/detach 重置后为 `null`），在途查询被新推送或新的 attach 会话超越时不覆盖当前值；`windowVisibilityChanged` 推送只接受 `{visible: bool}`，非法负载与未知方法被忽略；横幅仍按 `lifecycleVisible && native != false` 判定，原生为 `null` 时回退 `AppLifecycleState` 语义（`resumed` / `inactive` 可见）。
> - **焦点与可访问性（已落地）**：主窗口 `FocusTraversalGroup(OrderedTraversalPolicy)` 顺序为隐藏焦点锚点（-1，跳过遍历）→ 导航（0）→ 内容（1）→ 底部导航（2）；窄窗内容先于底部导航；跨 900 pt 断点切换导航形态后，仅在壳层自身页面位于最上层（无覆盖的根模态路由，且无上推详情路由或嵌套 popup 路由）时 post-frame 复位焦点锚点，详情或弹窗打开时不抢占其焦点。`AppFocusRing` 增加 `drawInside`（rail 内绘）并保持始终 `Stack` 结构、仅聚焦时追加环层，避免切换焦点重建子树。设备标题、离线设备名、扫描行、WAV 清理候选行、本机 / 设备录音行标题、批量下载进度标题、导出横幅的保存路径与错误文案、隐藏选择提示、详情页设备删除状态行与本地转写标签等 Tooltip 设置 `excludeFromSemantics: true`；侧栏设备名、主窗口顶部设备名与状态行、紧凑播放器标题的 Tooltip 未设置该参数（默认 `false`）。侧栏与主窗口顶部的设备名始终包有 Tooltip，主窗口顶部状态行仅在文字实际截断且与状态词不同时额外提供 Tooltip，状态点始终带 Tooltip 并设置 `excludeFromSemantics: true`。纯图标按钮要求非空 Tooltip（经 `SemanticsData.tooltip` 暴露）并提供按钮语义与键盘可达，不要求重复 `Icon.semanticLabel`。`disableAnimations` 下侧栏/rail/底部导航选中动画与连接引导切换时长归零，保存/检查/测试音频、扫描、WAV 清理、行内下载/删除、选择条删除、导出步骤等不确定加载指示器停用动画或换静态图标（确定进度保留），列表刷新改用 `RefreshIndicator.noSpinner`，详情页本地转写进度条用 `TickerMode(enabled: !disableAnimations)` 停动画；通知横幅直接显示/收起。列表局部键盘支持 Esc 退出选择、Delete/Backspace 删除所选、⌘A 选中当前筛选 ∩ 可选、本地行 `Space` / `Enter` / `⌘↓` / 菜单键 / ⇧F10 与设备行对应操作，受输入框编辑态与忙碌/保存/删除/重命名守卫；本地 / 设备标签页切换时立即清除隐藏页搜索与列表/行焦点并用 `ExcludeFocus` 包裹，隐藏页快捷键不再响应；`⌘click` / `⇧click` 未实现。页面/列表/对话框焦点作用域内的局部按键（详情页 `Space`/`←`/`→`、批量重命名对话框局部 `CallbackShortcuts`）不属于全局快捷键；不注册应用级或系统级键盘处理器（`⌘F` 保持移除）。

---

## 0. 依据、已执行检查、与既有调研的差异

### 0.1 本文依赖的关键源码事实

| 事实 | 证据 |
|---|---|
| 菜单栏是「一次构建、只改属性」的固定 NSMenu；17 个顶层项 + 连接子菜单 8 槽 + 声场 4 项（`far` / `shirt` / `close` / `off`，2026-12-07 起） | `soundcore-manager/macos/Runner/AppDelegate.swift:213-327`、`:355-396` |
| 菜单栏通道只有 `updateSnapshot` / `updateAudioProfileMenu` 两个入站方法；另有 2026-12-07 新增的 `soundcore/audioInput` 通道（默认输入状态与两个用户动作） | `AppDelegate.swift:188-202`、`MainFlutterWindow.swift`（`AudioInputChannel`） |
| Dart 快照冻结为 25 个顶层键 + 每个设备 4 键 | `soundcore-manager/lib/state/menu_bar_snapshot.dart:115-141` |
| `takeStateUnknown` 明确不序列化，原生靠 `stateLabel` 中文字面量反推 | `menu_bar_snapshot.dart:73-77`、`AppDelegate.swift:749-750` |
| 12 个原生→Dart 动作（2026-12-07 移除 ⌘F 的 `focusLibrarySearch` 后）都经 `invoke(_:arguments:)` 或等价 `channel.invokeMethod` | `AppDelegate.swift:805-866`、`soundcore-manager/lib/main.dart:115-150` |
| 退出握手三态机 + 3.0 s 原生超时；Dart 预算 2.6 s | `AppDelegate.swift:9-95`、`soundcore-manager/lib/platform/app_shutdown.dart:79`（源码引用） |
| 部署目标 macOS 14.0、arm64-only | `soundcore-manager/macos/Podfile:1`（`platform :osx, '14.0'`）、`macos/Runner.xcodeproj/project.pbxproj:759,842,892`（`MACOSX_DEPLOYMENT_TARGET = 14.0`）与 `:722,799,855`（`ARCHS = arm64`） |
| 主窗口 1180×760、最小 720×560、autosave 名 `soundcore.workbench.b1` | `soundcore-manager/macos/Runner/MainFlutterWindow.swift`、`WindowPreferences.swift` |
| 本地选择态是 Widget 私有字段；设备选择态在 controller | `soundcore-manager/lib/ui/screens/files_screen.dart:226-230`、`soundcore-manager/lib/state/recorder_controller.dart:2040-2041` |
| 本地在 build 期间 `removeWhere` 修改选择集合 | `files_screen.dart:335-337` |
| 批量重命名只存在于本地；设备端无 rename 协议 | `recorder_controller.dart:4883-4920`；既有源码调研 |
| 设备批量删除的逐项失败原因已能区分 locked/busy/notConfirmed/… | `soundcore-manager/lib/state/device_delete_outcome.dart:5-36`、`recorder_controller.dart:5579-5845` |
| `hasLocalExportCopy` 把 `.opus.bin` 与“文件已丢”都判为无可用副本 | `recorder_controller.dart:6190-6203` |
| 但 `unexportedFiles` / `selectedUnexportedFiles` 只看 `localPathFor == null` | `recorder_controller.dart:2216-2223` |
| 原生契约测试只读两个 Swift 文件，拆分文件会让 setup 直接 `StateError` | `soundcore-manager/test/menu_bar_native_source_test.dart:13-33` |

### 0.2 本次实际执行的检查

| 检查 | 命令 | 结果 |
|---|---|---|
| 菜单栏 + 库基线测试 | `cd soundcore-manager && flutter test test/menu_bar_native_source_test.dart test/menu_bar_handler_test.dart test/files_screen_test.dart test/files_screen_library_test.dart` | `00:02 +70: All tests passed!` |
| 原生契约测试条数 | `grep -c "^    test(" test/menu_bar_native_source_test.dart` | `19` |
| 通道处理器测试条数 | `grep -c "test(" test/menu_bar_handler_test.dart` | `9` |
| SwiftUI API 可用性（当前部署目标 macOS 14.0+） | 按当前部署目标核对 | `onExitCommand`、`@FocusState`、`alert(_:isPresented:actions:)`、`keyboardShortcut(_:modifiers:)`、`sizingOptions` 与 `MenuBarExtra` 在 macOS 14.0+ 部署目标下均可用；早期低版本基线对 `sizingOptions` 与 `MenuBarExtra` 的排除约束已作废 |
| 对比度计算 | 本地 `python3 -I` 按 WCAG 相对亮度公式计算（非第三方工具） | 旧稿（已被 §4.1.1 B1 取代）：`#666D7B` on 白 5.20 / on `#F5F6F8` 4.81；`#7A8294` on 白 3.85 / on `#F5F6F8` 3.56；`#1F5FD6` on 白 5.73、白字 on `#1F5FD6` 5.73；`#0F6E52` 6.23；`#9A4D00` 6.11；`#C92A2A` 5.46 / on bg 5.05；原 `#8B93A7` 3.07 / 2.84；原 `#3B7CFF` 3.81；白字 on `#3B7CFF` 3.81。B1 值见 visual §9.2 / 本文 §4.1.1 |
| 文件/目录盘点 | `wc -l`、`ls`、`grep` | `AppDelegate.swift` 929 行、`files_screen.dart` 2233 行、`recorder_controller.dart` 7020 行（历史盘点）；`macos/RunnerTests/` 当前已有多份测试文件（含 `RunnerTests.swift` 与 `MenuBarLocalizationTests.swift`） |

**没有执行、因此不能声称通过**：`flutter analyze`、`flutter build macos`、`xcodebuild test`、任何 SwiftUI/AppKit 运行、VoiceOver、全键盘控制、真实窗口截图、BLE/桥接/删除硬件验收、真实分享面板、大小写敏感卷上的重命名。

### 0.3 与既有调研的差异（实现以本文为准）

1. **设备行长按语义**：既有源码调研 §2/§3 写“已在选择态且已选时会取消”。实际代码是 `else if (!selected)`（`files_screen.dart:900-909`），**已选行长按是 no-op**，只有点击会取消。本规格统一为：**长按 = 切换选中**（两端一致），点击在选择态也切换。
2. **窗口尺寸**：既有源码调研建议默认 1080×720、最小 900×600；本文**不再采用该口径**。B1 视觉规格（`design-visual-spec.md`）已定为默认 **1180×760**、最小 **720×560**、`setFrameAutosaveName("soundcore.workbench.b1")`。720 保分屏（1440 → 720 仍可单列），1180 才够 B1 的 200 侧栏 + 320 列表 + 详情。该取舍已落地（1180×760 / 720×560 / `soundcore.workbench.b1`）；首启判断与注册顺序见 §4.1 及其风险段。
3. **Popover 宽度**：本文历史设计取 **360 pt**（当前实现为 300 pt 固定宽，见 §3 / visual §7.1）：固定宽避免内容变化时抖动，360 仍远窄于主窗口，且给 16 pt 内边距后还有 328 pt 内容宽度。
4. **弹窗形态**：既有源码调研建议把底部 sheet 改成 macOS sheet/popover。本文只对**重命名/删除确认/批量结果**做原生感处理；扫描与 Wi-Fi sheet 在阶段 2 改成居中 sheet，不改流程。

---

## 1. 决策摘要（可直接评审）

> **历史设计，当前实现见 §3 / §4 与 visual §7.1。** 本表保留设计定稿时的决策记录（例如早期 popover 宽度 360 pt、高度 320–520）；数字与当前实现不一致时，以 §3 / §4 的规格更新与 `design-visual-spec.md` §7.1 为准。

| # | 决策 | 理由 |
|---|---|---|
| D1 | 菜单栏保留 `NSStatusItem`；左键 toggle `NSPopover`，右键仍弹现有 `NSMenu` | 右键菜单是零风险的兜底与回滚路径 |
| D2 | Popover 内容用 **SwiftUI + `NSHostingController`**，状态用 `ObservableObject`/`@Published`；外壳、锚定、事件、退出仍由 AppKit 负责 | 数据是扁平 JSON + 能力布尔，声明式 UI 阻抗最低；当前部署目标 macOS 14.0+ 下 `NSHostingController`、`@FocusState` 与 `alert` 均可用 |
| D3 | **25+4 个快照键冻结**，v1 不改 Dart 快照、不加通道方法 | 现有 36+4+44+10 条 Dart 菜单栏测试可以完全不动 |
| D4 | `takeStateUnknown` 与 `connecting` 的“中文文案耦合”收敛到 `MenuBarState` 的**唯一**两个计算属性，并用 XCTest 钉死 | 保留现状但不让字符串散落 |
| D5 | Popover 固定宽 360，高 320–520 内容驱动；中段可滚动；**不显示独立计时区/电平/最近录音** | 计时复用现有 `status`（1 Hz 心跳）；电平/最近录音需要新键，属 v2 |
| D6 | 外点关闭 = `.transient` + 本地事件监视器 + `popoverShouldClose` 仲裁；ESC = `cancelOperation` + `.onExitCommand`；焦点 = `NSApp.activate` + `makeKey` + `@FocusState` | 三层兜底，任一失效仍有确定路径 |
| D7 | 解绑确认分入口：**popover 内**用 `NSAlert.beginSheetModal(for: popoverWindow)`，sheet 打开期间 `popoverShouldClose` 返回 false；**右键 NSMenu** 走 `LegacyMenuController` 的现有 `runModal`（先关 popover）。`UnbindConfirmation`/popover 路径禁用 `runModal`，legacy 路径允许 | 保留“取消在前 / Return=取消 / destructive”语义；两个入口都有确定的父窗口，不会把 sheet 挂到 nil |
| D8 | 退出时**先进入 `.waiting` 并 arm 3.0 s 定时器**，再做同步 UI teardown（`animates=false` 关 popover、移除监视器、复位高亮、不等待 sheet），最后 `prepareForTermination` | 定时器不被 `performClose`/sheet 阻塞；与现有 `AppDelegate.swift:57-64` 的顺序一致 |
| D9 | 多选入口 = 两个 Tab 工具栏**最右侧**的 `选择` 按钮；搜索框始终可见；选择态在搜索框下方新增一行操作条 | 入口可发现；搜索时仍可多选；不把搜索框推走 |
| D10 | 两个 Tab **各自保留**选择态；本地选择态从 Widget 上移到 controller | 消除“设备保留、本地丢失”的第三种行为 |
| D11 | 两端统一真实 `Checkbox`；选中底色用 `accentSoft` + 左侧 2 px accent 条，不再用 mint | mint 是“成功”语义，选中不是成功 |
| D12 | 本地批量：保存/分享、删除、重命名；设备批量：Wi-Fi 下载、BLE 逐个下载、删除；**设备端不提供重命名** | 设备无 rename 协议，标题派生自 fileId |
| D13 | 批量重命名 = **逐项编辑 + 模板填充**（模板只填输入框，不直接写盘）；**必须保留 `<fileId>_` 前缀与原后缀**；冲突固定“跳过并报告”，不自动加 `(2)`；逐项原子，无全局回滚 | 与 `ExportCatalog.renamedFileName` 的硬约束一致；避免隐藏命名和跨文件事务 |
| D14 | 设备批量操作在 `recording`、`paused`、`takeUnknown`、`busy`、`exporting`、`autoTransfer` 任一为真时全部禁用；单行删除保持现状 | 批量写入与实时流共享 BLE，风险未知；单行是既有行为 |
| D15 | 批量删除确认必须带“本地副本统计 + 搜索隐藏数量”；失败结果按 `DeviceDeleteFailure` 分原因；失败项保留选择 | 现有逐项结果已经能区分原因，缺的是 UI |
| D16 | `.opus.bin` 统一按 `hasLocalExportCopy` 判为“无可用本地副本”（影响“已下载”、批量下载目标、“下载全部”可见性） | 修掉既有调研指出的逻辑矛盾 |
| D17 | 窗口默认 **1180×760**、最小 **720×560**、`setFrameAutosaveName("soundcore.workbench.b1")`；`<900` 底部导航 56，`900–1119` 64 rail，`≥1120` 200 侧栏；内容区最大 720（详情文字稿），列表 320 固定 | 与 B1 视觉规格同一口径；三栏在宽/中窗可达，760 保分屏 |
| D18 | 实施顺序 **批次 1（阶段 1→2→3）**、**批次 2（阶段 4 多选，串行）** | 阶段 4 改 `local_tab/device_tab`，与阶段 2 的文件拆分冲突 |
| D19 | 每阶段独立合并；菜单栏回滚 = 把 `MenuBarPresentationMode` 从 `.popover` 改回 `.menu`（一行）+ 保留右键菜单 | 出问题时不需要回滚整个原生重构 |
| D20 | 测试契约：**Settings 标题固定「偏好设置」，不改** `recorder_controller_test.dart:121`；三处 `SurfaceCard findsNothing` 保持不变；`InlinePlayer` 类型名保留为 `TransportBar` 的薄包装；`TabBar` 类型保留（只换 `TabBarView`） | 把“视觉重构”与“测试契约重写”分开，降低回归噪音 |
| D21 | **B1 视觉规格是唯一 token 源**：颜色/字号/间距/圆角/断点/窗口全部引用 `design-visual-spec.md` §4；本文 §4.1.1 只是实现映射，不再维护第二套蓝色 palette | 防止两份规格继续漂移 |
| D22 | **宽/中窗三栏是本里程碑验收项**：Shell 持有 `selectedReference`，`FilesBody` 增加可选 `onSelect`，详情用 `RecordingDetailScreen(embedded: true)`；窄窗保留 push 与 live 自动打开 | 满足 visual §4.5/§6.1；`FilesBody` 独立测试仍只渲染列表 |
| D23 | 本地重命名 **no-replace**：目标已存在必须失败；只改大小写先用 `FileSystemEntity.identical` 判同一 inode；大小写敏感卷上不同目标按冲突处理 | Dart `File.rename` 会删除已存在目标（SDK `file.dart:281-283`），不能靠 `exists()` 防覆盖 |
| D24 | `deleteLocalExports` / `renameLocalExports` 开头共享一个本地变更 guard：`isExporting`、`isWifiExportSession`、`autoTransferActive`、`activeBleDownloadFileId`（必要时 `_liveProcessing`）任一为真即拒绝 | UI 的 `busy` 不是安全边界；`refreshLocalFiles` 已有同类早退 |
| D25 | 批量重命名复用单条 rename 的**核心**（`persist:false`、`pruneSelection:false`），批量结束统一 `_persistTranscripts()` 一次 + prune 一次；失败项保留选择 | 现有单条每项都 `_replaceExportedPaths` + 持久化，批量直接复用会清空后续选择 |

---

## 2. A. Menu Bar 自定义 NSPopover

> **当前实现核对（2026-12-15）**：下文 §2 的 360 pt 宽、320–520 pt 高、连接候选展开区与主/次按钮层级是 v1.0 历史设计。当前 `MenuBarPopover.swift` 为 300 pt 固定宽、高度 clamp 120–360，含状态头（最小 52 pt）、最多 2 条 transport 行（34 pt，行距 2 pt）、常驻声场 4 芯片行、常驻默认输入三态行、可选「最近提醒」（最多 5 条）与底部「更多…」「打开工作台」；以 `MenuBarPopoverMetrics` 与 visual §7.1 为准。

### 2.1 目标与非目标

**目标**

1. 左键点状态项 → 360 pt 宽的“当前录音控制台” popover；右键 → 现有完整 NSMenu。
2. Popover 只消费现有 `soundcore/menubar` 的 25-key snapshot，只发既有 12 个动作；**Swift 侧不 import CoreBluetooth、不碰 17890、不启动/监督桥接**。例外（native-local）：popover 额外读取 HAL 默认输入状态（`MenuBarDefaultInputState` 三态，常驻一行，仅 `notDefault` 可触发原生 `.fixDefaultInput`，失败回退打开系统声音输入设置，不走菜单栏通道）与应用内提醒最近记录（`recentAlerts`，最多展示 5 条），二者不新增 25 键快照键，也不新增 `soundcore/menubar` 通道方法。
3. 在 macOS 14.0+ 上稳定获得：外点关闭、ESC、Tab/全键盘、VoiceOver、深浅色、主窗口显示/隐藏、退出握手。
4. 保留现有状态项图标/电量/tooltip/AX 行为；保留解绑确认文案与“Return = 取消”。

**非目标（v1 明确不做）**

- 不在 popover 里嵌 Flutter（共享引擎需另写紧凑路由；独立引擎会二次 BLE/占 17890/二次桥接，属硬禁止，见既有源码调研）。
- 不新增独立 elapsed 键或独立计时区：录音中「已录 mm:ss」复用现有 `status`，由 Presenter 1 Hz 心跳刷新；不显示电平、最近录音、波形（主窗口 live hero 的实时电平除外，它不在 popover 里）。加键仍会破坏冻结契约（`menu_bar_snapshot.dart:115-141`）。
- 不新增通道方法（`openRecording`、`refreshSnapshot` 等都不加）。
- 不改主窗口路由、不改 BLE/录音/删除策略。

### 2.2 方案取舍：SwiftUI vs 纯 AppKit vs 菜单内自定义视图

| 维度 | A. SwiftUI + `NSHostingController` | B. 纯 AppKit `NSViewController` | F. `NSMenuItem.view` 自定义头部 | C. popover 内 Flutter |
|---|---|---|---|---|
| 布局代码量 | 中 | 高（手写约束/动态高度） | 低-中 | 高（要新写紧凑路由） |
| 视觉上限 | 高（分区、分段控件、滚动列表） | 高但费时 | 受菜单行高/跟踪限制 | 取决于新路由 |
| 键盘/ESC/外点 | 需自己做（本文给三层兜底） | 同 A | **免费继承** | 需自己做 + Flutter 语义树 |
| 与 25-key 契约契合 | 高（值类型 + 声明式重绘） | 高 | 高 | 中 |
| macOS 14.0+ 可用性 | ✅ `NSHostingController`、`@FocusState`、`alert`、`sizingOptions` 与 `MenuBarExtra` 均可用；当前实现仍用显式 `contentSize` 与 `ObservableObject` | ✅ | ✅ | ✅ 但见下 |
| 主要风险 | 焦点、AX、popover 尺寸 | 样式细节、动态高度 | 点击/AX 怪癖 | 双引擎致命 / 共享引擎需新 UI |
| 结论 | **推荐** | 仅当焦点与辅助功能原型验证失败且不愿用 SwiftUI | **焦点与辅助功能验证失败时的回退** | **禁止** |

**取舍说明**

- 选 A 的决定性理由不是“写起来快”，而是：12 个动作都是无参/单参，按钮直接映射 `MenuBarAction`；25 个键都是标量/数组，`Equatable` 状态天然替代现有 `renderedKey`（`AppDelegate.swift:576-612`）。AppKit 只保留它擅长的状态项、锚定、事件循环。
- **`MenuBarExtra` 与 `@Observable` 在 macOS 14.0+ 已可用**：项目部署目标已统一为 macOS 14.0，`project.pbxproj` 为 `MACOSX_DEPLOYMENT_TARGET = 14.0`、`ARCHS = arm64`，早期低版本基线的排除约束已作废；当前实现仍保留 `NSStatusItem` + `NSPopover` + `NSHostingController` 与 `ObservableObject`/`Combine`，因为右键菜单兜底、25 键快照冻结与既有交互/测试都围绕这一形态，不因 API 可用而改写。
- **`NSHostingController.sizingOptions` 在当前部署目标下可用**：popover 高度仍显式设置 `contentSize`（§2.6），不依赖 SwiftUI 自适应。
- 不选 B：分段控件、滚动列表、错误横幅、动态高度都要手写；以本项目复杂度估计布局代码翻倍，收益只有一个“不引入 SwiftUI”。而 SwiftUI 是系统框架，不增加打包体积，当前 macOS 14.0+ 部署目标下所需 API 均可用。
- 不选 F：它保留全部菜单行为，但**无法表达 transport 行 + 电量 + 错误横幅**的组合；只作为焦点与辅助功能原型验证失败时的降级（保留 Store/Router/Presenter，丢掉 Popover 视图）。
- 不选 C：`FlutterViewController(engine:)` 共享引擎技术上可行，但主窗口默认 1180×760、最小 720×560（`MainFlutterWindow.swift`），塞进 360 pt 必须新写一条紧凑路由；独立引擎会再跑 `main()`，产生第二个 `RecorderController`、第二次绑定 `127.0.0.1:17890`（`lib/audio/pcm_tap.dart:14`）、第二个桥接监督进程，直接破坏链路。**代码评审红线：popover 路径不得出现 `FlutterViewController()` 无参构造。**

### 2.3 文件结构与职责

```
soundcore-manager/macos/Runner/
├─ AppDelegate.swift                     # 只留 AppDelegate 终止逻辑 + 调 MenuBarController.install
├─ MainFlutterWindow.swift               # 基本不动；继续传 flutterViewController + window
└─ MenuBar/
   ├─ MenuBarController.swift            # 协调器：install、channel、mainWindow 弱引用、snapshot 应用、prepareUIForTermination/prepareForTermination
   ├─ MenuBarSnapshotStore.swift         # 25+4 键容错合并（原样搬迁）+ @Published state
   ├─ MenuBarState.swift                 # Equatable 值类型；能力派生；候选连接规则；中文耦合
   ├─ MenuBarFormatter.swift             # 电量/充电/读取中/已绑定/tooltip 的唯一文案源
   ├─ MenuBarActionRouter.swift          # 12 个动作名 → MethodChannel.invokeMethod
   ├─ MenuBarPopoverController.swift     # NSPopover 生命周期、toggle、事件监视、ESC、高亮
   ├─ MenuBarStatusItemPresenter.swift    # 图标/标题/tooltip/AX（搬迁 render 的 :727-767）
   ├─ MenuBarRootView.swift              # SwiftUI 根视图 + 分区子视图
   ├─ LegacyMenuController.swift         # 右键 NSMenu（原 setupStatusItem/makeConnectMenu 原样搬）
   └─ UnbindConfirmation.swift           # NSAlert sheet（文案/copy 不变）
```

**协调器归属**：**保留 `MenuBarController` 作为唯一协调器**，不要新增第二个单例。它拥有 `install(flutterViewController:window:)`、`MethodChannel`、`mainWindow` 弱引用、`MenuBarSnapshotStore`、`MenuBarPopoverController`、`LegacyMenuController`，以及 `prepareUIForTermination()` / `prepareForTermination(completion:)`。`AppDelegate.applicationShouldTerminate` 仍调用 `MenuBarController.shared.prepareForTermination`（`AppDelegate.swift:64`），这样 PR-1 的“纯重构”不改终止契约。

**install 顺序（必须固定）**：
1. `MenuBarController.shared.install(flutterViewController:window:)`（`MainFlutterWindow.swift:21-27` 现状）；
2. 创建 `statusItem` 与 `LegacyMenuController`（原 `setupStatusItem`）；
3. 创建 `MenuBarPopoverController`（此时还没有 snapshot）；
4. 注册 `soundcore/menubar` 的 `updateSnapshot` / `updateAudioProfileMenu`；channel 的 `setMethodCallHandler` 在 store 就绪后；
5. 先 `render()` 一次预快照状态（`状态：未连接`、recording items disabled），再等首个 snapshot；
6. 首个 snapshot 到达后只更新 store，不重建 status item / 不重建菜单。

**职责边界**

| 类型 | 拥有 | 不拥有 |
|---|---|---|
| `MenuBarController`（协调器） | `install`、`MethodChannel`、`mainWindow` 弱引用、`MenuBarSnapshotStore`、`MenuBarPopoverController`、`LegacyMenuController`、`prepareUIForTermination`/`prepareForTermination` | 具体排版/菜单构建 |
| `MenuBarSnapshotStore` | 合并后的原始字典、`MenuBarState`、`@Published` | 任何 AppKit 对象 |
| `MenuBarState` | 派生能力 `canStart…`、`canConnect(candidate:)`、`presentationState`、`isTakeStateUnknown`/`isConnecting` | 文案拼接（交给 Formatter） |
| `MenuBarFormatter` | 状态项标题、tooltip、电量行、设备名后缀 | 状态判断 |
| `MenuBarActionRouter` | `MenuBarAction` 枚举（rawValue = 方法名）+ 通道调用 + 无通道降级 | 业务逻辑 |
| `MenuBarPopoverController` | `NSPopover`、`NSHostingController`、事件监视器、ESC、按钮高亮、`contentSize` | 快照合并 |
| `MenuBarStatusItemPresenter` | `NSStatusItem`、`button.image/title/toolTip`、AX | 菜单/popover |
| `LegacyMenuController` | 既有 NSMenu 的全部 item 与点击 | popover 布局 |

**工程文件**：所有新 Swift 文件加入 Runner target 的 Sources；`RunnerTests` 加入新测试文件。`project.pbxproj` 是手改文件，合并冲突风险高，建议一次 PR 只加一组文件，并在 Xcode 打开验证 group 结构。当前 `macos/RunnerTests/` 已有多份测试文件（含 `RunnerTests.swift` 与 `MenuBarLocalizationTests.swift`），新测试按同样方式加入 `RunnerTests` target。

### 2.4 数据契约：25 键不变，映射到 popover

`MenuBarSnapshot.toJson()` 的 25 个顶层键与 4 个设备键保持**名称、顺序、类型**不变（`menu_bar_snapshot.dart:115-141`；原生镜像 `AppDelegate.swift:109-139`）。Popover 对每个键的消费如下：

| 键 | Popover 用途 | 缺失/未知时 |
|---|---|---|
| `connected` | 状态点、连接区形态、电量显示 | 视为 `false` |
| `bound` | 绑定/解绑行、离线连接兜底 | `false` |
| `scanning` | 状态文案、扫描/停止扫描 | `false` |
| `busy` | 所有 transport 禁用 + 状态行 spinner | `false` |
| `recording` / `paused` | transport 主按钮、状态色 | 互斥断言已在 Dart 侧（`menu_bar_snapshot.dart:160-162`） |
| `deviceName` | Header 标题（有则用；否则 `soundcore Work`）、离线兜底按钮 | 空 → `soundcore Work` |
| `micBattery` / `boxBattery` | 电量 chip | `null` → 麦克风“读取中…”、充电盒整块隐藏（保留现有非对称行为） |
| `micCharging` / `boxCharging` | 电量 chip 的“充电中” | `false` |
| `audioProfile` | 四段式声场选择（`far` / `shirt` / `close` / `off`，`off` 为直通） | 空 → 不选中 |
| `stateLabel` | State 行第一行 + 状态项 AX value | 空 → “未连接” |
| `status` | State 行第二行（最多 1 行） | `null` → 隐藏 |
| `error` | 错误横幅（最多 4 行） | `null` → 隐藏 |
| `devices[]` | 连接区候选列表（最多 8） | 空 → 只显示扫描 |
| `canStart`…`canStopScan` | 每个按钮的 `disabled` | 一律按 `false` |
| `takeStateUnknown`（非 JSON） | 由 `stateLabel` 派生 | 见 §2.5 |

**合并语义必须原样保留**（既有源码调研，代码 `AppDelegate.swift:402-509`）：

- 整包非字典 → 忽略，保持旧状态；
- 键缺失 → 保留旧值；
- 可空字段 `null` → 删除该键（回落未知/隐藏）；
- 类型错误 → 保留旧值；
- 布尔只接受 `CFBoolean`，普通数字不得翻转；
- 整数拒绝布尔、NaN/Inf、`|x| > 1e9`；
- 设备数组逐元素校验，最多 8 个；
- 非主线程 hop 回主线程。

**实现要求：搬迁，不重写。** 把 `mergeBool/mergeNullableString/mergeNullableInt/mergeDevices/boolValue/intValue` 原样搬进 `MenuBarSnapshotStore`，只把 `snap` 字典的写入改为“写入后重新计算 `state`，仅当 `Equatable` 不等时赋值 `@Published`”。不要改成整包覆盖——否则字段缺失时 UI 会闪回默认值。

### 2.5 状态模型与中文耦合

`MenuBarState` 是 `Equatable` 值类型，字段与 25 键一一对应（`takeStateUnknown` 为派生字段）。popover 的默认输入三态行（`MenuBarDefaultInputState`，由 HAL 探针 `isDefault` 映射为 `.isDefault` / `.notDefault` / `.unknown`，只有 `.notDefault` 渲染为可操作的「设为默认输入」并触发原生 `.fixDefaultInput`）与最近提醒（`recentAlerts`）是 native-local 的：不新增快照键，也不新增 `soundcore/menubar` 通道方法。派生规则：

```swift
var isConnecting: Bool { stateLabel == "正在连接…" }          // 唯一耦合点
var isTakeStateUnknown: Bool { stateLabel == "录音状态待确认" } // 唯一耦合点

enum PresentationState {
  case disconnectedUnbound
  case disconnectedBound(name: String)
  case scanning
  case connecting(name: String?)
  case connectedIdle
  case recording
  case paused
  case takeUnknown
  case saving        // busy && connected && !recording && !paused
}

var presentationState: PresentationState {
  if recording { return .recording }
  if paused { return .paused }
  if isConnecting { return .connecting(name: deviceName) }
  if scanning { return .scanning }
  if isTakeStateUnknown { return .takeUnknown }
  if connected { return busy ? .saving : .connectedIdle }
  if bound { return .disconnectedBound(name: deviceName ?? "") }
  return .disconnectedUnbound
}
```

**约束**

1. 这两个字符串只允许出现在 `MenuBarState.swift`。新增契约测试：在整个 native source set 中，`"录音状态待确认"` 与 `"正在连接…"` 各恰好出现 1 次；Dart 侧对应常量在 `menu_bar_snapshot.dart:211-226`。
2. `presentationState` 的优先级必须与 Dart `_stateLabel` 逐项一致：**recording > paused > connecting > scanning > takeUnknown > connected > 未连接**（`menu_bar_snapshot.dart:211-226`）。注意 `applySnapshot` 是逐键合并（`AppDelegate.swift:402-438`），后续 snapshot 可能只更新 `scanning/connected` 而保留旧的 `stateLabel`；因此不能把 `stateLabel` 当作唯一真源，必须让 `scanning/connected` 先于 `takeUnknown` 判断。新增一条“陈旧 stateLabel + 新 scanning”的 XCTest。
3. 错误不是状态，是叠加横幅：`error != nil` 时显示在 State 行下方，不改变 `presentationState`，不改变按钮 `can*`。

**候选设备连接规则**（必须与现有菜单逐字一致，`AppDelegate.swift:667-704`）：

```swift
let connectAllowed = !busy && !recording
func canConnect(candidate: MenuBarDevice) -> Bool {
  connectAllowed && (!paused || candidate.boundAdvertised)
}
var canConnectBoundDevice: Bool { bound && !connected && !recording && !busy }
```

`canConnect` 的 4 组真值表（busy/recording/paused/bound）必须在 XCTest 里覆盖；否则会出现“右键菜单能连、popover 不能连”。

### 2.6 Popover 尺寸、分区与版面

**尺寸**

| 项 | 值 | 说明 |
|---|---|---|
| 宽 | 360 pt 固定（当前实现为 300 pt，见 §3 / visual §7.1） | 固定宽避免内容变化时抖动 |
| 高 | 320–520 pt，内容驱动 | 先 `view.fittingSize`，再 clamp；超过 520 时中段 `ScrollView` |
| 圆角/材质 | 系统 `NSPopover` 默认（不要设已废弃的 `appearance`） | `NSPopover.h:105` 已废弃 |
| 更新时机 | 每次 `state` 变化后 `layoutSubtreeIfNeeded()` → 重算高 → `popover.contentSize = …`（`animates: false`） | 只在“分区显隐”变化时更新，避免每个 snapshot 重排 |

**版面（从上到下）**

```
┌──────────────────────────────────────────────┐ 360
│ Header 44   waveform 16  <deviceName> 13      │
│                          [状态点 7] [mic 82%] │
├──────────────────────────────────────────────┤
│ Device row 32  已连接 · 麦克风 82% · 盒 64%    │
├──────────────────────────────────────────────┤
│ State 40   <stateLabel 11> + <status 11>      │
├──────────────────────────────────────────────┤
│ 错误横幅（可选，最多 4 行 + “在工作台查看”）    │
├──────────────────────────────────────────────┤
│ Transport 48   [ 开始 / 暂停 / 继续 ] [ 结束 ] │
├──────────────────────────────────────────────┤
│ 声场 32        远端 | 衣领 | 贴嘴              │
├──────────────────────────────────────────────┤
│ 连接区（DisclosureGroup，默认收起）32          │
│  未连接：8 个候选行 28 + 扫描/停止扫描          │
│  已连接：断开 / 绑定 / 解绑…（按 can*）         │
├──────────────────────────────────────────────┤
│ Footer 40     打开工作台            ⋯ 全部命令 │
└──────────────────────────────────────────────┘
```

**高度预算**

| 组合 | 估算 |
|---|---|
| 最短（未连接、无错误、连接区收起） | 内容估算 16 + 44 + 32 + 40 + 48 + 32 + 32 + 40 + 间距 ≈ **300**；popover 高度 clamp 到 **320–520** |
| 已连接 + 电量 + 错误 | ≈ **372–404** |
| 连接区展开 8 个候选 | +8×28 + 32 ≈ **+256** → 触顶 520，中段滚动 |
| 录音 + 错误 + 连接区展开 | 触顶 520，Footer 固定 |

> 这与 visual §7.2 的分区与总高一致。**v1 没有计时/电平/最近录音区**，不要为它们预留高度。

**硬约束**

- 不在 popover 里放完整录音库、设置表单、波形编辑器、二级 popover（HIG：既有源码调研）。
- 不自绘波形/电平/进度环：没有数据，且增加 AX 负担。
- 只给“录音/停止”用语义色；电量、声场用中性色。
- 深浅色：全部用系统语义色 + SwiftUI 标准控件；`waveform` 继续 template image（`AppDelegate.swift:221`）。

### 2.7 状态矩阵（一级界面）

`can*` 是唯一的按钮可用性来源；下表只描述“显示什么”，不重新计算能力。

| 状态 | 状态行（stateLabel/status + 电量） | 主按钮 | 次按钮 | 连接区 | 声场 | 备注 |
|---|---|---|---|---|---|---|
| 未连接、未绑定 | “点「连接设备」扫描附近设备”，无电量 | 开始（`canStart`，通常 false） | 无 | 展开：扫描为主 | 可切换 | 扫描按钮是连接区第一行，不做大图标 |
| 未连接、已绑定 | “上次连接”或 `status`，无电量 | 开始（`canStart` 允许 bound 离线） | 无 | “连接 <设备名>” + 扫描 | 可切换 | 离线兜底只在一行，去重规则沿用 `hasBoundCandidate` |
| 扫描中 | “正在扫描附近设备…” | 开始（disabled） | 停止扫描（`canStopScan`） | 展开：候选实时更新 | 可切换 | 候选行显示 RSSI 与“已绑定” |
| 连接中 | `status` 或“正在连接…”，无电量 | 全部 disabled | 无 | 收起 | 可切换 | Header 已显示目标设备名；状态点用 accent 呼吸（120 ms） |
| 已连接空闲 | “已连接，可以开始录音” + 双电量 | 开始（`canStart`） | 无 | 收起：断开/绑定/解绑 | 可切换 | 电量 chip 是文本，不是图形 |
| 录音中 | `status` 或“录音中” + 双电量 | 暂停（`canPause`） | 结束（`canStop`，coral） | 断开 disabled | 可切换 | 状态点红色；`status` 显示「已录 mm:ss」，1 Hz 心跳 |
| 已暂停 | “已暂停，可继续或结束” + 双电量 | 继续（`canResume`） | 结束 | 断开 disabled | 可切换 | |
| 待确认 | “点「开始」会先探测设备状态” + 双电量 | 开始（`canStart`，先探测） | 结束（`canStop`） | 断开 disabled | 可切换 | 状态 label 用 amber |
| 待开始（排队中） | “正在保存上一段…” + `status`“正在保存上一段，将自动开始” | 取消自动开始（`canStop`，`stopRecording`） | 无 | 收起 | 可切换 | 上一段实时传输未收尾，`0x18/82 01` 被挂起；该行**替换**开始行，行数不变；`busy` 时仍走“保存中”分支 |
| 保存中/导出中/同步中/删除中 | busy kind 决定 `stateLabel`：已连接时显示“正在同步/正在导出/正在下载/正在删除/正在保存…”（此时 `status` 为 `null`，不重复操作文案）；离线导出保留“未连接”+ `status`“正在导出…”；主行统一“请稍候” + spinner | 全部 disabled | 无 | 收起 | 可切换 | kind 仅用于文案，不是 `can*` 门禁；`busy` 期间不显示可点的“结束”；stateLabel 取值集合扩大但 25-key 不变 |
| 叠加错误 | 状态行不变 | 按 `can*` | 按 `can*` | 按 `can*` | 可切换 | 错误横幅在 Transport 之上 |

> `canStop` 不等价于“存在可结束的 take”：排队中它只取消挂起的 `0x18/82 01`
> （`RecorderController.stopRecord()` 的早退分支，提示“已取消自动开始”，不写
> `0x18/82 00`，也不删除任何设备文件）。原生侧不新增 JSON 键：`canStop && connected &&
> !recording && !paused && !takeUnknown` 即排队态（`MenuBarPopoverContext.isStartQueued`）。

**按钮映射（与 source-contract 一一对应）**

| 控件 | 绑定 | 动作字面量 |
|---|---|---|
| 主按钮 Start | `canStart` | `startRecording` |
| 主按钮 Pause | `canPause` | `pauseRecording` |
| 主按钮 Resume | `canResume` | `resumeRecording` |
| 次按钮 Stop | `canStop` | `stopRecording` |
| 主按钮 取消自动开始 | `canStop`（排队中，见 2.7） | `stopRecording` |
| 断开 | `connected && canDisconnect` | `disconnectDevice` |
| 绑定 | `connected && !bound && canBind` | `bindDevice` |
| 解绑… | `connected && bound && canUnbind` | `unbindDevice`（先确认） |
| 扫描 | `canScan` | `startScan` |
| 停止扫描 | `canStopScan` | `stopScan` |
| 候选设备 | `canConnect(candidate:)` | `connectDevice(id)` |
| 离线兜底 | `canConnectBoundDevice` | `connectBoundDevice` |
| 声场 | 始终可用 | `setAudioProfile(id)` |
| 打开工作台 | 始终 | 本地方法 `showMainWindow`（不经过通道） |
| 退出 | 始终 | 本地 `NSApp.terminate` |

### 2.8 生命周期：toggle、外点关闭、ESC、焦点

**状态项安装（替换现状）**

1. `statusItem.menu = nil`（`NSStatusItem.menu` 的语义就是“点击显示菜单”，赋了 menu 会接管按钮点击；`NSStatusItem.h:58-60`，仍需 spike 复核）。
2. `button.target = self`；`button.action = #selector(statusItemClicked(_:))`；`button.sendAction(on: [.leftMouseUp, .rightMouseUp])`。
3. 左键：`togglePopover()`；右键：`closePopover(animated: false)` → `showLegacyMenu(anchoredTo: button)`。
4. 展示时 `button.highlight(true)`，关闭时 `highlight(false)`。

**toggle 的竞态处理（必须做，否则“关不掉/闪一下”）**

- `popover.behavior = .transient`（`NSPopover.h:44`：具体哪些交互会关闭**未规定**，不能只依赖它）。
- 本地事件监视器 `NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown])`：
  - 若点击在 popover 窗口内 → 放行；
  - 若点击在状态项按钮窗口内 → 放行给 `sendAction`；
  - 其它本 App 窗口 → `closePopover()`，放行（让主窗口成为 key）。
- `NSPopoverDelegate.popoverShouldClose(_:)`：若 `NSApp.currentEvent` 是状态项按钮上的鼠标按下，返回 `false`，把关闭交给随后的 `statusItemClicked`。
- 兜底：`popoverDidClose` 记录 `lastCloseUptime`（`ProcessInfo.processInfo.systemUptime` 的单调时钟，不受系统时间调整影响）；`statusItemClicked` 读取 `closedRecently`（内部用注入版 `closedRecently(atUptime:)` 做严格比较 `now < lastCloseUptime + 0.2`，正好 0.2 s 视为窗口外），且 popover 刚被 `.transient` 关闭时，本次不再打开（避免“关了又开”）。
- **外壳原型验证必测**：点击已打开 popover 的状态项 → 只关闭一次，不闪烁；点击其它 App → 关闭；点击主窗口 → 关闭且主窗口成为 key。

**锚定守卫**

```swift
guard let button = statusItem.button, button.window != nil else {
  NSLog("[MenuBar] status item has no window; skip popover")
  return
}
popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
```

`showRelativeToRect:ofView:` 在 view 不在窗口时抛 `NSInvalidArgumentException`（`NSPopover.h:171-176`）。菜单栏溢出/刘海遮挡时按钮可能不在窗口里：**不做 showMainWindow 兜底**（太突兀），只记日志并保留右键菜单路径。

**ESC**

1. `PopoverHostingController: NSHostingController<MenuBarRootView>` 覆写 `cancelOperation(_:)` → `popover.performClose(nil)`（走 responder chain，`NSPopover.h:40` 的建议）。
2. SwiftUI 根视图 `.onExitCommand { close() }`（macOS 10.15+）作为兜底。
3. v1 没有文本输入框；若将来加入，ESC 先由输入法/字段消费，需单独设计。

**键盘焦点**

1. show 之前：`NSApp.activate(ignoringOtherApps: true)`。App 是 `.accessory`（`AppDelegate.swift:182`），不主动激活时 popover 窗口可能拿不到 key。
2. show 之后：`popover.contentViewController?.view.window?.makeKey()`。
3. SwiftUI：`@FocusState private var focus: FocusTarget?`，`.onAppear { DispatchQueue.main.async { focus = .primaryAction } }`（当前 macOS 14.0+ 部署目标下可用；`onAppear` 同步设焦点可能太早，用 async 兜底）。
4. Tab 顺序依赖 `NSHostingController` 的默认 key loop：**不要**在根视图加自定义 `onKeyPress` 吞掉 Tab；行级自定义控件必须 `.focusable()`。
5. “全键盘控制”开/关两种状态都要能 Tab 到所有按钮、Space/Return 激活。焦点与辅助功能原型验证必测。
6. Cmd+Q：popover 为 key 时是否仍走 `MainMenu.xib` 的 Quit（`macos/Runner/Base.lproj/MainMenu.xib:61-63`）**未验证**；因此 `⋯ 全部命令` 里必须保留“退出”这一确定路径。

**外点关闭的语义**

- 点其它 App → 关闭；录音继续，不改变任何状态。
- 点本 App 主窗口 → 关闭，主窗口 `makeKeyAndOrderFront`（不额外激活）。
- 点状态项 → toggle。
- 点 popover 内弹出的 `NSMenu`（全部命令）→ 菜单关闭后 popover 保持打开（`NSPopover.h:44` 对“需要时才成为 key 的菜单/面板”有说明，需 spike 复核）。

### 2.9 右键菜单与“全部命令”

- **不再重建菜单**：`LegacyMenuController` 原样搬迁 `setupStatusItem()` 的 17 项、`makeConnectMenu()` 的 8 槽、`makeAudioProfileMenu()` 的 4 项（2026-12-07 起含 `off` / `原声`）；`autoenablesItems = false` 必须在第一次 `addItem` 之前（`AppDelegate.swift:234-236`；测试 `menu_bar_native_source_test.dart:148-189`）。
- **右键/Control-click 分流**：`button.sendAction(on: [.leftMouseUp, .rightMouseUp])` 只覆盖物理右键，**不覆盖 Control-click**。`statusItemClicked` 必须先判断 `NSApp.currentEvent`：
  - `rightMouseUp`，或 `leftMouseUp` 且 `modifierFlags.contains(.control)` → `closePopover(animated: false)` → `showLegacyMenu(anchoredTo: button)`；
  - 其余左键 → `togglePopover()`。
- **右键展示（首选）**：经典路径 `statusItem.menu = legacyMenu; button.performClick(nil); statusItem.menu = nil`。它继承 AppKit 的锚定/高亮/多显示器行为，不依赖手写坐标。
- **右键展示（备选）**：`legacyMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: button)`。不要用 `y: button.bounds.height + 6` 作为唯一锚点；外壳原型验证必须在多显示器/刘海/菜单栏溢出下验证菜单不出屏。
- **popover 的 `⋯ 全部命令`**：把 `legacyMenu` 锚定到 footer 的 `⋯` 按钮（`convert(button.bounds, to: view)`）弹出同一个菜单。菜单内容**冻结**：不把 popover 新功能加进去；它只是“完整命令 + 退出”的稳定出口。
- 菜单与 popover 的双维护是已知成本：右键菜单只做兼容，不再加新功能（既有源码调研）。

### 2.10 辅助功能

| 对象 | 要求 |
|---|---|
| 状态项按钮 | 保留 `setAccessibilityLabel("soundcore Work")`、`setAccessibilityValue(stateLabel)`、`setAccessibilityHelp(toolTip)`（`AppDelegate.swift:764-766`）。**不改 value 的格式**，电量已在 help 里，避免破坏现有测试与播报稳定性 |
| Popover 根 | `.accessibilityIdentifier("menubar.popover")`；分区的标题用真实 `Text`，不用图片代替 |
| 状态行/设备行 | `.accessibilityElement(children: .combine)` + `.accessibilityLabel("设备 <name>，<stateLabel>，麦克风 <n>%")`；无电量时省略该段 |
| Transport | 每个按钮有可见文字（开始/暂停/继续/结束），不需要额外 label；禁用时 `.help("…")` 说明原因 |
| 声场 | `Picker("声场模式", selection:)` + `.pickerStyle(.segmented)`；每个选项有文字 |
| 电量 | 文本 chip（“麦克风 80%”“充电盒 100% 充电中”），不要只画环 |
| 错误横幅 | `.accessibilityLabel("错误：" + error)`；`liveRegion` 等价物在 AppKit 里没有，靠 `NSAccessibility.post` 或让状态行 value 变化触发播报（焦点与辅助功能原型验证） |
| 连接候选 | 每行是一个 Button，label 为“设备名，信号强度，已绑定”；不要用自绘行 |
| 焦点环 | 用系统 `Button`/`Picker` 默认焦点环；不要自绘 |

**验收**：VoiceOver 打开后，不点开 popover 能听到设备名/状态/电量（help）；点开后 Tab 顺序为 主按钮 → 次按钮 → 声场 → 连接区 → 打开工作台 → 全部命令；Reduce Transparency / Increase Contrast 下重看一遍。

### 2.11 主窗口显示/隐藏

- `showMainWindow`：先 `closePopover(animated: false)`，再 `window.makeKeyAndOrderFront(nil)` + `NSApp.activate(ignoringOtherApps: true)`。避免两个窗口争 key。
- 关主窗口仍是 `orderOut`（`MainFlutterWindow.swift:27-29`），不退出（`AppDelegate.swift:22-25`）。
- 可选：监听 `NSWindow.didBecomeKeyNotification`，但**必须过滤 `notification.object === mainWindow`**；popover 自己的窗口在 show 后成为 key 时不能触发关闭。若不实现这个监听，也必须在外壳原型验证中确认“点主窗口关闭 popover”仍由本地事件监视器覆盖。
- 不要遍历 `NSApp.windows` 找主窗口：继续用 `install()` 传入的弱引用（`AppDelegate.swift:143,180`）。
- popover 关闭**不触发**“最后一个窗口关闭”退出；`popoverDidClose` 里不做任何终止动作。

### 2.12 退出握手

现有三态机保持不变（`AppDelegate.swift:34-95`），但 teardown 顺序按 D8 调整为**先 arm 定时器、再清 UI**：

1. `.idle` 分支进入 `.waiting`，先创建 3.0 s 定时器并加入 `.common` / `.modalPanel`（与现有 `AppDelegate.swift:57-64` 一致）；**定时器必须在任何 UI teardown 之前**。
2. 再调用 `MenuBarController.shared.prepareUIForTermination()`（必须是同步、非阻塞）：
   - `popover.animates = false; popover.performClose(nil)`；
   - 移除本地事件监视器；
   - `statusItem.button?.highlight(false)`；
   - 若解绑 sheet 还开着，调用 `popoverWindow?.endSheet(...)` 后立即返回，**不等待**用户响应；退出优先级高于 UI 状态。
3. 然后调用 `prepareForTermination`（`AppDelegate.swift:64`）。
4. 重复 Cmd+Q 落在 `.waiting`，继续 `.terminateLater`，不提前 `.terminateNow`。
5. `finishTermination` 只回复一次（`:79-87`）。
6. Dart 2.6 s 预算不变（`app_shutdown.dart:79`，源码引用）；`handleMenuBarShutdownCall` 永远 resolve `true`。

**测试**：`app_termination_test.dart` 增加两条：
- `.idle` 分支的 `terminationTimer` 创建/加入 runloop 出现在 `prepareUIForTermination` 之前；
- `prepareUIForTermination` 内不出现 `runModal`、不等待动画（`animates = false`），且 `popover.performClose` / `removeMonitor` 都在 `prepareForTermination` 之前。不要改三态机的既有断言。

### 2.13 解绑确认（按入口区分父窗口）

**两个入口，两条确定路径**：

1. **popover 内解绑**：`NSAlert.beginSheetModal(for: popoverWindow)`。sheet 打开期间：
   - `popoverShouldClose` 返回 `false`（不因点外部关闭）；
   - `.transient` 的行为不能依赖，必须由本地事件监视器显式跳过“sheet 打开中”的关闭；
   - `popoverWindow` 为 nil 时不要尝试挂 sheet：先 `closePopover(animated: false)`，退回路径 2。
2. **右键 NSMenu 解绑**：`LegacyMenuController` 在菜单跟踪结束后（`DispatchQueue.main.async`）先 `closePopover(animated: false)`，再用现有 `NSAlert.runModal()`（`AppDelegate.swift:877-905`）。这条路径**允许** `runModal`，因为此时没有 popover 事件跟踪。

```swift
// popover 路径
alert.beginSheetModal(for: popoverWindow) { response in
  guard response == .alertSecondButtonReturn else { return }
  router.invoke(.unbindDevice)
}

// legacy 菜单路径
DispatchQueue.main.async {
  closePopover(animated: false)
  let response = alert.runModal()
  guard response == .alertSecondButtonReturn else { return }
  router.invoke(.unbindDevice)
}
```

- 文案四句、按钮顺序、`取消` 的 ESC keyEquivalent、`解绑` 的 `hasDestructiveAction` 全部保留（`AppDelegate.swift:889-902`）。
- `unbindAlertVisible` 仍参与状态（禁用解绑行）；两个入口都要置位/复位。
- 为什么不用 SwiftUI `.alert`：当前部署目标 macOS 14.0+ 上它可用，但默认按钮与 Return 行为不一定能复刻“Return = 取消”；把破坏性操作的回车默认值改掉是不可接受的。`NSAlert` 的按钮语义是确定的。
- **禁止**在 popover 的事件回调里同步 `runModal`（会阻塞事件跟踪）。`UnbindConfirmation` 与 popover 路径不得出现 `runModal`；legacy 路径允许，source test 只对前者断言。
- 若 sheet 在 popover 窗口上表现异常（动作与退出原型验证），回退为：先关 popover，再 `runModal`，不重新打开。这是**唯一**允许的降级，且必须记录为已知限制。

### 2.14 测试影响

#### 2.14.1 必须更新的原生 source-contract（`test/menu_bar_native_source_test.dart`，19 条）

**前置问题**：该文件在 `main()` 顶部用 `File(...).readAsStringSync()` 读死两个文件（`:13-20`），并在 setup 阶段调用 `slice()`（`:23-33`）。一旦把 `setupStatusItem`/`render` 搬到新文件，`slice()` 会抛 `StateError`，**整个文件在任何 test 之前失败**，不是单条红。

**PR-1 必须先做测试脚手架改造**（不改行为）：

```dart
final nativeFiles = <String, String>{
  'AppDelegate.swift': File('macos/Runner/AppDelegate.swift').readAsStringSync(),
  'MainFlutterWindow.swift': File('macos/Runner/MainFlutterWindow.swift').readAsStringSync(),
  // 后续 PR 逐步加入 MenuBar/*.swift
};
String sliceAny(String start, String end) { /* 在所有文件里找，要求恰好 1 处 */ }
String get nativeAll => nativeFiles.values.join('\n');
```

然后按下表逐条处理：

| # | 测试（当前行） | 处理 | 新锚点/理由 |
|---|---|---|---|
| 1 | snapshot keys（`:49`） | 保留 | `SnapshotKey` 搬到 `MenuBarSnapshotStore.swift`；25/29 数量断言不变 |
| 2 | updateSnapshot 容错（`:81`） | 保留 | 通道名、`call.arguments as? [String: Any]`、`applySnapshot` 仍在协调器/Store |
| 3 | 7 个动作名（`:97`） | **改写** | 动作搬到 `MenuBarActionRouter.swift`；断言 `MenuBarAction` 的 rawValue 集合 + `channel.invokeMethod(action.rawValue, …)`；`connectDevice` 仍断言带 `id` 参数 |
| 4 | 既有 4 方法（`:121`） | **改文件** | 同上；`startRecording/pauseRecording/stopRecording/setAudioProfile/prepareForTermination` 仍在 Router/协调器 |
| 5 | Dart/native 方法一致（`:129`） | 保留 | 只查字面量；`nativeAll` 扫描所有文件 |
| 6 | item 顺序（`:148`） | **改文件** | 菜单构建搬到 `LegacyMenuController.swift`；顺序表保持原样（右键菜单仍是产品契约） |
| 7 | 预快照状态（`:191`） | **改文件** | 同上；`makeDisabledItem("状态：未连接")`、`renderedKey = ""`、四个 `isEnabled=false` |
| 8 | 连接子菜单 8 槽（`:215`） | **改文件** | 同上 |
| 9 | `can*` → 菜单项（`:239`） | **改文件** | 同上；每个 item 恰好赋值一次 |
| 10 | 详情/错误/离线兜底（`:279`） | **改文件** | 同上；`hasBoundCandidate`/`connectAllowed` 语义不变 |
| 11 | 电量行 + 状态栏（`:347`） | **拆分** | 行标题在 LegacyMenu；`button.title`/`font`/`imagePosition`/`toolTip` 在 `MenuBarStatusItemPresenter.swift` |
| 12 | 图标/禁用/AX（`:398`） | **拆分 + 强化** | `statusSymbolName` 在 Presenter；两个中文字面量断言改为“整个 native source set 各恰好 1 次”，位置在 `MenuBarState.swift` |
| 13 | 解绑文案（`:433`） | **改写** | 文案仍在 `UnbindConfirmation.swift`；断言 `beginSheetModal`、`alertSecondButtonReturn`、`hasDestructiveAction`；`UnbindConfirmation` 与 popover 路径无 `runModal`；legacy 菜单路径允许 `runModal`，不要把断言扩到 `LegacyMenuController`。 |
| 14 | 菜单跟踪后弹窗（`:472`） | **改写** | 变成“`MenuBarPopoverController.swift` / `MenuBarRootView.swift` / `UnbindConfirmation.swift` 内不得出现 `runModal`”；`DispatchQueue.main.async` 的约束对 LegacyMenu 的解绑入口保留；新增 legacy 路径的 `runModal` 正向断言。 |
| 15 | 无 `00 01`/强解包（`:487`） | 保留 | 扫描全部 native 文件；`removeAllItems` 仍禁止 |
| 16 | 容错解析（`:501`） | **改文件 + 降价** | 字符串断言搬到 Store；同时新增 XCTest 真值表，source 断言只保留“CFBoolean/finite/8 上限”这几个关键行 |
| 17 | 终止握手（`:549`） | 保留 + 增补 | 增加：timer 创建在 `prepareUIForTermination` 之前；popover teardown 不阻塞、无 `runModal`；`prepareForTermination` 在 teardown 之后。 |
| 18 | 关窗隐藏（`:579`） | 保留 | `MainFlutterWindow` 不动 |
| 19 | showMainWindow（`:593`） | **改写** | 现在在 PopoverController/协调器；断言“先 `performClose` 再 `makeKeyAndOrderFront`” |

**统计**：保留 6 条（1/2/5/15/17/18）；改文件/搬迁 7 条（4/6/7/8/9/10/16）；拆分 2 条（11/12，其中 12 同时强化）；改写 4 条（3/13/14/19）。**不要先删旧断言再补新断言**：先加 XCTest/fixture，再改 source-contract。

#### 2.14.2 可以完全不动

| 文件 | 条数 | 原因 |
|---|---:|---|
| `test/menu_bar_handler_test.dart` | 9 | 纯 Dart 路由 + `lib/main.dart` 源码检查；不加新方法就不变 |
| `test/menu_bar_snapshot_test.dart` | 36 | 只验证 Dart 快照；25 键冻结 |
| `test/menu_bar_auto_transfer_test.dart` | 4 | 只验证 `busy/canStart` 与 25 键 |
| `test/menu_bar_controller_test.dart` | 44 | controller 行为 |
| `test/menu_bar_presenter_test.dart` | 10 | 推送/节流/重试 |
| `test/app_termination_test.dart` | 4 | 只查终止分支；**新增 1 条** popover teardown |

#### 2.14.3 必须新增的 XCTest（`macos/RunnerTests/`）

| 测试文件 | 覆盖 |
|---|---|
| `MenuBarSnapshotStoreTests.swift` | 10 组合并真值：整包非字典、缺键、null 清空、错类型保留、布尔数字拒绝、int 布尔拒绝、NaN/Inf、设备元素非法跳过、>8 截断、主线程 hop |
| `MenuBarStateTests.swift` | 9 个 `presentationState`；`canStart…canStopScan` 真值表；`canConnect(candidate:)` 4 组；`canConnectBoundDevice`；`isTakeStateUnknown`/`isConnecting` |
| `MenuBarFormatterTests.swift` | 电量四态（未知/数值/充电中/断开隐藏）、设备名后缀、tooltip 拼接、`已绑定` |
| `MenuBarActionRouterTests.swift` | 12 个 rawValue；未知动作；无通道 → `showMainWindow` 降级（用协议注入假 channel） |
| `MenuBarLayoutTests.swift` | 分区高度常量之和 ≤ 520；最短高度 ≥ 320（只测常量，不测 UI） |
| `MenuBarFixtureTests.swift`（可选） | 读取与 Dart 共享的 `test/fixtures/menu_bar_snapshot.json`，断言解码结果；路径用 `#filePath` 相对定位，注意 Xcode 运行目录 |

**模块名**：App 的 `PRODUCT_NAME = D3200 Bridge`（`macos/Runner/Configs/AppInfo.xcconfig`），`@testable import` 很可能要写 `D3200_Bridge`。**未在本机验证**；PR-1 第一件事是在 Xcode 里确认 `PRODUCT_MODULE_NAME`/导入名。

**运行方式**：`xcodebuild test -workspace macos/Runner.xcworkspace -scheme Runner -configuration Debug -destination 'platform=macOS'`。本次未运行。

### 2.15 风险、Spike 与回退

| # | 风险 | 概率 | 影响 | 缓解 |
|---|---|---|---|---|
| 1 | `.transient` 与状态项点击竞态 | 高 | 中 | 事件监视器 + `popoverShouldClose` + 时间戳仲裁；外壳原型验证 |
| 2 | ESC/焦点在 `.accessory` App 失效 | 中 | 高 | `NSApp.activate` + `makeKey` + `cancelOperation` + `onExitCommand`；焦点与辅助功能原型验证 |
| 3 | AX 回归 | 中 | 高 | 只用标准控件；AX 清单人工验收 |
| 4 | 合并语义漂移 | 中 | 高 | 原样搬迁 + XCTest 真值表 |
| 5 | 候选连接规则漂移 | 中 | 中 | `canConnect(candidate:)` + 真值表 |
| 6 | 中文文案耦合 | 中 | 中 | 唯一属性 + “恰好 1 次”契约测试；长期扩第 26 键（§5） |
| 7 | 焦点、辅助功能与 popover 尺寸在 macOS 14 / 15 实机上的表现 | 中 | 低 | 固定宽 + 显式 `contentSize`；焦点与辅助功能在 GUI 会话中验证（macOS 14 / 15 实机尚未验证） |
| 8 | popover 内嵌 Flutter 的诱惑 | 低 | **致命** | 评审红线；只允许 `engine:` 构造 |
| 9 | 双 UI 维护 | 高 | 低 | 右键菜单冻结 |
| 10 | 退出时动画未结束 | 低 | 中 | `animates=false` 同步关闭 |
| 11 | 测试重写掩盖回归 | 高 | 中 | 先加 XCTest/fixture，再改 source-contract；逐条对照 §2.14.1 |
| 12 | popover 上 `NSAlert` sheet 异常 / 右键入口无父窗口 | 中 | 中 | 动作与退出原型验证；popover 入口用 sheet；popover 窗口 nil 时先关 popover 走 legacy `runModal`；legacy 入口单独验证 |
| 13 | pbxproj 手改冲突 | 中 | 低 | 一次只加一组文件；Xcode 验证 |

**Spike 计划（2 天，先做再合）**

| Spike | 内容 | 通过标准 |
|---|---|---|
| 外壳原型 | 空 SwiftUI + `NSPopover`，左键开、右键菜单 | 点击 toggle 只发生一次；点其它 App/主窗口关闭；ESC 关闭；主窗口不受影响 |
| 焦点与辅助功能原型 | 3 个按钮 + 1 个分段控件 + 固定 `contentSize` | `NSApp.activate` 后 Tab 可达；FKA 开/关都可操作；VoiceOver 能读按钮/分段；高度 320–520 不抖 |
| 数据原型 | 真实 `updateSnapshot` 驱动 | 5 种状态（未连接/已连接/录音/暂停/待确认）与菜单一致；电量三态一致；错误横幅出现 |
| 动作与退出原型 | 3 个动作 + sheet + Cmd+Q | Dart 日志收到正确方法名；popover 开着退出不卡、不重复回复；Return=取消 |

**决策门**：若焦点与辅助功能原型验证无法在 macOS 14.0+ / 当前目标系统稳定拿到键盘焦点，或 AX 需要大量自绘 → 退回方案 F（保留 NSMenu + 自定义 `NSMenuItem.view` 头部），Store/Router/Presenter 全部复用，只丢 Popover 视图。回退成本约 1 天。

**回滚点**：
- 编译期常量 `MenuBarPresentationMode { case popover, menu }`，默认 `.popover`；改成 `.menu` 时 `statusItem.menu = legacyMenu`、`button.action = nil`，行为完全回到现状。
- 保留 `LegacyMenuController` 到下一个大版本，不删。

---

## 3. B. 多选整理

### 3.1 目标与信息架构

**目标**

1. 两个 Tab 都有**显式、同位置**的“选择”入口；长按、右键、⌘A 为补充，不再是唯一入口。
2. 两端选择模型统一：真实 Checkbox、相同计数、相同失败保留策略、切 Tab 不丢。
3. 批量操作覆盖：本地保存/分享、删除、重命名；设备 Wi-Fi 下载、BLE 逐个下载、删除。
4. 把“破坏性操作的确认”做成可审计的文案：数量、隐藏选择、本地副本、不可恢复。

**信息架构（库页）**

```
LibraryBody
├─ 工具栏（常驻）
│   ├─ Row 1: [搜索] [排序 ▾] [选择]
│   └─ Row 2（仅选择态）: [全选][清空] 已选 N 项 [H 项被搜索隐藏] [保存/下载][重命名][删除][×]
├─ 结果横幅（仅批量结束后）
├─ TabBar（样式化为分段控件，高 36，选中指示器距底 4）：本地 (n) | 设备端 (n)   ← IndexedStack 保活
└─ 列表（RecordingRow，local/device 两种 variant）
```

**为什么把“选择”放最右**

- macOS 工具栏把主操作放右侧；`选择` 是模式入口，不是视图选项。
- 排序是“改变查看方式”的被动控件，放在选择左边更符合层级。
- 两个 Tab 同一位置，形成肌肉记忆。
- 与既有源码调研的“排序图标左边”不同，这是有意的调整；实现时以本文为准。

### 3.2 选择入口与状态机

**入口**

| 入口 | 行为 |
|---|---|
| `选择` 按钮（两个 Tab） | 进入选择态（空选）；按钮变 `完成`（同一个位置） |
| 长按行 | 进入选择态并选中该行；已在选择态 → 切换该行 |
| 右键行 → `选择` | 进入选择态并只选该行 |
| `⌘A` | 进入选择态，选中“当前筛选 ∩ 可选”的全部；替换旧选择 |
| `⌘click` | 进入选择态并切换该行（不打开详情） |
| `⇧click` | 在当前筛选顺序上做区间选择（从锚点到目标，替换旧区间） |
| `Esc` | 退出选择态并清空；若搜索框有焦点，第一次 Esc 先清焦点 |
| `⌘F` | ~~聚焦搜索框（不进入选择态）~~ 已于 2026-12-07 移除，仅保留 `⌘W` 关窗 |
| `⌫` / `Delete` | 有选择时打开删除确认；无选择时不响应 |

**状态机（每个 Tab 独立）**

```
idle
  --(选择 | 长按 | ⌘A | ⌘click | 右键选择)--> selecting
selecting
  --(行点击 | Checkbox | ⌘click | 长按)--> toggle(item)
selecting
  --(全选)--> selecting(filtered ∩ selectable)      // 替换
selecting
  --(清空)--> selecting(empty)                       // 不退出
selecting
  --(完成 | Esc | ×)--> idle(clear)
selecting
  --(批量操作全部成功)--> idle(clear)
selecting
  --(批量操作部分失败)--> selecting(仅失败/未确认项)   // 关键改进
selecting
  --(断连 / 列表被清空)--> idle(clear) + 错误横幅
```

**跨 Tab**

- 本地选择 → controller 的 `localSelecting` + `selectedLocalPaths`；设备保持 `selecting` + `selectedFileIds`。
- 切子 Tab 不改变任何选择；切一级 Tab（Home/Device/Settings）也不改变（`IndexedStack` 保活，`shell.dart:181-184`）。
- 非当前子 Tab 若有选择，在分段控件上显示一个最小宽 16 px 的多选计数徽章（水平 4 pt 胶囊，两位数不裁切；不改变 `本地 (n)` 文案，避免破坏 `find.text` 断言）。
- **不做跨 Tab 批量操作**：两端的 id 空间、操作语义（保存/下载/重命名/删除）不同；一个“跨 Tab 删除”会让确认文案无法说清。跨 Tab 只共享“入口样式”和“计数语义”。

**搜索/排序/滚动**

- 选择跨搜索、跨排序保留（现有行为，测试 `files_screen_library_test.dart:356-406`）。
- 滚动不改变选择；进入/退出选择态不重置滚动位置（`PageStorageKey` 保留）。
- 隐藏选择提示：`已选 N 项` 右侧出现 amber pill `H 项被搜索隐藏`；点击 pill → 清空搜索（让用户看到全部）。tooltip 列出前 5 个文件名 + “等 H 项”。

### 3.3 行与选择控件

**统一 `RecordingRow`（两个 variant）**

| 维度 | local variant | device variant |
|---|---|---|
| 高度 | 72（`minHeight`；标题 1 行 + 元信息 + 1 行预览；2026-12-02 试点由 90/2 行改为 72/1 行） | 56（标题 2 行 + 元信息） |
| 左选择控件 | 18 px `Checkbox` | 18 px `Checkbox`（替换现有 `check_circle` 图标，`files_screen.dart:1855-1861`） |
| 图标 | 24 px `audio_file` / `graphic_eq`（播放中） | 32×32 圆角 10、violet 12% 底、`audiotrack` |
| 标题 | 15/600，1 行 | 15/600，2 行 |
| 元信息 | `时长 · 状态` 12 | `大小 · 已下载` 12 tabular |
| 预览 | 14/1.45，2 行（仅非选择态） | 无 |
| 行尾 | chevron 20（非选择态） | 下载/删除图标，**常显**（无 hover 也可见、可 Tab/Space 操作、可朗读；不得用透明命中区；当前 spinner 在设备行 `files_screen.dart` 内） |
| 选中底 | `accentSoft` + 左侧 2 px accent 条 | 同左 |
| hover | `bgCardHover` | 同左 |
| 焦点 | 2 px accent 40% 外环 | 同左 |
| 锁定 | Checkbox disabled + 右侧 12 px 锁图标 + tooltip `录音保存后再删除` | 同左 |
| key | `recording-row-$path` | `device-recording-row-$fileId` |
| 预览 key | `recording-preview-$path`（保留 `Text` + `maxLines:2`） | — |

**保留的测试契约**

- `recording-preview-$path` 必须是 `Text` 且 `maxLines == 2`（`test/files_screen_test.dart:67-72`）。
- 行 key 不变；tooltip 文案尽量不变（`保存所选`/`下载所选`/`删除所选`/`取消选择`/`在设备上删除`/`通过蓝牙下载`）。
- `Semantics`：Checkbox 自带 checked 语义；行本身 `Semantics(selected: selected, button: true, label: '<title>，<meta>')`，避免读屏重复。

### 3.4 批量操作矩阵

| Tab | 操作 | 前置（UI） | 控制器兜底 | 结果 |
|---|---|---|---|---|
| 本地 | 保存/分享 | 有选择、无 locked、无 `busy` | `prepareLocalSharePaths` 逐项 `_requireFinishedRecording` | 分享成功 → 退出选择；Dismiss → 保留 |
| 本地 | 删除 | 有选择、无 locked、无 `busy` | `deleteLocalExports` 全有或全无预检 | 成功 → 退出；失败 → 保留失败项 |
| 本地 | 重命名… | 有选择、无 locked、无 `busy` | `renameLocalExports` 逐项 `_requireFinishedRecording` | 全部成功 → 退出；部分 → 保留失败项 |
| 设备 | 通过 Wi-Fi 下载 | 有未下载项、`!busy`、`!unknownTake`、无 locked | `beginWifiExport` | 成功 → 退出；失败 → 保留 |
| 设备 | 通过蓝牙逐个下载 | 有未下载项、`canDownloadOverBle`、无 locked | 新 `downloadFilesOverBle` | 全部成功 → 退出；部分 → 保留未完成 |
| 设备 | 删除 | 有选择、`!busy`、`!unknownTake`、无 locked | `deleteSelectedDeviceFilesConfirmed` | 已删项移除；失败项保留选择 + 原因 |
| 设备 | 重命名 | **不提供** | — | — |

**按钮形态（按选择条内容宽切换，测试契约优先）**

- 列表栏通常 320 宽，选择条按 **compact** 处理（内容宽 <480）：
  - 本地：`保存所选`、`重命名…`、`删除所选`、`取消选择` 全部是 `IconButton`（48 命中区 + 原 tooltip）；选中计数与全选/清空在 ≥340 且 `textScale(14)≤18` 时仍是文字，`<340` 或 1.5× 时变 48 `IconButton` + 原 tooltip（与 320×2 测试一致）。
  - 设备：`下载所选` 是 `IconButton`（48 命中区 + tooltip `下载所选`），右侧再放一个 24 宽 `PopupMenuButton`（chevron，菜单项 `通过蓝牙逐个下载…`）；`删除所选`/`取消选择` 同理是 `IconButton`。
- 内容宽 ≥480（选择条跨内容区）才允许文字 primary/danger 按钮或真正的 split button；此时必须新增类型测试，并同步更新 `files_screen_test.dart:22-24,673-674,712-714` 与 `device_single_delete_test.dart:265-276`。
- `通过 Wi-Fi 下载全部` 仍是 `OutlinedButton`（`files_screen_test.dart:117-119`），不改类型；split 只用于“所选下载”，不要动“下载全部”。
- 禁用时 tooltip 说明原因：`录音保存后再删除` / `录音状态待确认，请先结束录音` / `所选已下载` / `正在传输，请稍后` / `请先连接设备`。
- 保留 `recording-selection-toolbar` key 在 Row 2 容器上；`已选 N 项` 的 `Semantics` 保留（`files_screen.dart:554-568`）。

**为什么本地“保存所选”v1 继续用分享面板**

- 现有 `SharePlus` 已经处理多格式 + 文字稿 sidecar；改成“选文件夹 + `saveLocalCopies`”需要新的覆盖策略、sidecar 规则、失败回滚。
- 详情页的“保存录音”已经走文件夹选择（`recording_detail_screen.dart:62-82`），两处语义不一致是已知问题；v1 先在批量里加一个溢出菜单项 `存储到文件夹…`（调用 `saveLocalCopies`），主按钮仍是分享。**列为开放问题**（§5）。

### 3.5 批量重命名（仅本地）

#### 3.5.1 硬约束（来自现有实现）

1. 文件名必须是 `<fileId>_<label><suffix>`，`fileId` 是文件名开头的数字（`export_catalog.dart:14-21,33-47`）。**id 前缀不能丢**，否则 `localPathsByFileId` 重建失败（`recorder_controller.dart:4953-4957`），`hasLocalExportCopy`、已下载标识、自动删除策略全部失效。
2. 后缀保持原样（`.wav` / `.opus` / `.opus.bin`，`export_catalog.dart:23-29`）。
3. 标签：trim 后非空、≤100 字符、不含 `\ / : * ? " < > |` 与控制字符（`export_catalog.dart:40-45`）。
4. 目标已存在 → `同名文件已存在`（`recorder_controller.dart:4890-4892`）。
5. 只改大小写：现有 `targetPath == path` 是大小写敏感比较，在大小写不敏感卷上会被 `exists()` 误判为冲突（实测 `CASE-INSENSITIVE`，既有源码调研）。
6. 单文件 `rename` 是同目录原子操作；元数据迁移在 rename 之后（`recorder_controller.dart:4899-4915`）。**没有跨文件事务**。

#### 3.5.2 交互：逐项编辑 + 模板填充

**取舍**

| 方案 | 优点 | 缺点 | 适用 |
|---|---|---|---|
| 纯逐项编辑 | 每一项都可控；命名异构录音最自然 | N 大时点击多 | N ≤ 5，或名称差异大 |
| 纯模板 + 序号 | 一次输入，批量命名一致 | 会把不相关的录音套上同一模板；无法处理“这一段是会议、那一段是灵感” | 同质批量（导入、连续会议） |
| **逐项编辑 + 模板填充（推荐）** | 模板只填输入框，最终仍逐项预览/校验；兼顾效率与控制 | 多一个模式切换 | 全部场景 |

**决定**：一个 `BatchRenameDialog`，两种模式共享同一份“每项输入框”：

- `逐项编辑`：每行一个 `TextField`，预填当前 label；行尾显示原后缀；实时校验。
- `模板填充`：一个模板输入框 + token 说明 + `应用到全部` 按钮。**模板不直接写盘**，只把结果填进每行输入框，然后回到逐项预览。
- 底部 `重命名 N 个`（仅当所有行有效且无冲突时可点）；`取消`。

**模板 token**

| token | 含义 | 示例 |
|---|---|---|
| `{原名称}` | 当前 label；空则为空串 | `周会` |
| `{序号}` | 1 起始，按“打开对话框时的列表顺序” | `1`, `2` |
| `{序号:02}` | 补零到 2 位（支持 `:03`） | `01` |
| `{日期}` | 从 fileId 的 epoch 秒解析为本地 `yyyy-MM-dd`；无法解析时用文件 mtime | `2026-11-19` |
| `{时间}` | `HHmm`（避免 `:` 非法） | `1032` |

示例：`{日期} 会议 {序号:02}` → `1783917051_2026-11-19 会议 01.wav`。

**为什么序号按“当前列表顺序”**：用户看到的顺序就是编号顺序，不需要再解释“旧→新 / 新→旧”；对话框预览会逐行显示，避免意外。若后续需要“按时间从旧到新”，加一个排序下拉即可，不改核心。

#### 3.5.3 校验、冲突与失败

**校验（预览与提交共用同一函数）**

- 新增 `ExportCatalog.validateLabel(String) -> String?`（返回错误文案或 null）；`renamedFileName` 内部调用它，保证 UI 预览与落盘规则**同一个来源**。
- 错误文案沿用现有：`无法识别录音编号`、`不支持此文件格式`、`请输入文件名`、`文件名不能超过 100 个字符`、`文件名不能包含 \ / : * ? " < > |`。
- 字符数口径：沿用 Dart `String.length`（UTF-16 code units），与现有 100 上限一致；文档注明 emoji 计 2。**不**在本次改成 rune 计数（会改变既有行为与测试）。
- 长度预算：id ≤ 10 位 + `_` + 100 + `.opus.bin`（9）≈ 120 字符；macOS 默认 APFS `NAME_MAX=255`，实测 115 字符/315 字节中文名可创建（既有源码调研）。**注意**：exFAT/网络卷未验证，UI 在 `>100` 时已拒绝。

**冲突**

- 预检：对所有目标名做 `basename.lowercased()` 分组；同组 ≥2 → 全部标红 `与第 N 项重名`；同时检查磁盘上是否已存在（排除源文件自身）。实现上，磁盘存在性检查使用对话框打开时与每次提交后按目录取的名称快照：快照中不存在的名字不再逐个同步 `existsSync`，只对已出现过的名字做 `stat`；最终是否可改仍由 controller 的 no-replace 校验决定。
- **只改大小写**：必须先用 `FileSystemEntity.identical(source.path, targetPath)` 判断目标是否就是源文件。
  - 同一 inode（大小写不敏感卷）：允许大小写变体 rename；
  - 不同 inode（大小写敏感卷）：`Meeting` 与 `meeting` 是两个文件，目标存在时按 `同名文件已存在` 冲突处理，**不得覆盖**；
  - 不允许仅凭 `path.lowercased() == target.lowercased()` 跳过 `exists` 检查。
- **所有 rename 必须 no-replace**：Dart `File.rename` 在目标存在时会先删除目标（SDK `file.dart:281-283`），`target.exists()` → `rename()` 之间存在 TOCTOU。实现用 `File.create(exclusive: true)` 占位 + rename（失败清理占位），或用 macOS `renameatx_np(RENAME_EXCL)` 的 FFI；目标已存在必须返回 `同名文件已存在`，不能静默覆盖。大小写只改的同一 inode 是唯一例外。
- **默认策略：跳过冲突并报告**，不自动加 `(2)`。理由：
  1. 自动后缀是隐藏命名，用户下一次看到文件会困惑；
  2. `(2)` 仍在 label 内，长度/字符校验要再跑一遍；
  3. 模板已经提供 `{序号}`，需要唯一性时用户可自行加。
- 冲突项在对话框里阻止提交（`重命名 N 个` disabled），用户改完再提交；落盘阶段仍可能因并发出现新的冲突 → no-replace 必须让它失败并报告，而不是覆盖。

**失败与回滚**

- 逐项串行；每项：校验 → `_requireFinishedRecording` → 本地变更 guard（D24）→ 冲突复查 → `renameLocalExportCore(persist: false, pruneSelection: false)`。
- 单项失败不影响其它项；失败项保持原路径与原 label。
- **没有全局回滚**。跨文件回滚本身会失败（第二次 rename 可能也失败），并把已迁移的映射再改回去，制造更糟的状态。文档与 UI 都明确“逐项结果”。
- **批量流程必须拆 core**：现有单条 `renameLocalExport` 每项都会 `_replaceExportedPaths(renamedPaths)` + `await _persistTranscripts()`（`recorder_controller.dart:4913-4915`），而 `_replaceExportedPaths` 会清空并重建 `exportedPaths/localPathsByFileId`（`:4930-4957`）。批量如果直接复用单条，第一项就会裁剪选择、后续“失败项保留选择”不可靠。
  - 新增 `renameLocalExportCore(path, label, {bool persist = false, bool pruneSelection = false})`：只做文件 rename + 内存元数据迁移 + 返回新 path/失败原因；
  - 批量开始时快照 `selectedLocalPaths`；逐项调用 core；全部结束后 `_persistTranscripts()` **只调用一次**，再统一 `pruneLocalSelection`（失败项用旧 path 保留）；
  - 单条入口调用 `renameLocalExport` = core + persist + prune，行为与现状一致。
- 文件系统 `rename` 失败时，内存映射尚未改动（`recorder_controller.dart:4899` 之后才迁移），所以单项无需回滚。
- 播放中的项：批量开始前若任一被选中项正在播放/已加载，先 `stopPlayback()` 一次。

**结果模型**

```dart
class BatchRenameOutcome {
  final int renamed;
  final int unchanged;
  final List<({String path, String label, String reason})> failed;
  final List<String> newPaths; // 成功项的新路径，用于重映射选择
}
```

- `unchanged`：新名与旧名完全相同（label 未改）→ 不计入失败，不计入“已重命名”。
- 选择态：全部成功 → 退出选择；部分失败 → 只保留失败项（用旧 path）+ 结果横幅；成功项的新 path 不留在选择里。

#### 3.5.4 设备端：明确不可做

- `lib/protocol/commands.dart`、`lib/ble/`、`lib/wifi/` 中没有任何 rename 帧（既有源码调研）。
- 设备列表标题由 `fileId` 时间戳派生（`protocol/models.dart:365-372`）。
- 控制器没有设备端改名 API；唯一的 `renameLocalExport` 是本地文件。
- 伪重命名（只存本地别名）**不做**：会与“设备端标题=时间”的认知冲突，删除确认、排序、导出都以 fileId 为准；别名表还要跨设备/跨重装维护。
- UI：设备 Tab 的选择工具条**没有** `重命名` 按钮；右键菜单也不出现。若通过键盘触发，no-op + tooltip `设备端录音不支持重命名（名称由设备文件编号生成）`。

### 3.6 安全边界逐项

| 边界 | 检测点 | UI 行为 | Controller 兜底 |
|---|---|---|---|
| `audioLocked` | `recordingView(...).audioLocked`（`recorder_controller.dart:502-517`） | 该行 Checkbox 禁用 + 锁图标；`全选` 跳过；批量按钮在选中集合含 locked 时禁用 | `_requireFinishedRecording` / `deleteLocalExports` 预检 / `deleteSelectedDeviceFilesConfirmed` locked 结果 |
| `deviceTakeMayBeOpen` | 设备 Tab 顶部 amber 横幅 | 所有设备批量下载/删除禁用；**允许进入选择**（非破坏性，测试 `files_screen_test.dart:666-674`） | `downloadFileOverBle` / 批量删除开头拒绝 |
| 未绑定暂停 take | controller `_hasUnboundPausedTake`（`recorder_controller.dart:401-407`） | UI 的 `selectedLocked` 只看 `audioLocked`，会漏；**修复**：新增 `bool canDeleteDeviceFile(int)` / `canSelectDeviceFile(int)`，UI 直接复用 | 控制器始终拒绝 |
| 无本地副本 | `hasLocalExportCopy`（`recorder_controller.dart:6190-6203`） | 设备批量删除确认显示 “M 个尚未保存到本地”；单条已有 | 不涉及（删除本来就允许，只是提示） |
| 仅 `.opus.bin` | `hasLocalExportCopy` 判 false；`unexportedFiles` 判 false（矛盾） | **统一**：把 `unexportedFiles`/`selectedUnexportedFiles` 改为 `!hasLocalExportCopy(id)`；`下载全部` 与单行下载一致 | 下载落盘后 `_replaceExportedPaths` 重建映射 |
| 删除确认（本地） | N、隐藏数、sidecar、同 id 其它格式 | `将永久删除所选的 N 个本地录音，以及对应的文字稿/说话人姓名/翻译；同一录音的 .wav/.opus/.ogg/.opus.bin 副本会一并删除。` + 隐藏提示 | 全有或全无预检 |
| 删除确认（设备） | N、无副本 M、本地副本 K、隐藏数 | `将永久删除设备上的 N 个录音；其中 M 个尚未保存到本地，删除后无法恢复；本地已保存的 K 个不受影响。` + 隐藏提示 + 不可撤销 | ACK + 一次全新清单确认 |
| ACK 未确认 | `DeviceDeleteOutcome.failure`（`device_delete_outcome.dart:5-12`） | 结果按原因分组：`locked` → 先结束录音；`notConfirmed`/`ackRejected` → 可重试；`disconnected`/`notConnected` → 先重连；`busy` → 稍后 | 只有清单中不存在的 id 才算删除 |
| 删除时正在播放 | `playingPath`/`playingFileId` | 无额外提示 | `deleteLocalExports` 内部 `stopPlayback()` |
| 重命名时正在播放 | 同上 | 无额外提示 | 批量开始前 `stopPlayback()` |
| 跨 Tab 选择 | 两个独立集合 | 不提供跨 Tab 操作；非当前 Tab 显示计数圆点 | — |
| 搜索隐藏选择 | `selected ∖ filtered` | 工具栏 amber pill + 确认框一行 | — |
| 直播录音期间批量设备操作 | `recording` / `paused` / `finalizing` / `busy` 任一为真 | **禁用**（新增批量入口的保守策略） | 批量 API 开头拒绝 |
| 自动传输 / 导出 / BLE 下载中 | `autoTransferActive` / `isExporting` / `isWifiExportSession` / `activeBleDownloadFileId` | 批量按钮全禁用；`busy` 计算已在 `files_screen.dart:90-98` | **不能只靠 UI**：`deleteLocalExports` / `renameLocalExports` 开头调用共享 guard（D24）；`refreshLocalFiles` 已有 `isExporting` 早退（`recorder_controller.dart:3799-3805`） |
| 设备删除部分失败 | `deleteSelectedDeviceFilesConfirmed` 当前无条件 `selectedFileIds.clear()` + `selecting = false`（`recorder_controller.dart:5828-5829`） | 失败项保留选择 + 结果横幅 | 改为只移除已确认删除的 id；失败/未确认项保留；全部成功才退出选择 |
| 列表刷新导致选择失效 | `files` / `exportedPaths` 替换 | 无感移除；计数更新 | 新增 `pruneSelection` / `pruneLocalSelection`；不要每项 rename 都 prune |

**选择态与 build**：删除 `files_screen.dart:335-337` 在 build 里 `_selected.removeWhere(...)` 的写法。改到 controller 的 `_replaceExportedPaths` / `files` 替换点，或 `didUpdateWidget`；绝不能在 build 里改状态（未来加 `setState` 会直接抛错）。

### 3.7 进度与结果反馈

**进度**

- 批量开始时，Row 2 的按钮区替换为：`正在删除 2/5…` + 3 px `LinearProgressIndicator` + （仅 BLE 下载）`停止` 按钮。
- 单项进度已有：`deletingDeviceFileIds`（逐行 spinner，`files_screen.dart:917`）、`downloadingFileId`（单行 spinner，`files_screen.dart:1904-1916`）、`statusMessage`（`正在删除 i/n…`，`recorder_controller.dart:5715`）。
- 新增一个轻量 `BatchProgress { kind, index, total, label, canCancel }` 供工具栏读取；不要用一个布尔猜。
- BLE 下载的 `停止` 只在两项之间生效（当前项的 pull 不可中断）；删除不提供取消（写已发出，取消会产生“写了但没确认”的歧义）。

**结果**

- 用列表上方的 `BatchResultBanner`（`InlineBanner` 的变体），不只 SnackBar：
  - 本地删除：`已删除 3 个；2 个失败。` + `查看失败项` + `重试`。
  - 本地重命名：`已重命名 4 个；1 个未修改；2 个失败。` + `查看失败项` + `重试失败项`。
  - 设备删除：`已删除 2 个；1 个未确认，设备端仍保留；1 个正在录音，未删除。` + `重试未确认` + `查看失败项`。
  - 设备下载：`已下载 3 个；1 个连接中断，未完成。` + `重试未完成`。
- 结果横幅保留到用户关闭或下一次批量操作；不自动消失（破坏性操作的结果需要可回看）。
- 失败项的 tooltip/展开行显示 `DeviceDeleteFailure` 的中文映射（见 §3.6）。

**错误恢复**

- 断连：停止批处理，保留已完成项，结果横幅提示重连；重连后 `重试未完成` 只针对未完成项。
- 刷新：批量结束后调用 `refreshDeviceFiles` / `refreshLocalFiles`；设备删除以清单为准，不乐观删行。
- 重试：只重试“可重试”的原因（`notConfirmed`、`ackRejected`、BLE 中断）；`locked` 引导去结束录音；`notConnected` 引导去连接。

### 3.8 测试清单

**必须新增**

| 文件 | 用例 |
|---|---|
| `test/files_selection_state_test.dart` | 选择集合随 `files` 替换裁剪；库存为空自动退出；`clearSelection` 后 `selecting` 仍 true 的语义；删除死代码 `selectAllFiles` |
| `test/files_screen_selection_test.dart` | 两个 Tab 的 `选择` 按钮进入/退出；与长按等价；本地选 3 → 切设备 → 切回仍在；`⌘A`/`Esc`/`⌘click`/`⇧click`（macOS 平台）；隐藏选择 pill |
| `test/batch_rename_test.dart` | 保留 id/后缀；只改大小写；冲突；非法字符；空；100 字符；部分失败；元数据（文字稿/别名/时长/`localPathsByFileId`）迁移；暂停/直播拒绝；成功后选择态 |
| `test/files_screen_batch_download_test.dart` | Wi-Fi 只下未下载项；已下载跳过；仅 `.opus.bin` 时“下载全部”可用；BLE 逐个下载顺序/进度/停止/断连 |
| `test/device_batch_delete_ui_test.dart` | 确认文案含副本统计；`locked`/`notConfirmed` 分组；失败项保留选择；重试只针对未确认 |
| `test/library_shortcuts_test.dart`（树中不存在，属历史设计目标） | ~~`⌘F` 聚焦搜索~~（`⌘F` 已于 2026-12-07 移除）；`⌘A` 全选当前筛选；`Esc` 退出；`⌫` 打开确认 |

**必须更新**

| 文件 | 原因 |
|---|---|
| `test/files_screen_test.dart` | 行高改为 `minHeight`；选择条类型/位置/tooltip；`通过 Wi-Fi 下载全部` 保持 `OutlinedButton`；`find.byType(TabBar)` 必须仍为 1 |
| `test/files_screen_library_test.dart` | 设备行 `Icons.circle_outlined` 改为 `Checkbox`/`Semantics(checked:)`；删除确认文案新增副本/隐藏统计；`已选 N 项` 旁的 pill |
| `test/device_single_delete_test.dart` | 若 `selectedFileIds` 私有化，测试里直接 `add` 的写法要改成 `selectFiles`/`selectOnly`（`device_single_delete_test.dart:256-258`）；选择条 IconButton 断言保持 |
| `test/recorder_controller_test.dart` | **不改 Settings 标题断言**；Settings 标题用「偏好设置」，`find.text('设置') findsNothing` 继续通过。其余保持 |
| `test/ui_shell_test.dart` | 若 Shell 的底栏/导航结构变化；保留 key 的情况下改动应很小；320×2 活动条几何保持 |
| `test/paused_take_lock_test.dart` / `delete_transfer_race_test.dart` | 新增批量入口必须同样被拒；补断言，不改既有不变量 |
| 新增 `test/rename_no_overwrite_test.dart` | 目标存在必须失败；大小写敏感卷不同大小写目标不覆盖；并发冲突不静默覆盖 |
| 新增 `test/workbench_three_pane_test.dart` | 1180/900 三栏、默认选中最近一条、点击行更新详情、不自动播放、窄窗 push |
| 新增 `test/workbench_layout_heights_test.dart` | 行高 72/56（2026-12-02 试点由 90 改为 72）、B1 live hero 88、B2 hero 208、popover 分区常量之和 ≤520 |

**可直接复用（不要动）**

`device_delete_confirmation_test.dart`（ACK/清单/断连/部分成功）、`trusted_delete_adversarial_test.dart`（等待器/并发/选择态）、`export_catalog_test.dart`（改名规则）、`transcript_speaker_controller_test.dart`（元数据迁移）、`recording_processing_test.dart`（活动录音禁止改名/分享/删除）。

---

## 4. C. 实施拆分

> 原则：每个阶段独立可合并、可回滚；**阶段 4 必须串行在阶段 2 之后**（它会改阶段 2 拆出来的 `local_tab.dart` / `device_tab.dart`）。阶段 3 与阶段 2 文件不重叠，可并行，但建议按 1→2→3 的顺序评审，避免同时改 `MainFlutterWindow.swift` 与菜单栏安装。

### 4.1 阶段 1：Design tokens + 响应式 Shell + 窗口尺寸

**目标**：不改任何页面内容与文案，只建立 token、导航骨架和真实窗口尺寸；现有测试在旧视口下仍绿。

**文件级改动**

| 文件 | 动作 | 内容 |
|---|---|---|
| `lib/theme/app_tokens.dart` | 新增 | `AppSpacing`(**2/4/8/12/16/24/32**，禁止 5/6/10/14/18/20/28)、`AppRadius`(**4/6/10/12/999**)、`AppType`(pageTitle 22/28、section 15/20、rowTitle 13/18 600、body 13/19、secondary 12/16、meta 11/14、overline 11/14 600、transcript 18/29、timer 28/32、display 26/32、button 13/18)、`AppMotion`(80/120/160ms easeOut)、`AppOpacity`、`AppBreakpoints`(**1120 / 900**；组件级 `selectionBarText 480`)、`AppLayout`(sidebar 200、rail 64、list 320、detail min 480、content max 720) |
| `lib/theme/app_theme.dart` | 修改 | 接入 `cardTheme`/`inputDecorationTheme`/`filledButtonTheme`/`outlinedButtonTheme`/`textButtonTheme`/`iconButtonTheme`/`segmentedButtonTheme`/`switchTheme`/`scrollbarTheme`/`tooltipTheme`；颜色改为 §4.1.1 的 B1 语义对；`dark` 继续保持 light（明确文档化） |
| `lib/ui/navigation/app_sidebar.dart` | 新增 | 200 pt 侧栏：顶部设备状态、导航项 32（图标 18 + 文字 13 + 计数 11）、底部设备卡 56；keys `app-sidebar`、`nav-home`/`nav-device`/`nav-settings` |
| `lib/ui/navigation/app_navigation_rail.dart` | 新增 | **64 pt** rail：icon 20 + label 11；选中 3 px accent 左条 + `accentSoft` 底；keys `app-navigation-rail` 与同名导航 key |
| `lib/ui/navigation/app_bottom_nav.dart` | 新增 | 从 `shell.dart` 抽出 `_NavBar`；**保持** `bottom-navigation-bar` 是 `Container` + `BoxDecoration` 有 border、`borderRadius == null`（`test/widget_test.dart:12-20`） |
| `lib/ui/shell.dart` | 修改 | `LayoutBuilder` 选 **sidebar ≥1120 / rail 900–1119 / bottom <900**；`IndexedStack` 保留；`active-tab-indicator` 保留；内容最大宽 **720** 居中（详情文字稿），列表栏固定 320 |
| `lib/ui/widgets/app_page_scaffold.dart` | 新增 | 统一页面背景/安全区/标题；替代 `GradientScaffold` 的散落用法（保留旧类作为薄包装，避免一次性改所有页面） |
| `macos/Runner/MainFlutterWindow.swift` | 修改 | 最小 **720×560**；无条件先 `setContentSize(1180×760)` 作为默认尺寸，再读 `NSWindow Frame soundcore.workbench.b1` 判断是否首启（`setFrameAutosaveName` 在从未保存时也返回成功，不能作为依据），随后注册 `setFrameAutosaveName("soundcore.workbench.b1")`（有保存的 frame 时 AppKit 在这里恢复），仅当没有保存的 frame 时才 `center()`（判断逻辑在 `WindowPreferences.swift` 的 `WorkbenchWindowFramePolicy`） |
| `test/layout_breakpoints_test.dart` | 新增 | 1180×760、900×600、720×560、520×720、760×560×2.0 下 Shell 构建无溢出；sidebar/rail/bottom 切换 |
| `test/navigation_test.dart` | 新增 | 390 用 bottom；1024 用 rail；1180 用 sidebar；key 不变 |
| `test/workbench_layout_heights_test.dart` | 新增 | 行 72/56、B1 live hero 88、B2 hero 208、popover 分区常量之和 ≤520（只测常量，不测 UI） |

**4.1.1 Token 取值（B1 唯一真源；与 visual §4.2 同值）**

| token | 值 | 用途 | 对比度 |
|---|---|---|---|
| `textPrimary` | `#1A1B18` | 主文字 | 17.30 on white |
| `textSecondary` | `#565A52` | 13 px 正文 | 7.05 / 5.87 on sidebar |
| `textMuted` | `#64685F` | 11–12 px 辅助文字 | 5.70 / 5.46 on `bgList` / 4.74 on `bgSidebar` |
| `iconMuted` | `#928D80` | 非文字图标/chevron | 3.01 on `bgWindow` / 3.17 on `bgList`（≥3.0） |
| `accent` | `#1A6E76` | 焦点环、选中条、播放头、链接/主色文字 | 5.94（**可作 13 px 文字**） |
| `accentHover` | `#135A61` | 主按钮 hover/按下 | 更深一档 |
| `accentSoft` | `#E2F0EF` | 选中行底、chip | `accent` 在其上 5.07 |
| `record` | `#C43C3F` | 录音圆点/填充 | 5.17；白图标 5.17 |
| `success` | `#2C7355` | 成功文字/图形 | 5.69 |
| `warning` | `#8F5A12` | 警告文字/图形 | 5.77 |
| `danger` | `#B03338` | 危险/错误文字 | 6.22 |
| `live` | `#169B9B` | 实时波形/电平 | 3.39（仅图形 ≥3.0） |
| `waveIdle` | `#928D80` | 未播放波形 | 3.17（列表底） |
| `bg` | `#F6F4EF` | 窗口底 | — |
| `bgSidebar` | `#EDEAE3` | 侧栏/rail 底 | `textMuted` 4.74 |
| `bgCard` | `#FFFFFF` | 详情/输入/popover 内容 | `textPrimary` 17.30 |
| `bgHover` | `#F0EEE7` | 行/菜单 hover | 与列表底差约 4% |
| `border` | `#E2DED4` | 1px 分隔 | 装饰性 1.22（不承担信息） |
| `borderStrong` | `#CFC9BC` | 强分隔/波形网格 | 装饰性 1.65 |
| `borderInput` | `#928D80` | 输入/分段描边 | 3.01（窗口）/3.17（列表） |
| `focus` | `#1A6E76` | 2px 焦点环 | 5.94 / 侧栏 4.94 |
| `hero` / `onHero` / `onHeroMuted` | `#15565C` / `#F5FAF9` / `#C3DAD8` | B1 live hero | 7.91 / 5.70 |

> 旧符号 `accentFill` / `accentText` / `mintText` / `amberText` / `coralText` 不再需要独立的“文字专用深色”：B1 的 `accent`、`success`、`warning`、`danger` 已经 ≥4.5。为减少 100+ 引用点，保留这些符号作为别名（指向新值），不要删除。§0.2 的 `#3B7CFF` / `#666D7B` 等是旧稿计算，已被本表取代。

**测试**

- `flutter analyze` 0 error / 0 warning（现有 24 info 里 23 条 `material.dart` deprecated 属工具链噪音，不新增）。
- `flutter test test/widget_test.dart test/ui_shell_test.dart test/layout_breakpoints_test.dart test/navigation_test.dart`。
- 现有基线：既有测试记录的 55 + 65 条通过；本次只重跑了其中的 70 条（§0.2），阶段 1 不得引入新的失败。

**风险**

- `widget_test.dart` 把 `bottom-navigation-bar` 的形状钉死；**不要**改成浮动圆角 dock。保持全宽 `Container` + 顶部 1 px border。
- 1024 宽下若某些测试直接 pump 整个 Shell 并期待 bottom nav，会因 ≥900 变 rail 而红。现有 grep 显示只有 `device_screen_test` 用 1024 且只 pump `DeviceScreen`；`widget_test` 默认 800 → bottom；风险可控（`grep -rn "bottom-navigation-bar" test/` 仅 `widget_test.dart:14`）。
- `setFrameAutosaveName` 与 `center()` 的顺序：`setFrameAutosaveName` 在从未保存过时也返回成功，不能用来判断首启；代码先无条件 `setContentSize(1180×760)`（默认尺寸）并设最小 720×560，再读 `NSWindow Frame soundcore.workbench.b1`（`WorkbenchWindowFramePolicy.savedFrame`），随后注册 autosave（有保存的 frame 时 AppKit 在此恢复），仅当不存在保存的 frame 时才 `center()`；若每次启动都 `center()`，会覆盖用户上次的位置。

**回滚点**：阶段 1 单独一个 merge commit；窗口尺寸是 3 行改动，可单独 revert；rail 与 bottom 的切换逻辑在一个 `if` 里，可临时固定为 bottom。

### 4.2 阶段 2：Home/录音库 + Device + Settings + Detail

**目标**：换结构/视觉，不改变录音、删除、导出、选择的行为契约。所有破坏性逻辑继续调用现有 controller 方法。

**文件级改动**

| 文件 | 动作 | 内容 |
|---|---|---|
| `lib/ui/screens/home_screen.dart` | 修改 | `WorkbenchHeader`（页面标题“录音库”22 + 设备名/状态 12 + 电量 + 主录音按钮 + 扫描次级）+ `LibraryBody`；保留 `_subtitle` 的优先级逻辑（`home_screen.dart:74-101`） |
| `lib/ui/home/workbench_header.dart` | 新增 | 头部组件；主按钮复用 `RecordControl`；扫描降到 icon/text 次级 |
| `lib/ui/screens/files_screen.dart` | **拆分（保留 barrel）** | `lib/ui/library/files_body.dart`、`library_toolbar.dart`、`local_tab.dart`、`device_tab.dart`、`recording_row.dart`、`storage_strip.dart`、`library_states.dart`、`export_banner.dart`、`wifi_export_sheet.dart`、`selection_bar.dart`；`files_screen.dart` 继续 `export` `FilesBody`，`home_screen.dart:10` 与 `files_screen_test.dart:9` 不改 import |
| `lib/ui/library/files_body.dart` | 新增 | `FilesBody` 增加可选 `ValueChanged<RecordingReference>? onSelect`；为 null 时仍走 `RecordingNavigation.open` push（独立测试不变），非 null 时回调 Shell |
| `lib/ui/shell.dart` | 修改 | `WorkbenchShell`：`selectedReference`、三栏组合（sidebar/rail + list pane + detail pane）、`RecordingDetailScreen(embedded: true)`；窄窗保持 route push；`IndexedStack` 保留；`BottomDock` 最多一条（live 或 compact player），详情页隐藏 dock，删除“活动条 + 播放器 + 导航”三层叠加 |
| `lib/ui/widgets/section_group.dart` | 新增 | 合并 `_DeviceSection`（`device_screen.dart:516-537`）与 `_SettingsGroup`（`settings_screen.dart:96-113`）；保持“底边框 + 上下 padding”的扁平形态，**不包 SurfaceCard** |
| `lib/ui/screens/device_screen.dart` | 拆分 | `lib/ui/device/device_battery_card.dart`、`device_actions.dart`、`device_info_list.dart`、`device_offline_view.dart`；`_DeviceInfoRow` 与 `InfoRow` 二选一（建议 `InfoRow` 的右对齐 + tabular，`widgets.dart:449-487`） |
| `lib/ui/screens/settings_screen.dart` | 修改 | 加页面标题 **“偏好设置”** 22 + `SectionGroup`；保留现有 3 组（传输/录音声场/录音保留）+ 音频链路组（7 行状态 + 「设为默认输入」按钮 + 「防止蓝牙耳机抢走麦克风」开关）+ 诊断组（桥接日志、空闲时暂停回读监听、试音自检、导出诊断包…、打开隔离目录、重新校验并删除设备副本）+ 新增「提醒」分组（`settings-notifications-group`，总开关 + 五类分类 + 提示音共 7 个开关，位于「启动与窗口」之前）；传输组新增「导出时自动连接设备热点」（仅能力可用时显示）；`Switch.adaptive` 改成显式 `Switch`（测试与真机一致）；**不要写“设置”** |
| `lib/ui/screens/recording_detail_screen.dart` | 拆分（保留 barrel） | `lib/ui/detail/recording_reader.dart`、`detail_app_bar.dart`、`take_controls.dart`、`device_download.dart`、`name_dialog.dart`；增加 `RecordingDetailScreen({..., bool embedded = false})`；`recording_detail_screen.dart` 继续 `export` `RecordingTextReader`（`recording_detail_test.dart:9,149-153` 不改 import） |
| `lib/ui/widgets/inline_player.dart` | 修改 | 改为 `TransportBar(full)` 的薄包装；**保留 `InlinePlayer` 类名**（`recording_detail_test.dart:124-127` 断言类型） |
| `lib/ui/widgets/scan_sheet.dart` / `connect_onboarding.dart` | 微调 | 只换 token；macOS 上从底部滑出改为居中 sheet（阶段 2 末，可选） |
| `test/*` | 修改 | 精确文案、tooltip、`SurfaceCard findsNothing` 保持；新增真实视口测试 |

**具体约束**

1. **库页两个子 Tab 改用 `TabBar`（样式化为分段控件，高 `AppLayout.tabBarHeight` = 36）+ `IndexedStack`，移除 `TabBarView`**。理由：
   - 消除 `PageView` 卸载导致本地选择/滚动丢失的结构性风险（既有源码调研的静态推断）；
   - macOS 不需要横向滑动手势；
   - 文案仍是 `本地 (n)` / `设备端 (n)`，`find.text` 兼容；
   - **必须保留 `TabBar` 类型**：`files_screen_test.dart:858,869` 两次断言 `find.byType(TabBar) findsOneWidget`。只换掉 `TabBarView`，不要连 `TabBar` 一起删。
   - 搜索框最小高 `AppLayout.searchFieldMinHeight` = 34、内容上下 `AppLayout.searchFieldVerticalPadding` = 6、字号 13；多选计数徽章最小宽 `AppLayout.selectionBadgeMinWidth` = 16（胶囊，两位数不裁切）。
   - **宽屏三栏与窄屏单列共用同一个 `FilesBody` 元素**：`Home` 持有稳定 `GlobalKey`，外层保留 `ValueKey('files')` 作为 find 挂载点；跨 900 pt 断点重建会丢失标签页、本地/设备搜索词、排序与多选。
2. **库页/Device/Settings 继续扁平**：不要给行/设置组包 `SurfaceCard`，三处 `expect(find.byType(SurfaceCard), findsNothing)` 保持不变（`test/files_screen_test.dart:72`、`test/recorder_controller_test.dart:166,197`）。
3. **Detail 的 `InlinePlayer` 类型保留**；播放器核心抽到 `TransportBar`，`InlinePlayer` 只做参数转发。
4. **Home 的 live 自动 push 详情**：阶段 2 保留（`shell.dart:78-86`），但在 `localSelecting || selecting || 搜索框有焦点` 时抑制；后两个条件在阶段 4 接入，阶段 2 先留 hook。**宽/中窗 live 不 push**：详情栏内联更新。
5. **Settings 标题固定“偏好设置”**：`test/recorder_controller_test.dart:121` 的 `find.text('设置') findsNothing` **不改**；页面内也不得出现独立的“设置”二字。
6. 底部 padding 统一：Device 的 100（`device_screen.dart:113`）改为 24（与 Settings 一致），因为导航在 body 之外。
7. **三栏契约（三栏布局，最高风险项）**：
   - `Shell` 持有 `selectedReference`；默认最近一条本地录音；只预览不自动播放；
   - `FilesBody(onSelect:)` 为 null 时走 push（独立测试 1024/393 不变）；
   - `RecordingDetailScreen(embedded: true)` 隐藏返回与 AppBar，使用 66 pt（1×：上 12 + 48 命中区 + 下 6，`detailHeaderBottomGap=6`）pane header，底部仍 `InlinePlayer`；
   - 选择态下 checkbox/行点击不改变 `selectedReference`；
   - 删除/重命名后按 path 重新定位，找不到回退最近一条或空态；
   - **若三栏布局验证失败**：回退为「两栏 + push 详情」，删除 visual §12.2 的三栏验收，并在合并说明里记录；不要同时保留两套行为。

**测试**

- `flutter analyze`。
- `flutter test test/ui_shell_test.dart test/files_screen_test.dart test/files_screen_library_test.dart test/device_screen_test.dart test/device_single_delete_test.dart test/recorder_controller_test.dart test/recording_detail_test.dart test/connect_onboarding_test.dart test/storage_summary_test.dart`。
- 新增：`test/layout_breakpoints_test.dart` 覆盖 **1180×760、900×600、720×560、520×720**、720×560×2.0；Settings 首次加入 720×560×2.0。
- 基线：既有测试记录的 55 + 65 通过（本次未重跑整套）；阶段 2 只允许“因设计变更同步更新”的失败，不允许行为回归。

**风险**

- **最高**：`files_screen.dart` 2233 行拆分 + 20/17 条测试依赖 key/文案。缓解：先纯搬迁（不改行为）合并一次，再改视觉；每次只拆一个 Tab。
- `TabBarView` → `IndexedStack` 会改变 `TabController` 生命周期；测试里若直接拿 `TabController` 需调整。grep 显示测试主要 tap 文本，风险低。
- Home 加标题/主按钮会改变首屏高度预算；**720×560** 下必须仍能看到列表至少 3 行。
- Detail 播放器与 Shell 播放器的状态同步：只保留一个 controller 状态源，`TransportBar` 不持有播放状态。

**回滚点**：阶段 2 按屏拆成 4 个 merge（Home/Library、Device、Settings、Detail）；任一屏可单独 revert。库页拆分先以“纯搬迁”提交，回滚不影响行为。

### 4.3 阶段 3：Menu Bar NSPopover

**目标**：左键 popover、右键菜单；25 键冻结；交互/AX/退出达标。

**文件级改动**：见 §2.3。另加：

| 文件 | 动作 |
|---|---|
| `macos/Runner.xcodeproj/project.pbxproj` | 阶段 3 已落地：新文件已加入 Runner Sources / RunnerTests Sources；当前部署目标 macOS 14.0、`ARCHS = arm64` |
| `macos/RunnerTests/*.swift` | 新增 5 个测试文件 |
| `test/menu_bar_native_source_test.dart` | 多文件 source set + §2.14.1 的逐条改写 |
| `test/app_termination_test.dart` | 增补 popover teardown |
| `docs/ui/design-technical-spec.md` | 本文 |

**实施顺序（PR 级）**

1. **PR-1（纯重构，无行为变化）**：测试脚手架多文件化；拆 Store/State/Formatter/Router/StatusItemPresenter/LegacyMenu；**保留 `MenuBarController` 作为协调器**（install/channel/mainWindow/snapshot 应用/termination）；保留 NSMenu；跑通 19 + 9 + 94 条。
2. **PR-2（popover 外壳）**：`MenuBarPopoverController` + 静态 SwiftUI 视图；左键 popover、右键/Control-click 菜单；不接数据；完成外壳与焦点及辅助功能原型验证。
3. **PR-3（数据与动作）**：接 Store 与 12 个动作；按 §2.6/§2.7 排版；接解绑 sheet（popover 入口，后来删除）与 legacy `runModal`（右键入口）；完成数据与动作及退出原型验证。
4. **PR-4（收尾）**：AX、FKA、深浅色、多显示器、休眠唤醒、退出；更新验收记录。

**测试**

- `swiftc -parse macos/Runner/AppDelegate.swift macos/Runner/MainFlutterWindow.swift macos/Runner/MenuBar/*.swift`（只证语法，不证类型/链接）。
- `flutter test test/menu_bar_native_source_test.dart test/menu_bar_handler_test.dart test/app_termination_test.dart`。
- `xcodebuild test -workspace macos/Runner.xcworkspace -scheme Runner -configuration Debug -destination 'platform=macOS'`。
- 手工：§2.8–§2.12 的场景。

**风险 / 回滚**：见 §2.15。回滚 = `MenuBarPresentationMode.menu`。

### 4.4 阶段 4：多选整理（串行）

**目标**：显式入口、统一选择模型、批量保存/下载/删除/重命名、安全文案与结果反馈。

**文件级改动**

| 文件 | 动作 | 内容 |
|---|---|---|
| `lib/state/recorder_controller.dart` | 修改 | ① `localSelecting`/`selectedLocalPaths` + 只读视图 + `pruneLocalSelection`；② `selectedFileIds` 私有化 + `pruneSelection`；③ `selecting` 在库存为空时退出；④ `canSelectDeviceFile`/`canDeleteDeviceFile`；⑤ `renameLocalExports` + `renameLocalExportCore(persist:false, pruneSelection:false)`（逐项结果、一次持久化）；⑥ `downloadFilesOverBle`（串行、可停止、逐项结果）；⑦ `unexportedFiles` 改用 `hasLocalExportCopy`；⑧ 批量删除后只移除已删项、保留失败项（改 `deleteSelectedDeviceFilesConfirmed` 的 `selectedFileIds.clear()`）；⑨ `BatchProgress`；⑩ 本地变更 guard（`isExporting`/`isWifiExportSession`/`autoTransferActive`/`activeBleDownloadFileId`） |
| `lib/state/export_catalog.dart` | 修改 | `validateLabel` 抽出；`renamedFileName` 调用它；大小写只改的同一文件判定 |
| `lib/ui/library/library_toolbar.dart` | 修改 | 常驻搜索/排序/`选择`；选择态 Row 2；隐藏 pill；响应式（≥560 单行，<560 两行） |
| `lib/ui/library/selection_bar.dart` | 修改 | 从 `_SelectionToolbar` 提升；文字 + 图标双模式；本地加 `重命名…`；设备下载 split button |
| `lib/ui/library/local_tab.dart` | 修改 | 删除本地选择字段，改读 controller；Checkbox + 长按统一；右键菜单；快捷键 |
| `lib/ui/library/device_tab.dart` | 修改 | Checkbox；`selectedLocked` 改用 `canDeleteDeviceFile`；批量下载 split；结果横幅 |
| `lib/ui/library/recording_row.dart` | 修改 | 统一行；操作常显；focus ring；selected accent |
| `lib/ui/library/batch_rename_dialog.dart` | 新增 | 逐项 + 模板；预览/校验/冲突；`BatchRenameOutcome` 展示 |
| `lib/ui/library/batch_result_banner.dart` | 新增 | 成功/部分失败/重试/查看失败项 |
| `lib/ui/library/library_shortcuts.dart` | 新增 | `⌘A`/`Esc`/`⌫`/`⌘click`/`⇧click` 的 `Shortcuts`/`Actions`（`⌘F` 已于 2026-12-07 移除；该文件在树中不存在，属于历史设计目标） |
| `lib/ui/screens/recording_detail_screen.dart` | 修改 | 重命名改用共享 `RenameDialog`；错误区分“同名/非法字符/文件不存在” |

**实施顺序（安全修复步骤 1–6 → 批量功能步骤 1–3）**

| 步 | 内容 | 验收 |
|---|---|---|
| 安全修复 1 | 选择态归属、裁剪、空库存退出、只读视图 | 新 controller 测试；既有测试记录的 85 条相关测试不得回归 |
| 安全修复 2 | UI 复用 `canDeleteDeviceFile`；`selectedLocked` 不再漏 `_hasUnboundPausedTake` | “确认后 0 删除”的空转用例消失 |
| 安全修复 3 | 批量结果三分；失败项保留选择；本地失败也保留；`deleteSelectedDeviceFilesConfirmed` 只移除已删 id | `device_delete_confirmation_test` 更新；新增 UI 断言 |
| 安全修复 4 | `.opus.bin` 统一 | 新增“仅 `.opus.bin` 时下载全部可用”测试 |
| 安全修复 5 | 删除 build 内 `removeWhere`；新增共享本地变更 guard（D24） | 代码 review + 新测试；导出/自动传输中批量删除/重命名必须被拒 |
| 安全修复 6 | `renameLocalExportCore` 拆分 + no-replace helper | 3 项部分失败测试；失败项仍在选择集合；大小写敏感卷测试 |
| 批量功能 1 | 显式入口、右键、快捷键、切 Tab 保留、隐藏提示、确认文案 | `files_screen_selection_test` |
| 批量功能 2 | 本地批量重命名（`validateLabel` → `renameLocalExports` → 共享 dialog） | `batch_rename_test` |
| 批量功能 3 | 设备 BLE 批量下载、结果横幅、打磨 | `files_screen_batch_download_test` |

**测试**：见 §3.8。基线是既有测试执行的 85 条（既有源码调研，本次未重跑该组合）；本次实际跑的是 70 条（菜单栏 + 两个库测试文件）。

**风险**

- **控制器核心状态**：`selectedFileIds` 私有化会破坏测试里的直接 `add`（`files_screen_test.dart:135-137`、`device_single_delete_test.dart:256-258`）；先改测试再用新 API。
- 批量重命名的路径迁移涉及 5 处内存映射（`recorder_controller.dart:4901-4914`），必须复用单条 `renameLocalExport` 的核心，不要重写。
- BLE 批量下载与自动传输/实时录音竞争：新 API 必须在开头复用 `canDownloadOverBle` 的同一组 guard，并在每项之间让出事件循环。
- 批量删除的“失败项保留选择”会改变 `selecting` 生命周期，影响 `trusted_delete_adversarial_test` 的选择态断言。

**回滚点**：阶段 4 内每个步骤独立提交；安全修复步骤单独合并；若批量重命名出问题，只回滚批量重命名步骤（选择/删除不受影响）。BLE 批量下载是新增入口，回滚只需隐藏菜单项。

### 4.5 阶段依赖与并行度

```
批次 1: 阶段 1 ──► 阶段 2 ──► 阶段 3
批次 2: 阶段 4（必须等阶段 2 的 local_tab/device_tab 稳定）
```

- **批次 1** 交付 tokens/响应式 Shell/窗口 + Home/Device/Settings/Detail + 三栏 + Menu Bar NSPopover；阶段 3 与阶段 2 文件不重叠，可并行，但建议按 1→2→3 的顺序评审。
- **批次 2** 只做多选整理，串行在阶段 2 之后；不要与阶段 2 同时改 `local_tab.dart`/`device_tab.dart`。
- 阶段 1 必须先做：token/断点是阶段 2 与阶段 4 的公共依赖。

### 4.6 每阶段统一验收命令

```bash
cd soundcore-manager
flutter analyze
flutter test <本阶段列出的文件>

# 原生（阶段 3）
swiftc -parse macos/Runner/AppDelegate.swift macos/Runner/MainFlutterWindow.swift macos/Runner/MenuBar/*.swift
xcodebuild test -workspace macos/Runner.xcworkspace -scheme Runner -configuration Debug -destination 'platform=macOS'

# 可部署产物（阶段 3 收尾；flutter build 不会重编/重嵌 helper）
cd ..
./packaging/build-installer.sh --build-app
```

> 本次只执行了 §0.2 的 70 条测试与 SDK/对比度检查。上述 `analyze`、`build`、`xcodebuild`、`build-installer` 均**未运行**，不能标记为已验证。

---

## 5. 开放问题（需要产品/实现确认）

1. **窗口尺寸批准**：已批准并落地——B1 的 1180×760 / 最小 720×560 已写入 `MainFlutterWindow.swift`，必要时仍可按窄窗运行。
2. **三栏风险接受度**：宽/中窗三栏（`selectedReference` + `embedded` detail）是本里程碑验收项；若三栏布局方案验证失败，是否同意回退为「两栏 + push」并同步删除 visual §12.2 的三栏验收？
3. **数据 API 范围**：主窗口 live hero 的电平已批准落地——只读窄 `ValueListenable<LiveLevel>`（`RecorderController.liveInputLevel`，4800 样本 = 100 ms，10 Hz），不新增快照键、不新增通道方法（2026-12-07）；`peaks` / `elapsed` / `BridgeService.status` 仍未批准，未批准前 B1 live 只显示「录音中」+ 基线。popover v1 无论哪种都只消费 25+4 键，不新增通道方法。
4. **导航命名**：v1 是否保持导航标签 `首页 / 设备 / 设置`（`widget_test.dart:9-11` 锁定），仅页面标题用 `录音库 / 设备 / 偏好设置`？还是本轮就改导航文案并同步测试？
5. **多选行为**：是否确认本地/设备选择各自跨 Tab 保留、隐藏选择一并操作并在确认条显示 H、设备批量下载默认 Wi-Fi + BLE 次级串行？

**工程待确认（不阻塞选型，实施时定）**

- 本地“保存所选”v1 继续系统分享面板，还是改成“选文件夹 + `saveLocalCopies`”与详情页一致？本文推荐前者。
- `@testable import Soundcore_Manager` 的模块名需在 Xcode 里确认 `PRODUCT_MODULE_NAME`；本文未验证。
- no-replace rename helper 的具体实现（`File.create(exclusive: true)` 占位或 `renameatx_np(RENAME_EXCL)`）需在 APFS 大小写敏感卷上验证。

---

## 6. 附录：必须保留的 key / 文案兼容表

### 6.1 Key

| key | 位置 | 本文处理 |
|---|---|---|
| `bottom-navigation-bar`、`active-tab-indicator`、`nav-home`、`nav-device`、`nav-settings` | `shell.dart:431,505,439,446,453` | 保留；`bottom-navigation-bar` 仍是 Container/BoxDecoration/无圆角；rail/sidebar 也用同名导航 key，同一时刻只挂一个 |
| `app-sidebar`（新增）、`app-navigation-rail`（新增） | 新增 | 阶段 1；`app-sidebar` ≥1120，`app-navigation-rail` 900–1119 |
| `active-recording-bar*`、`compact-player` | `shell.dart` | 保留为 `NowBar`/`TransportBar` 的兼容 key（阶段 2） |
| `recording-selection-toolbar` | `files_screen.dart:531` | 保留，挂到 Row 2 容器 |
| `local-recording-search`、`local-recording-sort`、`device-recording-search`、`device-recording-sort` | `files_screen.dart:385-386,787-788` | 保留 |
| `local-recordings-refresh`、`device-recordings-refresh`、`local-list-loading`、`device-list-loading`、`retry-local-list`、`retry-device-list`、`clear-local-search`、`clear-device-search`、`device-unknown-take-banner`、`files-header-scroll` | `files_screen.dart:119,397,411,421,442,741,802,820,830,852,1096`；`files_screen_test.dart:228,643`；`recorder_controller_test.dart:100` | 全部保留；拆分后挂到新组件 |
| `recording-row-$path`、`device-recording-row-$fileId`、`recording-preview-$path` | `files_screen.dart:980,1848,1033` | 保留；preview 仍是 `Text`/`maxLines:2` |
| `recording-selection-toolbar`、`storage-overview`、`retry-pending-deletes` | `files_screen.dart:531,1970,1995` | 保留 |
| `files-export-banner`、`wifi-export-*` | `files_screen.dart:1153,1614,1643,1657` | 保留 |
| `settings-*-group` | `settings_screen.dart:24,37,79` | 保留；新增 `settings-audio-pipeline-group` |
| `stop-recording-device`、`pause-recording`、`resume-recording`、`stop-recording`、`connect-device` | `device_screen.dart:257`、`recording_detail_screen.dart:587,594,601,580` | 保留 |
| `menubar.*`（SwiftUI accessibility identifier） | 新增 | 阶段 3 |

> **barrel 要求**：拆分后 `lib/ui/screens/files_screen.dart` 必须 `export 'package:anker_recorder/ui/library/files_body.dart'`（或等价），`recording_detail_screen.dart` 必须 `export` `RecordingTextReader`；否则 `home_screen.dart:10`、`files_screen_test.dart:9`、`recording_detail_test.dart:9,149-153` 会编译失败。新增一个 grep 测试，断言这些符号仍可从旧路径导入。

### 6.2 文案

| 文案 | 位置 | 处理 |
|---|---|---|
| `录音中 · 打开`、`录音已暂停 · 打开`、`录音状态待确认 · 打开`、`正在保存 · 打开`、`打开录音` | `recording_presentation.dart:55-61` | **不动** |
| `未连接设备`、`上次连接`、`正在连接…`、`正在扫描附近设备…`、`已连接`、`点「扫描」查找 soundcore Work` | `home_screen.dart:87-92,150` | 不动 |
| `暂无本地录音`、`用设备开始录音，或在「设备端」下载已有录音。`、`无法读取本地录音`、`本地目录暂时不可用，请重试。` | `files_screen.dart:417-433` | 不动 |
| `设备上暂无录音`、`下拉刷新录音列表。`、`无法获取录音列表`、`请检查设备连接后重试，或下拉刷新。` | `files_screen.dart:824-842` | 不动 |
| `通过 Wi-Fi 下载全部` | `files_screen.dart:755` | **保留 `OutlinedButton` 类型**；split 只用于“所选下载”；`files_screen_test.dart:117-119` 不改 |
| `保存所选`、`下载所选`、`删除所选`、`取消选择`、`全选`、`清空`、`已选 N 项` | `files_screen.dart:364,559,576,585,546,550` | 保留；新增 `重命名…`、`完成`、`H 项被搜索隐藏` |
| `偏好设置` | `settings_screen.dart` 新标题 | **固定**；不要写独立的“设置”；`recorder_controller_test.dart:121` 不改 |
| Menu Bar v1 | `design-visual-spec.md` §7 | 计时复用 `status`（1 Hz）；不显示电平/最近录音；不加 `updateRecentRecordings`/`updateRecordingClock`/`openRecording`；25+4 键冻结 |
| `删除所选录音？`、`删除设备端录音？`、`删除这个设备端录音？` | `files_screen.dart:288,622,668` | 保留标题；正文按 §3.6 增补 |
| `确认解绑？` + 四句 | `AppDelegate.swift:888-894` | **逐字保留** |
| `正在保存`、`正在保存录音`、`已暂停`、`译文`、`原文` | `recording_detail_screen.dart:559-607` | 保留 |
| `已复制原文`、`已复制译文`、`保存录音`、`重命名`、`说话人姓名` | `recording_detail_screen.dart:75-77,294-297,228-240` | 保留 |

---

## 7. 一页式检查清单

**Menu Bar**

- [ ] 左键 toggle popover；右键 NSMenu；点状态项只关一次。
- [ ] 外点/主窗口点击关闭；ESC 关闭；录音继续。
- [ ] `NSApp.activate` + `makeKey`；Tab/FKA 可达所有按钮。
- [ ] VoiceOver 能读设备/状态/电量；图标按钮有 label。
- [ ] `showMainWindow` 先关 popover；关主窗口只隐藏。
- [ ] 退出：timer 先 arm，再同步 teardown（`animates=false` + removeMonitor）；3.0 s 握手不变、不重复回复。
- [ ] 解绑：popover 入口 sheet + Return=取消；右键入口 legacy `runModal`；两入口都有父窗口。
- [ ] 25+4 键不变；12 个动作名不变；无通道时回退主窗口；**v1 计时复用 `status`（1 Hz），不加新通道方法；不显示电平/最近录音**。popover 的第 8 个 action `.fixDefaultInput`（2026-12-07）是 native-local：读 HAL 探针 + 深链系统设置，不算通道动作，也不新增 `soundcore/menubar` 方法。
- [ ] native source 测试多文件化；19 条逐条处理；handler 9 条不动。
- [ ] `MenuBarPresentationMode.menu` 可一键回滚。

**多选**

- [ ] 两个 Tab 同一位置有 `选择`；长按/右键/⌘A 等价。
- [ ] 真实 Checkbox；locked 行禁用 + 锁图标；hover/focus 可见。
- [ ] 切 Tab 两端选择都保留；非当前 Tab 有计数圆点。
- [ ] 搜索/排序保留选择；隐藏 pill 可点清除搜索。
- [ ] 全选 = 当前筛选 ∩ 可选；清空不退出；Esc 退出。
- [ ] 本地：保存/分享、删除、重命名；设备：Wi-Fi、BLE、删除；设备无重命名。
- [ ] 重命名保留 id/后缀；100 字符/非法字符/冲突；no-replace；大小写只改 same-inode；逐项结果；无全局回滚；批量只持久化一次。
- [ ] 删除确认含副本统计 + 隐藏数 + 不可撤销；失败按原因分组 + 重试。
- [ ] `audioLocked`/`deviceTakeMayBeOpen`/`busy`/`isExporting`/`isWifiExportSession`/`autoTransferActive`/`activeBleDownloadFileId` 全部 fail-closed（UI + controller 双 guard）。
- [ ] `.opus.bin` 不再被当成“已下载”。
- [ ] 批量结束后失败项保留选择；结果横幅不自动消失。

**阶段**

- [ ] 阶段 1 不改行为；窗口 **1180×760 / 720×560**；sidebar ≥1120 / rail 900–1119 / bottom <900。
- [ ] 阶段 2 每屏独立可回滚；`SurfaceCard`/`InlinePlayer` 契约保持。
- [ ] 阶段 3 按外壳、焦点与辅助功能、数据、动作与退出四类原型验证通过再合；回滚一行。
- [ ] 阶段 4 串行在阶段 2 后；安全修复步骤先合。

---

*本文为设计规格，未修改任何生产代码、测试或构建脚本。*
