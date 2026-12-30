import Cocoa
import Combine
import FlutterMacOS
import SwiftUI
import XCTest
@testable import Soundcore_Manager

/// Native coverage for the `soundcore/menubar` `updateLocalization` bypass:
/// the built-in Simplified Chinese table, the full English push, the merge /
/// rejection rules, the frozen-label transition window and the forced popover
/// re-apply. Every test owns a dedicated `MenuBarController` and restores the
/// global `MenuBarStrings` tables in tearDown, so no pushed language can leak
/// into the host app or another test class.
@MainActor
final class MenuBarLocalizationTests: XCTestCase {
  private var controller: MenuBarController!
  private var didPushEnglish = false

  override func setUpWithError() throws {
    try super.setUpWithError()
    didPushEnglish = false
    controller = MenuBarController()
    controller.installForTesting()
  }

  override func tearDownWithError() throws {
    if let controller {
      if didPushEnglish {
        // Drain any queued main-actor alert-locale task first, then restore
        // the default zh_CN formatter locale.
        _ = spinRunLoop(until: { false }, timeout: 0.05)
        restoreAlertLocaleIfNeeded(controller)
      }
      controller.uninstallForTesting()
    }
    controller = nil
    didPushEnglish = false
    MenuBarStrings.resetForTesting()
    try super.tearDownWithError()
  }

  // MARK: - Fixtures

  /// The full English copy table the Dart side pushes for `locale == "en"`.
  /// Values match `lib/l10n/app_en.arb` (with the placeholders kept as
  /// templates). `revision` stays at its default 0; tests build the expected
  /// revisioned table with `versioned(_:revision:)`.
  private let englishStrings = MenuBarStrings(
    stateConnecting: "Connecting…",
    stateTakeUnknown: "Take unconfirmed",
    stateDisconnected: "Not connected",
    stateConnected: "Connected",
    busyPleaseWait: "Please wait",
    startRecording: "Start recording",
    pauseRecording: "Pause recording",
    resumeRecording: "Resume recording",
    stopRecording: "End recording",
    cancelQueuedStart: "Cancel auto-start",
    disconnectDevice: "Disconnect",
    bindDevice: "Bind device",
    unbindDevice: "Unbind device…",
    connectDevice: "Connect device",
    connectMenuTitle: "Connect",
    connectNamed: "Connect to {name}",
    boundSuffix: "{name} (bound)",
    scanNearby: "Scan for devices",
    stopScan: "Stop scanning",
    showMainWindow: "Show main window",
    openWorkbench: "Open workbench",
    more: "More…",
    quitApp: "Quit D3200 Bridge",
    audioProfileMenuTitle: "Sound field",
    soundFieldLabel: "Sound",
    profileFar: "Distant",
    profileShirt: "Collar",
    profileClose: "Close",
    profileOff: "Original",
    stateRowPrefix: "State: {value}",
    deviceRowPrefix: "Device: {value}",
    micBatteryPrefix: "Mic battery: {value}",
    boxBatteryPrefix: "Case battery: {value}",
    micBatteryShort: "Mic {value}",
    boxBatteryShort: "Case {value}",
    batteryReading: "Reading…",
    batteryChargingSuffix: " (charging)",
    batteryChargingShort: " charging",
    setDefaultInput: "Set as default",
    defaultInput: "Default input",
    defaultInputIsDefault: "Is default",
    defaultInputNotDefault: "Not default",
    defaultInputUnknown: "Unknown",
    rowUnavailableSuffix: " (unavailable)",
    recentAlerts: "Recent alerts",
    badgeUnread: "Unread alerts",
    axDevice: "Device {name}",
    axListSeparator: ", ",
    axError: "Error: {text}. Open the workbench for details",
    unbindTitle: "Unbind this device?",
    unbindBody1: "Unbind sends the same command as Feishu (payload 00).",
    unbindBody2: "Unbinding does not delete recordings or reset the device.",
    unbindBody3: "The device disconnects once it succeeds.",
    unbindBody4: "Only this Mac\u{2019}s pairing record is removed; recordings on the device are kept.",
    cancel: "Cancel",
    unbind: "Unbind",
    micBatteryTooltip: "Mic battery {value}",
    boxBatteryTooltip: "Case battery {value}"
  )

  private func versioned(
    _ table: MenuBarStrings,
    revision: Int
  ) -> MenuBarStrings {
    var copy = table
    copy.revision = revision
    return copy
  }

  /// One `{locale, strings}` payload with every known field of `table`. The
  /// explicit key list keeps the test honest: a renamed or dropped Swift
  /// field fails to compile here instead of silently skipping the merge.
  private func stringsPayload(_ table: MenuBarStrings) -> [String: Any] {
    [
      "stateConnecting": table.stateConnecting,
      "stateTakeUnknown": table.stateTakeUnknown,
      "stateDisconnected": table.stateDisconnected,
      "stateConnected": table.stateConnected,
      "busyPleaseWait": table.busyPleaseWait,
      "startRecording": table.startRecording,
      "pauseRecording": table.pauseRecording,
      "resumeRecording": table.resumeRecording,
      "stopRecording": table.stopRecording,
      "cancelQueuedStart": table.cancelQueuedStart,
      "disconnectDevice": table.disconnectDevice,
      "bindDevice": table.bindDevice,
      "unbindDevice": table.unbindDevice,
      "connectDevice": table.connectDevice,
      "connectMenuTitle": table.connectMenuTitle,
      "connectNamed": table.connectNamed,
      "boundSuffix": table.boundSuffix,
      "scanNearby": table.scanNearby,
      "stopScan": table.stopScan,
      "showMainWindow": table.showMainWindow,
      "openWorkbench": table.openWorkbench,
      "more": table.more,
      "quitApp": table.quitApp,
      "audioProfileMenuTitle": table.audioProfileMenuTitle,
      "soundFieldLabel": table.soundFieldLabel,
      "profileFar": table.profileFar,
      "profileShirt": table.profileShirt,
      "profileClose": table.profileClose,
      "profileOff": table.profileOff,
      "stateRowPrefix": table.stateRowPrefix,
      "deviceRowPrefix": table.deviceRowPrefix,
      "micBatteryPrefix": table.micBatteryPrefix,
      "boxBatteryPrefix": table.boxBatteryPrefix,
      "micBatteryShort": table.micBatteryShort,
      "boxBatteryShort": table.boxBatteryShort,
      "batteryReading": table.batteryReading,
      "batteryChargingSuffix": table.batteryChargingSuffix,
      "batteryChargingShort": table.batteryChargingShort,
      "setDefaultInput": table.setDefaultInput,
      "defaultInput": table.defaultInput,
      "defaultInputIsDefault": table.defaultInputIsDefault,
      "defaultInputNotDefault": table.defaultInputNotDefault,
      "defaultInputUnknown": table.defaultInputUnknown,
      "rowUnavailableSuffix": table.rowUnavailableSuffix,
      "recentAlerts": table.recentAlerts,
      "badgeUnread": table.badgeUnread,
      "axDevice": table.axDevice,
      "axListSeparator": table.axListSeparator,
      "axError": table.axError,
      "unbindTitle": table.unbindTitle,
      "unbindBody1": table.unbindBody1,
      "unbindBody2": table.unbindBody2,
      "unbindBody3": table.unbindBody3,
      "unbindBody4": table.unbindBody4,
      "cancel": table.cancel,
      "unbind": table.unbind,
      "micBatteryTooltip": table.micBatteryTooltip,
      "boxBatteryTooltip": table.boxBatteryTooltip,
    ]
  }

