// ignore_for_file: deprecated_member_use

// ignore: unused_import
import 'package:intl/intl.dart' as intl;

import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for Chinese (`zh`).
class AppLocalizationsZh extends AppLocalizations {
  AppLocalizationsZh([String locale = 'zh']) : super(locale);

  @override
  String get settingsLanguageTitle => '语言 / Language';

  @override
  String get settingsLanguageSubtitle => '「跟随系统」使用 macOS 的首选语言。';

  @override
  String get settingsLanguageSystem => '跟随系统';

  @override
  String get settingsLanguageZh => '简体中文';

  @override
  String get settingsLanguageEn => 'English';

  @override
  String get statusAppExiting => 'App 正在退出';

  @override
  String errorSaveFailed(String error) {
    return '保存失败：$error';
  }

  @override
  String get commonCancel => '取消';

  @override
  String get menuStateConnecting => '正在连接…';

  @override
  String get menuStateTakeUnknown => '录音状态待确认';

  @override
  String get menuStateDisconnected => '未连接';

  @override
  String get menuStateConnected => '已连接';

  @override
  String get menuBusyPleaseWait => '请稍候';

  @override
  String get menuStartRecording => '开始录音';

  @override
  String get menuPauseRecording => '暂停录音';

  @override
  String get menuResumeRecording => '继续录音';

  @override
  String get menuStopRecording => '结束录音';

  @override
  String get menuCancelQueuedStart => '取消自动开始';

  @override
  String get menuDisconnectDevice => '断开连接';

  @override
  String get menuBindDevice => '绑定设备';

  @override
  String get menuUnbindDevice => '解绑设备…';

  @override
  String get menuConnectDevice => '连接设备';

  @override
  String get menuConnectMenuTitle => '连接';

  @override
  String menuConnectNamed(String name) {
    return '连接 $name';
  }

  @override
  String menuBoundSuffix(String name) {
    return '$name 已绑定';
  }

  @override
  String get menuScanNearby => '扫描附近设备';

  @override
  String get menuStopScan => '停止扫描';

  @override
  String get menuShowMainWindow => '显示主窗口';

  @override
  String get menuOpenWorkbench => '打开工作台';

  @override
  String get menuMore => '更多…';

  @override
  String get menuQuitApp => '退出 D3200 Bridge';

  @override
  String get menuAudioProfileMenuTitle => '声场模式';

  @override
  String get menuSoundFieldLabel => '声场';

  @override
  String get menuProfileFar => '远端';

  @override
  String get menuProfileShirt => '衣领';

  @override
  String get menuProfileClose => '贴嘴';

  @override
  String get menuProfileOff => '原声';

  @override
  String menuStateRowPrefix(String value) {
    return '状态：$value';
  }

  @override
  String menuDeviceRowPrefix(String value) {
    return '设备：$value';
  }

  @override
  String menuMicBatteryPrefix(String value) {
    return '麦克风电量：$value';
  }

  @override
  String menuBoxBatteryPrefix(String value) {
    return '充电盒电量：$value';
  }

  @override
  String menuMicBatteryTooltip(String value) {
    return '麦克风电量 $value';
  }

  @override
  String menuBoxBatteryTooltip(String value) {
    return '充电盒电量 $value';
  }

  @override
  String menuMicBatteryShort(String value) {
    return '麦克风 $value';
  }

  @override
  String menuBoxBatteryShort(String value) {
    return '充电盒 $value';
  }

  @override
  String get menuBatteryReading => '读取中…';

  @override
  String get menuBatteryChargingSuffix => '（充电中）';

  @override
  String get menuBatteryChargingShort => ' 充电中';

  @override
  String get menuSetDefaultInput => '设为默认输入';

  @override
  String get menuDefaultInput => '默认输入';

  @override
  String get menuDefaultInputIsDefault => '已设为默认';

  @override
  String get menuDefaultInputNotDefault => '非默认';

  @override
  String get menuDefaultInputUnknown => '未知';

  @override
  String get menuRowUnavailableSuffix => '（当前不可用）';

  @override
  String get menuRecentAlerts => '最近提醒';

  @override
  String get menuBadgeUnread => '有未读提醒';

  @override
  String menuAxDevice(String name) {
    return '设备 $name';
  }

  @override
  String get menuAxListSeparator => '，';

  @override
  String menuAxError(String text) {
    return '错误：$text，打开工作台查看';
  }

  @override
  String get menuUnbindTitle => '确认解绑？';

  @override
  String get menuUnbindBody1 => '解绑命令与飞书相同，payload 00。';

  @override
  String get menuUnbindBody2 => '解绑不会清空录音或恢复出厂。';

  @override
  String get menuUnbindBody3 => '成功后会断开连接。';

  @override
  String get menuUnbindBody4 => '解绑只移除本机的绑定记录，设备上的录音仍会保留。';

  @override
  String get menuUnbind => '解绑';

  @override
  String get loginItemRequiresApproval =>
      '已注册，等待系统允许。请在「系统设置 → 通用 → 登录项」中允许本 App。';

  @override
  String get loginItemNotInApplications => '请先把 App 移到「应用程序」文件夹，再开启登录时自动启动。';

  @override
  String get loginItemInvalidSignature =>
      '当前构建为 ad-hoc 签名，系统拒绝注册登录项。请在「系统设置 → 通用 → 登录项」中手动添加本 App。';

  @override
  String loginItemOperationFailed(String error) {
    return '登录项操作失败：$error';
  }

  @override
  String get loginItemUnavailable => '当前环境不支持自动设置登录项。';

  @override
  String get loginItemOnlyOnMacos => '登录项仅在 macOS 可用。';

  @override
  String get loginItemChannelUnavailable =>
      '当前构建未提供登录项控制；请在「系统设置 → 通用 → 登录项」中手动添加本 App。';

  @override
  String get loginItemStatusUnavailable => '登录项状态不可用。';

  @override
  String loginItemPlatformErrorWithMessage(String message, String code) {
    return '$message（$code）';
  }

  @override
  String loginItemPlatformError(String code) {
    return '登录项操作失败（$code）';
  }

  @override
  String get loginItemPlatformErrorGeneric => '登录项操作失败';

  @override
  String get statusPreparingDevice => '正在准备设备…';

  @override
  String get statusPlaying => '正在播放';

  @override
  String statusPlayingAt(String sec) {
    return '正在播放 · ${sec}s';
  }

  @override
  String get statusPreparingPlayback => '正在准备播放…';

  @override
  String get statusListingFiles => '正在获取录音列表…';

  @override
  String get statusRecording => '录音中';

  @override
  String statusRecordingFile(int fileId) {
    return '录音中 · 文件 $fileId';
  }

  @override
  String get statusSaved => '已保存';

  @override
  String get statusExportCancelled => '已取消导出';

  @override
  String get errorExportWavFailed => '无法导出 WAV，请重试';

  @override
  String get errorPreparePlaybackFailed => '无法准备播放，录音已保留，请重试';

  @override
  String get errorDeviceNoResponse => '设备无响应，请重新连接';

  @override
  String get errorDeviceSerialMismatch =>
      '设备序列号与本机保存的记录不一致，已断开连接。请确认是本机录音豆后重试。';

  @override
  String transcriptDefaultSpeaker(String id) {
    return '说话人 $id';
  }

  @override
  String get statusStartingRecording => '正在开始录音…';

  @override
  String get statusGettingDeviceInfo => '正在获取设备信息…';

  @override
  String get statusSyncingClock => '正在同步时钟…';

  @override
  String get statusPausingRecording => '正在暂停录音…';

  @override
  String get statusResumingRecording => '正在继续录音…';

  @override
  String get statusStoppingRecording => '正在结束录音…';

  @override
  String get statusBinding => '正在绑定…';

  @override
  String get statusUnbinding => '正在解绑…';

  @override
  String get statusFactoryReset => '正在恢复出厂…';

  @override
  String get statusEnablingFindMy => '正在开启查找…';

  @override
  String get statusDisablingFindMy => '正在关闭查找…';

  @override
  String get statusLoginItemEnabled => '已开启登录时自动启动';

  @override
  String get statusLoginItemDisabled => '已关闭登录时自动启动';

  @override
  String get errorLoginItemBusy => '正在处理登录项状态，请稍候';

  @override
  String get errorLoginItemStatusUnread => '尚未读取登录项状态，请稍后重试';

  @override
  String get errorLoginItemUnsupported => '当前环境不支持自动设置登录项';

  @override
  String get errorLoginItemStatusError => '登录项状态异常，请重试';

  @override
  String get errorLoginItemSetFailed => '登录项设置失败';

  @override
  String get errorLoginItemNotEffective =>
      '登录项未生效；请在「系统设置 → 通用 → 登录项」中允许本 App。';

  @override
  String get errorLoginItemStillEnabled => '登录项仍处于开启状态；请在「系统设置 → 通用 → 登录项」中关闭。';

  @override
  String errorLoginItemReadFailed(String error) {
    return '读取登录项状态失败：$error';
  }

  @override
  String get commonClose => '关闭';

  @override
  String get commonDetails => '详情';

  @override
  String get commonResume => '继续';

  @override
  String get commonPaused => '已暂停';

  @override
  String get commonSaving => '正在保存';

  @override
  String get commonScan => '扫描';

  @override
  String get commonScanning => '正在扫描';

  @override
  String get commonConnecting => '正在连接';

  @override
  String get commonLastConnected => '上次连接';

  @override
  String get commonNoDeviceConnected => '未连接设备';

  @override
  String get commonRecordingTitle => '录音';

  @override
  String get commonBattery => '电量';

  @override
  String get commonBatteryUnknown => '电量未知';

  @override
  String get commonCharging => '充电中';

  @override
  String commonBatteryChargingLabel(String percent) {
    return '$percent，充电中';
  }

  @override
  String get commonPausePlayback => '暂停播放';

  @override
  String get commonResumePlayback => '继续播放';

  @override
  String get navHome => '首页';

  @override
  String get navDevice => '设备';

  @override
  String get navSettings => '设置';

  @override
  String get navBrand => '录音豆';

  @override
  String get shellClosePlayer => '关闭播放器';

  @override
  String get homeWorkbenchTitle => '录音库';

  @override
  String get homeAutoDeleteNoticeTitle => '用完自动清理设备录音（已开启）';

  @override
  String get homeAutoDeleteNoticeSummary => '仅 App 开始并正常结束、本地副本完整时删除；其余保留。';

  @override
  String get homeAutoDeleteNoticeMessage =>
      '这是已有设置，不是本次更新新增的删除行为。仅当本次录音由本 App 开始并正常结束、且 Mac 本地副本完整校验通过时，才会删除设备内的这份录音。\n设备按键开始的录音、暂停过或断连过的录音一律保留；Mac 副本和文字稿始终保留。\n可在「设置 → 录音存储与保留」关闭该功能；关闭这张卡片后不再提示。';

  @override
  String homeNotificationBannerSemantics(
    String title,
    String body,
    String time,
  ) {
    return '$title。$body。$time';
  }

  @override
  String get homeNotificationCloseTooltip => '关闭提醒';

  @override
  String homeRecordingElapsedOpen(String elapsed) {
    return '录音中 $elapsed · 打开';
  }

  @override
  String get homeScanningNearby => '正在扫描附近设备…';

  @override
  String get homeScanToFindDevice => '点「扫描」查找 soundcore Work';

  @override
  String get homeAutoStartCancelled => '已取消自动开始';

  @override
  String get homeQueuedStartPending => '正在保存上一段，将自动开始';

  @override
  String get homeBridgeNoticeFallback => '查看桥接日志后重试';

  @override
  String get homeDefaultInputHint => 'Typeless 设为 Auto-detect 时会跟随系统默认输入。';

  @override
  String homeDefaultInputHintCurrent(String name) {
    return '当前：$name。Typeless 设为 Auto-detect 时会跟随系统默认输入。';
  }

  @override
  String get homeDefaultInputNoticeTitle => '系统默认输入不是 soundcore Work';

  @override
  String get homeDetailEmptyTitle => '暂无可预览的录音';

  @override
  String get homeDetailEmptyBody => '用「开始录音」录制，或在「设备端」下载后，会在这里预览。';

  @override
  String get homePaneHandleLabel => '调整录音库宽度';

  @override
  String get homePaneHandleHint => '左右拖动或用方向键微调';

  @override
  String get homePaneHandleTooltip => '拖动调整录音库宽度，方向键左右微调';

  @override
  String get recordingTranscriptTitle => '文字稿';

  @override
  String get recordingSavingTake => '正在保存录音';

  @override
  String get recordingBarLiveOpen => '录音中 · 打开';

  @override
  String get recordingBarPausedOpen => '录音已暂停 · 打开';

  @override
  String get recordingBarUnknownOpen => '录音状态待确认 · 打开';

  @override
  String get recordingBarSavingOpen => '正在保存 · 打开';

  @override
  String get recordingBarOpen => '打开录音';

  @override
  String get recordingRowNotDecrypted => '加密未解密，不可播放';

  @override
  String get recordingRowHasTranscript => '有文字稿';

  @override
  String get recordingDeviceDeletePendingConfirmed => '本地实时副本已收全 · 设备文件待删除';

  @override
  String get recordingDeviceDeletePending => '设备文件待删除';

  @override
  String get recordingDeviceDeleteDeletedConfirmed => '本地副本已确认 · 设备文件已删除';

  @override
  String get recordingDeviceDeleteDeleted => '设备文件已删除';

  @override
  String get recordingDeviceDeleteUnknown => '删除状态未知 · 设备录音可能仍在';

  @override
  String get recordingDeviceDeleteKeptLocalIncomplete => '本地副本未确认 · 设备录音已保留';

  @override
  String get recordingDeviceDeleteKeptManifestMismatch =>
      '本地副本已确认 · 设备文件与本地不一致，已保留';

  @override
  String get recordingDeviceDeleteKeptManifestStale => '设备文件在结束录音后发生变化 · 已保留';

  @override
  String get recordingDeviceDeleteKeptPausedTake => '本次录音包含暂停 · 设备录音已保留';

  @override
  String get recordingDeviceDeleteKeptInterruptedTake => '录音过程中连接中断 · 设备录音已保留';

  @override
  String get recordingDeviceDeleteKeptDeviceKeyTake =>
      '不是由 App 结束的录音 · 设备录音已保留';

  @override
  String get recordingDeviceDeleteKeptAutoDeleteDisabled => '未开启自动清理 · 设备录音已保留';

  @override
  String get recordingDeviceDeleteKeptAckRejected => '设备拒绝了删除请求 · 设备录音已保留';

  @override
  String get recordingDeviceDeleteKeptStillPresent => '设备上仍有该录音 · 可重试删除';

  @override
  String get recordingDeviceDeleteKeptSupersededByNewTake =>
      '已开始新录音 · 上一条设备录音已保留';

  @override
  String get recordingDeviceDeleteKeptFileIdReused => '设备文件编号已变化 · 设备录音已保留';

  @override
  String get recordingDeviceDeleteKeptLocalConfirmed => '本地副本已确认 · 设备录音已保留';

  @override
  String get recordingDeviceDeleteKept => '设备录音已保留';

  @override
  String get recordingEmptyHintLive => '本段录音还没有文字稿';

  @override
  String get recordingEmptyHintLiveTranscribing => '正在监听并实时转写，停顿后显示文字…';

  @override
  String get recordingEmptyHintLiveLoadingModel => '正在加载本地语音模型…';

  @override
  String get recordingEmptyHintFinalizing => '录音保存后即可播放';

  @override
  String get recordingEmptyHintUnknown => '录音状态确认后即可播放';

  @override
  String get recordingEmptyHintDownload => '下载录音后即可播放';

  @override
  String get recordingEmptyHintNone => '这段录音没有文字稿';

  @override
  String get libraryTabLocal => '本地';

  @override
  String libraryTabLocalCount(int count) {
    return '本地 ($count)';
  }

  @override
  String get libraryTabDevice => '设备端';

  @override
  String libraryTabDeviceCount(int count) {
    return '设备端 ($count)';
  }

  @override
  String librarySelectedCount(int count) {
    return '已选 $count 项';
  }

  @override
  String librarySelectedCountShort(int count) {
    return '$count 项';
  }

  @override
  String get librarySelectAll => '全选';

  @override
  String get libraryClearSelection => '清空';

  @override
  String get libraryBleDownloadOneByOne => '通过蓝牙逐个下载…';

  @override
  String get libraryRename => '重命名';

  @override
  String get libraryDeleting => '删除中…';

  @override
  String get libraryDeleteSelected => '删除所选';

  @override
  String get libraryCancelSelection => '取消选择';

  @override
  String get libraryBatchStopping => '正在停止批量下载…';

  @override
  String get libraryBatchPreparing => '正在准备批量下载…';

  @override
  String get libraryBatchStoppingCurrentItem => '正在停止…（当前项完成后停止）';

  @override
  String libraryBatchDownloading(int index, int total, String label) {
    return '正在下载 $index/$total… $label';
  }

  @override
  String get libraryStop => '停止';

  @override
  String libraryHiddenSelectionHint(int count) {
    return '其中 $count 项不在当前搜索结果中（已一并选中）';
  }

  @override
  String get libraryRetry => '重试';

  @override
  String libraryStorageDevice(String device) {
    return '设备存储 $device';
  }

  @override
  String libraryStorageLocal(String local) {
    return '本地 $local';
  }

  @override
  String libraryStorageSummaryCompact(String device, String local) {
    return '设备存储 $device · 本地 $local';
  }

  @override
  String libraryStorageSummaryCompactPending(
    String device,
    String local,
    String pending,
  ) {
    return '设备存储 $device · 本地 $local · $pending';
  }

  @override
  String get libraryAutoDeleteEnabled => '用完自动清理设备录音：开';

  @override
  String get libraryAutoDeleteDisabled => '用完自动清理设备录音：关';

  @override
  String get librarySortNewest => '最新优先';

  @override
  String get librarySortOldest => '最早优先';

  @override
  String get librarySortName => '名称';

  @override
  String get librarySortDuration => '时长';

  @override
  String get librarySortStatusNewest => '按时间 · 新→旧';

  @override
  String get librarySortStatusOldest => '按时间 · 旧→新';

  @override
  String get librarySortStatusName => '按名称';

  @override
  String get librarySortStatusDuration => '按时长';

  @override
  String get librarySortTooltip => '排序';

  @override
  String librarySortTooltipWithStatus(String status) {
    return '排序：$status';
  }

  @override
  String get libraryDone => '完成';

  @override
  String get librarySelect => '选择';

  @override
  String get libraryClearSearch => '清除搜索';

  @override
  String get libraryPlay => '播放';

  @override
  String get libraryRenameMenu => '重命名…';

  @override
  String get libraryCancelTranscribe => '取消转写';

  @override
  String get libraryRetranscribe => '重新转写';

  @override
  String get libraryTranscribe => '转写';

  @override
  String get libraryEncryptedCannotTranscribe => '加密未解密，无法转写';

  @override
  String get libraryRevealInFinder => '在 Finder 中显示';

  @override
  String get libraryShareMenu => '分享…';

  @override
  String get libraryDeleteMenu => '删除…';

  @override
  String libraryRowSemantics(String title, String detail) {
    return '$title，$detail';
  }

  @override
  String libraryRowSemanticsExtra(String title, String detail, String extra) {
    return '$title，$detail，$extra';
  }

  @override
  String libraryRowSemanticsStatusDate(
    String title,
    String duration,
    String status,
    String date,
  ) {
    return '$title，$duration，$status，$date';
  }

  @override
  String get libraryActionMenu => '操作菜单';

  @override
  String get libraryCancellingTranscription => '正在取消转写…';

  @override
  String get libraryPreparingTranscription => '准备转写…';

  @override
  String libraryTranscribingPercent(int percent) {
    return '转写中 $percent%';
  }

  @override
  String get libraryLockedSelectAfterSave => '录音保存后可选择';

  @override
  String get libraryRenameRecordingTitle => '重命名录音';

  @override
  String get libraryRecordingNameLabel => '录音名称';

  @override
  String get librarySave => '保存';

  @override
  String get libraryDeviceRenameUnsupported => '设备端名称由录音 ID 生成，暂不支持重命名';

  @override
  String get libraryDownload => '下载';

