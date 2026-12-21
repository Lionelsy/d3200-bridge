import Foundation

/// Every user-visible string the menu bar item, the legacy right-click menu,
/// the popover and the unbind alert render.
///
/// Dart owns the copy: `soundcore/menubar`'s `updateLocalization` pushes a
/// `{locale, strings}` payload whose keys match these field names one-to-one.
/// The built-in `zh` table is the pre-push default (and what the native tests
/// assert against), so the menu renders correctly before Dart's first push and
/// when no push ever arrives. Placeholders (`{value}`, `{name}`, `{text}`) are
/// templates filled with `replacingOccurrences(of:with:)`.
///
/// Field order matches the Dart payload; do not add, remove or rename a field
/// without updating `lib/l10n/menu_bar_localization.dart` and the ARB keys.
struct MenuBarStrings: Equatable {
  var stateConnecting: String
  var stateTakeUnknown: String
  var stateDisconnected: String
  var stateConnected: String
  var busyPleaseWait: String
  var startRecording: String
  var pauseRecording: String
  var resumeRecording: String
  var stopRecording: String
  var cancelQueuedStart: String
  var disconnectDevice: String
  var bindDevice: String
  var unbindDevice: String
  var connectDevice: String
  var connectMenuTitle: String
  var connectNamed: String
  var boundSuffix: String
  var scanNearby: String
  var stopScan: String
  var showMainWindow: String
  var openWorkbench: String
  var more: String
  var quitApp: String
  var audioProfileMenuTitle: String
  var soundFieldLabel: String
  var profileFar: String
  var profileShirt: String
  var profileClose: String
  var profileOff: String
  var stateRowPrefix: String
  var deviceRowPrefix: String
  var micBatteryPrefix: String
  var boxBatteryPrefix: String
  var micBatteryShort: String
  var boxBatteryShort: String
  var batteryReading: String
  var batteryChargingSuffix: String
  var batteryChargingShort: String
  var setDefaultInput: String
  var defaultInput: String
  var defaultInputIsDefault: String
  var defaultInputNotDefault: String
  var defaultInputUnknown: String
  var rowUnavailableSuffix: String
  var recentAlerts: String
  var badgeUnread: String
  var axDevice: String
  var axListSeparator: String
  var axError: String
  var unbindTitle: String
  var unbindBody1: String
  var unbindBody2: String
  var unbindBody3: String
  var unbindBody4: String
  var cancel: String
  var unbind: String
  var micBatteryTooltip: String
  var boxBatteryTooltip: String

  /// Monotonic table version. `MenuBarController.render()` includes it in its
  /// fingerprint so swapping the table always repaints, even when a pushed
  /// value happens to repeat the previous one.
  var revision: Int = 0

  /// The built-in Simplified Chinese table. Every value is byte-for-byte the
  /// copy the native sources shipped before localization was pushed; the two
  /// frozen state labels keep their single owner in `MenuBarFrozenLabels`.
  static let zh = MenuBarStrings(
    stateConnecting: MenuBarFrozenLabels.connecting,
    stateTakeUnknown: MenuBarFrozenLabels.takeStateUnknown,
    stateDisconnected: "未连接",
    stateConnected: "已连接",
    busyPleaseWait: "请稍候",
    startRecording: "开始录音",
    pauseRecording: "暂停录音",
    resumeRecording: "继续录音",
    stopRecording: "结束录音",
    cancelQueuedStart: "取消自动开始",
    disconnectDevice: "断开连接",
    bindDevice: "绑定设备",
    unbindDevice: "解绑设备…",
    connectDevice: "连接设备",
    connectMenuTitle: "连接",
    connectNamed: "连接 {name}",
    boundSuffix: "{name} 已绑定",
    scanNearby: "扫描附近设备",
    stopScan: "停止扫描",
    showMainWindow: "显示主窗口",
    openWorkbench: "打开工作台",
    more: "更多…",
    quitApp: "退出 D3200 Bridge",
    audioProfileMenuTitle: "声场模式",
    soundFieldLabel: "声场",
    profileFar: "远端",
    profileShirt: "衣领",
    profileClose: "贴嘴",
    profileOff: "原声",
    stateRowPrefix: "状态：{value}",
    deviceRowPrefix: "设备：{value}",
    micBatteryPrefix: "麦克风电量：{value}",
    boxBatteryPrefix: "充电盒电量：{value}",
    micBatteryShort: "麦克风 {value}",
    boxBatteryShort: "充电盒 {value}",
    batteryReading: "读取中…",
    batteryChargingSuffix: "（充电中）",
    batteryChargingShort: " 充电中",
    setDefaultInput: "设为默认输入",
    defaultInput: "默认输入",
    defaultInputIsDefault: "已设为默认",
    defaultInputNotDefault: "非默认",
    defaultInputUnknown: "未知",
    rowUnavailableSuffix: "（当前不可用）",
    recentAlerts: "最近提醒",
    badgeUnread: "有未读提醒",
    axDevice: "设备 {name}",
    axListSeparator: "，",
    axError: "错误：{text}，打开工作台查看",
    unbindTitle: "确认解绑？",
    unbindBody1: "解绑命令与飞书相同，payload 00。",
    unbindBody2: "解绑不会清空录音或恢复出厂。",
    unbindBody3: "成功后会断开连接。",
    unbindBody4: "解绑只移除本机的绑定记录，设备上的录音仍会保留。",
    cancel: "取消",
    unbind: "解绑",
    micBatteryTooltip: "麦克风电量 {value}",
    boxBatteryTooltip: "充电盒电量 {value}"
  )

  /// The table currently rendered by the popover context helpers and the
  /// menu bar controller.
  static private(set) var current = MenuBarStrings.zh