  private func localizationPayload(
    _ table: MenuBarStrings,
    locale: String
  ) -> [String: Any] {
    [
      "locale": locale,
      "strings": stringsPayload(table),
    ]
  }

  /// Calls the channel-facing `updateLocalization` handler and reports how
  /// many times (and with what) the Flutter result was completed.
  private func invokeLocalization(
    _ arguments: Any?
  ) -> (resultCalled: Bool, resultValue: Any?, resultCount: Int) {
    var count = 0
    var value: Any?
    controller.handleLocalizationCall(arguments: arguments) { result in
      count += 1
      value = result
    }
    if let payload = arguments as? [String: Any],
       let locale = payload["locale"] as? String,
       locale == "en",
       value == nil {
      didPushEnglish = true
    }
    return (count > 0, value, count)
  }

  private func snapshot(
    connected: Bool = false,
    bound: Bool = false,
    scanning: Bool = false,
    busy: Bool = false,
    recording: Bool = false,
    paused: Bool = false,
    deviceName: String? = nil,
    micBattery: Int? = nil,
    boxBattery: Int? = nil,
    micCharging: Bool = false,
    boxCharging: Bool = false,
    audioProfile: String = "",
    stateLabel: String = "未连接",
    status: String? = nil,
    error: String? = nil,
    devices: [[String: Any]] = [],
    canStart: Bool = false,
    canStop: Bool = false,
    canDisconnect: Bool = false,
    canBind: Bool = false,
    canUnbind: Bool = false,
    canScan: Bool = false,
    canStopScan: Bool = false
  ) -> [String: Any] {
    [
      "connected": NSNumber(value: connected),
      "bound": NSNumber(value: bound),
      "scanning": NSNumber(value: scanning),
      "busy": NSNumber(value: busy),
      "recording": NSNumber(value: recording),
      "paused": NSNumber(value: paused),
      "deviceName": unwrapOrNull(deviceName),
      "micBattery": unwrapOrNull(micBattery.map { NSNumber(value: $0) }),
      "boxBattery": unwrapOrNull(boxBattery.map { NSNumber(value: $0) }),
      "micCharging": NSNumber(value: micCharging),
      "boxCharging": NSNumber(value: boxCharging),
      "audioProfile": audioProfile,
      "stateLabel": stateLabel,
      "status": unwrapOrNull(status),
      "error": unwrapOrNull(error),
      "devices": devices,
      "canStart": NSNumber(value: canStart),
      "canPause": NSNumber(value: false),
      "canResume": NSNumber(value: false),
      "canStop": NSNumber(value: canStop),
      "canDisconnect": NSNumber(value: canDisconnect),
      "canBind": NSNumber(value: canBind),
      "canUnbind": NSNumber(value: canUnbind),
      "canScan": NSNumber(value: canScan),
      "canStopScan": NSNumber(value: canStopScan),
    ]
  }

  private func unwrapOrNull<T>(_ value: T?) -> Any {
    value.map { $0 as Any } ?? NSNull()
  }

  private func legacyMenu() throws -> NSMenu {
    try XCTUnwrap(
      controller.legacyMenuForTesting,
      "installForTesting must install the legacy menu"
    )
  }

  private func popoverModel() throws -> MenuBarPopoverModel {
    let popover = try XCTUnwrap(controller.popoverControllerForTesting)
    let hosting = try XCTUnwrap(
      popover.popover.contentViewController as? PopoverHostingController
    )
    return hosting.rootView.model
  }