  @override
  String libraryDeviceRowSemanticsDownloaded(String title, String size) {
    return '$title，$size，已下载';
  }

  @override
  String libraryDeviceMetaDownloaded(String size) {
    return '$size · 已下载';
  }

  @override
  String get libraryCancelDownload => '取消下载';

  @override
  String get libraryDownloaded => '已下载';

  @override
  String get libraryDownloading => '正在下载';

  @override
  String get libraryDownloadOverBluetooth => '通过蓝牙下载';

  @override
  String get libraryDeletingDevice => '正在删除';

  @override
  String get libraryDeleteOnDevice => '在设备上删除';

  @override
  String get libraryShareTitle => '保存或分享录音';

  @override
  String get libraryShareSubject => '录音导出';

  @override
  String libraryShareFailedCount(int count) {
    return '无法分享：$count 个文件无法导出，请检查文件后重试';
  }

  @override
  String get libraryShareMenuFailed => '无法打开分享菜单，请重试';

  @override
  String get libraryDeleteLocalSingleTitle => '删除这个本地录音？';

  @override
  String get libraryDeleteLocalBatchTitle => '删除所选录音？';

  @override
  String get libraryDeleteLocalSingleBody =>
      '将永久删除这个本地录音，以及对应的文字稿/说话人姓名/翻译；同一录音的 .wav/.opus/.ogg/.opus.bin 副本会一并删除。此操作无法撤销。';

  @override
  String libraryDeleteLocalBatchBody(int count) {
    return '将永久删除所选的 $count 个本地录音，以及对应的文字稿/说话人姓名/翻译；同一录音的 .wav/.opus/.ogg/.opus.bin 副本会一并删除。此操作无法撤销。';
  }

  @override
  String libraryDeleteLocalBatchBodyHidden(int count, int hiddenCount) {
    return '将永久删除所选的 $count 个本地录音，以及对应的文字稿/说话人姓名/翻译；同一录音的 .wav/.opus/.ogg/.opus.bin 副本会一并删除。此操作无法撤销。\n其中 $hiddenCount 项不在当前搜索结果中，已一并选中。';
  }

  @override
  String get libraryDelete => '删除';

  @override
  String get libraryDeleteFailed => '删除失败，请重试';

  @override
  String libraryDeletedCount(int count) {
    return '已删除 $count 个录音';
  }

  @override
  String libraryDeletedWithFailures(int deleted, int failed) {
    return '已删除 $deleted 个录音，$failed 个失败';
  }

  @override
  String get libraryRenameFailedGeneric => '无法重命名，请检查名称后重试';

  @override
  String libraryRenamedCount(int count) {
    return '已重命名 $count 个录音';
  }

  @override
  String get libraryNothingToRename => '没有需要重命名的录音';

  @override
  String libraryRenamedWithFailures(int renamed, int failed) {
    return '已重命名 $renamed 个录音，$failed 个失败';
  }

  @override
  String libraryRenameFailedCount(int count) {
    return '$count 个重命名失败';
  }

  @override
  String get librarySearchLocalHint => '搜索标题或文字稿';

  @override
  String get librarySavingLabel => '保存中…';

  @override
  String get librarySaveSelected => '保存所选';

  @override
  String get libraryLocalListStale => '刷新本地列表失败，列表可能不是最新';

  @override
  String get libraryReloadingLocalList => '正在重新读取本地库…';

  @override
  String get libraryLoadingLocal => '正在读取本地录音…';

  @override
  String get libraryLocalLoadFailedTitle => '无法读取本地录音';

  @override
  String get libraryLocalLoadFailedBody => '本地目录暂时不可用，请重试。';

  @override
  String get libraryLocalEmptyTitle => '暂无本地录音';

  @override
  String get libraryLocalEmptyBody => '用设备开始录音，或在「设备端」下载已有录音。';

  @override
  String get libraryViewDeviceTab => '查看设备端';

  @override
  String get libraryNoMatchesTitle => '没有匹配的录音';

  @override
  String get libraryNoMatchesBody => '换个关键词试试，或清除搜索。';

  @override
  String get libraryRefreshBlockedExporting => '正在导出或下载，完成后可刷新设备列表';

  @override
  String get libraryDeleteDeviceBatchTitle => '删除设备端录音？';

  @override
  String get libraryDeleteDeviceSingleTitle => '删除这个设备端录音？';

  @override
  String libraryDeleteDeviceBatchBody(int count, int missingLocal, int local) {
    return '将删除设备上的 $count 个录音；其中 $missingLocal 个尚未保存到本地，删除后无法恢复。本地已保存的 $local 个不受影响。';
  }

  @override
  String libraryDeleteDeviceBatchBodyHidden(
    int count,
    int missingLocal,
    int local,
    int hiddenCount,
  ) {
    return '将删除设备上的 $count 个录音；其中 $missingLocal 个尚未保存到本地，删除后无法恢复。本地已保存的 $local 个不受影响。\n其中 $hiddenCount 项不在当前搜索结果中，已一并选中。';
  }

  @override
  String libraryDeletedDeviceCount(int count) {
    return '已删除 $count 个设备端录音';
  }

  @override
  String get libraryRetryUnconfirmed => '重试未确认项';

  @override
  String get libraryAllSelectedHaveLocalCopy => '所选录音均已有完整本地副本';

  @override
  String get libraryBleDownloadDialogTitle => '通过蓝牙逐个下载';

  @override
  String libraryBleDownloadDialogBody(int count) {
    return '将逐个下载所选的 $count 个录音；期间请保持设备连接。可随时停止，当前项会先完成。';
  }

  @override
  String get libraryStartDownload => '开始下载';

  @override
  String libraryBatchStoppedSummary(int downloaded) {
    return '已停止批量下载；已下载 $downloaded 个';
  }

  @override
  String libraryBatchStoppedWithFailure(
    int downloaded,
    int failed,
    String reason,
  ) {
    return '已停止批量下载；已下载 $downloaded 个；$failed 个失败（$reason）';
  }

  @override
  String libraryBatchDownloadedCount(int downloaded) {
    return '已下载 $downloaded 个';
  }

  @override
  String libraryBatchDownloadedSkipped(int downloaded, int skipped) {
    return '已下载 $downloaded 个；$skipped 个已有本地副本';
  }

  @override
  String libraryBatchDownloadedPending(int downloaded, int pending) {
    return '已下载 $downloaded 个；$pending 个未完成';
  }

  @override
  String libraryBatchDownloadedSkippedPending(
    int downloaded,
    int skipped,
    int pending,
  ) {
    return '已下载 $downloaded 个；$skipped 个已有本地副本；$pending 个未完成';
  }

  @override
  String get libraryRetryUnfinished => '重试未完成';

  @override
  String get libraryBlockedBatchDownloading => '正在批量下载';

  @override
  String get libraryBlockedTakeUnknown => '录音状态待确认，请先结束录音';

  @override
  String get libraryBlockedNoSelection => '请先选择录音';

  @override
  String get libraryBlockedWaitForSave => '录音保存后再下载';

  @override
  String get libraryBlockedNotConnected => '请先连接设备';

  @override
  String get libraryBlockedTransferBusy => '当前传输结束后再下载';

  @override
  String get libraryUnknownTakeBanner => '录音状态待确认：请先结束录音，确认设备状态后再下载或删除设备端录音。';

  @override
  String get libraryDownloadAllOverWifi => '通过 Wi-Fi 下载全部';

  @override
  String get librarySearchDeviceHint => '搜索录音';

  @override
  String get librarySelectedAlreadyDownloaded => '所选已下载';

  @override
  String get libraryDownloadSelected => '下载所选';

  @override
  String get libraryDeviceSelectionBusyHint => '正在处理，可用搜索行的「完成」退出选择';

  @override
  String get libraryDeviceListStale => '刷新设备列表失败，列表可能不是最新';

  @override
  String get libraryReloadingDeviceList => '正在重新读取设备列表…';

  @override
  String get libraryDeviceListRefreshBlocked => '正在导出或下载，完成后再刷新列表';

  @override
  String get libraryDeviceDisconnectedBody =>
      '扫描附近的 soundcore Work（D3200）并连接，即可列出设备端录音。';

  @override
  String get libraryScanDevices => '扫描设备';

  @override
  String get libraryDeviceLoadFailedTitle => '无法获取录音列表';

  @override
  String get libraryDeviceLoadFailedBody => '请检查设备连接后重试，或下拉刷新。';

  @override
  String get libraryDeviceEmptyTitle => '设备上暂无录音';

  @override
  String get libraryDeviceEmptyBody => '下拉刷新录音列表。';

  @override
  String get libraryRefresh => '刷新';

  @override
  String get libraryErrorDetailsTitle => '错误详情';

  @override
  String libraryExportSavedPaths(String savedNames) {
    return '已保存到应用 Documents/AnkerRecorder/exports\n$savedNames';
  }

  @override
  String libraryExportSavedPathsMore(String savedNames, int count) {
    return '已保存到应用 Documents/AnkerRecorder/exports\n$savedNames 等 $count 个';
  }

  @override
  String get libraryVerifyingIntegrity => '正在校验文件完整性…';

  @override
  String get libraryExportIncomplete => '导出未完成';

  @override
  String libraryFileProgress(int current, int total) {
    return '文件 $current / $total';
  }

  @override
  String libraryFileProgressWithBytes(
    int current,
    int total,
    String received,
    String expected,
  ) {
    return '文件 $current / $total · $received / $expected KB';
  }

  @override
  String get libraryPendingContinueFailed => '未能开始继续导出：请确认设备已连接，且当前没有录音或传输。';

  @override
  String get libraryPendingManualContinueFailed => '未能开始继续导出：请确认已加入设备热点后重试。';

  @override
  String get libraryPendingDiscardFailed => '未能丢弃续传计划，请稍后重试。';

  @override
  String libraryCancelExportFailed(String error) {
    return '取消导出失败：$error';
  }

  @override
  String libraryPendingDiscardFailedWithDetail(String error) {
    return '未能丢弃续传计划：$error';
  }

  @override
  String get libraryContinueBlockedNotConnected => '请先连接设备后再继续导出';

  @override
  String get libraryContinueBlockedRecording => '录音保存完成后再继续导出';

  @override
  String get libraryContinueBlockedTransfer => '当前传输结束后再继续导出';

  @override
  String get libraryContinueBlockedExport => '当前导出结束后再继续';

  @override
  String get libraryContinueBlockedDeviceBusy => '设备忙碌中，请稍后再继续导出';

  @override
  String get libraryContinuingExport => '正在继续导出…';

  @override
  String get libraryPendingExportTitle => '上次导出未完成';

  @override
  String get libraryPendingExportBody => '继续会重新开启设备热点并传输剩余文件；丢弃不会删除已导出的文件。';

  @override
  String get libraryDiscardingPendingPlan => '正在丢弃续传计划…';

  @override
  String get libraryCancellingExport => '正在取消导出…';

  @override
  String get libraryPreparingResumeExport => '正在准备继续导出…';

  @override
  String libraryPendingSsidValue(String ssid) {
    return 'SSID：$ssid';
  }

  @override
  String libraryPendingPasswordValue(String password) {
    return '密码：$password';
  }

  @override
  String get libraryContinue => '继续';

  @override
  String get libraryDiscard => '丢弃';

  @override
  String wifiSheetSavedCount(int count) {
    return '已保存 $count 个文件';
  }

  @override
  String wifiSheetSavedCountBle(int count) {
    return '已保存 $count 个文件 蓝牙已断开，正在自动重连…';
  }

  @override
  String get wifiSheetIosOpenSettingsHint => '请返回「设置」首页，点击「无线局域网」加入热点';

  @override
  String wifiSheetJoinHintClipboard(String ssid, String password) {
    return '网络名称：$ssid\n密码：$password\n（若列表里找不到，用「其他…」手动加入，可能为隐藏网络）';
  }

  @override
  String get wifiSheetCopiedCredentials => '已复制 SSID 与密码';

  @override
  String get wifiSheetCopiedSsid => '已复制 SSID';

  @override
  String get wifiSheetCopiedPassword => '已复制 密码';

  @override
  String get wifiSheetCopiedEndpoint => '已复制 端点';

  @override
  String get wifiSheetTitle => 'Wi‑Fi 导出';

  @override
  String get wifiSheetTitleTransferring => '正在导出…';

  @override
  String get wifiSheetStep1Title => '设备已应答热点（IP 已就绪）';

  @override
  String get wifiSheetStep2Probing => '正在检测热点…';

  @override
  String get wifiSheetStep2Connected => '已连接到设备 Wi‑Fi';

  @override
  String get wifiSheetStep2Manual => '手动加入热点（可能隐藏）';

  @override
  String get wifiSheetStep3TransferringFallback => '传输文件中…';

  @override
  String get wifiSheetStep3Title => '传输并保存到本机';

  @override
  String wifiSheetHotspotInfoCard(String ssid) {
    return 'SSID「$ssid」是发给录音豆的热点名（与飞书相同：WiFi-时间戳）。\n列表里经常看不到它——多为隐藏网络，请用系统「其他…」手动输入加入，不要只在「其他网络」列表里找。\n录音豆请保持开机并打开充电盒；热点为 2.4GHz，约需几秒才就绪。';
  }

  @override
  String get wifiSheetPasswordLabel => '密码';

  @override
  String get wifiSheetEndpointLabel => '端点';

  @override
  String get wifiSheetOpenWifiSettings => '打开 Wi‑Fi 设置';

  @override
  String get wifiSheetCopyCredentials => '复制凭证';

  @override
  String get wifiSheetAutoDetectNote =>
      '检测到设备热点网络后会自动开始导出；若未检测到，可手动加入热点后点下方按钮继续。检测仅检查本机网络，不会提前占用设备的 WebSocket 端口。';

  @override
  String get wifiSheetAutoStartNotice => '已检测到设备网络，正在开始导出…';

  @override
  String get wifiSheetRejectedListSeparator => '、';

  @override
  String get wifiSheetExportFailedNoFiles => '导出未完成，没有可用的本地文件。';

  @override
  String get wifiSheetExportingButton => '导出中…';

  @override
  String get wifiSheetStartExport => '开始导出';

  @override
  String get wifiSheetJoinedWifiContinue => '我已加入 Wi‑Fi — 继续';

  @override
  String get wifiSheetCancelExport => '取消导出';

  @override
  String get wifiSheetCopySsidTooltip => '复制 SSID';

  @override
  String get wifiSheetCopyPasswordTooltip => '复制密码';

  @override
  String get wifiSheetCopyEndpointTooltip => '复制端点';

  @override
  String get libraryDeleteDeviceSingleHasLocalBody =>
      '本地已保存副本，删除设备上的这个录音不会影响本地文件。此操作无法撤销。';

  @override
  String get libraryDeleteDeviceSingleNoLocalBody =>
      '尚未保存到本地，删除后无法恢复。\n将永久删除设备上的这个录音，此操作无法撤销。';

  @override
  String get libraryDeletedDeviceSingle => '已删除设备端录音';

  @override
  String get libraryDeleteDeviceUnconfirmed => '删除未确认，设备端录音仍保留，请稍后重试';

  @override
  String get detailShareFailed => '无法分享，请重试';

  @override
  String get detailSavedRecording => '已保存录音';

  @override
  String get detailSavedRecordingWithTranscript => '已保存录音和文字稿';

  @override
  String get detailSaveFailed => '保存失败，请重试';

  @override
  String get detailSaveError => '无法保存，请重试';

  @override
  String detailRenameFailedWithReason(String reason) {
    return '无法重命名：$reason';
  }

  @override
  String detailWavExported(String name) {
    return '已导出 $name';
  }

  @override
  String get detailTranscribeCancelled => '已取消转写';

  @override
  String get detailDeletedOne => '已删除 1 个录音';

  @override
  String get detailSpeakerNames => '说话人姓名';

  @override
  String get detailRenameSpeakerTitle => '重命名说话人';

  @override
  String get detailSpeakerNameRequired => '请输入说话人姓名';

  @override
  String get detailSpeakerSaveFailed => '无法保存姓名，请重试';

  @override
  String get detailShareTooltip => '分享录音';

  @override
  String get detailMoreTooltip => '更多操作';

  @override
  String get detailMenuSave => '保存录音';

  @override
  String get detailMenuExportWav => '导出为 WAV';

  @override
  String get detailOriginalLabel => '原文';

  @override
  String get detailTranslationLabel => '译文';

  @override
  String get detailCopyTranslation => '复制译文';

  @override
  String get detailCopyOriginal => '复制原文';

  @override
  String get detailCopiedTranslation => '已复制译文';

  @override
  String get detailCopiedOriginal => '已复制原文';

  @override
  String get detailPause => '暂停';

  @override
  String get detailEnd => '结束';

  @override
  String get detailInputLevel => '输入电平';

  @override
  String get detailInputFormat => '48 kHz · 单声道';

  @override
  String detailSecondsAgo(int seconds) {
    return '$seconds 秒前';
  }

  @override
  String get detailNow => '现在';

  @override
  String get detailCancelling => '正在取消…';

  @override
  String get detailEncryptedRawNotice => '加密未解密，不可播放 · 可在设备端重新下载';

  @override
  String get detailFollowLatest => '最新内容';

  @override
  String get detailDownloading => '下载中…';

  @override
  String get detailDownloadRecording => '下载录音';

  @override
  String detailReceivedKnown(String received, String expected) {
    return '已收 $received / $expected';
  }

  @override
  String detailReceivedUnknownSize(String received) {
    return '已收 $received（大小未知）';
  }

  @override
  String get playerProgressLabel => '播放进度';

  @override
  String get playerPauseTooltip => '暂停播放（空格）';

  @override
  String get playerPlayTooltip => '播放录音（空格）';

  @override
  String get playerBack5Tooltip => '后退 5 秒（←）';

  @override
  String get playerForward5Tooltip => '前进 5 秒（→）';

  @override
  String get playerSpeedTooltip => '播放速度';

  @override
  String get batchRenameTokenOriginal => '原名称';

  @override
  String get batchRenameTokenSequence => '序号';

  @override
  String get batchRenameTokenSequencePadded => '序号:02';

  @override
  String get batchRenameTokenDate => '日期';

  @override
  String get batchRenameTokenTime => '时间';

  @override
  String batchRenameDuplicateItem(int index) {
    return '与第 $index 项重名';
  }

  @override
  String get batchRenameFileExists => '同名文件已存在';

  @override
  String get batchRenameFailedUnknown => '无法重命名，请稍后重试';

  @override
  String batchRenameTitle(int count) {
    return '重命名 $count 个录音';
  }

  @override
  String batchRenameInsertTokenTooltip(String token) {
    return '在光标处插入 $token';
  }

  @override
  String get batchRenameTemplateLabel => '模板';

  @override
  String batchRenameTemplateHint(String date, String seq) {
    return '$date 会议 $seq';
  }

  @override
  String get batchRenameApplyToAll => '应用到全部';

  @override
  String get batchRenameResetTooltip => '恢复初始模板';

  @override
  String get batchRenameReset => '重置';

  @override
  String batchRenameRowSemantics(int index, String suffix) {
    return '第 $index 项，后缀 $suffix';
  }

  @override
  String batchRenameRowRenamed(String label, String name) {
    return '$label：已重命名为 $name';
  }

  @override
  String batchRenameRowFailed(String label, String reason) {
    return '$label：失败 · $reason';
  }

  @override
  String batchRenameRowUnchanged(String label) {
    return '$label：未修改';
  }

  @override
  String batchRenameProgress(int done, int total) {
    return '正在重命名 $done/$total…';
  }

  @override
  String get batchRenameRetryFailed => '重试失败项';

  @override
  String batchRenameSubmit(int count) {
    return '重命名 $count 个';
  }

  @override
  String get batchRenameIntro => '名称只改变显示标签；文件名保留录音 ID 前缀，以维持与设备录音的关联。';

  @override
  String get batchRenamePreviewTitle => '逐项预览';

  @override
  String get selfTestTitle => '试音自检';

  @override
  String get selfTestExplainer =>
      '录 3 秒检查设备原始输入的电平，结果会保存为一条本地录音。电平不含声场处理：声场只影响虚拟麦克风输出。';

  @override
  String selfTestLevelReadout(String rms, String peak) {
    return 'RMS $rms dBFS · 峰值 $peak dBFS';
  }