  /// The table active before the latest swap. The frozen state-label checks
  /// consult both so a snapshot and a table push crossing in flight never
  /// misclassify the connecting/unknown states.
  static private(set) var previous = MenuBarStrings.zh

  /// Swaps the active table, retaining the previous one for the transition.
  static func activate(_ next: MenuBarStrings) {
    previous = current
    current = next
  }

  /// Restores the built-in zh tables. Native tests call this so one test's
  /// pushed language can never leak into the next test.
  static func resetForTesting() {
    current = zh
    previous = zh
  }

  /// Merges one pushed `strings` map over the receiver.
  ///
  /// Only the known String fields are overwritten; unknown keys and non-String
  /// values are ignored so the previous value survives. `revision` is kept so
  /// an unchanged table compares equal to the receiver and can short-circuit.
  func merging(_ values: [String: Any]) -> MenuBarStrings {
    var copy = self
    if let v = values["stateConnecting"] as? String { copy.stateConnecting = v }
    if let v = values["stateTakeUnknown"] as? String { copy.stateTakeUnknown = v }
    if let v = values["stateDisconnected"] as? String { copy.stateDisconnected = v }
    if let v = values["stateConnected"] as? String { copy.stateConnected = v }
    if let v = values["busyPleaseWait"] as? String { copy.busyPleaseWait = v }
    if let v = values["startRecording"] as? String { copy.startRecording = v }
    if let v = values["pauseRecording"] as? String { copy.pauseRecording = v }
    if let v = values["resumeRecording"] as? String { copy.resumeRecording = v }
    if let v = values["stopRecording"] as? String { copy.stopRecording = v }
    if let v = values["cancelQueuedStart"] as? String { copy.cancelQueuedStart = v }
    if let v = values["disconnectDevice"] as? String { copy.disconnectDevice = v }
    if let v = values["bindDevice"] as? String { copy.bindDevice = v }
    if let v = values["unbindDevice"] as? String { copy.unbindDevice = v }
    if let v = values["connectDevice"] as? String { copy.connectDevice = v }
    if let v = values["connectMenuTitle"] as? String { copy.connectMenuTitle = v }
    if let v = values["connectNamed"] as? String { copy.connectNamed = v }
    if let v = values["boundSuffix"] as? String { copy.boundSuffix = v }
    if let v = values["scanNearby"] as? String { copy.scanNearby = v }
    if let v = values["stopScan"] as? String { copy.stopScan = v }
    if let v = values["showMainWindow"] as? String { copy.showMainWindow = v }
    if let v = values["openWorkbench"] as? String { copy.openWorkbench = v }
    if let v = values["more"] as? String { copy.more = v }
    if let v = values["quitApp"] as? String { copy.quitApp = v }
    if let v = values["audioProfileMenuTitle"] as? String { copy.audioProfileMenuTitle = v }
    if let v = values["soundFieldLabel"] as? String { copy.soundFieldLabel = v }
    if let v = values["profileFar"] as? String { copy.profileFar = v }
    if let v = values["profileShirt"] as? String { copy.profileShirt = v }
    if let v = values["profileClose"] as? String { copy.profileClose = v }
    if let v = values["profileOff"] as? String { copy.profileOff = v }
    if let v = values["stateRowPrefix"] as? String { copy.stateRowPrefix = v }
    if let v = values["deviceRowPrefix"] as? String { copy.deviceRowPrefix = v }
    if let v = values["micBatteryPrefix"] as? String { copy.micBatteryPrefix = v }
    if let v = values["boxBatteryPrefix"] as? String { copy.boxBatteryPrefix = v }
    if let v = values["micBatteryShort"] as? String { copy.micBatteryShort = v }
    if let v = values["boxBatteryShort"] as? String { copy.boxBatteryShort = v }
    if let v = values["batteryReading"] as? String { copy.batteryReading = v }
    if let v = values["batteryChargingSuffix"] as? String { copy.batteryChargingSuffix = v }
    if let v = values["batteryChargingShort"] as? String { copy.batteryChargingShort = v }
    if let v = values["setDefaultInput"] as? String { copy.setDefaultInput = v }
    if let v = values["defaultInput"] as? String { copy.defaultInput = v }
    if let v = values["defaultInputIsDefault"] as? String { copy.defaultInputIsDefault = v }
    if let v = values["defaultInputNotDefault"] as? String { copy.defaultInputNotDefault = v }
    if let v = values["defaultInputUnknown"] as? String { copy.defaultInputUnknown = v }
    if let v = values["rowUnavailableSuffix"] as? String { copy.rowUnavailableSuffix = v }
    if let v = values["recentAlerts"] as? String { copy.recentAlerts = v }
    if let v = values["badgeUnread"] as? String { copy.badgeUnread = v }
    if let v = values["axDevice"] as? String { copy.axDevice = v }
    if let v = values["axListSeparator"] as? String { copy.axListSeparator = v }
    if let v = values["axError"] as? String { copy.axError = v }
    if let v = values["unbindTitle"] as? String { copy.unbindTitle = v }
    if let v = values["unbindBody1"] as? String { copy.unbindBody1 = v }
    if let v = values["unbindBody2"] as? String { copy.unbindBody2 = v }
    if let v = values["unbindBody3"] as? String { copy.unbindBody3 = v }
    if let v = values["unbindBody4"] as? String { copy.unbindBody4 = v }
    if let v = values["cancel"] as? String { copy.cancel = v }
    if let v = values["unbind"] as? String { copy.unbind = v }
    if let v = values["micBatteryTooltip"] as? String { copy.micBatteryTooltip = v }
    if let v = values["boxBatteryTooltip"] as? String { copy.boxBatteryTooltip = v }
    return copy
  }
}