  @discardableResult
  private func spinRunLoop(
    until condition: () -> Bool,
    timeout: TimeInterval = 2
  ) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    return condition()
  }

  /// Pushes the built-in zh table back before teardown when a test switched
  /// the shared alert timestamp formatter away from its default locale.
  private func restoreAlertLocaleIfNeeded(_ controller: MenuBarController) {
    guard controller.alertLocaleIdentifierForTesting() != "zh_CN" else {
      return
    }
    // If the controller already settled on zh, pushing zh again would be
    // short-circuited and never schedule the formatter task; bounce through
    // en first so the final zh push always runs.
    if controller.stringsLocaleForTesting == "zh" {
      _ = controller.applyLocalization(
        localizationPayload(englishStrings, locale: "en")
      )
      _ = spinRunLoop(
        until: {
          controller.stringsLocaleForTesting == "en"
            && controller.alertLocaleIdentifierForTesting() == "en_US"
        },
        timeout: 1
      )
    }
    _ = controller.applyLocalization(
      localizationPayload(MenuBarStrings.zh, locale: "zh")
    )
    _ = spinRunLoop(
      until: { controller.alertLocaleIdentifierForTesting() == "zh_CN" },
      timeout: 1
    )
  }

  // MARK: - Built-in table and pre-push state

  /// Before Dart pushes anything every native surface renders the built-in
  /// Simplified Chinese table, and the controller's own copy is that table.
  func testDefaultChineseTitlesComeFromTheBuiltInTable() throws {
    XCTAssertEqual(controller.stringsForTesting, MenuBarStrings.zh)
    XCTAssertEqual(controller.previousStringsForTesting, MenuBarStrings.zh)
    XCTAssertEqual(controller.stringsLocaleForTesting, "zh")
    XCTAssertEqual(MenuBarStrings.current, MenuBarStrings.zh)
    XCTAssertEqual(MenuBarStrings.previous, MenuBarStrings.zh)

    // The frozen labels keep their single literal owner.
    XCTAssertEqual(
      MenuBarStrings.zh.stateConnecting,
      MenuBarFrozenLabels.connecting
    )
    XCTAssertEqual(
      MenuBarStrings.zh.stateTakeUnknown,
      MenuBarFrozenLabels.takeStateUnknown
    )
    XCTAssertEqual(MenuBarStrings.zh.stateConnecting, "正在连接…")
    XCTAssertEqual(MenuBarStrings.zh.stateTakeUnknown, "录音状态待确认")
    XCTAssertEqual(MenuBarStrings.zh.startRecording, "开始录音")
    XCTAssertEqual(MenuBarStrings.zh.quitApp, "退出 D3200 Bridge")
    XCTAssertEqual(MenuBarStrings.zh.axListSeparator, "，")

    let menu = try legacyMenu()
    XCTAssertEqual(menu.items.count, 21)
    XCTAssertEqual(
      menu.items[0].title,
      MenuBarStrings.zh.stateRowPrefix.replacingOccurrences(
        of: "{value}",
        with: MenuBarStrings.zh.stateDisconnected
      )
    )
    XCTAssertEqual(menu.items[0].title, "状态：未连接")
    XCTAssertEqual(menu.items[8].title, MenuBarStrings.zh.disconnectDevice)
    XCTAssertEqual(menu.items[9].title, MenuBarStrings.zh.bindDevice)
    XCTAssertEqual(menu.items[10].title, MenuBarStrings.zh.unbindDevice)
    XCTAssertEqual(menu.items[12].title, MenuBarStrings.zh.startRecording)
    XCTAssertEqual(menu.items[13].title, MenuBarStrings.zh.pauseRecording)
    XCTAssertEqual(menu.items[14].title, MenuBarStrings.zh.resumeRecording)
    XCTAssertEqual(menu.items[15].title, MenuBarStrings.zh.stopRecording)
    XCTAssertEqual(menu.items[19].title, MenuBarStrings.zh.showMainWindow)
    XCTAssertEqual(menu.items[20].title, MenuBarStrings.zh.quitApp)

    let connectRoot = menu.items[7]
    XCTAssertEqual(connectRoot.title, MenuBarStrings.zh.connectDevice)
    let connectSubmenu = try XCTUnwrap(connectRoot.submenu)
    XCTAssertEqual(connectSubmenu.items[0].title, MenuBarStrings.zh.connectMenuTitle)
    XCTAssertEqual(connectSubmenu.items[11].title, MenuBarStrings.zh.scanNearby)
    XCTAssertEqual(connectSubmenu.items[12].title, MenuBarStrings.zh.stopScan)

    let profileRoot = menu.items[17]
    XCTAssertEqual(profileRoot.title, MenuBarStrings.zh.audioProfileMenuTitle)
    let profileSubmenu = try XCTUnwrap(profileRoot.submenu)
    XCTAssertEqual(
      profileSubmenu.items.map(\.title),
      ["远端", "衣领", "贴嘴", "原声"]
    )
    XCTAssertEqual(
      profileSubmenu.items.map(\.title),
      MenuBarProfileOptions.all.map(\.title)
    )
    XCTAssertEqual(
      profileSubmenu.items.compactMap { $0.representedObject as? String },
      ["far", "shirt", "close", "off"]
    )
    XCTAssertEqual(
      controller.audioProfileRootItemForTesting?.title,
      MenuBarStrings.zh.audioProfileMenuTitle
    )
    XCTAssertEqual(
      controller.profileItemsForTesting["shirt"]?.title,
      MenuBarStrings.zh.profileShirt
    )

    XCTAssertEqual(
      MenuBarProfileOptions.all.map(\.title),
      [
        MenuBarStrings.zh.profileFar,
        MenuBarStrings.zh.profileShirt,
        MenuBarStrings.zh.profileClose,
        MenuBarStrings.zh.profileOff,
      ]
    )
    XCTAssertEqual(MenuBarDefaultInputState.isDefault.title, MenuBarStrings.zh.defaultInput)
    XCTAssertEqual(
      MenuBarDefaultInputState.isDefault.detail,
      MenuBarStrings.zh.defaultInputIsDefault
    )
    XCTAssertEqual(
      MenuBarDefaultInputState.notDefault.title,
      MenuBarStrings.zh.setDefaultInput
    )
    XCTAssertEqual(
      MenuBarDefaultInputState.notDefault.detail,
      MenuBarStrings.zh.defaultInputNotDefault
    )
    XCTAssertEqual(
      MenuBarDefaultInputState.unknown.title,
      MenuBarStrings.zh.defaultInput
    )
    XCTAssertEqual(
      MenuBarDefaultInputState.unknown.detail,
      MenuBarStrings.zh.defaultInputUnknown
    )

    XCTAssertEqual(MenuBarPopoverContext.preSnapshot.displayStateLabel, "未连接")
    XCTAssertEqual(
      MenuBarPopoverContext().displayStateLabel,
      MenuBarStrings.zh.stateDisconnected
    )
    XCTAssertEqual(
      MenuBarPopoverContext(stateLabel: "").displayStateLabel,
      MenuBarStrings.zh.stateDisconnected
    )
    let connected = MenuBarPopoverContext(
      connected: true,
      deviceName: "soundcore Work",
      micBattery: 88,
      boxBattery: 64,
      micCharging: true,
      boxCharging: true,
      stateLabel: "已连接",
      status: "录音中"
    )
    XCTAssertEqual(connected.micBatteryText, "88% 充电中")
    XCTAssertEqual(connected.boxBatteryText, "64% 充电中")
    XCTAssertEqual(
      connected.deviceRowText,
      "已连接 · 麦克风 88% 充电中 · 充电盒 64% 充电中"
    )
    XCTAssertEqual(
      connected.accessibilityLabel,
      "设备 soundcore Work，已连接，录音中，麦克风 88%，充电盒 64%"
    )

    XCTAssertEqual(
      controller.alertBadgeAccessibilityLabelForTesting(),
      MenuBarStrings.zh.badgeUnread
    )
    XCTAssertEqual(controller.alertBadgeAccessibilityLabelForTesting(), "有未读提醒")

    let alert = controller.makeUnbindAlertForTesting()
    XCTAssertEqual(alert.messageText, MenuBarStrings.zh.unbindTitle)
    XCTAssertEqual(
      alert.informativeText,
      [
        MenuBarStrings.zh.unbindBody1,
        MenuBarStrings.zh.unbindBody2,
        MenuBarStrings.zh.unbindBody3,
        MenuBarStrings.zh.unbindBody4,
      ].joined(separator: "\n")
    )
    XCTAssertEqual(
      alert.buttons.map(\.title),
      [MenuBarStrings.zh.cancel, MenuBarStrings.zh.unbind]
    )
  }

  // MARK: - Merge semantics

  /// `merging` overwrites every known String field, ignores unknown keys and
  /// non-String values, and preserves the revision (so an unchanged payload
  /// compares equal to the receiver).
  func testMergingAppliesEveryKnownFieldAndKeepsRevision() {
    let base = versioned(MenuBarStrings.zh, revision: 7)
    let payload = stringsPayload(englishStrings)
    XCTAssertEqual(payload.count, 58)

    let merged = base.merging(payload)
    XCTAssertEqual(merged, versioned(englishStrings, revision: 7))
    XCTAssertEqual(merged.revision, 7)

    let junk: [String: Any] = [
      "unknownKey": "ignored",
      "endRecording": "nope",
      "startRecording": "Start recording",
      "stopRecording": NSNumber(value: 1),
      "pauseRecording": NSNull(),
      "resumeRecording": ["nested": "value"],
    ]
    let withJunk = base.merging(junk)
    XCTAssertEqual(withJunk.startRecording, "Start recording")
    XCTAssertEqual(withJunk.stopRecording, MenuBarStrings.zh.stopRecording)
    XCTAssertEqual(withJunk.pauseRecording, MenuBarStrings.zh.pauseRecording)
    XCTAssertEqual(withJunk.resumeRecording, MenuBarStrings.zh.resumeRecording)
    XCTAssertEqual(withJunk.revision, 7)
  }

  /// A valid channel push returns nil, records the previous table, bumps the
  /// revision and switches every static menu title, the unbind alert and the
  /// derived popover copy to English.
  func testEnglishPushSwitchesStaticMenusAlertAndDerivedCopy() throws {
    let reply = invokeLocalization(
      localizationPayload(englishStrings, locale: "en")
    )
    XCTAssertTrue(reply.resultCalled, "updateLocalization must answer the channel")
    XCTAssertEqual(reply.resultCount, 1)
    XCTAssertNil(reply.resultValue, "a valid updateLocalization returns nil")

    let expected = versioned(englishStrings, revision: 1)
    XCTAssertEqual(controller.stringsForTesting, expected)
    XCTAssertEqual(controller.previousStringsForTesting, MenuBarStrings.zh)
    XCTAssertEqual(controller.stringsLocaleForTesting, "en")
    XCTAssertEqual(MenuBarStrings.current, expected)
    XCTAssertEqual(MenuBarStrings.previous, MenuBarStrings.zh)

    let menu = try legacyMenu()
    XCTAssertEqual(menu.items[0].title, "State: Not connected")
    XCTAssertEqual(menu.items[8].title, "Disconnect")
    XCTAssertEqual(menu.items[9].title, "Bind device")
    XCTAssertEqual(menu.items[10].title, "Unbind device…")
    XCTAssertEqual(menu.items[12].title, "Start recording")
    XCTAssertEqual(menu.items[13].title, "Pause recording")
    XCTAssertEqual(menu.items[14].title, "Resume recording")
    XCTAssertEqual(menu.items[15].title, "End recording")
    XCTAssertEqual(menu.items[19].title, "Show main window")
    XCTAssertEqual(menu.items[20].title, "Quit D3200 Bridge")
    XCTAssertEqual(controller.audioProfileRootItemForTesting?.title, "Sound field")

    let connectRoot = menu.items[7]
    XCTAssertEqual(connectRoot.title, "Connect device")
    let connectSubmenu = try XCTUnwrap(connectRoot.submenu)
    XCTAssertEqual(connectSubmenu.items[0].title, "Connect")
    XCTAssertEqual(connectSubmenu.items[11].title, "Scan for devices")
    XCTAssertEqual(connectSubmenu.items[12].title, "Stop scanning")

    let profileRoot = menu.items[17]
    XCTAssertEqual(profileRoot.title, "Sound field")
    let profileSubmenu = try XCTUnwrap(profileRoot.submenu)
    XCTAssertEqual(
      profileSubmenu.items.map(\.title),
      ["Distant", "Collar", "Close", "Original"]
    )
    XCTAssertEqual(
      profileSubmenu.items.map(\.title),
      MenuBarProfileOptions.all.map(\.title)
    )
    XCTAssertEqual(
      profileSubmenu.items.compactMap { $0.representedObject as? String },
      ["far", "shirt", "close", "off"]
    )
    XCTAssertEqual(controller.profileItemsForTesting["far"]?.title, "Distant")
    XCTAssertEqual(controller.profileItemsForTesting["shirt"]?.title, "Collar")
    XCTAssertEqual(controller.profileItemsForTesting["close"]?.title, "Close")
    XCTAssertEqual(controller.profileItemsForTesting["off"]?.title, "Original")

    let alert = controller.makeUnbindAlertForTesting()
    XCTAssertEqual(alert.messageText, "Unbind this device?")
    XCTAssertEqual(
      alert.informativeText,
      [
        "Unbind sends the same command as Feishu (payload 00).",
        "Unbinding does not delete recordings or reset the device.",
        "The device disconnects once it succeeds.",
        "Only this Mac\u{2019}s pairing record is removed; recordings on the device are kept.",
      ].joined(separator: "\n")
    )
    XCTAssertEqual(alert.buttons.map(\.title), ["Cancel", "Unbind"])
    XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\u{1b}")

    // Sound-field chips and the default-input row read the active table.
    XCTAssertEqual(
      MenuBarProfileOptions.all.map(\.id),
      ["far", "shirt", "close", "off"]
    )
    XCTAssertEqual(
      MenuBarProfileOptions.all.map(\.title),
      ["Distant", "Collar", "Close", "Original"]
    )
    XCTAssertEqual(
      MenuBarProfileOptions.all.map(\.title),
      [
        englishStrings.profileFar,
        englishStrings.profileShirt,
        englishStrings.profileClose,
        englishStrings.profileOff,
      ]
    )
    XCTAssertEqual(MenuBarProfileOptions.selectedID("far"), "far")
    XCTAssertNil(MenuBarProfileOptions.selectedID("bogus"))
    XCTAssertEqual(MenuBarDefaultInputState.isDefault.title, "Default input")
    XCTAssertEqual(MenuBarDefaultInputState.isDefault.detail, "Is default")
    XCTAssertEqual(MenuBarDefaultInputState.notDefault.title, "Set as default")
    XCTAssertEqual(MenuBarDefaultInputState.notDefault.detail, "Not default")
    XCTAssertEqual(MenuBarDefaultInputState.unknown.title, "Default input")
    XCTAssertEqual(MenuBarDefaultInputState.unknown.detail, "Unknown")

    // Popover header copy, row copy and accessibility labels.
    let connected = MenuBarPopoverContext(
      connected: true,
      deviceName: "soundcore Work",
      micBattery: 88,
      boxBattery: 64,
      micCharging: true,
      boxCharging: true,
      stateLabel: "Connected",
      status: "Recording"
    )
    XCTAssertEqual(connected.micBatteryText, "88% charging")
    XCTAssertEqual(connected.boxBatteryText, "64% charging")
    XCTAssertEqual(
      connected.deviceRowText,
      "Connected · Mic 88% charging · Case 64% charging"
    )
    XCTAssertEqual(
      connected.accessibilityLabel,
      "Device soundcore Work, Connected, Recording, Mic 88%, Case 64%"
    )
    let idle = MenuBarPopoverContext(connected: true, stateLabel: "Connected")
    XCTAssertEqual(idle.micBatteryText, "Reading…")
    XCTAssertNil(idle.boxBatteryText)
    XCTAssertEqual(idle.deviceRowText, "Connected · Mic Reading…")
    XCTAssertEqual(MenuBarPopoverContext().displayStateLabel, "Not connected")
    XCTAssertEqual(MenuBarPopoverContext().deviceRowText, "Not connected")
    XCTAssertEqual(MenuBarPopoverContext.preSnapshot.displayStateLabel, "Not connected")
    XCTAssertEqual(
      MenuBarPopoverContext(stateLabel: "").displayStateLabel,
      "Not connected"
    )
    XCTAssertEqual(
      MenuBarPopoverContext(stateLabel: "Not connected").accessibilityLabel,
      "Device soundcore Work, Not connected"
    )
    XCTAssertEqual(MenuBarStrings.current.rowUnavailableSuffix, " (unavailable)")
    XCTAssertEqual(
      "Start recording" + MenuBarStrings.current.rowUnavailableSuffix,
      "Start recording (unavailable)"
    )
    XCTAssertEqual(
      MenuBarStrings.current.axError.replacingOccurrences(
        of: "{text}",
        with: "boom"
      ),
      "Error: boom. Open the workbench for details"
    )

    XCTAssertEqual(controller.alertBadgeAccessibilityLabelForTesting(), "Unread alerts")
    let button = try XCTUnwrap(controller.statusItemForTesting?.button)
    XCTAssertEqual(button.accessibilityLabel(), "soundcore Work")
    XCTAssertEqual(button.accessibilityValue() as? String, "Not connected")
    XCTAssertEqual(button.toolTip, "Not connected")

    // The closed popover only stages the forced update; opening it applies the
    // new table to the published model that every row reads.
    let popover = try XCTUnwrap(controller.popoverControllerForTesting)
    XCTAssertEqual(popover.stringsForTesting, MenuBarStrings.zh)
    XCTAssertTrue(popover.pendingForceForTesting)
    let model = try popoverModel()
    XCTAssertEqual(model.strings, MenuBarStrings.zh)
    var objectWillChangeCount = 0
    let cancellable = model.objectWillChange.sink { _ in
      objectWillChangeCount += 1
    }
    defer { withExtendedLifetime(cancellable) {} }
    popover.flushPendingContextForTesting()
    XCTAssertEqual(popover.stringsForTesting, expected)
    XCTAssertEqual(model.strings, expected)
    XCTAssertGreaterThan(
      objectWillChangeCount,
      0,
      "publishing the new table must rebuild the popover rows"
    )
    XCTAssertEqual(model.strings.startRecording, "Start recording")
    XCTAssertEqual(model.strings.pauseRecording, "Pause recording")
    XCTAssertEqual(model.strings.resumeRecording, "Resume recording")
    XCTAssertEqual(model.strings.stopRecording, "End recording")
    XCTAssertEqual(model.strings.cancelQueuedStart, "Cancel auto-start")
    XCTAssertEqual(model.strings.stopScan, "Stop scanning")
    XCTAssertEqual(model.strings.scanNearby, "Scan for devices")
    XCTAssertEqual(model.strings.connectDevice, "Connect device")
    XCTAssertEqual(model.strings.connectNamed, "Connect to {name}")
    XCTAssertEqual(model.strings.busyPleaseWait, "Please wait")
    XCTAssertEqual(model.strings.stateTakeUnknown, "Take unconfirmed")
    XCTAssertEqual(model.strings.more, "More…")
    XCTAssertEqual(model.strings.openWorkbench, "Open workbench")
    XCTAssertEqual(model.strings.soundFieldLabel, "Sound")
    XCTAssertEqual(model.strings.recentAlerts, "Recent alerts")
  }

  /// Dynamic rows, candidate device titles and the status-item tooltip
  /// rebuild from the pushed table on the very next snapshot; the `⚠ ` prefix
  /// and the ` · ` separator stay native literals.
  func testEnglishPushUpdatesDynamicRowsCandidateTitlesAndTooltip() throws {
    let push = invokeLocalization(
      localizationPayload(englishStrings, locale: "en")
    )
    XCTAssertNil(push.resultValue)

    controller.applySnapshotForTesting(
      snapshot(
        connected: true,
        bound: true,
        deviceName: "soundcore Work",
        micBattery: 88,
        boxBattery: 64,
        micCharging: true,
        audioProfile: "far",
        stateLabel: "Connected",
        status: "Recording",
        error: "Connection lost",
        devices: [[
          "id": "device-1",
          "name": "soundcore Work",
          "rssi": NSNumber(value: -40),
          "boundAdvertised": NSNumber(value: true),
        ]],
        canStart: true,
        canStop: true,
        canDisconnect: true,
        canUnbind: true
      )
    )

    let menu = try legacyMenu()
    XCTAssertEqual(menu.items[0].title, "State: Connected")
    XCTAssertEqual(menu.items[1].title, "Recording")
    XCTAssertEqual(menu.items[2].title, "⚠ Connection lost")
    XCTAssertFalse(menu.items[2].isHidden)
    XCTAssertEqual(menu.items[3].title, "Device: soundcore Work")
    XCTAssertFalse(menu.items[3].isHidden)
    XCTAssertEqual(menu.items[4].title, "Mic battery: 88% (charging)")
    XCTAssertFalse(menu.items[4].isHidden)
    XCTAssertEqual(menu.items[5].title, "Case battery: 64%")
    XCTAssertFalse(menu.items[5].isHidden)
    XCTAssertEqual(menu.items[8].title, "Disconnect")
    XCTAssertFalse(menu.items[8].isHidden)
    XCTAssertEqual(menu.items[10].title, "Unbind device…")
    XCTAssertFalse(menu.items[10].isHidden)
    XCTAssertTrue(menu.items[7].isHidden, "the connect submenu hides while connected")

    let button = try XCTUnwrap(controller.statusItemForTesting?.button)
    XCTAssertEqual(
      button.toolTip,
      "soundcore Work · Connected · Mic battery 88% (charging) · Case battery 64% · ⚠ Connection lost"
    )
    XCTAssertEqual(button.accessibilityValue() as? String, "Connected")
    XCTAssertEqual(button.accessibilityLabel(), "soundcore Work")

    // Bound device that is silent: the offline "Connect to <name>" entry.
    controller.applySnapshotForTesting(
      snapshot(
        bound: true,
        deviceName: "soundcore Work",
        stateLabel: "Not connected"
      )
    )
    XCTAssertEqual(menu.items[0].title, "State: Not connected")
    XCTAssertTrue(menu.items[1].isHidden)
    XCTAssertTrue(menu.items[2].isHidden)
    XCTAssertEqual(menu.items[3].title, "Device: soundcore Work")
    XCTAssertFalse(menu.items[3].isHidden)
    XCTAssertTrue(menu.items[4].isHidden)
    XCTAssertTrue(menu.items[5].isHidden)
    XCTAssertFalse(menu.items[7].isHidden)
    XCTAssertTrue(menu.items[8].isHidden)
    let offlineConnect = try XCTUnwrap(menu.items[7].submenu).items[0]
    XCTAssertFalse(offlineConnect.isHidden)
    XCTAssertEqual(offlineConnect.title, "Connect to soundcore Work")
    XCTAssertEqual(button.toolTip, "soundcore Work · Not connected")

    // Bound device that is advertising lands in the first candidate slot.
    controller.applySnapshotForTesting(
      snapshot(
        bound: true,
        deviceName: "soundcore Work",
        stateLabel: "Not connected",
        devices: [[
          "id": "device-1",
          "name": "soundcore Work",
          "rssi": NSNumber(value: -40),
          "boundAdvertised": NSNumber(value: true),
        ]]
      )
    )
    let connectSubmenu = try XCTUnwrap(menu.items[7].submenu)
    XCTAssertTrue(connectSubmenu.items[0].isHidden)
    XCTAssertFalse(connectSubmenu.items[2].isHidden)
    XCTAssertEqual(connectSubmenu.items[2].title, "soundcore Work (bound)")
  }

  /// The English snapshot joins paused/queued state with ": detail"; the
  /// popover must strip that repeated state prefix at the colon so the header
  /// stays one line tall instead of printing the state twice. A semicolon is
  /// accepted defensively even though the ARB copy uses a colon.
  func testEnglishPausedAndQueuedStatusStripTheRepeatedStatePrefix() throws {
    let push = invokeLocalization(
      localizationPayload(englishStrings, locale: "en")
    )
    XCTAssertNil(push.resultValue)
    let popover = try XCTUnwrap(controller.popoverControllerForTesting)

    controller.applySnapshotForTesting(
      snapshot(
        connected: true,
        paused: true,
        stateLabel: "Paused",
        status: "Paused: recording kept on device"
      )
    )
    popover.flushPendingContextForTesting()
    _ = spinRunLoop(until: { false }, timeout: 0.05)
    XCTAssertEqual(
      popover.contextForTesting.displayStatus,
      "recording kept on device"
    )

    controller.applySnapshotForTesting(
      snapshot(
        connected: true,
        stateLabel: "Saving previous…",
        status: "Saving previous: auto-start queued"
      )
    )
    popover.flushPendingContextForTesting()
    _ = spinRunLoop(until: { false }, timeout: 0.05)
    XCTAssertEqual(
      popover.contextForTesting.displayStatus,
      "auto-start queued"
    )

    XCTAssertEqual(
      MenuBarPopoverContext(
        paused: true,
        stateLabel: "Paused",
        status: "Paused; recording kept on device"
      ).displayStatus,
      "recording kept on device"
    )
  }

  // MARK: - Rendering fingerprint

  /// The rendered-key fingerprint carries the table revision, so a table swap
  /// repaints even when the snapshot is unchanged, while an identical payload
  /// for the same locale short-circuits.
  func testRenderedKeyIncludesRevisionAndForcesRepaint() throws {
    let initialKey = controller.renderedKeyForTesting
    XCTAssertFalse(initialKey.isEmpty)
    XCTAssertTrue(initialKey.contains("rev0"))

    let push = invokeLocalization(
      localizationPayload(englishStrings, locale: "en")
    )
    XCTAssertNil(push.resultValue)
    let key1 = controller.renderedKeyForTesting
    XCTAssertTrue(key1.contains("rev1"))
    XCTAssertNotEqual(key1, initialKey)
    XCTAssertEqual(controller.stringsForTesting.revision, 1)

    // Repeating the same table for the same locale is a no-op.
    let repeatPush = invokeLocalization(
      localizationPayload(englishStrings, locale: "en")
    )
    XCTAssertNil(repeatPush.resultValue)
    XCTAssertEqual(controller.renderedKeyForTesting, key1)
    XCTAssertEqual(controller.stringsForTesting.revision, 1)
    XCTAssertEqual(controller.previousStringsForTesting, MenuBarStrings.zh)
    XCTAssertEqual(controller.popoverForceApplyCountForTesting, 0)

    controller.applySnapshotForTesting(
      snapshot(connected: true, stateLabel: "Connected")
    )
    let key2 = controller.renderedKeyForTesting
    XCTAssertTrue(key2.contains("rev1"))
    XCTAssertNotEqual(key2, key1)
    let menu = try legacyMenu()
    XCTAssertEqual(menu.items[0].title, "State: Connected")

    // A second table change bumps the revision and repaints the same snapshot.
    let changed: [String: Any] = [
      "locale": "en",
      "strings": [
        "startRecording": "Begin recording",
        "stateRowPrefix": "Status: {value}",
      ] as [String: Any],
    ]
    let changedReply = invokeLocalization(changed)
    XCTAssertNil(changedReply.resultValue)
    let key3 = controller.renderedKeyForTesting
    XCTAssertTrue(key3.contains("rev2"))
    XCTAssertNotEqual(key3, key2)
    XCTAssertEqual(menu.items[12].title, "Begin recording")
    XCTAssertEqual(menu.items[0].title, "Status: Connected")
    XCTAssertEqual(controller.stringsForTesting.revision, 2)
    XCTAssertEqual(
      controller.previousStringsForTesting,
      versioned(englishStrings, revision: 1)
    )

    let unchangedReply = invokeLocalization(changed)
    XCTAssertNil(unchangedReply.resultValue)
    XCTAssertEqual(controller.renderedKeyForTesting, key3)
    XCTAssertEqual(controller.stringsForTesting.revision, 2)
    XCTAssertEqual(
      controller.previousStringsForTesting,
      versioned(englishStrings, revision: 1)
    )
  }

  /// A partial payload merges only known String fields; unknown keys and
  /// non-String values keep the built-in zh values for those fields.
  func testChannelPushMergesOnlyKnownStringFields() throws {
    let arguments: [String: Any] = [
      "locale": "en",
      "strings": [
        "startRecording": "Start recording",
        "stateRowPrefix": "State: {value}",
        "stopRecording": NSNumber(value: 42),
        "pauseRecording": NSNull(),
        "resumeRecording": ["nested": "ignored"],
        "unknownKey": "ignored",
      ] as [String: Any],
    ]
    let reply = invokeLocalization(arguments)
    XCTAssertTrue(reply.resultCalled)
    XCTAssertEqual(reply.resultCount, 1)
    XCTAssertNil(reply.resultValue)

    let applied = controller.stringsForTesting
    XCTAssertEqual(applied.revision, 1)
    XCTAssertEqual(controller.stringsLocaleForTesting, "en")
    XCTAssertEqual(MenuBarStrings.current, applied)
    XCTAssertEqual(applied.startRecording, "Start recording")
    XCTAssertEqual(applied.stateRowPrefix, "State: {value}")
    XCTAssertEqual(applied.stopRecording, MenuBarStrings.zh.stopRecording)
    XCTAssertEqual(applied.pauseRecording, MenuBarStrings.zh.pauseRecording)
    XCTAssertEqual(applied.resumeRecording, MenuBarStrings.zh.resumeRecording)
    XCTAssertEqual(applied.stateConnected, MenuBarStrings.zh.stateConnected)

    let menu = try legacyMenu()
    XCTAssertEqual(menu.items[12].title, "Start recording")
    XCTAssertEqual(menu.items[15].title, "结束录音")
    XCTAssertEqual(
      menu.items[3].title,
      MenuBarStrings.zh.deviceRowPrefix.replacingOccurrences(
        of: "{value}",
        with: ""
      )
    )
    XCTAssertEqual(menu.items[3].title, "设备：")
    XCTAssertEqual(menu.items[0].title, "State: 未连接")
  }

  // MARK: - Transition window

  /// The frozen state-label checks match either the current or the previous
  /// table, so a stale snapshot label crossing a localization push never
  /// misclassifies the connecting / take-unknown states.
  func testFrozenLabelChecksMatchBothTablesAcrossAPush() throws {
    XCTAssertTrue(
      MenuBarFrozenLabels.isConnecting(
        "正在连接…",
        current: MenuBarStrings.zh,
        previous: MenuBarStrings.zh
      )
    )
    XCTAssertFalse(
      MenuBarFrozenLabels.isConnecting(
        "Connecting…",
        current: MenuBarStrings.zh,
        previous: MenuBarStrings.zh
      )
    )
    XCTAssertTrue(
      MenuBarFrozenLabels.isConnecting(
        "正在连接…",
        current: englishStrings,
        previous: MenuBarStrings.zh
      )
    )
    XCTAssertTrue(
      MenuBarFrozenLabels.isConnecting(
        "Connecting…",
        current: englishStrings,
        previous: MenuBarStrings.zh
      )
    )
    XCTAssertTrue(
      MenuBarFrozenLabels.isConnecting(
        "正在连接…",
        current: MenuBarStrings.zh,
        previous: englishStrings
      )
    )
    XCTAssertTrue(
      MenuBarFrozenLabels.isConnecting(
        "Connecting…",
        current: MenuBarStrings.zh,
        previous: englishStrings
      )
    )
    XCTAssertFalse(
      MenuBarFrozenLabels.isConnecting(
        "Not connected",
        current: englishStrings,
        previous: MenuBarStrings.zh
      )
    )

    XCTAssertTrue(
      MenuBarFrozenLabels.isTakeStateUnknown(
        "录音状态待确认",
        current: MenuBarStrings.zh,
        previous: MenuBarStrings.zh
      )
    )
    XCTAssertFalse(
      MenuBarFrozenLabels.isTakeStateUnknown(
        "Take unconfirmed",
        current: MenuBarStrings.zh,
        previous: MenuBarStrings.zh
      )
    )
    XCTAssertTrue(
      MenuBarFrozenLabels.isTakeStateUnknown(
        "录音状态待确认",
        current: englishStrings,
        previous: MenuBarStrings.zh
      )
    )
    XCTAssertTrue(
      MenuBarFrozenLabels.isTakeStateUnknown(
        "Take unconfirmed",
        current: englishStrings,
        previous: MenuBarStrings.zh
      )
    )
    XCTAssertTrue(
      MenuBarFrozenLabels.isTakeStateUnknown(
        "录音状态待确认",
        current: MenuBarStrings.zh,
        previous: englishStrings
      )
    )
    XCTAssertTrue(
      MenuBarFrozenLabels.isTakeStateUnknown(
        "Take unconfirmed",
        current: MenuBarStrings.zh,
        previous: englishStrings
      )
    )
    XCTAssertFalse(
      MenuBarFrozenLabels.isTakeStateUnknown(
        "Connected",
        current: englishStrings,
        previous: MenuBarStrings.zh
      )
    )

    // The snapshot still carries the zh label while the table is already en.
    controller.applySnapshotForTesting(
      snapshot(stateLabel: "正在连接…")
    )
    let pushEn = invokeLocalization(
      localizationPayload(englishStrings, locale: "en")
    )
    XCTAssertNil(pushEn.resultValue)
    XCTAssertEqual(MenuBarStrings.current, versioned(englishStrings, revision: 1))
    XCTAssertEqual(MenuBarStrings.previous, MenuBarStrings.zh)

    let staleZh = MenuBarPopoverContext(stateLabel: "正在连接…")
    XCTAssertTrue(staleZh.isConnecting)
    XCTAssertFalse(staleZh.isTakeStateUnknown)
    XCTAssertEqual(staleZh.presentationState, .connecting(name: nil))
    XCTAssertTrue(
      MenuBarFrozenLabels.isConnecting(
        "正在连接…",
        current: controller.stringsForTesting,
        previous: controller.previousStringsForTesting
      )
    )

    // Switching back to zh leaves the en table as the previous one.
    let pushZh = invokeLocalization(
      localizationPayload(MenuBarStrings.zh, locale: "zh")
    )
    XCTAssertNil(pushZh.resultValue)
    XCTAssertEqual(controller.stringsLocaleForTesting, "zh")
    XCTAssertEqual(
      controller.previousStringsForTesting,
      versioned(englishStrings, revision: 1)
    )
    XCTAssertEqual(
      controller.stringsForTesting,
      versioned(MenuBarStrings.zh, revision: 2)
    )
    XCTAssertTrue(MenuBarPopoverContext(stateLabel: "Connecting…").isConnecting)
    XCTAssertTrue(MenuBarPopoverContext(stateLabel: "正在连接…").isConnecting)
    XCTAssertTrue(
      MenuBarPopoverContext(stateLabel: "Take unconfirmed").isTakeStateUnknown
    )
    XCTAssertTrue(
      MenuBarPopoverContext(stateLabel: "录音状态待确认").isTakeStateUnknown
    )
    XCTAssertFalse(
      MenuBarPopoverContext(stateLabel: "Connected").isTakeStateUnknown
    )
    XCTAssertTrue(
      MenuBarFrozenLabels.isTakeStateUnknown(
        "Take unconfirmed",
        current: controller.stringsForTesting,
        previous: controller.previousStringsForTesting
      )
    )
  }

  // MARK: - Forced popover refresh

  /// A localization push while the popover is closed stages a forced apply;
  /// opening it re-applies the same context with the new table and re-measures
  /// the panel height.
  func testForcePushReappliesPopoverContextAndRemeasuresHeight() throws {
    controller.applySnapshotForTesting(
      snapshot(connected: true, stateLabel: "Connected")
    )
    let popover = try XCTUnwrap(controller.popoverControllerForTesting)
    popover.flushPendingContextForTesting()
    _ = spinRunLoop(until: { false }, timeout: 0.05)
    XCTAssertEqual(popover.forceApplyCountForTesting, 0)
    let appliedContext = popover.contextForTesting
    XCTAssertTrue(appliedContext.connected)
    XCTAssertEqual(appliedContext.stateLabel, "Connected")
    XCTAssertEqual(popover.stringsForTesting, MenuBarStrings.zh)
    let measuresBefore = popover.layoutMeasureCountForTesting
    let heightBefore = popover.popover.contentSize.height
    XCTAssertEqual(
      heightBefore,
      MenuBarPopoverMetrics.expectedHeight(isLive: false, rowCount: 1),
      accuracy: 0.5
    )
    XCTAssertEqual(heightBefore, 320, accuracy: 0.5)

    let push = invokeLocalization(
      localizationPayload(englishStrings, locale: "en")
    )
    XCTAssertNil(push.resultValue)
    XCTAssertTrue(popover.pendingForceForTesting)
    XCTAssertEqual(popover.pendingContextForTesting, appliedContext)
    XCTAssertEqual(
      popover.stringsForTesting,
      MenuBarStrings.zh,
      "a closed popover waits for its show path before applying the table"
    )
    XCTAssertEqual(popover.forceApplyCountForTesting, 0)
    XCTAssertEqual(controller.popoverForceApplyCountForTesting, 0)
    XCTAssertEqual(popover.layoutMeasureCountForTesting, measuresBefore)

    popover.flushPendingContextForTesting()
    XCTAssertFalse(popover.pendingForceForTesting)
    XCTAssertNil(popover.pendingContextForTesting)
    XCTAssertEqual(popover.forceApplyCountForTesting, 1)
    XCTAssertEqual(controller.popoverForceApplyCountForTesting, 1)
    XCTAssertEqual(
      popover.stringsForTesting,
      versioned(englishStrings, revision: 1)
    )
    XCTAssertEqual(
      popover.contextForTesting,
      appliedContext,
      "force must re-apply the context even though it did not change"
    )
    XCTAssertGreaterThan(
      popover.layoutMeasureCountForTesting,
      measuresBefore,
      "force must re-measure the popover height"
    )
    _ = spinRunLoop(until: { false }, timeout: 0.05)
    XCTAssertGreaterThan(
      controller.popoverLayoutMeasureCountForTesting,
      measuresBefore
    )
    XCTAssertEqual(popover.popover.contentSize.width, 360)
    XCTAssertEqual(
      popover.popover.contentSize.height,
      MenuBarPopoverMetrics.expectedHeight(isLive: false, rowCount: 1),
      accuracy: 0.5
    )
    XCTAssertEqual(popover.popover.contentSize.height, 320, accuracy: 0.5)
    XCTAssertGreaterThanOrEqual(
      popover.popover.contentSize.height,
      MenuBarPopoverMetrics.minHeight
    )
    XCTAssertLessThanOrEqual(
      popover.popover.contentSize.height,
      MenuBarPopoverMetrics.maxHeight
    )
  }

  /// The controller-level force flag survives an ordinary context update that
  /// lands while the popover is still closed, and the apply short-circuit is
  /// bypassed exactly once per push.
  func testPopoverControllerStagesForceAcrossOrdinaryUpdates() throws {
    let popover = MenuBarPopoverController()
    let context = MenuBarPopoverContext(
      connected: true,
      stateLabel: "Connected"
    )
    popover.update(context: context)
    popover.flushPendingContextForTesting()
    _ = spinRunLoop(until: { false }, timeout: 0.05)
    XCTAssertEqual(popover.stringsForTesting, MenuBarStrings.zh)
    let measuresBefore = popover.layoutMeasureCountForTesting

    MenuBarStrings.activate(versioned(englishStrings, revision: 1))
    popover.update(context: context, force: true)
    XCTAssertTrue(popover.pendingForceForTesting)
    XCTAssertEqual(popover.pendingContextForTesting, context)
    XCTAssertEqual(popover.stringsForTesting, MenuBarStrings.zh)
    XCTAssertEqual(popover.forceApplyCountForTesting, 0)

    let newer = MenuBarPopoverContext(
      connected: true,
      recording: true,
      stateLabel: "Connected"
    )
    popover.update(context: newer)
    XCTAssertTrue(
      popover.pendingForceForTesting,
      "an ordinary update must not drop the staged force flag"
    )
    XCTAssertEqual(popover.pendingContextForTesting, newer)

    popover.flushPendingContextForTesting()
    XCTAssertFalse(popover.pendingForceForTesting)
    XCTAssertNil(popover.pendingContextForTesting)
    XCTAssertEqual(popover.forceApplyCountForTesting, 1)
    XCTAssertEqual(
      popover.stringsForTesting,
      versioned(englishStrings, revision: 1)
    )
    XCTAssertEqual(popover.contextForTesting, newer)
    XCTAssertGreaterThan(popover.layoutMeasureCountForTesting, measuresBefore)
    _ = spinRunLoop(until: { false }, timeout: 0.05)
    XCTAssertEqual(popover.popover.contentSize.width, 360)
    XCTAssertGreaterThanOrEqual(
      popover.popover.contentSize.height,
      MenuBarPopoverMetrics.minHeight
    )
    XCTAssertLessThanOrEqual(
      popover.popover.contentSize.height,
      MenuBarPopoverMetrics.maxHeight
    )
    MenuBarStrings.resetForTesting()
  }

  // MARK: - Alert formatter and badge accessibility label

  /// The alert timestamp formatter switches between `zh_CN` and `en_US` with
  /// the pushed locale, and the unread badge's accessibility label follows the
  /// table.
  func testAlertFormatterLocaleAndBadgeLabelFollowThePush() throws {
    XCTAssertEqual(controller.alertBadgeAccessibilityLabelForTesting(), "有未读提醒")
    let button = try XCTUnwrap(controller.statusItemForTesting?.button)
    XCTAssertTrue(
      button.subviews.contains { $0.accessibilityLabel() == "有未读提醒" }
    )

    let pushEn = invokeLocalization(
      localizationPayload(englishStrings, locale: "en")
    )
    XCTAssertNil(pushEn.resultValue)
    XCTAssertEqual(controller.alertBadgeAccessibilityLabelForTesting(), "Unread alerts")
    XCTAssertTrue(
      button.subviews.contains { $0.accessibilityLabel() == "Unread alerts" }
    )
    XCTAssertTrue(
      spinRunLoop(
        until: { controller.alertLocaleIdentifierForTesting() == "en_US" },
        timeout: 2
      ),
      "alert formatter locale stayed \(controller.alertLocaleIdentifierForTesting())"
    )
    XCTAssertEqual(controller.alertLocaleIdentifierForTesting(), "en_US")

    let pushZh = invokeLocalization(
      localizationPayload(MenuBarStrings.zh, locale: "zh")
    )
    XCTAssertNil(pushZh.resultValue)
    XCTAssertEqual(controller.alertBadgeAccessibilityLabelForTesting(), "有未读提醒")
    XCTAssertTrue(
      button.subviews.contains { $0.accessibilityLabel() == "有未读提醒" }
    )
    XCTAssertTrue(
      spinRunLoop(
        until: { controller.alertLocaleIdentifierForTesting() == "zh_CN" },
        timeout: 2
      ),
      "alert formatter locale stayed \(controller.alertLocaleIdentifierForTesting())"
    )
    XCTAssertEqual(controller.alertLocaleIdentifierForTesting(), "zh_CN")
  }

  // MARK: - Malformed payloads

  /// Malformed payloads are rejected as a whole with `bad_args`, and every
  /// piece of controller state keeps its previous value.
  func testMalformedPayloadsReturnBadArgsAndLeaveStateUntouched() throws {
    let install = invokeLocalization(
      localizationPayload(englishStrings, locale: "en")
    )
    XCTAssertNil(install.resultValue)

    let stringsBefore = controller.stringsForTesting
    let previousBefore = controller.previousStringsForTesting
    let localeBefore = controller.stringsLocaleForTesting
    let keyBefore = controller.renderedKeyForTesting
    let badgeBefore = controller.alertBadgeAccessibilityLabelForTesting()
    let forceBefore = controller.popoverForceApplyCountForTesting
    let measureBefore = controller.popoverLayoutMeasureCountForTesting

    let malformed: [(String, Any?)] = [
      ("nil arguments", nil),
      ("string arguments", "en"),
      ("number arguments", NSNumber(value: 1)),
      ("array arguments", ["locale", "en"]),
      ("empty dictionary", [:] as [String: Any]),
      ("missing strings", ["locale": "en"] as [String: Any]),
      ("missing locale", ["strings": [:] as [String: Any]] as [String: Any]),
      ("non-map strings", ["locale": "en", "strings": "not a map"] as [String: Any]),
      ("array strings", ["locale": "en", "strings": ["a", "b"]] as [String: Any]),
      ("null strings", ["locale": "en", "strings": NSNull()] as [String: Any]),
      ("non-string locale", ["locale": 1, "strings": [:] as [String: Any]] as [String: Any]),
      ("unknown locale", ["locale": "fr", "strings": [:] as [String: Any]] as [String: Any]),
      ("uppercase locale", ["locale": "EN", "strings": [:] as [String: Any]] as [String: Any]),
      ("region locale", ["locale": "zh-Hans", "strings": [:] as [String: Any]] as [String: Any]),
    ]

    for (name, arguments) in malformed {
      let reply = invokeLocalization(arguments)
      XCTAssertTrue(reply.resultCalled, name)
      XCTAssertEqual(reply.resultCount, 1, name)
      guard let error = reply.resultValue as? FlutterError else {
        XCTFail(
          "\(name): expected a FlutterError, got \(String(describing: reply.resultValue))"
        )
        continue
      }
      XCTAssertEqual(error.code, "bad_args", name)
      XCTAssertEqual(
        error.message,
        "updateLocalization expects {locale: zh|en, strings: map}",
        name
      )
      XCTAssertTrue(
        error.details == nil || error.details is NSNull,
        "\(name): bad_args carries no details"
      )
    }

    // Direct callers get false for an invalid payload as well.
    XCTAssertFalse(
      controller.applyLocalization(
        ["locale": "fr", "strings": [:] as [String: Any]]
      )
    )
    XCTAssertFalse(
      controller.applyLocalization(
        ["locale": "en", "strings": "not a map"] as [String: Any]
      )
    )
    XCTAssertFalse(controller.applyLocalization(["locale": "en"] as [String: Any]))

    XCTAssertEqual(controller.stringsForTesting, stringsBefore)
    XCTAssertEqual(controller.previousStringsForTesting, previousBefore)
    XCTAssertEqual(controller.stringsLocaleForTesting, localeBefore)
    XCTAssertEqual(controller.renderedKeyForTesting, keyBefore)
    XCTAssertEqual(controller.alertBadgeAccessibilityLabelForTesting(), badgeBefore)
    XCTAssertEqual(controller.popoverForceApplyCountForTesting, forceBefore)
    XCTAssertEqual(controller.popoverLayoutMeasureCountForTesting, measureBefore)
  }

  /// A valid payload whose `strings` map carries only unknown keys or
  /// non-String values still returns nil and changes nothing except the
  /// revision/locale bookkeeping only when the locale actually differs.
  func testValidEmptyStringMapDoesNotOverwriteExistingValues() throws {
    let install = invokeLocalization(
      localizationPayload(englishStrings, locale: "en")
    )
    XCTAssertNil(install.resultValue)
    let before = controller.stringsForTesting

    let sameLocale = invokeLocalization([
      "locale": "en",
      "strings": [
        "unknownKey": "ignored",
        "startRecording": NSNumber(value: 1),
      ] as [String: Any],
    ])
    XCTAssertNil(sameLocale.resultValue)
    XCTAssertEqual(controller.stringsForTesting, before)
    XCTAssertEqual(controller.stringsLocaleForTesting, "en")
  }
}