  @override
  String selfTestResultReadout(String rms, String peak) {
    return '实测 RMS $rms dBFS · 峰值 $peak dBFS';
  }

  @override
  String get selfTestNoRecommendation => '没有明确的声场建议，可按当前声场继续试听。';

  @override
  String selfTestRecommendation(String profile, String description) {
    return '参考建议：$profile声场。$description';
  }

  @override
  String get selfTestRecommendationNote => '建议按本次实测电平给出，阈值仅作参考，不替代实际听感。';

  @override
  String get selfTestApplyProfile => '切换到推荐声场';

  @override
  String selfTestAppliedProfile(String profile) {
    return '已切换到「$profile」声场';
  }

  @override
  String get selfTestStart => '开始试音';

  @override
  String get selfTestStatusReady => '准备就绪';

  @override
  String get selfTestStatusWaiting => '等待设备声音…';

  @override
  String get selfTestStatusMeasuring => '正在测量 3 秒…';

  @override
  String get selfTestStatusStopping => '正在结束试音录音…';

  @override
  String get selfTestVerdictOk => '音量正常';

  @override
  String get selfTestVerdictTooQuiet => '音量偏小：请靠近麦克风或提高说话音量';

  @override
  String get selfTestVerdictClipping => '接近削波：请离远一点或降低音量';

  @override
  String get selfTestVerdictCancelled => '试音已取消';

  @override
  String get selfTestFailedRetry => '试音失败，请重试';

  @override
  String get selfTestFailedStartRefused => '未能开始：请确认设备已连接且当前没有录音';

  @override
  String get selfTestFailedStartTimeout => '等待开始超时，请重试';

  @override
  String get selfTestFailedNoSignal => '没有收到设备声音：请确认设备正在录音';

  @override
  String get selfTestFailedInterrupted => '录音被中断，请重试';

  @override
  String get selfTestFailedSuperseded => '试音已被取消';

  @override
  String get selfTestFailedStopTimeout => '结束录音超时，请在设备上停止录音';

  @override
  String get selfTestFailedDisconnected => '设备连接已断开，请重新连接后重试';

  @override
  String get transcribeConfirmTitle => '重新转写？';

  @override
  String get transcribeConfirmBody => '将用新的转写结果覆盖现有文字稿。旧译文不会再显示（译文数据仍保留在本机）。';

  @override
  String get transcribeContinue => '继续转写';

  @override
  String get wavCleanupLoadFailed => '无法统计 WAV，请稍后重试';

  @override
  String get wavCleanupDeleteDialogTitle => '删除这些 WAV？';

  @override
  String wavCleanupDeleteDialogBody(int count, String size) {
    return '将永久删除选中的 $count 个 WAV（约 $size），保留对应的 Opus 原始录音、转写、说话人姓名和翻译。之后播放会按需生成 Ogg，App 不会再自动为它生成 WAV（Opus 之后被替换时除外）。Opus 仅校验了大小与帧对齐，未验证能否解码；若 Opus 损坏，播放可能失败。此操作无法撤销。\n\n设备副本可能已被自动删除，本机 Opus 可能是唯一副本。';
  }

  @override
  String get wavCleanupConfirm => '清理';

  @override
  String get wavCleanupFailed => '清理失败，请稍后重试';

  @override
  String get wavCleanupNothingToClean => '没有可清理的 WAV';

  @override
  String wavCleanupOutcomeSuccess(int count, String size) {
    return '已清理 $count 个 WAV，释放 $size';
  }

  @override
  String wavCleanupOutcomePartial(int deleted, String size, int kept) {
    return '已清理 $deleted 个 WAV，释放 $size，$kept 个已保留';
  }

  @override
  String wavCleanupRunHeadlinePartial(int deleted, String size, int kept) {
    return '已清理 $deleted 个 WAV，释放 $size；$kept 个已保留。';
  }

  @override
  String get wavCleanupNothingCleaned => '没有清理任何 WAV。';

  @override
  String get wavCleanupPartialDialogTitle => '清理未完成文件？';

  @override
  String wavCleanupPartialDialogBody(int count, String size) {
    return '将永久删除闲置超过 10 分钟的 .wav.part / .opus.part 临时文件（当前约 $count 个，$size）。\n\n不会删除 .opus.incomplete，也不会删除最终的 .wav / .opus / .opus.bin、转写、说话人姓名或设备端录音。实际清理数量以执行结果为准。';
  }

  @override
  String get wavCleanupPartialFailed => '无法清理未完成文件，请稍后重试';

  @override
  String wavCleanupPartialSuccess(int count, String size) {
    return '已清理 $count 个，释放 $size';
  }

  @override
  String get wavCleanupPartialEmpty => '没有可清理的未完成文件';

  @override
  String get wavCleanupPartialNoneCleaned => '未清理任何未完成文件';

  @override
  String get wavCleanupTitle => '清理 WAV 副本';

  @override
  String get wavCleanupIntro =>
      '同时存在 WAV 与其原始 Opus 时，可以删除体积更大的 WAV。Opus、转写和翻译会保留；只有唯一 Opus 且 WAV 头/大小完全匹配的录音才会列出。';

  @override
  String get wavCleanupDeviceWarning => '设备副本可能已被自动删除，本机 Opus 可能是唯一副本。';

  @override
  String get wavCleanupLoadErrorHint => '本地目录暂时不可用；上次清理结果（如有）仍保留，重新扫描后再试。';

  @override
  String get wavCleanupRescan => '重新扫描';

  @override
  String wavCleanupLocalWavStats(int count, String size) {
    return '本地 WAV $count 个 · $size';
  }

  @override
  String wavCleanupOpusStats(int count, String size) {
    return 'Opus $count 个 · $size';
  }

  @override
  String wavCleanupIncompleteOpusStats(int count, String size) {
    return '未完成 .opus.incomplete $count 个 · $size';
  }

  @override
  String wavCleanupIncompleteOpusStatsWithTotal(
    int count,
    String size,
    String total,
  ) {
    return '未完成 .opus.incomplete $count 个 · $size · 合计 $total';
  }

  @override
  String wavCleanupPartialWavStats(int count, String size) {
    return '未完成 .wav.part $count 个 · $size';
  }

  @override
  String wavCleanupTotalStats(String size) {
    return '合计 $size';
  }

  @override
  String wavCleanupRawOpusStats(int count, String size) {
    return '加密原始文件 .opus.bin $count 个 · $size（不计入合计）';
  }

  @override
  String wavCleanupReclaimableSummary(int count, String size) {
    return '可清理 $count 个 · 约 $size';
  }

  @override
  String get wavCleanupScanNote => '扫描结果；执行时会重新校验每个文件，不匹配的会保留。';

  @override
  String get wavCleanupSelectPrompt => '勾选要清理的 WAV（默认不选）：';

  @override
  String wavCleanupSelectedTotal(int count, String size) {
    return '已选 $count 个 · 约 $size';
  }

  @override
  String get wavCleanupNoWav => '本地没有 WAV 副本。';

  @override
  String get wavCleanupNothingCleanable =>
      '没有可清理的 WAV。只有同时存在唯一 Opus、WAV 头/大小匹配且未被录音或播放占用的录音才会列出；下方是跳过原因统计。';

  @override
  String wavCleanupClaimSkips(int count) {
    return '$count 个 WAV 的设备端删除待确认，暂不清理。';
  }

  @override
  String wavCleanupOtherSkips(int count) {
    return '$count 个 WAV 暂不清理（缺少唯一 Opus，或大小/头/时间不匹配）。';
  }

  @override
  String wavCleanupStalePartialsStats(int count, String size) {
    return '未完成的 .wav.part / .opus.part $count 个 · $size（闲置超过 10 分钟）';
  }

  @override
  String get wavCleanupPartialsButton => '清理未完成文件（.part）';

  @override
  String wavCleanupPartialFailedCount(int count) {
    return '$count 个文件未能删除';
  }

  @override
  String get wavCleanupRunning => '正在清理，请勿退出…';

  @override
  String get wavCleanupDateUnknown => '日期未知';

  @override
  String get deviceCommandBusy => '正在处理设备指令，请稍候';

  @override
  String get deviceDisconnectBlockedRecording => '录音中不能断开连接';

  @override
  String get deviceTakeOpenHint => '设备可能仍在录音，请先结束录音';

  @override
  String get deviceTakeUnknownHint => '录音状态待确认；点「开始录音」会先检查设备是否仍在录音，或点「结束录音」收尾。';

  @override
  String get deviceBatteryReading => '电量读取中…';

  @override
  String get deviceSectionPairing => '配对绑定';

  @override
  String get deviceBound => '已绑定';

  @override
  String get deviceBind => '绑定';

  @override
  String get deviceBoundTooltip => '当前设备已绑定';

  @override
  String get deviceUnboundTooltip => '当前设备未绑定';

  @override
  String get deviceSectionInfo => '设备信息';

  @override
  String get deviceInfoProduct => '产品';

  @override
  String get deviceInfoSerial => '序列号';

  @override
  String get deviceInfoFirmware => '固件版本';

  @override
  String get deviceInfoStorage => '存储';

  @override
  String get deviceSectionDanger => '危险操作';

  @override
  String get deviceFactoryResetWarning =>
      '恢复出厂会清除设备设置；设备端录音不会自动备份，请先在「录音库」的设备端下载需要保留的录音。';

  @override
  String get deviceFactoryReset => '恢复出厂设置';

  @override
  String get deviceFactoryResetConfirmTitle => '确定恢复出厂设置？';

  @override
  String get deviceFactoryResetConfirmBody1 => '将发送重置指令，设备将恢复默认设置。';

  @override
  String get deviceFactoryResetConfirmBody2 =>
      '本操作不会自动备份设备端录音，请先在「录音库」的设备端下载需要保留的录音。';

  @override
  String get deviceFactoryResetConfirmAction => '确认恢复出厂设置';

  @override
  String get deviceRecordingActive => '录音中…';

  @override
  String get deviceSyncClock => '同步设备时钟';

  @override
  String get deviceMicLabel => '麦克风';

  @override
  String get deviceBoxLabel => '充电盒';

  @override
  String get deviceResetBlockedTransfer => '正在传输录音，请稍候';

  @override
  String get deviceResetBlockedProcessing => '正在处理录音，请稍候';

  @override
  String get deviceResetBlockedStarting => '正在开始录音，请稍候';

  @override
  String get deviceResetBlockedSaving => '正在保存录音，请稍候';

  @override
  String get deviceResetBlockedGeneric => '当前无法恢复出厂设置';

  @override
  String get devicePairBlockedRecording => '录音中不能绑定或解绑，请先结束录音';

  @override
  String get devicePairBlockedTakeUnknown => '录音状态待确认，请先结束录音再绑定或解绑';

  @override
  String get deviceConnectingDevice => '正在连接设备…';

  @override
  String get deviceOfflineHint => '设备已断开。点下方按钮扫描并重新连接。';

  @override
  String get deviceScanning => '正在扫描…';

  @override
  String get deviceReconnectBound => '重新连接已绑定设备';

  @override
  String get deviceScanAndConnect => '扫描并连接';

  @override
  String get deviceBoundOnDevice => '设备端已绑定';

  @override
  String get deviceNoDeviceTitle => '尚未连接设备';

  @override
  String get deviceScanHint => '扫描附近的 soundcore Work（D3200）并连接。';

  @override
  String get deviceOfflineSemantics => '设备离线，蓝牙连接已断开';

  @override
  String get onboardTipRecordBody => '按下按键开始录音\n再次按下即可结束';

  @override
  String get onboardTipWearTitle => '佩戴麦克风';

  @override
  String get onboardTipWearBody => '推开磁吸垫片\n夹在衣物边缘';

  @override
  String get onboardNext => '下一步';

  @override
  String get onboardTipSyncTitle => '下载录音';

  @override
  String get onboardTipSyncBody => '在设置中开启自动传输，可下载设备上的录音';

  @override
  String get onboardGotIt => '我知道了';

  @override
  String get onboardCloseGuide => '关闭引导';

  @override
  String get onboardConnectSuccess => '连接成功';

  @override
  String get onboardConnectLost => '连接已断开';

  @override
  String get onboardConnectLostBody => '设备连接已断开，请关闭后重新扫描并连接。';

  @override
  String get onboardConnectFailedDetails => '连接失败详情';

  @override
  String get scanGuideTitle => '将麦克风放入充电盒';

  @override
  String get scanGuideBody => '短按充电盒下方按钮完成连接';

  @override
  String get scanWaitingBroadcast => '正在等待设备广播…';

  @override
  String scanAdsSeen(int count) {
    return '已见 $count 台 BLE 设备，无匹配 D3200 — 请重启录音豆后重试';
  }

  @override
  String get scanFoundDevices => '发现设备，点选连接';

  @override
  String get scanScanningMore => '继续扫描中…';

  @override
  String get scanConnectingPill => '连接中';

  @override
  String scanDeviceMacTail(String tail) {
    return 'MAC 尾号 $tail';
  }

  @override
  String scanDeviceIdTail(String tail) {
    return 'ID 尾号 $tail';
  }

  @override
  String get scanStatusBound => '本机已绑定';

  @override
  String get scanStatusUnpaired => '未配对';

  @override
  String get scanStatusBoundElsewhere => '已被其他设备绑定';

  @override
  String get scanBoundElsewhereTitle => '该设备已被其他设备绑定';

  @override
  String scanBoundElsewhereBody(String name, String tail) {
    return '「$name」（$tail）已被其他设备绑定，可能属于他人。继续连接会尝试将其绑定到本机。';
  }

  @override
  String get scanBoundElsewhereConfirm => '继续连接';

  @override
  String get scanUnknownDeviceName => '未知 BLE 设备';

  @override
  String get settingsPageTitle => '偏好设置';

  @override
  String get settingsCategoryGeneral => '通用';

  @override
  String get settingsCategoryAudioDevice => '音频与设备';

  @override
  String get settingsCategorySpeech => '语音';

  @override
  String get settingsCategoryStorageDiagnostics => '存储与诊断';

  @override
  String get settingsThemeTitle => '外观主题';

  @override
  String get settingsThemeSubtitle => '「跟随系统」会随 macOS 的浅色或深色外观即时切换。';

  @override
  String get settingsThemeSystem => '跟随系统';

  @override
  String get settingsThemeLight => '浅色';

  @override
  String get settingsThemeDark => '深色';

  @override
  String get settingsSectionGeneral => '通用';

  @override
  String get settingsSectionTransfer => '传输';

  @override
  String get settingsAutoTransferTitle => '自动传输';

  @override
  String get settingsAutoTransferSubtitleActive => '正在传输设备端未导出录音…';

  @override
  String get settingsAutoTransferSubtitleIdle => '自动下载设备上的历史录音';

  @override
  String get settingsSectionAudioProfile => '录音声场';

  @override
  String get settingsAudioProfileNote => '只影响虚拟麦克风输出，不改变设备内的原始录音。';

  @override
  String get settingsSectionRetention => '录音存储与保留';

  @override
  String get settingsAutoDeleteTitle => '用完自动清理设备录音';

  @override
  String get settingsAutoDeleteSubtitle =>
      '由本 App 开始并正常结束的录音，在 Mac 本地副本校验完整后会自动从设备删除；设备按键开始、暂停过或断连过的录音会保留，Mac 副本和文字稿不受影响。';

  @override
  String get settingsAutoWavTitle => '额外保存 WAV 副本';

  @override
  String get settingsAutoWavSubtitle =>
      '开启后，新录音会额外保存一份 48 kHz WAV（约 5.76 MB/分钟），占用更多存储空间。';

  @override
  String get settingsSectionAsr => '语音转文字';

  @override
  String get settingsLocalStorageTitle => '本地录音目录';

  @override
  String get settingsLocalStorageSubtitle =>
      '已导出的录音保存在本机；当新录音与旧录音编号重复时，被移出的旧文件会存放在隔离目录。';

  @override
  String get settingsOpenExportsAction => '打开目录';

  @override
  String get settingsExportsMissing => '本地录音目录还不存在';

  @override
  String get settingsExportsOpenFailed => '无法打开本地录音目录';

  @override
  String get settingsSectionAudioPipeline => '音频链路';

  @override
  String get settingsAudioPipelineMicLabel => '虚拟麦克风';

  @override
  String get settingsAudioPipelineFormatLabel => '格式';

  @override
  String get settingsAudioPipelineFormatValue => '48 kHz / PCM16 / 单声道';

  @override
  String get settingsAudioPipelineTargetLabel => '目标设备';

  @override
  String get settingsSectionDiagnostics => '音频桥接与诊断';

  @override
  String get settingsSectionNotifications => '提醒';

  @override
  String get settingsSectionStartup => '启动与窗口';

  @override
  String get settingsSaveWriteFailed => '保存失败：无法写入设置';

  @override
  String get settingsWifiJoinModeTitle => '加入设备热点的方式';

  @override
  String get settingsWifiJoinModeAuto => '自动（推荐）';

  @override
  String get settingsWifiJoinModeManual => '手动';

  @override
  String get settingsWifiCapabilityNamed => '当前网络名可读，导出后会切回该网络。';

  @override
  String get settingsWifiCapabilityUnnamed => '读不到当前网络名：导出后会断开热点并由系统自动回连。';

  @override
  String get settingsWifiCapabilityNotAssociated => '当前未连接 Wi‑Fi：导出后会断开热点。';

  @override
  String get settingsWifiCapabilityOff => 'Wi‑Fi 未打开，自动连接前需要先打开。';

  @override
  String get settingsWifiCapabilityUnknown =>
      '无法检测当前 Wi‑Fi 状态；导出时不会自动连接，请手动加入设备热点。';

  @override
  String get connectionAutoRestoreGuardTitle => '防止蓝牙耳机抢走麦克风';

  @override
  String connectionAutoRestoreGuardSubtitle(String device) {
    return '默认关闭：即默认输入守护（自动切回默认输入）。仅当你原本使用 $device 作为默认输入，且因蓝牙耳机戴上或摘下被系统切走时，尝试自动切回；手动切换输入时通常不会自动切回，实际表现取决于系统如何触发切换。';
  }

  @override
  String get connectionBluetoothConnectedRecording => '已连接 · 录音中';

  @override
  String get connectionBluetoothBoundNotConnected => '已绑定，未连接';

  @override
  String get connectionStatusNotChecked => '未检测';

  @override
  String get connectionDriverNotInstalled => '未安装';

  @override
  String get connectionDriverInstalledUnavailable => '已安装，设备不可用';

  @override
  String get connectionDriverInstalled => 'D3200Mic.driver 已安装';

  @override
  String connectionSystemInputOtherDevice(String device) {
    return '其他设备（不是 $device）';
  }

  @override
  String connectionSystemInputNamedDevice(String name, String device) {
    return '$name（不是 $device）';
  }

  @override
  String get connectionSystemInputUnreadable => '无法读取系统默认输入';

  @override
  String connectionDefaultInputSetToast(String device) {
    return '已设为默认输入：$device';
  }

  @override
  String connectionDefaultInputSwitchFailedToast(String device) {
    return '未能自动切换，已尝试打开系统设置；若系统设置未打开，请手动打开「系统设置 → 声音 → 输入」选择 $device。';
  }

  @override
  String get connectionBluetoothDeviceLabel => '蓝牙设备';

  @override
  String get connectionDriverLabel => '驱动';

  @override
  String get connectionSystemInputLabel => '系统输入';

  @override
  String get notifyMasterTitle => '启用提醒';

  @override
  String get notifyMasterSubtitle => '总开关：关闭后不再显示应用内提醒与提示音；各类提醒保留各自设置。';

  @override
  String get notifyRecordingInterruptedTitle => '录音意外中断';

  @override
  String get notifyRecordingInterruptedSubtitle => '设备连接中断、录音意外结束时提示。';

  @override
  String get notifyLowBatteryTitle => '设备电量低';

  @override
  String get notifyLowBatterySubtitle => '设备电量不足、可能中断录音时提示。';

  @override
  String get notifyBridgeUnhealthyTitle => '桥接未就绪';

  @override
  String get notifyBridgeUnhealthySubtitle => '虚拟麦克风暂时无法送出声音时提示。';

  @override
  String get notifyTranscriptionDoneTitle => '后台转写完成';

  @override
  String get notifyTranscriptionDoneSubtitle => '后台转写完成且超过 30 秒时提醒，避免打断当前操作。';

  @override
  String get notifyInputGuardPausedTitle => '自动切回暂停';

  @override
  String get notifyInputGuardPausedSubtitle => '「防止蓝牙耳机抢走麦克风」连续触发后暂停时提示。';

  @override
  String get notifyAlertSoundTitle => '提示音';

  @override
  String get notifyAlertSoundSubtitle => '应用内提醒出现时播放系统提示音。';

  @override
  String get startupOpenLoginItemsFailed => '无法打开登录项设置，请手动打开「系统设置 → 通用 → 登录项」。';

  @override
  String get startupLoginItemBusy => '正在处理登录项状态…';

  @override
  String get startupLoginItemLoading => '正在读取登录项状态…';

  @override
  String get startupLaunchAtLoginTitle => '登录时自动启动';

  @override
  String get startupLaunchAtLoginSubtitle => '登录 macOS 后自动在菜单栏启动（使用系统登录项）。';

  @override
  String get startupLoginItemApprovalHint =>
      '系统已登记，但还需要允许本 App。请打开登录项设置并开启本 App。';

  @override
  String get startupOpenLoginItems => '打开登录项设置';

  @override
  String get startupSilentStartTitle => '静默启动';

  @override
  String get startupSilentStartSubtitle => '启动后只显示菜单栏图标，不自动打开主窗口。仍可从菜单栏打开工作台。';

  @override
  String get startupHideOnCloseTitle => '关闭窗口时隐藏到菜单栏';

  @override
  String get startupHideOnCloseSubtitleOn => '点关闭按钮时隐藏主窗口，App 和菜单栏图标继续运行。';

  @override
  String get startupHideOnCloseSubtitleOff =>
      '点关闭按钮时退出 App。录音中会先安全结束本次录音，不会截断设备文件。';

  @override
  String get bridgeLogOpenFailed => '无法打开桥接日志';

  @override
  String get bridgeLogEmpty => '桥接日志为空';

  @override
  String bridgeLogCopiedTail(int lines) {
    return '已复制最近 $lines 行';
  }

  @override
  String get bridgeLogReadFailed => '无法读取桥接日志';

  @override
  String get bridgeLogTitle => '桥接日志';

  @override
  String get bridgeLogSubtitleExists => '排查 soundcore Work 没有声音、音频桥接重启等问题';

  @override
  String get bridgeLogSubtitleMissing => '还没有日志；音频桥接启动后会自动生成';

  @override
  String get bridgeLogCopyTail => '复制最近 50 行';

  @override
  String get bridgeLogOpen => '打开';

  @override
  String get bridgeMonitorIdleSleepTitle => '空闲时暂停音频监听';

  @override
  String get bridgeMonitorIdleSleepSubtitle =>
      '空闲时暂停后台音频监听，通常可让菜单栏的麦克风指示灯熄灭；极少数情况下开始录音会短暂延迟，等待监听恢复。下次音频桥接启动后生效。';

  @override
  String settingsDiagnosticsExportSuccess(String name, int bytes) {
    return '已导出诊断包：$name（$bytes 字节，已脱敏）';
  }

  @override
  String get settingsDiagnosticsExportFailed =>
      '导出失败：无法写入诊断包。请检查目标文件夹的写入权限，或重新选择文件夹后重试。';

  @override
  String get settingsQuarantineMissing =>
      '尚未创建隔离目录：当新录音与已有录音编号重复、需要隔离旧文件时才会创建。';

  @override
  String get settingsQuarantineOpenFailed =>
      '无法打开隔离目录。请稍后重试，或在 Finder 中查看导出目录下的 .quarantine 文件夹。';

  @override
  String get settingsDiagnosticsExportAction => '导出…';

  @override
  String get settingsDiagnosticsBundleTitle => '故障诊断包';

  @override
  String get settingsDiagnosticsBundleSubtitle => '导出已脱敏的诊断信息，便于排查音频、连接或转写问题。';

  @override
  String get settingsOpenQuarantineAction => '隔离目录';

  @override
  String get settingsDeviceRecheckAction => '重新校验并删除设备副本';

  @override
  String get settingsDeviceCleanupTitle => '清理设备残留录音';

  @override
  String get settingsDeviceCleanupSubtitle =>
      '列出仍留在设备上的录音副本，重新校验后可逐条删除；Mac 本地副本会保留。';

  @override
  String get settingsDeviceCleanupAction => '清理…';

  @override
  String get settingsDeviceRecheckReasonLocalIncomplete => '本地副本尚未确认完整';

  @override
  String get settingsDeviceRecheckReasonManifestPending => '设备清单中尚未列出该设备副本';

  @override
  String get settingsDeviceRecheckReasonManifestStale => '设备副本在结束录音后发生变化';

  @override
  String get settingsDeviceRecheckReasonDeviceBusy => '设备当前忙碌或在录音';

  @override
  String get settingsDeviceRecheckReasonAwaitingConfirmation => '设备尚未确认删除结果';

  @override
  String get settingsDeviceRecheckReasonPausedTake => '本次录音包含暂停';

  @override
  String get settingsDeviceRecheckReasonInterruptedTake => '录音过程中连接中断';

  @override
  String get settingsDeviceRecheckReasonDeviceKeyTake => '不是由本 App 结束的录音';

  @override
  String get settingsDeviceRecheckReasonManifestMismatch => '设备副本与本地副本不一致';

  @override
  String get settingsDeviceRecheckReasonAckRejected => '设备拒绝了删除请求';

  @override
  String get settingsDeviceRecheckReasonStillPresent => '设备上仍有该设备副本';

  @override
  String get settingsDeviceRecheckReasonSupersededByNewTake => '已开始新录音，上一条不再删除';

  @override
  String get settingsDeviceRecheckReasonFileIdReused => '设备副本编号发生变化';

  @override
  String get settingsDeviceRecheckReasonAutoDeleteDisabled => '未开启「用完自动清理设备录音」';

  @override
  String get settingsDeviceRecheckReasonListTimeout => '读取设备清单超时';

  @override
  String get settingsDeviceRecheckReasonDisconnected => '设备连接已断开';

  @override
  String get settingsDeviceRecheckReasonConfirmed => '删除未完成';

  @override
  String get settingsDeviceRecheckReasonUnknown => '当前条件不满足';

  @override
  String get settingsDeviceRecheckStatusPendingLocalConfirmed =>
      '本地实时副本已收全 · 设备副本待删除';

  @override
  String get settingsDeviceRecheckStatusPending => '设备副本待删除';

  @override
  String get settingsDeviceRecheckStatusDeletedLocalConfirmed =>
      '本地副本已确认 · 设备副本已删除';

  @override
  String get settingsDeviceRecheckStatusDeleted => '设备副本已删除';

  @override
  String get settingsDeviceRecheckStatusUnknown => '删除状态未知 · 设备副本可能仍在';

  @override
  String get settingsDeviceRecheckStatusKeptLocalIncomplete =>
      '本地副本未确认 · 设备副本已保留';

  @override
  String get settingsDeviceRecheckStatusKeptManifestMismatch =>
      '本地副本已确认 · 设备副本与本地不一致，已保留';

  @override
  String get settingsDeviceRecheckStatusKeptManifestStale =>
      '设备副本在结束录音后发生变化 · 已保留';

  @override
  String get settingsDeviceRecheckStatusKeptPausedTake => '本次录音包含暂停 · 设备副本已保留';

  @override
  String get settingsDeviceRecheckStatusKeptInterruptedTake =>
      '录音过程中连接中断 · 设备副本已保留';

  @override
  String get settingsDeviceRecheckStatusKeptDeviceKeyTake =>
      '不是由本 App 结束的录音 · 设备副本已保留';

  @override
  String get settingsDeviceRecheckStatusKeptAutoDeleteDisabled =>
      '未开启自动清理 · 设备副本已保留';

  @override
  String get settingsDeviceRecheckStatusKeptAckRejected =>
      '设备拒绝了删除请求 · 设备副本已保留';

  @override
  String get settingsDeviceRecheckStatusKeptStillPresent =>
      '设备上仍有该设备副本 · 可重试删除';

  @override
  String get settingsDeviceRecheckStatusKeptSuperseded => '已开始新录音 · 上一条设备副本已保留';

  @override
  String get settingsDeviceRecheckStatusKeptFileIdReused => '设备副本编号已变化 · 已保留';

  @override
  String get settingsDeviceRecheckStatusKeptLocalConfirmed =>
      '本地副本已确认 · 设备副本已保留';

  @override
  String get settingsDeviceRecheckStatusKept => '设备副本已保留';

  @override
  String settingsDeviceRecheckKept(String reason) {
    return '保留：$reason';
  }

  @override
  String settingsDeviceRecheckUnavailableWithReason(
    String reason,
    String hint,
  ) {
    return '不可用：$reason。$hint';
  }

  @override
  String settingsDeviceRecheckUnavailable(String hint) {
    return '不可用：当前无法确认。$hint';
  }

  @override
  String get settingsDeviceRecheckUnavailableHint =>
      '请先连接设备、开启「用完自动清理设备录音」，并等待录音、导出或清理结束后重试';

  @override
  String get settingsDeviceRecheckResultDeleted => '已删除设备副本';

  @override
  String get settingsDeviceRecheckConfirmTitle => '确认删除设备副本？';

  @override
  String get settingsDeviceRecheckConfirmBody =>
      '只会在同一套完整性与设备清单校验通过时请求删除设备副本；Mac 本地副本会保留。此操作无法撤销。';

  @override
  String get settingsDeviceRecheckConfirmDelete => '确认删除';

  @override
  String get settingsDeviceRecheckEmpty => '没有可重新校验的设备副本。';

  @override
  String get settingsDeviceRecheckRun => '重新校验';

  @override
  String get bridgeStatusLabel => '桥接状态';

  @override
  String asrSettingsTimeoutRangeError(int minMs, int maxMs, int defaultMs) {
    return '请求超时需为 $minMs–$maxMs 毫秒（即 1–120 秒，默认 $defaultMs）';
  }

  @override
  String asrSettingsChunkRangeError(
    int minSeconds,
    int maxSeconds,
    int defaultSeconds,
  ) {
    return '批量分块需为 $minSeconds–$maxSeconds 的整数秒（默认 $defaultSeconds）';
  }

  @override
  String asrSettingsUnsavedSnack(String error) {
    return '未保存：$error';
  }

  @override
  String asrSettingsNotTestedSnack(String error) {
    return '未实测：$error';
  }

  @override
  String get asrSettingsSwitchTitle => '录音时自动转写';

  @override
  String get asrSettingsLoadingConfig => '正在读取服务配置…';

  @override
  String get asrSettingsBaseUrlLabel => '服务地址';

  @override
  String get asrSettingsHideKeyTooltip => '隐藏 API Key';

  @override
  String get asrSettingsShowKeyTooltip => '显示 API Key';

  @override
  String get asrSettingsClearSavedKey => '清除已保存的 API Key';

  @override
  String get asrSettingsClearKeyPending => '保存后将清除 API Key';

  @override
  String get asrSettingsModelLabel => '模型';

  @override
  String get asrSettingsModelHint => '留空使用服务端默认';

  @override
  String get asrSettingsLanguageLabel => '语言';

  @override
  String get asrSettingsLanguageHint => 'zh / en；留空自动';

  @override
  String get asrSettingsProtocolHint =>
      '原生 /inference 固定使用批量模式；API Key 可留空（匿名发送）。';

  @override
  String get asrSettingsChunkLabel => '批量分块（秒）';

  @override
  String asrSettingsDefaultHint(int value) {
    return '默认 $value';
  }

  @override
  String get asrSettingsTimeoutLabel => '请求超时（毫秒）';

  @override
  String get asrSettingsTesting => '正在实测…';

  @override
  String get asrSettingsTestAction => '发送测试音频';

  @override
  String get asrSettingsSaveAction => '保存';

  @override
  String get asrSettingsSubtitleUnconfigured => '未配置 ASR 服务；填写地址后即可开启。';

  @override
  String get asrSettingsSubtitleUnavailable => 'ASR 服务不可用，功能已停用；录音不受影响。';

  @override
  String get asrSettingsSubtitleStarting => '正在连接 ASR 服务…录音中实时显示初稿。';

  @override
  String get asrSettingsSubtitleReady => 'ASR 服务已就绪。录音中实时显示初稿，结束后整段精修。';

  @override
  String get asrSettingsSubtitleFailed => 'ASR 服务会话中断；录音不受影响。';

  @override
  String get asrSettingsSubtitleStopped => '开启后录音中实时显示文字初稿，结束后整段精修。默认关闭。';

  @override
  String get asrSettingsTestResultHint => '只证明服务接受上传并返回了响应；流式模式仍需真实录音验证。';

  @override
  String get presetLabelLocal => '本地服务';

  @override
  String get asrConfigModeAuto => '自动';

  @override
  String get asrConfigModeStream => '流式';

  @override
  String get asrConfigModeBatch => '批量';

  @override
  String get asrConfigProtocolOpenAi => 'OpenAI 兼容';

  @override
  String get asrConfigProtocolInference => '原生 /inference';

  @override
  String statusAutoRetry(String reason, int seconds) {
    return '$reason，$seconds 秒后自动重试…';
  }

  @override
  String get statusReasonDeviceNotFound => '未找到已绑定设备';

  @override
  String get statusReasonScanStartFailed => '扫描启动失败';

  @override
  String get statusAutoStartCancelled => '自动开始已取消';

  @override
  String get statusShortcutNotStarted => '快捷录音未开始';

  @override
  String get statusShortcutStarting => '正在开始快捷录音…';

  @override
  String get statusShortcutPreparingConnection => '快捷录音：正在准备连接…';

  @override
  String statusShortcutConnecting(String name) {
    return '快捷录音：正在连接 $name…';
  }

  @override
  String get statusNoActiveRecording => '当前没有录音';

  @override
  String get statusNoPausedRecording => '当前没有暂停的录音';

  @override
  String get statusCheckingBluetooth => '正在检查蓝牙…';

  @override
  String statusRestoringConnection(String name) {
    return '正在恢复 $name 的连接…';
  }

  @override
  String get statusScanningSoundcore => '正在扫描 soundcore Work（D3200）…';

  @override
  String statusConnectingTo(String name) {
    return '正在连接 $name…';
  }

  @override
  String statusBatchDownloaded(int count) {
    return '已下载 $count 个录音';
  }

  @override
  String statusBatchDownloadedPartial(int downloaded, int pending) {
    return '已下载 $downloaded 个录音，$pending 个未完成';
  }

  @override
  String get statusBatchDownloadStopped => '已停止批量下载';

  @override
  String get statusSelectedHaveLocalCopy => '所选录音均已有本地副本';

  @override
  String statusSavedCopies(int audios, int transcripts) {
    return '已另存 $audios 个录音、$transcripts 份转写';
  }

  @override
  String statusSavedCopiesWithFailures(int audios, int failed) {
    return '另存完成：$audios 个录音，$failed 个失败';
  }

  @override
  String statusDeletedLocal(int count) {
    return '已删除 $count 个本地录音';
  }

  @override
  String statusRenamedTo(String name) {
    return '已重命名为 $name';
  }

  @override
  String statusRenameSummaryRenamedUnchanged(int renamed, int unchanged) {
    return '已重命名 $renamed 个录音，$unchanged 个未修改';
  }

  @override
  String statusRenameSummaryAll(int renamed, int unchanged, int failed) {
    return '已重命名 $renamed 个录音，$unchanged 个未修改，$failed 个失败';
  }

  @override
  String statusRenameSummaryUnchanged(int count) {
    return '$count 个未修改';
  }

  @override
  String statusRenameSummaryUnchangedFailed(int unchanged, int failed) {
    return '$unchanged 个未修改，$failed 个失败';
  }

  @override
  String statusRenameSummaryFailed(int count) {
    return '$count 个失败';
  }

  @override
  String get statusDeleteUnavailable => '暂时无法删除';

  @override
  String get statusDeletingFiles => '正在删除文件…';

  @override
  String statusDeletingProgress(int index, int total) {
    return '正在删除 $index/$total…';
  }

  @override
  String get statusDeleteResultUnconfirmed => '删除结果未确认';

  @override
  String get statusPreparingDownload => '正在准备下载…';

  @override
  String get statusOpeningDeviceWifi => '正在开启设备 Wi‑Fi…';

  @override
  String statusConnectDeviceWifi(String ssid) {
    return '请连接 Wi‑Fi「$ssid」，然后点「继续导出」';
  }

  @override
  String get statusWifiTransferDecrypting => '正在通过 Wi‑Fi 传输并解密…';

  @override
  String get statusWifiTransferring => '正在通过 Wi‑Fi 传输…';

  @override
  String get statusExportFailed => '导出失败';

  @override
  String get statusCannotPlay => '无法播放';

  @override
  String statusPreparingPlaybackNamed(String name) {
    return '正在准备播放 $name…';
  }

  @override
  String statusPlayingNamed(String name) {
    return '正在播放 $name';
  }

  @override
  String get statusCredentialsCopied => '凭证已复制';

  @override
  String statusWifiCredentialsClipboard(String ssid, String password) {
    return 'SSID：$ssid\n密码：$password';
  }

  @override
  String get statusCurrentRecordingTitle => '当前录音';

  @override
  String get statusRecordingStopped => '已停止录音';

  @override
  String statusStateWithDuration(String label, int durationSec) {
    return '$label（${durationSec}s）';
  }

  @override
  String get statusRecordingSaving => '录音正在保存';

  @override
  String get statusExportingRecording => '正在导出录音';

  @override
  String get statusDeviceAlreadyRecording => '设备已在录音';

  @override
  String get statusDeviceRecordingUnknown => '无法确认设备录音状态';

  @override
  String get statusDeviceIdleUnconfirmed => '无法确认设备空闲，请重试';

  @override
  String get statusSavingPreviousTake => '正在保存上一段，将自动开始…';

  @override
  String statusLiveRecordingSaved(String name, String size) {
    return '实时录音已保存 $name（$size KB）';
  }

  @override
  String get statusDecryptFailedReconnect => '录音暂时无法解密，请重新连接设备后重试';

  @override
  String get statusLiveWaitingForFile => '实时传输：等待当前录音文件…';

  @override
  String get statusCheckingUnexported => '正在检查未导出录音…';

  @override
  String get statusWaitingForRecordingStart => '等待录音开始…';

  @override
  String get statusReceivingRecording => '正在接收录音…';

  @override
  String get statusAutoConnectingBound => '正在自动连接已绑定设备…';

  @override
  String get statusDeviceResetDone => '设备已重置';

  @override
  String get errorDeviceResetFailed => '重置失败';

  @override
  String get statusClockSynced => '时钟已同步';

  @override
  String get errorClockSyncFailed => '时钟同步失败';

  @override
  String get statusDeviceReady => '设备已就绪';

  @override
  String get statusDevicePrepareFailed => '设备准备失败，请重新连接';

  @override
  String get statusTranscriptionUnpersisted => '已转写但无法写入本地转写库，重启后可能丢失';

  @override
  String get statusSkipped => '已跳过';

  @override
  String statusWavCleanupPartialKept(int deleted, int kept) {
    return '已清理 $deleted 个 WAV，$kept 个已保留';
  }

  @override
  String get errorAllExported => '所有录音均已导出';

  @override
  String get errorSelectedExported => '所选录音均已导出';

  @override
  String get errorAppExiting => '应用正在退出';

  @override
  String get errorAutoTransferBusy => '正在自动传输，请稍后再试';

  @override
  String get errorBatchDownloadBusy => '正在批量下载，请稍后再试';

  @override
  String get errorConnectionInterrupted => '连接中断';

  @override
  String get errorDownloadCancelled => '下载已取消';

  @override
  String get statusDownloadFailed => '下载失败';

  @override
  String get errorRecordingInUse => '录音正在使用';

  @override
  String get errorBatchDownloadStoppedDisconnected => '连接中断，批量下载已停止';

  @override
  String get errorBatchDownloadStoppedRecordingInUse => '录音正在使用，批量下载已停止';

  @override
  String errorBatchDownloadIncomplete(int count) {
    return '有 $count 个录音未下载完成';
  }

  @override
  String get errorBatchDownloadInProgressExport => '批量下载进行中，请稍后再导出';

  @override
  String get errorConnectBleFirst => '请先通过 BLE 连接';

  @override
  String get errorConnectionSwitched => '连接已切换';

  @override
  String get errorConnectionNotKept => '连接未能保持';

  @override
  String get errorDeleteAfterSave => '录音保存后再删除';

  @override
  String get errorDeleteFailedRetry => '无法删除，请稍后重试';

  @override
  String errorDeleteUnconfirmedRefresh(int count) {
    return '$count 个录音未确认删除，请刷新后重试';
  }

  @override
  String get errorDestinationNotWritable => '无法写入所选文件夹，请更换位置后重试';

  @override
  String get errorDeviceAlreadyRecording => '设备已在录音，请先在设备上结束当前录音';

  @override
  String get errorDeviceBusyLater => '设备正忙，请稍后再试';

  @override
  String get errorDeviceBusyPressAgain => '设备正忙，请稍后再按一次操作按钮';

  @override
  String get errorDeviceDeleteConfirming => '设备端删除确认中，请稍后重试';

  @override
  String get errorDeviceMayBeRecording => '设备可能已在录音，请稍后重试';

  @override
  String get errorDeviceMayStillRecord => '设备可能仍在录音，请重新连接或先在设备上结束录音';

  @override
  String get errorDeviceNotReadyLive => '设备未就绪，无法接收实时录音';

  @override
  String get statusDevicePrepareTimeout => '设备准备超时，请重新连接';

  @override
  String get errorDeviceNotInScan => '设备已不在扫描结果中，请重新扫描';

  @override
  String get errorNoSavedDevice => '没有已保存的设备，请先扫描附近设备';

  @override
  String get errorDeviceStillRecordingDisconnect => '设备可能仍在录音，请先结束录音再断开连接';

  @override
  String get errorEncryptedFileCannotExport => '加密文件无法导出';

  @override
  String get errorExportingCannotConnect => '正在导出录音，暂时无法连接设备';

  @override
  String get errorExportingCannotStart => '正在导出录音，暂时无法开始新的录音';

  @override
  String get errorFileEmptyCannotPlay => '文件为空，无法播放';

  @override
  String get errorFileNotFound => '文件不存在';

  @override
  String errorFileFailureLine(String name, String reason) {
    return '$name：$reason';
  }

  @override
  String get errorRecordingFileMissing => '录音文件不存在';

  @override
  String get errorFileGoneRefresh => '文件已不存在，请刷新列表';

  @override
  String errorInvalidPlayableAudio(int bytes) {
    return '封装后的音频无效（${bytes}B）';
  }

  @override
  String get errorLocalDirInaccessible => '本地录音目录暂时不可访问，未删除任何录音；请检查权限后重试';

  @override
  String get errorNoFilesSelected => '未选择文件';

  @override
  String get errorNotConnectedDeleteAfterSave => '未连接；录音保存后再删除';

  @override
  String get errorPausedResumeOrStop => '录音已暂停，请继续或结束当前录音';

  @override
  String get errorPlaybackControlFailed => '无法控制播放，请重新打开录音';

  @override
  String get errorPlaybackFailedRedownload => '无法播放录音，请重新下载后重试';

  @override
  String get errorPlaybackSpeedFailed => '无法更改播放速度，请重试';

  @override
  String get errorPlayableFileFailed => '无法生成可播放文件';

  @override
  String get errorPreviousRecordingSaving => '上一段录音正在保存，请稍后再开始';

  @override
  String get errorRecordingNotFoundRedownload => '找不到录音，请重新下载';

  @override
  String get errorRecordingNotFoundRefresh => '录音不存在，请刷新后重试';

  @override
  String get errorShortcutScanTimeout => '未在 30 秒内找到已绑定的录音豆，请靠近设备后重试';

  @override
  String get errorShortcutTargetChanged => '快捷录音目标已变更，请重新连接后重试';

  @override
  String get errorShortcutConnectionEnding => '连接正在结束，请稍后重试';

  @override
  String get errorShortcutNoBoundDevice => '未找到已绑定的录音豆，请先在应用中连接设备';

  @override
  String get errorSpeakerNameTooLong => '说话人姓名不能超过 40 个字符';

  @override
  String get errorSpeakerNotFound => '说话人不存在';

  @override
  String get errorSaveBeforeReset => '录音保存后再重置';

  @override
  String get errorSaveBeforeExport => '录音保存后再导出';

  @override
  String get errorSavingTryAgainButton => '录音正在保存，请稍后再按一次操作按钮';

  @override
  String get errorTranscriptionBusy => '已有转写任务在进行';

  @override
  String get errorTranscriptionEmpty => '未识别到文字';

  @override
  String errorTranscriptionFailed(String detail) {
    return '转写失败：$detail';
  }

  @override
  String get errorTranscriptionInProgress => '正在转写录音，请稍后重试';

  @override
  String get errorTranscriptStoreUnreadable => '无法读取本地转写，请重启应用后重试';

  @override
  String get errorUnknownRecordingId => '无法识别录音编号';

  @override
  String get errorWavCleanupStale => '所选 WAV 已变化，请刷新后重试';

  @override
  String get errorWavCleanupTranscriptSaveFailed => '无法保存转写，WAV 已保留';

  @override
  String get errorWavCleanupTranscriptUnreadable => '无法读取本地转写，WAV 已保留';

  @override
  String get errorWavCleanupNothingSelected => '没有选择要清理的 WAV';

  @override
  String get errorTransferBusyRetry => '当前有导出/下载任务，请稍后重试';

  @override
  String get errorCannotStartRecording => '无法开始录音';

  @override
  String get errorSaveThenRetry => '录音保存后再试';

  @override
  String get errorWriteTranscriptFailed => '无法写入转写';

  @override
  String get errorCleanupStateWriteFailed => '无法记录清理状态';

  @override
  String get errorDisconnectedReconnect => '连接已断开，请重新连接后重试';

  @override
  String get errorDeviceWifiNotReady => '设备 Wi‑Fi 未就绪，请重新开始导出';

  @override
  String get errorSeekFailed => '无法跳转，请重试';

  @override
  String get errorDisconnectBlockedRecording => '录音中不能断开连接，请先结束录音';

  @override
  String get errorConnectBlockedRecording => '录音中不能连接设备，请先结束录音';

  @override
  String get errorPreviousSaveTimeout => '上一段录音保存超时，请稍后再开始';

  @override
  String get snapshotBusyDownloading => '正在下载…';

  @override
  String get snapshotBusyDeleting => '正在删除…';

  @override
  String get snapshotBusySyncing => '正在同步…';

  @override
  String get snapshotBusySaving => '正在保存…';

  @override
  String get snapshotBusyWorking => '正在处理…';

  @override
  String get snapshotStateSavingPrevious => '正在保存上一段…';

  @override
  String get snapshotStatusReceivingAudio => '正在收录音频';

  @override
  String snapshotStatusRecordedElapsed(String elapsed) {
    return '已录 $elapsed';
  }

  @override
  String get snapshotStatusPausedKept => '已暂停，设备仍保留本次录音';

  @override
  String get snapshotStatusDeviceButtonTake => '设备按键发起，请在录音豆上按键结束';

  @override
  String get snapshotStatusDeviceButtonTakePaused => '设备按键发起，请在录音豆上继续或结束';

  @override
  String get snapshotStatusTakeUnconfirmed => '录音状态待确认，请在录音豆上按键结束';

  @override
  String get detailDeviceTakeTitle => '设备按键发起';

  @override
  String get detailDeviceTakeHint => '请在录音豆上按键结束，设备原文件自动保留';

  @override
  String get deviceTakeReadOnly => '本次录音由设备按键发起，请在录音豆上操作';

  @override
  String get takeUnconfirmedReadOnly => '录音状态待确认，请在录音豆上操作';

  @override
  String get snapshotBridgeError => '桥接异常';

  @override
  String snapshotBridgeErrorReason(String reason) {
    return '桥接异常：$reason';
  }

  @override
  String snapshotBridgeErrorWithStep(String reason, String nextStep) {
    return '桥接异常：$reason；$nextStep';
  }

  @override
  String snapshotBridgeNotReadyReason(String reason) {
    return '桥接未就绪：$reason';
  }

  @override
  String snapshotBridgeNotReadyWithStep(String reason, String nextStep) {
    return '桥接未就绪：$reason；$nextStep';
  }

  @override
  String storageLocalSummary(int count, String size) {
    return '$count 个 · $size';
  }

  @override
  String storagePendingDeleteLabel(int count) {
    return '待自动删除 $count';
  }

  @override
  String storageWavSummary(int count, String size) {
    return 'WAV $count · 可清理约 $size';
  }

  @override
  String get errorListFilesFailed => '无法获取录音列表，请重试';

  @override
  String statusRecordingCount(int count) {
    return '$count 条录音';
  }

  @override
  String get errorRefreshTimeout => '刷新超时，请下拉重试';

  @override
  String get errorLoadAllRecordingsFailed => '无法获取全部录音，请刷新重试';

  @override
  String statusListingFilesCount(int count) {
    return '正在获取录音列表…（$count 条）';
  }

  @override
  String statusRecordingsPageTimeout(int count, int page) {
    return '$count 条录音（第 $page 页无响应）';
  }

  @override
  String get statusExportsUpToDate => '已导出录音已是最新';

  @override
  String statusAutoTransfer(int completed, int total, String title) {
    return '自动传输 $completed/$total · $title';
  }

  @override
  String statusAutoTransferProgress(
    int completed,
    int total,
    int percent,
    String received,
    String expected,
    String title,
  ) {
    return '自动传输 $completed/$total $percent% · $received / $expected · $title';
  }

  @override
  String statusAutoTransferUnknownSize(
    int completed,
    int total,
    String received,
    String title,
  ) {
    return '自动传输 $completed/$total · 已收 $received（大小未知） · $title';
  }

  @override
  String errorAutoTransferFailed(int count) {
    return '有 $count 条录音自动传输失败，刷新后将重试';
  }

  @override
  String statusAutoTransferDone(int count) {
    return '已自动传输 $count 条录音';
  }

  @override
  String get statusAutoTransferIncomplete => '自动传输未完成';

  @override
  String statusMicBoxBattery(String mic, String box) {
    return '麦克风 $mic% · 充电盒 $box%';
  }

  @override
  String get statusCharging => '充电中…';

  @override
  String get statusNotCharging => '未充电';

  @override
  String get statusFileListRejected => '设备拒绝了录音列表请求';

  @override
  String get errorFileListRejectedFirmware => '设备拒绝了录音列表请求，当前固件可能需要官方 App 授权';

  @override
  String get statusFileDeleted => '文件已删除';

  @override
  String get statusDeleteFailed => '删除失败';

  @override
  String get statusUnbound => '已解绑（可重新扫描连接）';

  @override
  String get statusUnbindUnconfirmed => '解绑结果未确认';

  @override
  String get errorUnbindUnconfirmed => '解绑结果未确认，请重新连接后确认设备状态';

  @override
  String get statusUnbindFailed => '解绑失败';

  @override
  String get errorUnbindFailed => '解绑失败，请重新连接后重试';

  @override
  String get statusBindUnconfirmed => '绑定结果未确认';

  @override
  String get errorBindUnconfirmed => '绑定结果未确认，请重新连接后确认绑定状态';

  @override
  String get statusBindFailed => '绑定失败';

  @override
  String get errorBindFailed => '绑定失败，请重新连接后重试';

  @override
  String get statusBindConfirmUnconfirmed => '绑定确认结果未确认';

  @override
  String get errorBindConfirmUnconfirmed => '绑定确认结果未确认，请重新连接后确认绑定状态';

  @override
  String get statusBindConfirmFailed => '绑定确认失败';

  @override
  String statusDownloadingFile(String title) {
    return '正在下载 $title…';
  }

  @override
  String statusDownloadedFile(String title) {
    return '已下载 $title';
  }

  @override
  String get statusDownloadCancelled => '已取消下载';

  @override
  String get errorDownloadFailed => '下载失败，请重新连接设备后重试';

  @override
  String statusDownloadingProgress(
    int percent,
    String received,
    String expected,
    String title,
  ) {
    return '正在下载 $percent% · $received / $expected · $title';
  }

  @override
  String statusDownloadingUnknownSize(String received, String title) {
    return '正在下载 · 已收 $received（大小未知） · $title';
  }

  @override
  String statusConnectWifiHotspot(String ssid) {
    return '请连接 Wi-Fi「$ssid」，等待网络就绪…';
  }

  @override
  String get statusAutoJoinHotspotFailed => '未能自动连接设备热点，请手动加入后点「继续导出」';

  @override
  String get errorExportWavConversionPartial => 'WAV 转码失败，部分文件未通过完整性校验，请重新导出。';

  @override
  String get errorExportWavConversionFailed => 'WAV 转码失败，请重新导出。';

  @override
  String get errorExportIntegrityFailed => '未通过完整性校验，请重新导出。';

  @override
  String get errorExportNoUsableFiles => '没有可用的导出文件，请重试';

  @override
  String get statusExportDoneNoFiles => '导出完成但没有完整文件';

  @override
  String statusExportedFiles(int count) {
    return '已导出 $count 个完整文件';
  }

  @override
  String statusExportedFilesDecrypted(int count) {
    return '已导出 $count 个完整文件（已解密）';
  }

  @override
  String get statusDeviceRecordingDeleted => '已删除设备端录音（本次）';

  @override
  String get statusDeleteUnconfirmed => '删除未确认';

  @override
  String get errorDeleteUnconfirmedReconnect => '删除结果未确认，请重连后刷新';

  @override
  String get errorDeleteUnconfirmedRetry => '删除结果未确认，请重试';

  @override
  String get wavCleanupStateCleanupRunning => '正在清理 WAV，请稍后重试';

  @override
  String get wavCleanupStateRecordingInUse => '录音正在使用，请结束后再清理';

  @override
  String get wavCleanupStateRecordingPaused => '录音已暂停，请结束后再清理';

  @override
  String get wavCleanupStateReceivingRecording => '正在接收录音，请结束后再清理';

  @override
  String get wavCleanupStateStartingRecording => '正在开始录音，请稍后重试';

  @override
  String get wavCleanupStateDeviceRecording => '设备正在录音，请结束后再清理';

  @override
  String get wavCleanupStatePreparingPlayback => '正在准备播放文件，请稍后重试';

  @override
  String get wavCleanupStateSavingRecording => '录音正在保存，请稍后重试';

  @override
  String get wavCleanupStateScanFailed => '无法读取本地录音目录，请稍后重试';

  @override
  String get wavCleanupStateOpusProbeFailed => 'Opus 抽检失败，WAV 已保留';

  @override
  String get wavCleanupStateDeviceDeleteClaimed => '设备端删除待确认，暂不清理';

  @override
  String get wavCleanupStateSkipBlocked => '当前状态不允许清理';

  @override
  String get wavCleanupStateSkipNotUniquePair => '不是唯一的 WAV + Opus 组合';

  @override
  String get wavCleanupStateSkipNotCatalogPath => '不是当前本地录音路径';

  @override
  String get wavCleanupStateSkipOpusUnverified => 'Opus 无法验证';

  @override
  String get wavCleanupStateSkipWavHeaderMismatch => 'WAV 头与 Opus 不匹配';

  @override
  String get wavCleanupStateSkipWavSizeMismatch => 'WAV 与 Opus 大小不匹配';

  @override
  String get wavCleanupStateSkipOpusNewer => 'Opus 比 WAV 新';

  @override
  String get wavCleanupStateSkipChanged => '文件已变化';

  @override
  String get localLibraryTranscriptStoreUnreadable => '转写库读取失败，已停止写盘';

  @override
  String get localLibraryTempFileCreateFailed => '无法创建临时文件';

  @override
  String get healthStarting => '桥接启动中';

  @override
  String get healthNextStepWaitStart => '等待桥接启动后重试';

  @override
  String get healthNextStepWaitAutoRetry => '等待桥接自动重试，或查看桥接日志';

  @override
  String get healthNextStepReinstallDriver => '重装驱动后重试';

  @override
  String get healthNextStepCheckPort => '确认 17890 端口空闲后重试';

  @override
  String get healthNextStepReleasePort => '释放 17890 端口再试';

  @override
  String get healthNextStepTcpBindFailed => '释放 17890 端口后重试';

  @override
  String get healthNextStepCheckMic => '检查麦克风权限后重试';

  @override
  String get healthNextStepWaitAutoRecover => '等待桥接自动恢复，或查看桥接日志';

  @override
  String get healthNextStepReinstallApp => '重新安装 App';

  @override
  String get healthReasonEngineNotReady => '音频引擎未就绪';

  @override
  String get healthReasonTcpNotReady => '音频通道尚未接通';

  @override
  String get healthReasonReadbackNotReady => '回读检测未就绪';

  @override
  String get healthReasonTcpBindFailed => '无法监听 17890 端口，正在重试';

  @override
  String healthDetailDriverMissing(String name) {
    return '未找到虚拟声卡 $name，请检查驱动';
  }

  @override
  String healthDetailDeviceIdFailed(String name) {
    return '无法绑定虚拟声卡 $name，请重装驱动';
  }

  @override
  String get healthDetailEngineStartFailed => '音频引擎启动失败，正在重试';

  @override
  String get healthDetailEngineRestartFailed => '音频引擎重启失败，正在重试';

  @override
  String get healthDetailEngineRecovered => '音频引擎已恢复';

  @override
  String get healthDetailSpawnFailed => '桥接进程启动失败，正在重试';

  @override
  String get healthDetailNotBundled => '未找到内置桥接程序，请重新安装 App';

  @override
  String get healthDetailHelperExited => '桥接进程已退出，正在重试';

  @override
  String get healthDetailTcpConnectFailed => '无法连接 App 的音频通道，请检查端口是否被占用';

  @override
  String get healthDetailTcpBindFailed => '无法监听 App 的音频端口 17890，正在自动重试';

  @override
  String get healthDetailMonitorIssue => '回读检测未就绪，请检查麦克风权限';

  @override
  String get healthDetailReadbackOk => '回读正常';

  @override
  String get healthDetailMonitorInterrupted => '回读检测中断，正在恢复';

  @override
  String get healthDetailOutputSilent => '未检测到虚拟麦克风输出，正在恢复';

  @override
  String get healthDetailOutputReady => '输出设备已就绪';

  @override
  String get healthDetailReadbackIdle => '回读检测空闲休眠';

  @override
  String get healthMicPermissionDetail =>
      '麦克风权限未授予，无声检测已停用，请在系统设置中允许 D3200 Bridge 使用麦克风';

  @override
  String get healthMicPermissionReason => '麦克风权限未授予，回读检测受限';

  @override
  String get healthMicPermissionNextStep => '在系统设置中允许麦克风';

  @override
  String get healthRetryingSuffix => '（正在重试）';

  @override
  String get healthLabelStarting => '启动中';

  @override
  String get healthLabelFailed => '异常';

  @override
  String get healthLabelNormalIdle => '正常（空闲）';

  @override
  String get healthLabelNormal => '正常';

  @override
  String get healthLabelNormalLimited => '正常（受限）';

  @override
  String get healthLabelNotReady => '未就绪';

  @override
  String get healthAxisUnknown => '未确认';

  @override
  String get healthAxisDegraded => '受限';

  @override
  String get healthAxisIdle => '空闲';

  @override
  String healthAxisSummary(String engine, String link, String readback) {
    return '引擎：$engine · 链路：$link · 回读：$readback';
  }

  @override
  String get noticeRecordingDisconnectedTitle => '录音已断开';

  @override
  String get noticeRecordingDisconnectedBody => '设备连接中断，本次录音已结束。';

  @override
  String get noticeLowBatteryTitle => '录音豆电量低';

  @override
  String get noticeLowBatteryBody => '请尽快充电，避免录音中断。';

  @override
  String get noticeBridgeUnhealthyTitle => '桥接未就绪';

  @override
  String get noticeBridgeUnhealthyBody => '虚拟麦克风暂时无法送出声音，请打开设置查看原因。';

  @override
  String get noticeTranscriptionDoneTitle => '转写完成';

  @override
  String get noticeTranscriptionDoneBody => '后台转写已生成结果，可在本地库查看。';

  @override
  String get diagHeaderTitle => '# 诊断信息';

  @override
  String diagHeaderGeneratedAt(String time) {
    return '- 生成时间: $time';
  }

  @override
  String diagHeaderSystem(String system) {
    return '- 系统: $system';
  }

  @override
  String diagHeaderLogLimit(int lines, int bytes) {
    return '- 日志上限: $lines 行 / $bytes 字节（每份）';
  }

  @override
  String get diagSectionStartup => '## 启动耗时';

  @override
  String get diagSectionAudioInput => '## 音频输入';

  @override
  String get diagSectionBridgeLog => '## 桥接日志';

  @override
  String get diagSectionAsrLog => '## ASR 日志';

  @override
  String get diagLogMissing => '(文件不存在)';

  @override
  String get diagLogEmpty => '(空)';

  @override
  String get diagLogUnreadable => '(日志不可读)';

  @override
  String get diagStartupNoRecords => '(无 [Startup] 记录)';

  @override
  String get diagAudioSnapshotUnavailable => '(音频输入快照不可用)';

  @override
  String get diagRedactedPassword => '密码=<redacted>';

  @override
  String diagWriteFailed(String error) {
    return '无法写入诊断包：$error';
  }

  @override
  String get loginItemLabelEnabled => '已开启';

  @override
  String get loginItemLabelRequiresApproval => '已注册，等待系统允许';

  @override
  String get loginItemLabelNotRegistered => '未开启';

  @override
  String get loginItemLabelUnsupported => '当前环境不支持自动设置';

  @override
  String get loginItemLabelError => '登录项状态异常';

  @override
  String get inputGuardPausedTitle => '默认输入守护已暂停';

  @override
  String get inputGuardPausedBody =>
      '检测到默认输入被反复切换，自动切回已暂停 60 秒。可在设置中关闭「自动切回默认输入」。';

  @override
  String asrLocalTranscriptionDoneBody(String name, String elapsed) {
    return '$name 已完成（耗时 $elapsed）';
  }

  @override
  String asrLocalElapsedSeconds(int seconds) {
    return '$seconds 秒';
  }

  @override
  String asrLocalElapsedMinutesSeconds(int minutes, int seconds) {
    return '$minutes 分 $seconds 秒';
  }

  @override
  String get asrLocalDone => '已转写文字稿';

  @override
  String get asrLocalMissingOpus => '缺少原始 .opus（.ogg 只是播放副本）';

  @override
  String get asrLocalUnsupportedFormat => '不支持的文件格式';

  @override
  String get asrLocalNotWav => '不是可识别的 WAV 文件';

  @override
  String get asrLocalUnsupportedWav =>
      'WAV 格式不受支持（需要 PCM16 单声道 16 kHz 或 48 kHz）';

  @override
  String get asrLocalWavNoAudio => 'WAV 没有音频数据';

  @override
  String get asrLocalRawOpusRequired => '需要原始 Opus 帧';

  @override
  String get asrLocalOpusDecodeFailed => 'Opus 解码失败';

  @override
  String get asrLocalFileChanged => '文件在转写期间发生变化';

  @override
  String get asrLocalFileUnreadable => '无法读取录音文件';

  @override
  String get asrSecretBackendKeychain => 'macOS Keychain';

  @override
  String get asrSecretBackendFile => 'App 容器内 0600 文件';

  @override
  String get asrSecretBackendMemory => '本次运行内存';

  @override
  String get asrSecretBackendFallback => '密钥后端';

  @override
  String get asrSecretKeychainOnlyMacos => 'Keychain 仅在 macOS 可用';

  @override
  String get asrSecretKeychainUnavailable => 'Keychain 不可用';

  @override
  String asrSecretKeychainUnavailableStatus(int status) {
    return 'Keychain 不可用（OSStatus $status）';
  }

  @override
  String get asrSecretKeychainProbeTimeout => 'Keychain 探测超时（3 s）';

  @override
  String get asrSecretKeychainChannelMissing => 'Keychain 通道未注册';

  @override
  String get asrSecretKeychainProbeFailed => 'Keychain 探测失败';

  @override
  String asrSecretKeychainProbeFailedWithError(String error) {
    return 'Keychain 探测失败：$error';
  }

  @override
  String get asrSecretFileChmodFailed => 'App 容器内密钥文件无法设置为 0600';

  @override
  String asrSecretFileUnavailable(String error) {
    return 'App 容器内密钥文件不可用：$error';
  }

  @override
  String get asrSecretKeyStateUnconfirmed => 'API Key 状态待确认，请重新保存设置';

  @override
  String get asrSecretPendingSaveRequiresKey =>
      '上次 ASR 保存未完成，请重新填写 API Key 或清除后重试';

  @override
  String get asrSecretKeySaveUnconfirmed => 'API Key 保存状态待确认，请重试';

  @override
  String get asrErrorJournalClearFailed => '配置已保存，但保存状态未清理，请重试';

  @override
  String get asrSecretClearTargetUnknown => '无法确认要清除的密钥后端，请重新填写 API Key';

  @override
  String get asrHealthNotConfigured => '未配置 ASR 服务地址';

  @override
  String get asrHealthInvalidUrl => 'ASR 服务地址无效（仅支持 http/https/ws/wss）';

  @override
  String get asrTestBusy => '已有一次实测在进行中，请等待它结束';

  @override
  String get asrErrorInvalidUrl =>
      '服务地址无效：仅支持 http/https/ws/wss，且不能包含账号、查询参数或片段';

  @override
  String get asrTestNewAddressNeedsKey =>
      '这是尚未保存的新地址：请填写该服务的 API Key（已保存的 Key 不会发往其他地址）';

  @override
  String get asrTestRequestFailed => 'ASR 服务请求失败，请检查服务地址与网络';

  @override
  String get asrTestEmptyText => '服务返回 200，但没有可识别的文本';

  @override
  String get asrTestNotText => '服务返回 200，但内容不是转写文本（可能是错误信息）；请检查服务地址与模型';

  @override
  String get asrTestSuccess => '服务接受上传并返回了文本；这只证明批量上传可转写，流式模式仍需真实录音验证';

  @override
  String asrTestAuthFailed(String status) {
    return '鉴权失败（HTTP $status）：请检查 API Key 是否属于该服务';
  }

  @override
  String get asrTestHttp400 => 'HTTP 400：模型名或参数不被接受，请检查模型、语言与音频格式';

  @override
  String get asrTestHttp404 => 'HTTP 404：端点不存在；服务地址不要带 /v1，填写服务根地址即可';

  @override
  String get asrTestHttp413 => 'HTTP 413：测试音频体积被服务拒绝';

  @override
  String get asrTestHttp415 => 'HTTP 415：服务不接受 WAV 上传格式';

  @override
  String get asrTestHttp422 => 'HTTP 422：请求参数不被接受，请检查模型与语言';

  @override
  String get asrTestHttp429 => 'HTTP 429：请求被限流，请稍后再试';

  @override
  String asrTestHttpServerError(int code) {
    return 'HTTP $code：服务端内部错误，请查看服务日志';
  }

  @override
  String asrTestHttpRejected(String code) {
    return 'HTTP $code：服务拒绝了这次上传';
  }

  @override
  String asrTestTimeout(int timeoutMs) {
    return '请求超时（$timeoutMs ms）：服务无响应，或模型首次加载较慢';
  }

  @override
  String asrErrorInvalidKeyNotSaved(String message) {
    return '$message；配置未保存';
  }

  @override
  String asrSecretUnsupportedBackend(String backend) {
    return '不支持的 API Key 存储（$backend）；请重新填写 API Key';
  }

  @override
  String asrSecretUnsupportedBackendClear(String backend) {
    return '不支持的 API Key 存储（$backend）；无法清除，请重新填写 API Key';
  }

  @override
  String asrSecretUnsupportedBackendSettings(String backend) {
    return '不支持的 API Key 存储（$backend）；请在设置中重新填写';
  }

  @override
  String get asrSecretJournalMarkFailed => '无法记录 API Key 保存状态，配置未保存；请重试';

  @override
  String asrErrorSaveFailedPending(String error, String pending) {
    return '配置保存失败：$error；$pending';
  }

  @override
  String asrErrorSaveFailed(String error) {
    return '配置保存失败：$error，请重试';
  }

  @override
  String asrErrorSaveFailedJournal(String error) {
    return '配置保存失败：$error；保存状态未能清理，请重试';
  }

  @override
  String get asrServiceSavedKeyFile =>
      '已保存。Keychain 不可用，API Key 已保存到 App 容器内的 0600 文件（仅当前用户可读），重启后无需重新填写。';

  @override
  String get asrServiceSavedKeyMemory =>
      '已保存。Keychain 与容器文件均不可用，API Key 仅保存在本次运行内存，重启后需重新填写。';

  @override
  String get asrServiceSavedKeyKeychain => '已保存，API Key 已存入 Keychain。';

  @override
  String asrServiceSavedKeyCleared(String backend) {
    return '已保存，已清除 API Key（$backend）。';
  }

  @override
  String get asrServiceSaved => '已保存。';

  @override
  String get asrServiceSavedNeedsUrl => '已保存；填写服务地址后即可开启在线转写。';

  @override
  String get asrHealthChecking => '正在检查 ASR 服务…';

  @override
  String asrHealthAvailable(String transport) {
    return 'ASR 服务可用（$transport）';
  }

  @override
  String asrHealthCheckFailed(String error) {
    return 'ASR 服务检查失败：$error';
  }

  @override
  String get asrHealthConnecting => '正在连接 ASR 服务…';

  @override
  String get asrHealthStreamInterruptedBatch => '流式会话已中断，后续录音改用批量模式';

  @override
  String asrHealthAuthFailedHttp(int status) {
    return 'ASR 服务鉴权失败（HTTP $status）';
  }

  @override
  String get asrHealthNoResponse => '无响应';

  @override
  String asrHealthUnavailableWithReason(String reason) {
    return 'ASR 服务不可用（$reason）';
  }

  @override
  String asrHealthReasonsJoin(String first, String second) {
    return '$first；$second';
  }

  @override
  String get asrHealthBatchNote => '批量模式仅验证连通/鉴权，未验证上传转写';

  @override
  String get asrHealthStreamProbeSkipped => '录音进行中，跳过 WebSocket 探测；流式传输未验证';

  @override
  String asrHealthWsAuthFailed(String status) {
    return 'ASR WebSocket 鉴权失败（HTTP $status）；请检查 API Key 或改用批量模式';
  }

  @override
  String asrSecretUnavailableMemory(String backend) {
    return 'API Key 不可用（$backend）：Key 只存在于进程内存，重启后已丢失；请在设置中重新填写';
  }

  @override
  String asrSecretUnavailableWithReason(String backend, String reason) {
    return 'API Key 不可用（$backend：$reason）；请在设置中重新填写';
  }

  @override
  String asrSecretUnavailable(String backend) {
    return 'API Key 不可用（$backend）；请在设置中重新填写';
  }

  @override
  String get asrSecretProbeUnavailable => '不可用';

  @override
  String asrSecretProbeReasonWithStatus(String reason, int status) {
    return '$reason（OSStatus $status）';
  }

  @override
  String asrHealthReady(String transport) {
    return 'ASR 服务已就绪（$transport）';
  }

  @override
  String get asrHealthStreamFallbackBatch => '流式不可用，已降级为批量模式';

  @override
  String get asrHealthStopped => '在线转写已停止';

  @override
  String get asrHealthNotEnabled => '未启用在线转写';

  @override
  String get asrHealthReconnecting => '配置已更新，正在重新连接 ASR 服务…';

  @override
  String asrHealthStreamDowngraded(String message) {
    return '流式不可用（$message），已降级为批量；批量上传转写尚未验证';
  }

  @override
  String asrHealthWsHandshakeFallback(String message) {
    return 'ASR WebSocket 握手失败：$message；服务可能只提供批量接口，请改用批量模式';
  }

  @override
  String asrHealthAuthFailedCode(String code) {
    return 'ASR 鉴权失败（$code）';
  }

  @override
  String asrHealthReconnectExhausted(int attempts) {
    return 'ASR 连接中断，重连 $attempts 次失败';
  }

  @override
  String asrHealthReconnectingAttempt(int attempt, int maxAttempts) {
    return 'ASR 连接中断，正在重连（$attempt/$maxAttempts）…';
  }

  @override
  String get asrSecretInvalidKeyFormat =>
      'API Key 格式无效：不能包含空格、换行或非 ASCII 字符，请重新输入';

  @override
  String get asrSecretInvalidStoredKey =>
      '已保存的 API Key 格式无效：包含不可用于请求头的字符，请重新输入 API Key';

  @override
  String get asrErrorTimeoutOpen => 'ASR 服务连接超时';

  @override
  String get asrErrorTimeoutRequest => 'ASR 批量请求超时';

  @override
  String get asrErrorTimeoutResponse => 'ASR 服务响应超时';

  @override
  String get asrErrorTimeoutBody => 'ASR 服务响应读取超时';

  @override
  String asrErrorBatchHttpStatus(int status) {
    return 'ASR 批量请求返回 HTTP $status';
  }

  @override
  String get asrErrorHttpClientClosed => 'ASR HTTP 客户端已关闭';

  @override
  String get asrErrorResponseTooLarge => 'ASR 服务响应过大';

  @override
  String get asrErrorResponseClosedEarly => 'ASR 服务响应读取失败：连接提前关闭';

  @override
  String asrErrorConnectFailed(String error) {
    return 'ASR 服务连接失败：$error';
  }

  @override
  String asrErrorCannotConnect(String error) {
    return '无法连接 ASR 服务：$error';
  }

  @override
  String asrErrorHttpError(String error) {
    return 'ASR 服务 HTTP 错误：$error';
  }

  @override
  String asrErrorBatchRequestFailed(String error) {
    return 'ASR 批量请求失败：$error';
  }

  @override
  String asrErrorResponseFailed(String error) {
    return 'ASR 服务响应失败：$error';
  }

  @override
  String asrErrorResponseInterrupted(String error) {
    return 'ASR 服务响应中断：$error';
  }

  @override
  String asrErrorResponseReadFailed(String error) {
    return 'ASR 服务响应读取失败：$error';
  }

  @override
  String asrErrorWsHandshakeHttp(int code) {
    return 'ASR WebSocket 握手返回 HTTP $code';
  }

  @override
  String get asrErrorWsHandshakeTimeout => 'ASR WebSocket 握手超时';

  @override
  String asrErrorWsCannotConnect(String error) {
    return '无法连接 ASR WebSocket：$error';
  }

  @override
  String asrErrorWsHandshakeFailed(String error) {
    return 'ASR WebSocket 握手失败：$error';
  }

  @override
  String get bleErrorGeneric => '设备通信中断，请重新连接';

  @override
  String get bleErrorRetryAction => '请重试或重新连接设备。';

  @override
  String get bleErrorUnsupported => '此设备不支持蓝牙低功耗（BLE）。';

  @override
  String get bleErrorPermissionDeniedMacos =>
      'D3200 Bridge 未获得蓝牙权限。\n系统设置 → 隐私与安全性 → 蓝牙 → 启用本应用后重试。';

  @override
  String get bleErrorPermissionDenied => '蓝牙权限被拒绝。请允许 D3200 Bridge 使用蓝牙后重试。';

  @override
  String get bleErrorUnavailable => '此设备上蓝牙不可用。';

  @override
  String get bleErrorAdapterOff =>
      '应用检测到蓝牙似乎已关闭。\n请在控制中心确认蓝牙已开启，然后重新扫描。\n若仍卡住：完全退出应用后重开（macOS 权限提示）。';

  @override
  String bleErrorNotReady(String state) {
    return '蓝牙未就绪（状态：$state）。';
  }

  @override
  String get bleErrorConnectCancelled => '连接已取消';

  @override
  String get bleErrorConnectInProgress => '连接进行中，请稍候';

  @override
  String get bleErrorGattDisconnected =>
      '建立 GATT 时连接中断。\n请将录音豆靠近电脑并保持唤醒，然后重试。\n提示：先关闭占用设备的其他应用（如飞书）再试。';

  @override
  String get bleErrorConnectTimeout => '连接超时。请靠近设备后重试。';

  @override
  String bleErrorWriteExportFailed(String error) {
    return '写入 BLE 导出失败: $error';
  }

  @override
  String bleErrorDecryptUnavailable(int fileId) {
    return '无法解密文件 $fileId 的数据（文件密钥不可用），已放弃本次下载。';
  }

  @override
  String bleErrorSliceDecryptFailed(int seq, int fileId) {
    return '无法解密切片 $seq（文件 $fileId），已放弃本次下载。';
  }

  @override
  String bleErrorPlaintextFrameInvalid(int seq) {
    return '设备返回了未加密的数据，但切片 $seq 不是明文音频帧，已放弃本次下载。';
  }

  @override
  String bleErrorSliceConflict(int seq, int fileId) {
    return '切片 $seq 与已接收的内容不一致（文件 $fileId），已放弃本次下载。';
  }

  @override
  String bleErrorMissingFileHead(int fileId) {
    return '设备未返回文件 $fileId 的文件头，已放弃本次下载。';
  }

  @override
  String bleErrorNoFileHead(int fileId) {
    return '未收到文件 $fileId 的文件头。';
  }

  @override
  String bleErrorUnexpectedFile(int headId, int requestedId) {
    return '设备返回了其他文件 ($headId) 的数据，而不是 $requestedId。请在录音结束后重试。';
  }

  @override
  String get bleErrorPublishFailed => '无法保存录音文件，原有文件未受影响。请重试。';

  @override
  String get bleErrorChannelClosed => '写入通道已关闭';

  @override
  String realtimeReceiving(String kb) {
    return '实时接收 $kb KB';
  }

  @override
  String get realtimeTransferring => '实时传输中…';

  @override
  String get realtimeStartFailed => '实时传输启动失败';

  @override
  String get realtimeRequestRejected => '设备拒绝了实时传输请求';

  @override
  String get realtimeFileIncomplete => '实时文件不完整';

  @override
  String get realtimeTakeSuperseded => '实时文件已被新录音接替';

  @override
  String get realtimeReceivePaused => '已暂停接收';

  @override
  String get realtimeFileSaved => '实时文件已保存';

  @override
  String realtimeQuarantineFailed(String path) {
    return '无法隔离旧录音文件 $path';
  }

  @override
  String get realtimeQuarantineTargetExists => '隔离目标已存在';

  @override
  String get wifiErrorSoftApTimeout => '设备热点没有就绪，请重新开始导出。';

  @override
  String get wifiErrorLinkLost => '与设备的连接已断开，导出没有完成。请确认设备热点仍可连接后重新导出。';

  @override
  String get wifiErrorGeneric => '导出失败。请保持设备靠近电脑后重新导出。';

  @override
  String get wifiErrorTimeout => '导出超时。请确认设备热点仍可连接后重新导出。';

  @override
  String get wifiErrorWebSocket => '无法连接设备热点，导出没有开始。请确认已加入设备热点后重新导出。';

  @override
  String get wifiErrorRejected => '设备拒绝了 Wi-Fi 配置，请重新开始导出。';

  @override
  String get wifiErrorSelfHealAction => '请保持设备靠近电脑后重新导出。';

  @override
  String get wifiErrorExportCancelled => '已取消 Wi-Fi 导出';

  @override
  String get wifiErrorNoConfig => '设备未返回 Wi‑Fi 配置';

  @override
  String get wifiErrorPublishFailed => '无法保存录音文件，原有文件未受影响。请重试。';

  @override
  String get wifiProgressOpeningSoftAp => '正在开启设备 SoftAP…';

  @override
  String get wifiProgressStartingHotspot => '设备热点启动中…';

  @override
  String wifiProgressJoinHotspot(String ssid) {
    return '设备热点已就绪，请加入「$ssid」';
  }

  @override
  String get wifiProgressHotspotTimeout => '设备热点超时';

  @override
  String wifiProgressConnectingWs(String endpoint) {
    return '正在连接 WebSocket $endpoint…';
  }

  @override
  String wifiProgressConnectingWsAttempt(String endpoint, int attempt) {
    return '正在连接 WebSocket $endpoint…（$attempt/3）';
  }

  @override
  String get wifiProgressNoFilesSaved => '未保存任何文件';

  @override
  String wifiProgressExportedCount(int count) {
    return '已导出 $count 个文件';
  }

  @override
  String wifiProgressSavedFile(String name) {
    return '已保存 $name';
  }

  @override
  String wifiProgressTransferring(String title) {
    return '正在传输 $title…';
  }

  @override
  String wifiProgressAutoJoining(String ssid) {
    return '正在自动连接设备热点「$ssid」…';
  }

  @override
  String wifiProgressAutoJoinFailed(String ssid) {
    return '未能自动连接设备热点，请手动加入「$ssid」';
  }

  @override
  String wifiProgressAutoJoined(String ssid) {
    return '已连接设备热点「$ssid」';
  }

  @override
  String get wifiSheetJoiningHotspot => '正在连接设备热点…';

  @override
  String get wifiSheetOneClickNotice =>
      '导出期间这台 Mac 会临时连接设备热点，期间无法上网；结束后会自动断开并恢复原来的网络。';

  @override
  String get wifiSheetSwitchToManual => '改为手动加入';

  @override
  String get wifiSheetLeavingHotspot => '导出完成，正在断开设备热点并恢复网络…';

  @override
  String get wifiSheetNetworkRestored => '已恢复原来的网络';

  @override
  String get wifiSheetNetworkLeftHotspot => '已断开设备热点';

  @override
  String get wifiSheetNetworkAttention => '这台 Mac 仍连接着设备热点';

  @override
  String get wifiSheetNetworkAttentionRestore => '已断开设备热点，但未能确认原网络已恢复';

  @override
  String get wifiStartupRecoveryRestoredNotice =>
      '检测到上次 Wi‑Fi 导出意外中断，已自动断开设备热点并恢复原网络。';

  @override
  String get wifiStartupRecoveryLeftNotice => '检测到上次 Wi‑Fi 导出意外中断，已自动断开设备热点。';

  @override
  String get wifiSheetRetryLeave => '再试一次';

  @override
  String get wifiSheetRetryAutoJoin => '重试自动连接';

  @override
  String get wifiProgressAutoJoinAdminRequired =>
      '系统要求管理员授权，无法自动加入设备热点，请手动加入并打开 Wi‑Fi 设置。';

  @override
  String get wifiProgressAutoJoinWifiOff => 'Wi‑Fi 未打开，请先打开 Wi‑Fi 再手动加入设备热点。';

  @override
  String wifiErrorDecryptUnavailable(int fileId) {
    return '无法解密文件 $fileId 的数据（文件密钥不可用），已放弃本次导出。';
  }

  @override
  String get wifiErrorNoFileHead => '未收到文件头，无法确认加密状态，已放弃本次导出。';

  @override
  String wifiErrorSliceDecryptFailed(String fileId) {
    return '文件 $fileId 的切片解密失败，已放弃本次导出。';
  }

  @override
  String get wifiErrorDataNotDecrypted => '文件数据未解密（缺少可用的文件密钥），已放弃本次导出。';

  @override
  String wifiErrorSliceOutOfRange(int seq, int expectedFrames) {
    return '切片 $seq 超出文件长度（$expectedFrames 帧），已放弃本次导出。';
  }

  @override
  String wifiErrorSliceConflict(int seq) {
    return '切片 $seq 与已接收的内容不一致，已放弃本次导出。';
  }

  @override
  String wifiErrorSliceSequence(int expected, int seq) {
    return '切片序号不连续（期望 $expected，收到 $seq），已放弃本次导出。';
  }

  @override
  String wifiErrorFileNotFound(int fileId) {
    return '设备上找不到文件 $fileId';
  }

  @override
  String wifiErrorNoFileData(int fileId, String ssid) {
    return '未收到文件 $fileId 的数据。请确认已加入 SoftAP $ssid。';
  }

  @override
  String wifiErrorUnknownLength(int fileId) {
    return '无法确认文件 $fileId 的长度（清单与文件头都未给出大小），已放弃本次导出。';
  }

  @override
  String wifiErrorIncompleteFile(
    int fileId,
    int received,
    int expected,
    int frames,
    int expectedFrames,
  ) {
    return '未接收完整文件 $fileId（$received/$expected 字节，$frames/$expectedFrames 帧），已放弃本次导出。';
  }

  @override
  String wifiErrorIncompleteFileBytes(int fileId, int received, int expected) {
    return '未接收完整文件 $fileId（$received/$expected 字节），已放弃本次导出。';
  }

  @override
  String get profileFarDescription => '设备放在桌面或房间另一侧；强 AGC、噪声门、轻微存在感提升';

  @override
  String get profileShirtDescription => '夹在衣领/胸前，距嘴约 15–30 cm；去衣物低频、中度 AGC';

  @override
  String get profileCloseDescription => '麦克风正对嘴，距离 10 cm 以内；衰减为主、防爆音限幅';

  @override
  String get profileOffDescription => '关闭软件声场处理，直接输出原始解码音频';

  @override
  String audioErrorFileMissing(String path) {
    return '文件不存在：$path';
  }

  @override
  String get audioErrorEmptyFile => '文件为空';

  @override
  String get audioErrorPlayableInvalid => '生成的可播放文件无效';

  @override
  String get audioErrorSourceChanged => '源文件已改变，请重试';

  @override
  String get audioErrorNoAudioData => '无音频数据';

  @override
  String get audioErrorRawEncrypted => '加密的原始文件无法转换';

  @override
  String firmwarePassiveBindingKey(String version) {
    return '当前固件 $version 可能需要绑定密钥认证（0B/8B），本版本未实现；绑定、解绑与设备端录音列表可能被设备拒绝。';
  }

  @override
  String firmwarePassiveNewer(String version, String baseline) {
    return '当前固件 $version 高于本版本验证过的 $baseline，兼容性未验证；若连接或录音列表失败，可能与固件版本有关。';
  }

  @override
  String firmwareShortBindingKey(String version) {
    return '固件 $version 可能需绑定密钥认证';
  }

  @override
  String firmwareShortNewer(String version) {
    return '固件 $version 高于已验证版本';
  }

  @override
  String firmwareClauseBindingKey(String version) {
    return '；固件 $version 可能需绑定密钥认证';
  }

  @override
  String firmwareClauseNewer(String version) {
    return '；固件 $version 高于已验证版本';
  }

  @override
  String get firmwareClauseUnknown => '；设备固件版本未能识别';

  @override
  String protocolFileLabel(int fileId) {
    return '文件 $fileId';
  }

  @override
  String get exportLabelEmpty => '请输入文件名';

  @override
  String get exportLabelTooLong => '文件名不能超过 100 个字符';

  @override
  String get exportLabelInvalidChars => '文件名不能包含 \\ / : * ? \" < > |';

  @override
  String get exportUnsupportedFormat => '不支持此文件格式';

  @override
  String get settingsAsrAddProfile => '添加服务';

  @override
  String get settingsAsrProfileLabel => '名称';

  @override
  String get settingsAsrProfileLabelHint => '例如：我的转写服务';

  @override
  String get settingsAsrProviderLabel => '服务商';

  @override
  String get settingsAsrProviderOpenAi => 'OpenAI 兼容';

  @override
  String get settingsAsrProviderInference => '原生 /inference';

  @override
  String get settingsAsrProviderDoubao => '火山引擎豆包';

  @override
  String get settingsAsrProviderXfyunIat => '科大讯飞·语音听写';

  @override
  String get settingsAsrProviderXfyunLfasr => '科大讯飞·录音文件转写';

  @override
  String get settingsAsrProviderSiliconflow => '硅基流动';

  @override
  String get settingsAsrProviderTogether => 'Together';

  @override
  String get settingsAsrProviderMistral => 'Mistral';

  @override
  String get settingsAsrProviderGroq => 'Groq';

  @override
  String get settingsAsrProviderCustom => '自定义';

  @override
  String get settingsAsrProviderXfyunRtasr => '科大讯飞·实时语音转写';

  @override
  String get settingsAsrProfileEditTooltip => '编辑';

  @override
  String get settingsAsrProfileDeleteTooltip => '删除';

  @override
  String get settingsAsrProfileTestTooltip => '发送测试音频';

  @override
  String get settingsAsrSecretKey => 'API Key';

  @override
  String get settingsAsrSecretAppId => 'App ID';

  @override
  String get settingsAsrSecretApiSecret => 'APISecret';

  @override
  String get settingsAsrSecretAccessToken => 'Access Token';

  @override
  String get settingsAsrSecretHint => '留空保持不变';

  @override
  String get settingsAsrSecretHintNew => '请输入凭据';

  @override
  String get settingsAsrSecretStored => '已保存（留空保持不变）';

  @override
  String get settingsAsrOptionResourceId => '资源 ID';

  @override
  String get settingsAsrOptionAuthMode => '鉴权方式';

  @override
  String get settingsAsrOptionAuthModeAppKey => 'App ID + Access Token';

  @override
  String get settingsAsrOptionAuthModeSingle => '单 Key 鉴权';

  @override
  String get settingsAsrOptionFileMode => '文件转写模式';

  @override
  String get settingsAsrOptionFileModeAuto => '自动（55 秒内用听写）';

  @override
  String get settingsAsrOptionFileModeIat => '语音听写';

  @override
  String get settingsAsrOptionFileModeLfasr => '录音文件转写';

  @override
  String get settingsAsrOptionFieldProfile => '兼容字段档';

  @override
  String get settingsAsrOptionFieldProfileOpenAi => 'OpenAI 标准';

  @override
  String get settingsAsrOptionFieldProfileMinimal => '精简';

  @override
  String get settingsAsrOptionFieldProfileTogether => 'Together';

  @override
  String get settingsAsrOptionFieldProfileMistral => 'Mistral';

  @override
  String get settingsAsrStatusUnverified => '未验证';

  @override
  String get settingsAsrStatusCredentialMissing => '凭据缺失';

  @override
  String get settingsAsrStatusVerified => '已验证';

  @override
  String get settingsAsrStatusNotDownloaded => '未下载模型';

  @override
  String get settingsAsrDeleteTitle => '删除这个服务？';

  @override
  String settingsAsrDeleteBody(String name) {
    return '将删除配置「$name」及其保存的凭据；从旧版本迁移的遗留密钥条目会保留；历史录音与转写不受影响。';
  }

  @override
  String get settingsAsrDeleteConfirmAction => '删除';

  @override
  String get settingsAsrNoProfiles => '还没有保存的云端或自定义服务';

  @override
  String get settingsAsrPrivacyPolicyLink => '隐私政策';

  @override
  String get settingsAsrLocalPrivacyNote => '本地转写不上传音频；模型下载前会展示来源、许可、体积与校验和。';

  @override
  String get settingsAsrLocalProfileLabel => '内置本地引擎';

  @override
  String settingsAsrLocalEngineStatus(String state) {
    return '引擎状态：$state';
  }

  @override
  String get settingsAsrLocalEngineStateStopped => '未运行';

  @override
  String get settingsAsrLocalEngineStateStarting => '启动中';

  @override
  String get settingsAsrLocalEngineStateReady => '就绪';

  @override
  String get settingsAsrLocalEngineStateFailed => '失败';

  @override
  String get settingsAsrLocalReleaseNow => '释放内存';

  @override
  String get settingsAsrLocalReleaseDone => '已释放本地引擎占用的内存';

  @override
  String get settingsAsrLocalRecommendedBadge => '推荐';

  @override
  String get settingsAsrLocalCurrentBadge => '当前模型';

  @override
  String get settingsAsrLocalTierDefault => '默认（中文 / 中英）';

  @override
  String get settingsAsrLocalTierFlagship => '旗舰（中文 / 中英）';

  @override
  String get settingsAsrLocalTierMultilingual => '多语言';

  @override
  String get settingsAsrLocalModelUpgraded =>
      '当前本地模型不再支持，请改选 Qwen3-ASR-0.6B 或下载受支持模型';

  @override
  String settingsAsrLocalFilesLine(int count) {
    return '共 $count 个文件';
  }

  @override
  String settingsAsrLocalQuantSizeLine(String quant, String size) {
    return '$quant · $size';
  }

  @override
  String settingsAsrLocalLicenseLine(String license) {
    return '许可：$license';
  }

  @override
  String settingsAsrLocalMemoryLine(int mb) {
    return '内存约 $mb MiB';
  }

  @override
  String settingsAsrLocalChecksumLine(String prefix) {
    return 'SHA-256 校验和 $prefix';
  }

  @override
  String settingsAsrLocalSourceLine(String source) {
    return '来源：$source';
  }

  @override
  String settingsAsrLocalMirrorLine(String url) {
    return '自定义镜像：$url';
  }

  @override
  String settingsAsrLocalStatusDownloading(int percent) {
    return '下载中 $percent%';
  }

  @override
  String get settingsAsrLocalStatusVerifying => '校验中';

  @override
  String get settingsAsrLocalStatusReady => '已就绪';

  @override
  String get settingsAsrLocalStatusFailed => '下载失败';

  @override
  String get settingsAsrLocalActionDownload => '下载';

  @override
  String get settingsAsrLocalActionResume => '续传';

  @override
  String get settingsAsrLocalActionDelete => '删除';

  @override
  String get settingsAsrLocalActionSetActive => '设为当前';

  @override
  String get settingsAsrLocalErrorInvalidModel => '模型信息无效，请重新选择模型';

  @override
  String get settingsAsrLocalErrorInvalidSource => '下载源无效';

  @override
  String get settingsAsrLocalErrorInvalidMirrorUrl =>
      '镜像地址无效，请输入完整的 http 或 https 地址';

  @override
  String get settingsAsrLocalErrorNoSource => '没有可用的下载源';

  @override
  String get settingsAsrLocalErrorDiskCheckFailed => '无法检查磁盘可用空间';

  @override
  String get settingsAsrLocalErrorInsufficientDiskSpace =>
      '磁盘空间不足，至少需要模型体积的 1.2 倍';

  @override
  String get settingsAsrLocalErrorNetwork => '网络请求失败，请检查网络或代理设置';

  @override
  String get settingsAsrLocalErrorIo => '读写模型文件失败，请重试';

  @override
  String settingsAsrLocalErrorHttpStatus(int code) {
    return '下载失败（HTTP $code）';
  }

  @override
  String get settingsAsrLocalErrorContentLength => '服务器返回的文件大小与目录不一致';

  @override
  String get settingsAsrLocalErrorSizeMismatch => '下载的文件大小与目录不一致';

  @override
  String get settingsAsrLocalErrorChecksum => '文件校验和不匹配，请重新下载';

  @override
  String get settingsAsrLocalErrorInvalidFile => '下载的文件格式无效';

  @override
  String get settingsAsrLocalErrorManifest => '写入模型清单失败';

  @override
  String get settingsAsrLocalErrorProxy =>
      '系统代理配置不受支持（例如 PAC 脚本或 SOCKS），无法自动重试；请改用自定义镜像';

  @override
  String get settingsAsrLocalErrorDelete => '删除模型失败，请重试';

  @override
  String get settingsAsrLocalErrorGeneric => '下载失败，请重试';

  @override
  String get settingsAsrLocalPartialFailedSegment => '[转写失败]';

  @override
  String get settingsAsrLocalPartialNotice => '部分片段转写失败，结果不完整';

  @override
  String get settingsAsrLocalMirrorLabel => '自定义镜像 URL';

  @override
  String get settingsAsrLocalMirrorHint => 'https://example.com/file';

  @override
  String get settingsAsrLocalMirrorHelp => '可选：留空则使用官方下载源；自定义镜像仍按固定校验和校验';

  @override
  String get settingsAsrLocalIdleLabel => '空闲释放（秒）';

  @override
  String settingsAsrLocalIdleRangeError(
    int minSeconds,
    int maxSeconds,
    int defaultSeconds,
  ) {
    return '空闲时长需为 $minSeconds–$maxSeconds 秒的整数（默认 $defaultSeconds）';
  }

  @override
  String get settingsAsrLocalContextLabel => '热词 / 上下文（可选）';

  @override
  String get settingsAsrLocalContextHint => '例如：专有名词、人名或领域词';

  @override
  String get settingsAsrLocalContextHelp => '仅 Qwen3-ASR 模型使用热词与上下文，其他模型会忽略。';

  @override
  String get settingsAsrLocalSaveSettings => '保存引擎设置';

  @override
  String get settingsAsrLocalSettingsSaved => '本地引擎设置已保存';

  @override
  String settingsAsrLocalModelSelected(String name) {
    return '已切换到本地模型：$name';
  }

  @override
  String get settingsAsrLocalDeleteTitle => '删除这个模型？';

  @override
  String settingsAsrLocalDeleteBody(String name, String size) {
    return '将删除 $name（$size）并释放磁盘空间；之后需要时要重新下载。';
  }

  @override
  String settingsAsrLocalDeleteInUseWarning(String name) {
    return '本地引擎正在使用 $name；删除后需切换模型才能再次转写。';
  }

  @override
  String settingsAsrLocalDeleted(String name) {
    return '已删除模型 $name';
  }

  @override
  String get settingsAsrErrorAuth => '鉴权失败，请检查凭据是否正确';

  @override
  String get settingsAsrErrorNotEnabled => '该应用未开通此服务，请在服务商控制台开通后重试';

  @override
  String get settingsAsrErrorQuota => '配额不足或请求被限流，请稍后重试';

  @override
  String get settingsAsrErrorInvalidRequest => '请求参数不被接受，请检查配置后重试';

  @override
  String get settingsAsrErrorNetwork => '无法连接服务，请检查网络或端点地址';

  @override
  String get settingsAsrErrorTimeout => '请求超时，请稍后重试';

  @override
  String get settingsAsrErrorServer => '服务商内部错误，请稍后重试';

  @override
  String get settingsAsrErrorEmptyAudio => '音频为空或没有可识别的语音';

  @override
  String get settingsAsrErrorUnknown => '转写服务返回了未知错误';

  @override
  String get settingsAsrErrorClockSkew => '系统时间与服务商偏差超过 5 分钟，请校准系统时间';

  @override
  String get settingsAsrErrorInvalidAudio => '音频格式不受支持，请检查采样率与编码';

  @override
  String get settingsAsrErrorKeepAudio => '8 秒内没有收到音频，请保持连续送音频';

  @override
  String get settingsAsrErrorAudioTooLong => '音频时长超过单次限制，请缩短或分段后重试';

  @override
  String get settingsAsrErrorAudioTooShort => '音频时长过短，无法识别';

  @override
  String get settingsAsrErrorIdleTimeout => '会话空闲超时，请重试';

  @override
  String get settingsAsrErrorChunkTooLarge => '音频分块过大，请调小分块后重试';

  @override
  String get settingsAsrErrorNotConfigured => '请先选择或配置转写服务';

  @override
  String get settingsAsrErrorLocalModelMissing => '请先下载所选本地模型';

  @override
  String get settingsAsrErrorLocalEngineUnavailable => '本地转写引擎不可用，请重试';

  @override
  String get settingsAsrErrorLocalEngineStartFailed => '本地转写引擎启动失败';

  @override
  String get settingsAsrErrorLocalTranscriptionIncomplete => '本地转写不完整，部分音频未转写';

  @override
  String get settingsAsrFallbackIatNotice => '录音文件转写未开通或配额不足，已改用语音听写分段转写';

  @override
  String get settingsAsrProfileSaved => '已保存服务配置。';

  @override
  String get settingsAsrProfileCredentialMissing => '请填写必填凭据后再保存';

  @override
  String get settingsAsrProfileInvalidId => '配置标识无效';

  @override
  String get settingsAsrProfileInvalidSecret => '凭据格式无效：不能包含空格、换行或非 ASCII 字符';

  @override
  String get settingsAsrProfileNotFound => '配置不存在或已被删除';

  @override
  String settingsAsrProfileDeleteFailed(String error) {
    return '删除配置失败：$error';
  }

  @override
  String get settingsAsrProfileUnsupportedSchema => '配置由更新版本的 App 创建，当前版本不会修改它';

  @override
  String get settingsAsrProfileCorrupt => '配置文件损坏；首次保存时会先备份原文件';

  @override
  String get settingsAsrProfileBlocked => '上次保存尚未确认，请在下方选择「重试保存」或「放弃未确认更改」';

  @override
  String get settingsAsrProfileSecretSaveFailed => '凭据保存失败，请重试';

  @override
  String get settingsAsrProfileJournalFailed => '无法记录保存状态，配置未保存；请重试';

  @override
  String get settingsAsrProfileTestSuccess => '服务接受测试音频并返回了文本';

  @override
  String settingsAsrProfileTestFailed(String error) {
    return '测试失败：$error';
  }

  @override
  String get settingsAsrProfileSecretUnconfirmed => '凭据状态待确认，请重新保存该服务';

  @override
  String get settingsAsrErrorFileRealtimeOnly => '豆包文件转写失败，当前仅支持实时录音转写';

  @override
  String get settingsAsrErrorFileNotSupported => '该服务暂不支持本地文件转写';

  @override
  String get settingsAsrProfileDeleted => '已删除服务配置。';

  @override
  String get settingsAsrProfileDiscarded => '已放弃未确认的更改。';

  @override
  String get settingsAsrProfileBlockedRetry => '重试保存';

  @override
  String get settingsAsrProfileBlockedDiscard => '放弃未确认更改';

  @override
  String get settingsAsrProfileNoPending => '没有待确认的保存。';

  @override
  String get settingsAsrProfileBaseUrlRequired => '请填写服务地址后再保存';

  @override
  String get settingsAsrOptionNoAuth => '无需 API Key';

  @override
  String get settingsAsrProfileSelectTooltip => '选择此服务';

  @override
  String get settingsAsrProfileSelectedTooltip => '已选中';

  @override
  String get asrHealthFailedNextStep => '请检查配置并点击「重新检查服务」，或点击「发送测试音频」验证服务';

  @override
  String asrHealthFailedWithNextStep(String reason, String nextStep) {
    return '$reason；下一步：$nextStep';
  }

  @override
  String get settingsAsrModeOff => '关闭';

  @override
  String get settingsAsrModeLocal => '本地模型';

  @override
  String get settingsAsrModeCloud => '云端 / 自定义';

  @override
  String get settingsAsrOffNote =>
      '当前已关闭语音转文字；已保存的历史文字稿不受影响。可随时切换到「本地模型」或「云端 / 自定义」重新开启。';

  @override
  String settingsAsrLocalDownloadRecommended(String model, String size) {
    return '一键下载推荐模型（$model · ~$size）';
  }

  @override
  String get settingsAsrLocalSwitchDefault => '改用推荐模型';

  @override
  String settingsAsrManageModels(int downloaded, int total) {
    return '管理模型（已下载 $downloaded/$total）';
  }

  @override
  String get settingsAsrManageModelsTitle => '管理本地模型';

  @override
  String get settingsAsrAdvancedOptions => '高级选项';

  @override
  String get settingsAsrAdvancedSettings => '高级设置';

  @override
  String get settingsAsrLocalSelectModelHint => '选择已下载模型';

  @override
  String get settingsAsrProviderBailian => '阿里云百炼';

  @override
  String get settingsAsrUnsupportedProfile => '不再支持的旧服务（可删除）';

  @override
  String get settingsAsrEditProfileTitle => '编辑服务';

  @override
  String settingsAsrPrivacyShort(String host) {
    return '转写时音频会发送到 $host；';
  }

  @override
  String get settingsAsrAutoSubtitle =>
      '开启后录音时自动转写；关闭后仍可在录音库手动转写单条录音。日常主要用 Typeless 听写时建议关闭，以省电和节省配额。';

  @override
  String get settingsAsrAutoNoLocalModel => '请先下载本地模型，再开启自动转写';

  @override
  String get settingsAsrAutoCredentialMissing => '请先补全当前服务的凭据，再开启自动转写';

  @override
  String get detailShowTimestamps => '显示时间戳';

  @override
  String get detailHideTimestamps => '隐藏时间戳';

  @override
  String get detailCopyTimestamped => '复制带时间戳文本';

  @override
  String get detailCopiedTimestamped => '已复制带时间戳文本';

  @override
  String settingsAsrManageHotwords(int enabled) {
    return '管理热词词典（已启用 $enabled 条）';
  }

  @override
  String get hotwordsDialogTitle => '管理热词词典';

  @override
  String hotwordsBudgetLabel(int used, int max) {
    return '已用 $used / $max 字节';
  }

  @override
  String hotwordsOverLimitNotice(int dropped) {
    return '已超出 2048 字节上限，$dropped 条热词不会发送。';
  }

  @override
  String get hotwordsModelNote => '仅 Qwen3-ASR 模型使用热词词典，其他模型会忽略。';

  @override
  String get hotwordsSearchHint => '搜索热词或备注';

  @override
  String get hotwordsAddTermLabel => '热词';

  @override
  String get hotwordsAddTermHint => '输入要提升识别率的名称或术语';

  @override
  String get hotwordsAddNoteLabel => '备注（可选）';

  @override
  String get hotwordsAddNoteHint => '用途或说明';

  @override
  String get hotwordsAddAction => '添加';

  @override
  String get hotwordsBulkLabel => '批量粘贴（每行一个热词）';

  @override
  String get hotwordsBulkHint => '每行一个热词';

  @override
  String get hotwordsBulkAction => '批量添加';

  @override
  String hotwordsBulkAdded(int count) {
    return '已添加 $count 条热词';
  }

  @override
  String get hotwordsEditAction => '编辑';

  @override
  String get hotwordsDeleteAction => '删除';

  @override
  String get hotwordsSaveAction => '保存';

  @override
  String get hotwordsImportCsv => '导入 CSV';

  @override
  String get hotwordsExportCsv => '导出 CSV';

  @override
  String get hotwordsExportTemplateCsv => '导出 CSV 模板';

  @override
  String get hotwordsTemplateExported => '已导出 CSV 模板';

  @override
  String hotwordsImported(int added, int updated, int skipped, int invalid) {
    return '导入完成：新增 $added 条，更新 $updated 条，跳过 $skipped 条，无效 $invalid 条';
  }

  @override
  String get hotwordsExported => '已导出 CSV 文件';

  @override
  String get hotwordsExportFailed => '导出 CSV 失败';

  @override
  String get hotwordsImportFailed => '读取 CSV 失败';

  @override
  String get hotwordsSaveFailed => '保存热词词典失败';

  @override
  String get hotwordsEmpty => '还没有热词，添加或导入 CSV 开始。';

  @override
  String get hotwordsNoResults => '没有匹配的热词';

  @override
  String get hotwordsTermRequired => '请输入热词';

  @override
  String get hotwordsDuplicate => '热词已存在';

  @override
  String get hotwordsBulkEmpty => '请输入至少一个热词';

  @override
  String get settingsAsrLocalDownloadSourceLabel => '模型下载源';

  @override
  String get settingsAsrLocalDownloadSourceAuto => '自动（双源回退）';

  @override
  String get settingsAsrLocalDownloadSourceModelScope => 'ModelScope';

  @override
  String get settingsAsrLocalDownloadSourceHuggingFace => 'Hugging Face';

  @override
  String get settingsAsrLocalDownloadSourceMirror => '自定义镜像';

  @override
  String get settingsAsrLocalDownloadSourceAutoHint =>
      '自动按语言优先尝试 ModelScope 或 Hugging Face，失败时自动回退另一来源。';

  @override
  String settingsAsrLocalChannelsLine(String channels) {
    return '支持源：$channels';
  }

  @override
  String get settingsAsrLocalOfflineModelLabel => '离线整段模型';

  @override
  String get settingsAsrLocalOfflineModelFollow => '跟随当前模型';

  @override
  String get settingsAsrLocalOfflineModelHelp =>
      '转写已保存录音时优先使用所选模型；录音进行中保持当前实时模型不变。';

  @override
  String settingsAsrLocalOfflineModelSaved(String name) {
    return '离线整段模型已更新：$name';
  }

  @override
  String settingsAsrLocalDownloadSourceSaved(String source) {
    return '模型下载源已更新：$source';
  }

  @override
  String get detailEmptyTranscribe => '转写这段录音';

  @override
  String detailOfflineModelHintLocal(String name) {
    return '离线模型：$name';
  }

  @override
  String get libraryDownloadAndTranscribe => '下载并转写';

  @override
  String get libraryTranscribeSelected => '批量转写';

  @override
  String get libraryBatchTranscribePreparing => '正在准备批量转写…';

  @override
  String get libraryBatchTranscribeStopping => '正在停止批量转写…';

  @override
  String get libraryBatchTranscribeStoppingCurrentItem => '正在停止…（当前项停止后结束）';

  @override
  String get libraryBatchTranscribeDialogTitle => '批量转写';

  @override
  String libraryBatchTranscribeDialogBodyMixed(
    int total,
    int existing,
    int missing,
  ) {
    return '所选的 $total 个录音中，有 $existing 个已有文字稿，$missing 个尚未转写。';
  }

  @override
  String libraryBatchTranscribeDialogBodyAllExisting(int total) {
    return '所选的 $total 个录音均已有文字稿，重新转写将覆盖现有文字稿。';
  }

  @override
  String libraryBatchTranscribeMissingOnly(int count) {
    return '仅转写未转写项 ($count)';
  }

  @override
  String libraryBatchTranscribeOverwriteAll(int count) {
    return '全部重新转写 ($count)';
  }

  @override
  String libraryBatchTranscribeStoppedSummary(int transcribed) {
    return '已停止批量转写；已转写 $transcribed 条';
  }

  @override
  String libraryBatchTranscribeStoppedWithFailure(
    int transcribed,
    int failed,
    String reason,
  ) {
    return '已停止批量转写；已转写 $transcribed 条；$failed 条失败（$reason）';
  }

  @override
  String libraryBatchTranscribedCount(int transcribed) {
    return '已转写 $transcribed 条';
  }

  @override
  String libraryBatchTranscribedSkipped(int transcribed, int skipped) {
    return '已转写 $transcribed 条；跳过 $skipped 条已有文字稿';
  }

  @override
  String libraryBatchTranscribedPending(int transcribed, int pending) {
    return '已转写 $transcribed 条；$pending 条未完成';
  }

  @override
  String libraryBatchTranscribedSkippedPending(
    int transcribed,
    int skipped,
    int pending,
  ) {
    return '已转写 $transcribed 条；跳过 $skipped 条；$pending 条未完成';
  }

  @override
  String libraryBatchTranscribedUnpersisted(int count) {
    return '$count 条写入本地失败（未保存）';
  }

  @override
  String libraryBatchTranscribedPartialNotice(String notice) {
    return '注意：$notice';
  }

  @override
  String libraryBatchTranscribedSummaryJoin(String first, String second) {
    return '$first；$second';
  }

  @override
  String get settingsAsrRecheckService => '重新检查服务';

  @override
  String get settingsAsrLocalDownloadFirstTooltip => '请先下载此模型，再设为当前模型';

  @override
  String settingsAsrLocalActiveModelMissing(String name) {
    return '当前所选模型「$name」尚未下载到本地，请先下载或改选其他已就绪模型';
  }

  @override
  String settingsAsrLocalDownloadModelAction(String name, String size) {
    return '下载 $name（$size）';
  }

  @override
  String settingsAsrLocalOfflineModelMissingOption(String name) {
    return '$name（未下载）';
  }

  @override
  String settingsAsrLocalOfflineModelMissingNotice(String name) {
    return '当前离线整段模型「$name」未下载，离线转写将无法使用；可下载该模型或重置为跟随当前模型。';
  }

  @override
  String get settingsAsrLocalOfflineModelResetFollow => '重置为跟随当前模型';

  @override
  String get hotwordsCorruptBanner => '热词词典文件已损坏或无法读取（已尝试备份），暂停自动覆盖。';

  @override
  String get hotwordsCorruptResetAction => '重置并覆盖';

  @override
  String get hotwordsCorruptResetDone => '已重置热词词典文件';

  @override
  String get hotwordsCorruptConfirmTitle => '覆盖损坏的热词文件？';

  @override
  String get hotwordsCorruptConfirmBody =>
      '现有热词词典文件无法读取（已尝试备份）。继续保存将用当前列表覆盖原文件。';

  @override
  String get hotwordsCorruptConfirmAction => '确认覆盖';

  @override
  String get hotwordsRetryLoadAction => '重试加载';

  @override
  String get hotwordsLoadFailedState => '热词词典未加载，现有热词暂不可用。请重试加载，或重置后重新添加。';

  @override
  String get hotwordsReloadedAfterConflict => '热词词典已在别处更新，已重新加载。请核对后重新操作。';

  @override
  String get libraryAsrDestinationChangedTitle => '转写服务已更改';

  @override
  String get libraryAsrDestinationSettingsChangedTitle => '转写设置已更改';

  @override
  String libraryAsrDestinationChangedBody(
    String oldDestination,
    String newDestination,
    int count,
  ) {
    return '已暂停。原服务：$oldDestination；新服务：$newDestination。继续后将把剩余 $count 个录音发送到新服务。';
  }

  @override
  String libraryAsrDestinationSettingsChangedBody(
    String destination,
    String changed,
    int count,
  ) {
    return '已暂停。$destination 的转写设置已更改（$changed）。继续后将把剩余 $count 个录音发送到新设置。';
  }

  @override
  String libraryAsrDestinationChangeJoin(String first, String second) {
    return '$first、$second';
  }

  @override
  String get libraryAsrDestinationChangeModel => '模型';

  @override
  String get libraryAsrDestinationChangeMode => '模式';

  @override
  String get libraryAsrDestinationChangeCredentials => '密钥';

  @override
  String get libraryAsrDestinationChangeSettings => '连接设置';

  @override
  String get libraryAsrDestinationContinue => '继续转写到新服务';

  @override
  String get libraryAsrDestinationCancelRemaining => '取消剩余项';

  @override
  String get libraryAsrDestinationOff => '未启用';

  @override
  String get libraryAsrDestinationUnavailable => '当前配置不可用';

  @override
  String get libraryAsrDestinationLocalHost => '本机';

  @override
  String get libraryAsrDestinationDefaultHost => '服务默认地址';

  @override
  String libraryAsrDestinationWithHost(String label, String host) {
    return '$label（$host）';
  }

  @override
  String detailTranscribePausedDestination(
    String oldDestination,
    String newDestination,
  ) {
    return '转写已暂停。原服务：$oldDestination；新服务：$newDestination。重新发起转写即可继续。';
  }

  @override
  String detailTranscribePausedSettingsChanged(
    String destination,
    String changed,
  ) {
    return '转写已暂停。$destination 的转写设置已更改（$changed）。重新发起转写即可继续。';
  }

  @override
  String get settingsAsrErrorLocalEngineNotReady => '本地转写引擎未在等待时间内就绪';

  @override
  String get detailLiveTranscriptionIssueHint => '实时转写未完成，录音已保存；可在录音页重新转写';

  @override
  String get settingsAsrLocalTruncatedNotice => '本地引擎输出达到长度上限，文字稿可能不完整';

  @override
  String get detailTranscriptPartialNotice => '此文字稿为部分结果，可能不完整，可重新转写';

  @override
  String get asrLocalKeptExistingTranscript => '新的转写结果不完整，已保留原有完整文字稿';

  @override
  String libraryBatchTranscribedKeptExisting(int count) {
    return '保留原有完整文字稿 $count 条';
  }

  @override
  String get wifiSheetPreparingHotspot => '正在准备设备热点…';

  @override
  String get wifiSheetTitleVerifying => '正在核对本地录音…';

  @override
  String get wifiSheetVerifyingDetail => '正在检查保存到本机的文件。';

  @override
  String get wifiResultTitleSaved => '录音已保存';

  @override
  String get wifiResultTitlePartial => '部分录音已保存';

  @override
  String get wifiResultTitleNotConfirmed => '导出结果尚未确认';

  @override
  String wifiResultSummarySaved(int count) {
    return '已保存 $count 个完整文件。';
  }

  @override
  String wifiResultSummaryPartial(int saved, int failed) {
    return '已保存 $saved 个文件，$failed 个文件未保存。';
  }

  @override
  String wifiResultSummaryNotConfirmed(int count) {
    return '本次导出有 $count 个文件的保存结果尚未确认。';
  }

  @override
  String wifiResultSummaryMixed(int count) {
    return '本次导出有 $count 个文件未能完成保存校验。';
  }

  @override
  String get wifiResultSummaryNoneSaved => '本次导出没有保存任何文件。';

  @override
  String wifiResultReasonIntegrityFailed(int count) {
    return '$count 个文件未通过完整性校验。';
  }

  @override
  String wifiResultReasonWavConversionFailed(int count) {
    return '$count 个文件的 WAV 副本未能生成，原始文件已保存。';
  }

  @override
  String wifiResultReasonOwnershipUnconfirmed(int count) {
    return '$count 个文件的归属暂时无法确认。';
  }

  @override
  String wifiResultReasonMissingOrUnusable(int count) {
    return '$count 个文件没有保存到本机。';
  }

  @override
  String get wifiResultNextStepRetry => '可以重新导出未保存的文件。';

  @override
  String get wifiResultNextStepCheckLibrary => '请先检查本地录音库，再决定是否重新导出。';

  @override
  String get wifiResultNextStepOriginalsKept => '原始录音已保存，可以照常使用。';

  @override
  String wifiResultDetailsToggle(int count) {
    return '查看详细信息（$count）';
  }

  @override
  String get wifiResultDetailsColumnFile => '文件名';

  @override
  String get wifiResultDetailsColumnStatus => '状态';

  @override
  String get wifiResultStatusIntegrityFailed => '未通过完整性校验';

  @override
  String get wifiResultStatusWavConversionFailed => 'WAV 副本未生成';

  @override
  String get wifiResultStatusOwnershipUnconfirmed => '归属待确认';

  @override
  String get wifiResultStatusMissingOrUnusable => '未保存到本机';

  @override
  String get wifiResultCopyDiagnostics => '复制诊断信息';

  @override
  String get wifiResultDiagnosticsCopied => '已复制诊断信息';

  @override
  String get wifiResultViewLocal => '查看本地录音';

  @override
  String get wifiSheetRetryExport => '重试导出';

  @override
  String get errorExportOwnershipUnconfirmed => '未能确认导出文件的归属，请先检查本地录音库。';

  @override
  String get errorExportMissingOrUnusable => '文件未能保存到本机，请重新导出。';

  @override
  String get batchTaskDeviceDeletePreparing => '正在准备删除设备录音…';

  @override
  String get batchTaskDeviceDeleteRunning => '正在删除设备录音';

  @override
  String get batchTaskDeviceDeleteVerifying => '正在核对设备录音清单…';

  @override
  String batchTaskItemSemantics(int index, int total) {
    return '正在处理第 $index 条，共 $total 条';
  }

  @override
  String batchTaskDeviceDeleteSucceeded(int count) {
    return '已删除 $count 条设备录音';
  }

  @override
  String batchTaskDeviceDeletePartial(int deleted, int unconfirmed) {
    return '已删除 $deleted 条，$unconfirmed 条尚未确认';
  }

  @override
  String get batchTaskDeviceDeletePartialHint => '已保留未确认项';

  @override
  String get batchTaskDeviceDeleteFailed => '未能删除设备录音';

  @override
  String get batchTaskDeviceDeleteFailedLink => '设备未连接或连接已中断，删除结果未知';

  @override
  String get batchTaskDeviceDeleteFailedLocked => '有录音仍在保存或状态未明，请稍后再试';

  @override
  String get batchTaskDeviceDeleteFailedUnconfirmed => '设备未确认删除，录音仍保留在设备上';

  @override
  String get batchTaskDeviceDeleteFailedBusy => '设备忙，未删除任何录音，请稍后重试';

  @override
  String get batchTaskLocalDeletePreparing => '正在准备删除本地录音…';

  @override
  String get batchTaskLocalDeleteRunning => '正在删除本地录音';

  @override
  String batchTaskLocalDeleteFailed(int count) {
    return '未能删除 $count 个录音';
  }

  @override
  String batchTaskDownloadingLabel(String label) {
    return '正在下载… $label';
  }

  @override
  String batchTaskTranscribingLabel(String label) {
    return '正在转写… $label';
  }

  @override
  String get libraryExitSelection => '退出选择';

  @override
  String get libraryExitSelectionTaskContinues => '退出选择，任务将继续';

  @override
  String get libraryStorageUpdating => '更新中…';

  @override
  String get detailCopySegment => '复制此段';

  @override
  String get detailCopied => '已复制';

  @override
  String get detailCopyFailed => '复制失败，请重试';

  @override
  String detailCopySegmentSemantics(int index, String time) {
    return '复制第 $index 段，时间 $time';
  }
}
