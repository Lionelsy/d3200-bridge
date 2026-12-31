import Cocoa
import CoreFoundation
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  /// Phases of the `.terminateLater` handshake. Guarantees that
  /// `reply(toApplicationShouldTerminate:)` is sent at most once.
  private enum TerminationPhase {
    case idle
    case waiting
    case replied
  }

  /// Hard deadline for the Dart-side cleanup (stop recording, disconnect).
  /// On expiry we allow the quit anyway so logout/shutdown never hangs.
  private static let terminationTimeout: TimeInterval = 3.0

  private var terminationPhase: TerminationPhase = .idle
  private var terminationTimer: Timer?

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    // Closing the window hides the app to the menu bar instead of quitting.
    // The close-to-quit preference (MainFlutterWindow.performClose) calls
    // NSApp.terminate explicitly; it never relies on this delegate.
    return false
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  override func applicationShouldHandleReopen(
    _ sender: NSApplication,
    hasVisibleWindows flag: Bool
  ) -> Bool {
    // With LSUIElement there is no Dock icon, so reopening the app from
    // Finder / `open` is the only system entry point. A silent start has no
    // visible window; bring the workbench back instead of doing nothing.
    if !flag {
      MenuBarController.shared.showMainWindowForReopen()
    }
    return true
  }

  /// One entry point for menu "退出 D3200 Bridge" (NSApp.terminate), Cmd+Q and
  /// logout/shutdown. We deliberately do not call `super`: FlutterAppDelegate's
  /// cancel-and-retry model would add a second reply.
  override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    // Quitting is the one reliable exit path for the HAL listener (the app has
    // no applicationWillTerminate override). Stop it before waiting on the
    // Dart cleanup: the probe only feeds the popover and must not outlive the
    // quit handshake.
    MenuBarController.shared.stopAudioInputMonitoring()
    switch terminationPhase {
    case .waiting:
      // A first quit is already waiting on the Dart cleanup (0x82 00 stop and
      // the BLE disconnect). A repeat Cmd+Q or menu quit lands here again.
      // Returning `.terminateNow` would kill the process mid-cleanup and can
      // truncate the stop command or the disconnect, so keep waiting instead.
      // Do not send a second reply: `reply(toApplicationShouldTerminate:)` may
      // only answer once per request, and the in-flight cleanup (or the
      // timeout timer) already owns that single reply.
      return .terminateLater
    case .replied:
      // The single reply has already been sent; there is nothing left to wait
      // for, so let AppKit finish the quit it started.
      return .terminateNow
    case .idle:
      break
    }

    // No Flutter channel yet (engine not ready or not installed): there is no
    // Dart-side cleanup to wait for. `prepareForTermination` returns false and
    // never calls the completion in that case.
    terminationPhase = .waiting
    let timer = Timer(timeInterval: AppDelegate.terminationTimeout, repeats: false) { [weak self] _ in
      self?.finishTermination(reason: "timeout")
    }
    RunLoop.main.add(timer, forMode: .common)
    RunLoop.main.add(timer, forMode: .modalPanel)
    terminationTimer = timer

    let started = MenuBarController.shared.prepareForTermination { [weak self] replied in
      // Channel replies arrive on the platform (main) thread. Hop anyway so the
      // reply can never run before this method has returned `.terminateLater`.
      DispatchQueue.main.async {
        self?.finishTermination(reason: "dart:\(replied)")
      }
    }
    guard started else {
      cancelPendingTermination()
      return .terminateNow
    }
    return .terminateLater
  }

  /// Replies `true` (allow quitting) exactly once, from the main thread.
  private func finishTermination(reason: String) {
    guard terminationPhase == .waiting else { return }
    terminationPhase = .replied
    terminationTimer?.invalidate()
    terminationTimer = nil
    // Release builds suppress debugPrint; NSLog reaches the system log.
    NSLog("[Terminate] reply(true) reason=%@", reason)
    NSApp.reply(toApplicationShouldTerminate: true)
  }

  /// Rolls back an abandoned `.terminateLater` attempt (no channel).
  private func cancelPendingTermination() {
    terminationTimer?.invalidate()
    terminationTimer = nil
    terminationPhase = .idle
  }

  /// Main-menu 窗口 > 关闭窗口 (Cmd+W). The xib targets the app delegate, so
  /// the selector must live here. MainFlutterWindow owns the actual
  /// hide/quit policy and the termination handshake.
  @objc func closeMainWindow(_ sender: Any?) {
    // Forward to the menu-bar controller, which owns the workbench window
    // reference even while the popover is key.
    MenuBarController.shared.performCloseMainWindow(sender)
  }
}

/// The unread-alert dot drawn over the status item's icon.
///
/// It is a subview of the status button rather than part of the symbol image:
/// `render()` refreshes the cached template symbol on every snapshot, so a dot
/// baked into an image could not carry a state that changes between frames.
/// The view never takes clicks, so the status item keeps opening the popover.
private final class StatusAlertBadgeView: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.backgroundColor = NSColor.systemRed.cgColor
    layer?.cornerRadius = frameRect.height / 2
    isHidden = true
    setAccessibilityRole(.staticText)
    setAccessibilityLabel(MenuBarStrings.current.badgeUnread)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("StatusAlertBadgeView does not support coding")
  }

  override func layout() {
    super.layout()
    layer?.cornerRadius = bounds.height / 2
  }
}

/// The one main-actor seam between the non-isolated menu-bar controller and
/// the `@MainActor` in-app alert service.
///
/// `MenuBarController` stays non-isolated because AppKit's lifecycle calls it
/// from non-isolated contexts. Every service read therefore hops with
/// `Task { @MainActor in … }` and hands plain values back to the caches below.
@MainActor private enum NotificationServiceAccess {
  /// Unread count plus the recent alerts, already formatted as plain values.
  static func snapshot() -> (
    unreadCount: Int,
    recent: [MenuBarAlertPresentation]
  ) {
    let service = NotificationService.shared
    return (service.unreadCount, service.recent.map(presentation))
  }

  /// Installs the single change callback. Its type carries no actor
  /// annotation, so the receiver hops back to the main actor itself.
  static func setOnDidChange(_ handler: @escaping () -> Void) {
    NotificationService.shared.onDidChange = handler
  }

  /// Clears the unread badge; the recent list stays untouched by contract.
  static func markAllRead() {
    NotificationService.shared.markAllRead()
  }

  private static let alertTimeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateStyle = .none
    formatter.timeStyle = .short
    return formatter
  }()

  /// Switches the alert timestamp formatter to the active app language
  /// (`zh` → `zh_CN`, `en` → `en_US`) and asks the popover to refresh.
  @MainActor
  static func setAlertLocale(_ identifier: String) {
    alertTimeFormatter.locale = Locale(identifier: identifier)
  }

  /// The formatter's current locale identifier; used by the native tests to
  /// prove a localization push updated the formatter.
  @MainActor
  static func alertLocaleIdentifier() -> String {
    (alertTimeFormatter.locale ?? Locale.current).identifier
  }

  private static func presentation(
    _ event: AppAlertEvent
  ) -> MenuBarAlertPresentation {
    MenuBarAlertPresentation(
      id: event.id,
      timeText: alertTimeFormatter.string(from: event.date),
      title: event.title,
      body: event.body
    )
  }
}

/// Owns the menu bar item. Installed from MainFlutterWindow.awakeFromNib,
/// which runs after the Flutter engine exists, so the method channel is ready.
///
/// The menu is built once in `setupStatusItem()` and afterward only stable
/// item references are mutated (title/enabled/state/isHidden). The connection
/// submenu keeps eight fixed candidate slots so a snapshot can never rebuild a
/// menu that AppKit is currently tracking.
final class MenuBarController: NSObject {
  static let shared = MenuBarController()

  /// Active copy table pushed by Dart over `updateLocalization`, plus the
  /// table it replaced (kept for the frozen-label transition window).
  private var strings = MenuBarStrings.zh
  private var previousStrings = MenuBarStrings.zh
  private var stringsLocale = "zh"

  /// JSON keys of `updateSnapshot`. Kept as literals so the native source test
  /// can assert that the parser and the Dart `toJson()` stay aligned.
  private enum SnapshotKey {
    static let connected = "connected"
    static let bound = "bound"
    static let scanning = "scanning"
    static let busy = "busy"
    static let recording = "recording"
    static let paused = "paused"
    static let deviceName = "deviceName"
    static let micBattery = "micBattery"
    static let boxBattery = "boxBattery"
    static let micCharging = "micCharging"
    static let boxCharging = "boxCharging"
    static let audioProfile = "audioProfile"
    static let stateLabel = "stateLabel"
    static let status = "status"
    static let error = "error"
    static let devices = "devices"
    static let canStart = "canStart"
    static let canPause = "canPause"
    static let canResume = "canResume"
    static let canStop = "canStop"
    static let canDisconnect = "canDisconnect"
    static let canBind = "canBind"
    static let canUnbind = "canUnbind"
    static let canScan = "canScan"
    static let canStopScan = "canStopScan"
    static let id = "id"
    static let name = "name"
    static let rssi = "rssi"
    static let boundAdvertised = "boundAdvertised"
  }

  private var statusItem: NSStatusItem?
  /// Monotonic `ProcessInfo.systemUptime` captured when `setupStatusItem()`
  /// actually installs the item. The Dart cold-start timeline queries this so
  /// the native segment does not need a separate NSLog timestamp.
  private var statusItemInstalledAt: TimeInterval?
  /// Right-click / Control-click target. The status item no longer owns a
  /// permanent menu: left click opens the popover, right click reuses this
  /// frozen legacy menu.
  private var legacyMenu: NSMenu?
  private var popoverController: MenuBarPopoverController?
  /// Guards `performClick` re-entry while the legacy menu is being shown.
  private var legacyMenuVisible = false
  /// True while the "更多…" footer menu is tracking. The popover already owns
  /// the status header and the transport, so `render()` hides those duplicate
  /// rows for this presentation mode. Only the footer path may set this; the
  /// right-click path keeps `legacyMenuVisible` and the full 21-item menu.
  private var popoverFooterMenuActive = false
#if DEBUG
  /// Native tests have no status-item window; this lets the footer menu run
  /// through the production presentation path without an on-screen popover.
  private var allowsHeadlessFooterMenu = false
#endif
  private var channel: FlutterMethodChannel?
  private weak var mainWindow: NSWindow?
  /// Test seam for the native startup-visibility cache. Production uses the
  /// same UserDefaults store as `MainFlutterWindow.performClose`.
  var windowPreferences: WindowPreferencesStoring = WindowPreferencesStore.shared
  /// HAL probe for the system default input. Production uses the shared
  /// monitor; native tests inject a fake so a test-owned controller can never
  /// start or stop the host app's listener.
  var audioInputMonitor: AudioInputMonitoring = AudioInputMonitor.shared
  private var profileItems: [String: NSMenuItem] = [:]
  private var currentProfile = "shirt"
  private var audioProfileRootItem: NSMenuItem?
  /// Plain caches fed by `NotificationServiceAccess`: the non-isolated snapshot
  /// and menu code reads these, never the main-actor service itself.
  private var notificationUnreadCount = 0
  private var notificationRecent: [MenuBarAlertPresentation] = []
  /// The dot over the status icon. A subview of the button, never part of the
  /// cached symbol image.
  private weak var alertBadge: StatusAlertBadgeView?
  /// True once the change callback is installed; keeps `startAlertObservation`
  /// idempotent.
  private var observingAlerts = false
  /// Template symbol images keyed by symbol name. The 1 Hz render path reuses
  /// them instead of constructing a new `NSImage` per snapshot.
  private var symbolImages: [String: NSImage] = [:]
#if DEBUG
  /// How many symbol images were actually constructed; the native tests use it
  /// to prove the cache is hit. Debug builds only.
  private(set) var symbolImageBuilds = 0
  /// Every method name handed to `invoke(_:arguments:)`, in call order. The
  /// native tests read it to observe native-to-Dart commands without a live
  /// channel. Debug builds only.
  private(set) var invokedMethodsForTesting: [String] = []
#endif

  /// Last merged snapshot. Only values that passed the type checks are stored;
  /// a missing or mistyped field leaves the previous value untouched.
  private var snap: [String: Any] = [:]
  /// Fingerprint of the last rendered state, so duplicate snapshots and
  /// repeated notifications never touch AppKit objects.
  private var renderedKey = ""
  /// Disables 解绑设备… while the modal confirmation is on screen.
  private var unbindAlertVisible = false

  // Stable item references, created once in `setupStatusItem()`.
  private var statusRow: NSMenuItem?
  private var statusDetailRow: NSMenuItem?
  private var errorRow: NSMenuItem?
  private var deviceRow: NSMenuItem?
  private var micBatteryRow: NSMenuItem?
  private var boxBatteryRow: NSMenuItem?
  private var connectRoot: NSMenuItem?
  private var disconnectItem: NSMenuItem?
  private var bindItem: NSMenuItem?
  private var unbindItem: NSMenuItem?
  private var startItem: NSMenuItem?
  private var pauseItem: NSMenuItem?
  private var resumeItem: NSMenuItem?
  private var stopItem: NSMenuItem?
  private var separatorAfterStatus: NSMenuItem?
  private var separatorBeforeTransport: NSMenuItem?
  private var separatorBeforeAudioProfile: NSMenuItem?
  private var candidatesSubmenu: NSMenu?
  private var candidateSlots: [NSMenuItem] = []
  private var connectOfflineItem: NSMenuItem?
  private var connectSeparatorBeforeCandidates: NSMenuItem?
  private var connectSeparatorAfterCandidates: NSMenuItem?
  private var scanItem: NSMenuItem?
  private var stopScanItem: NSMenuItem?
  private var showWindowItem: NSMenuItem?
  private var quitItem: NSMenuItem?

  func install(flutterViewController: FlutterViewController, window: NSWindow) {
    mainWindow = window
    // Menu-bar-only app: no Dock icon and no app-switcher entry.
    NSApp.setActivationPolicy(.accessory)
    if channel == nil {
      let methodChannel = FlutterMethodChannel(
        name: "soundcore/menubar",
        binaryMessenger: flutterViewController.engine.binaryMessenger
      )
      methodChannel.setMethodCallHandler { [weak self] call, result in
        if call.method == "updateAudioProfileMenu",
           let profile = call.arguments as? String {
          self?.selectProfile(profile)
          result(nil)
        } else if call.method == "updateSnapshot" {
          // A non-dictionary payload is ignored as a whole; the menu keeps its
          // previous state instead of crashing.
          let snapshot = call.arguments as? [String: Any]
          self?.applySnapshot(snapshot)
          result(nil)
        } else if call.method == "updateLocalization" {
          self?.handleLocalizationCall(arguments: call.arguments, result: result)
        } else if call.method == "updateThemeMode" {
          self?.handleThemeModeCall(arguments: call.arguments, result: result)
        } else if call.method == "updateLiveLevel" {
          self?.handleLiveLevelCall(arguments: call.arguments, result: result)
        } else {
          result(FlutterMethodNotImplemented)
        }
      }
      channel = methodChannel
    }
    if statusItem == nil {
      setupStatusItem()
      // Created before the first snapshot; the shell shows 未连接 until one
      // arrives. It only receives value updates, never a rebuild.
      let popoverController = MenuBarPopoverController()
      popoverController.onShowWindow = { [weak self] in
        self?.showMainWindow()
      }
      popoverController.onShowAllCommands = { [weak self] anchorView in
        self?.showLegacyMenuFromPopover(anchoredTo: anchorView)
      }
      popoverController.onAction = { [weak self] action in
        self?.handlePopoverAction(action)
      }
      // Opening the popover is what marks the in-app alerts read; the badge
      // clears itself through the service's change callback.
      popoverController.onWillShow = { [weak self] in
        self?.markAlertsReadIfNeeded()
      }
      self.popoverController = popoverController
      // Accessory apps don't activate on their own. The xib window is
      // `visibleAtLaunch=NO` so this is the only place that can show the main
      // window at launch: a silent start therefore cannot flash one first.
      // The menu-bar item and popover above are already installed either way.
      if WindowPreferencePolicy.shouldShowWindowAtLaunch(
        windowPreferences.preferences
      ) {
        presentMainWindow(window)
      } else {
        window.orderOut(nil)
      }
    }
    // Last step of the production install: the status item and popover now
    // exist, so a HAL change can be projected into the popover context. Only
    // this production path starts the probe — the test-only install path never
    // does, because the app-hosted RunnerTests host already monitors through
    // this controller's shared instance.
    // The alert observer starts with the status item (idempotent); the
    // test-only install path never touches the shared alert service.
    startAlertObservation()
    audioInputMonitor.startMonitoring { [weak self] _ in
      self?.updatePopoverContext()
    }
  }

  /// Milliseconds from status-item installation to the query, or nil before
  /// installation. Monotonic uptime only: wall-clock time would be vulnerable
  /// to NTP or a manual clock change and could produce a bogus segment.
  private func statusItemTiming() -> Int? {
    guard let installedAt = statusItemInstalledAt else { return nil }
    let elapsed = ProcessInfo.processInfo.systemUptime - installedAt
    return Int((elapsed * 1000).rounded())
  }

  /// Channel-facing accessor for `soundcore/startup`. `MainFlutterWindow`
  /// installs the handler and replies with `statusItemAgoMs`; the private
  /// arithmetic above is forwarded through this internal entry.
  func statusItemTimingForChannel() -> Int? { statusItemTiming() }

  /// Stops the HAL property listeners and any pending debounce. Idempotent;
  /// called from the quit path. Reading the status never depends on the
  /// listener, so the Dart side's 60 s fallback poll keeps working.
  func stopAudioInputMonitoring() {
    audioInputMonitor.stopMonitoring()
  }

  /// Recomputes the popover's native-local default-input row from the probe's
  /// latest status snapshot.
  ///
  /// The snapshot is updated on the main queue by `refreshAsync`, so this is a
  /// pure projection and never reads the HAL itself. Dart's 60 s fallback poll
  /// calls this after refreshing the probe, so the row reconverges even if a
  /// coreaudiod restart silently dropped the HAL listeners.
  func refreshDefaultInputPresentation() {
    updatePopoverContext()
  }

  private func setupStatusItem() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    item.button?.image = statusSymbolImage("waveform")
    if item.button?.image == nil {
      item.button?.title = "SC"
    }
    // A fixed-width monospaced font plus a " %3d%%" title keeps the battery
    // text from shifting the status item, and `.imageLeading` keeps the icon
    // and the text visible together after the state symbol changes.
    if let button = item.button {
      button.font = NSFont.monospacedSystemFont(ofSize: 0, weight: .regular)
      button.imagePosition = .imageLeading
      // The unread dot is a separate 6 pt subview of the button: it toggles
      // without touching the cached template symbol.
      let badge = StatusAlertBadgeView(
        frame: NSRect(x: 0, y: 0, width: 6, height: 6)
      )
      button.addSubview(badge)
      alertBadge = badge
    }

    let menu = NSMenu()
    // Without this AppKit overrides every custom `isEnabled` we set.
    menu.autoenablesItems = false

    let statusRow = makeDisabledItem(strings.stateRowPrefix.replacingOccurrences(of: "{value}", with: strings.stateDisconnected))
    let statusDetailRow = makeDisabledItem("")
    statusDetailRow.isHidden = true
    let errorRow = makeDisabledItem("")
    errorRow.isHidden = true
    let deviceRow = makeDisabledItem(strings.deviceRowPrefix.replacingOccurrences(of: "{value}", with: ""))
    deviceRow.isHidden = true
    let micBatteryRow = makeDisabledItem(strings.micBatteryPrefix.replacingOccurrences(of: "{value}", with: strings.batteryReading))
    micBatteryRow.isHidden = true
    let boxBatteryRow = makeDisabledItem(strings.boxBatteryPrefix.replacingOccurrences(of: "{value}", with: strings.batteryReading))
    boxBatteryRow.isHidden = true

    menu.addItem(statusRow)
    menu.addItem(statusDetailRow)
    menu.addItem(errorRow)
    menu.addItem(deviceRow)
    menu.addItem(micBatteryRow)
    menu.addItem(boxBatteryRow)
    menu.addItem(.separator())
    let separatorAfterStatus = menu.items.last

    let connectRoot = makeConnectMenu()
    menu.addItem(connectRoot)

    let disconnectItem = makeItem(strings.disconnectDevice, #selector(disconnectDevice))
    disconnectItem.isHidden = true
    disconnectItem.isEnabled = false
    menu.addItem(disconnectItem)

    let bindItem = makeItem(strings.bindDevice, #selector(bindDevice))
    bindItem.isHidden = true
    bindItem.isEnabled = false
    menu.addItem(bindItem)

    let unbindItem = makeItem(strings.unbindDevice, #selector(unbindDevice))
    unbindItem.isHidden = true
    unbindItem.isEnabled = false
    menu.addItem(unbindItem)

    menu.addItem(.separator())
    let separatorBeforeTransport = menu.items.last

    let startItem = makeItem(strings.startRecording, #selector(startRecording))
    startItem.isEnabled = false
    menu.addItem(startItem)

    let pauseItem = makeItem(strings.pauseRecording, #selector(pauseRecording))
    pauseItem.isEnabled = false
    menu.addItem(pauseItem)

    let resumeItem = makeItem(strings.resumeRecording, #selector(resumeRecording))
    resumeItem.isEnabled = false
    menu.addItem(resumeItem)

    let stopItem = makeItem(strings.stopRecording, #selector(stopRecording))
    stopItem.isEnabled = false
    menu.addItem(stopItem)

    menu.addItem(.separator())
    let separatorBeforeAudioProfile = menu.items.last
    menu.addItem(makeAudioProfileMenu())
    menu.addItem(.separator())

    let showWindowItem = makeItem(strings.showMainWindow, #selector(showMainWindow))
    menu.addItem(showWindowItem)

    let quitItem = makeItem(strings.quitApp, #selector(quit))
    menu.addItem(quitItem)

    self.statusRow = statusRow
    self.statusDetailRow = statusDetailRow
    self.errorRow = errorRow
    self.deviceRow = deviceRow
    self.micBatteryRow = micBatteryRow
    self.boxBatteryRow = boxBatteryRow
    self.connectRoot = connectRoot
    self.disconnectItem = disconnectItem
    self.bindItem = bindItem
    self.unbindItem = unbindItem
    self.startItem = startItem
    self.pauseItem = pauseItem
    self.resumeItem = resumeItem
    self.stopItem = stopItem
    self.separatorAfterStatus = separatorAfterStatus
    self.separatorBeforeTransport = separatorBeforeTransport
    self.separatorBeforeAudioProfile = separatorBeforeAudioProfile
    self.showWindowItem = showWindowItem
    self.quitItem = quitItem

    legacyMenu = menu
    if let button = item.button {
      button.target = self
      button.action = #selector(statusItemClicked(_:))
      button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }
    // A permanent `item.menu` would swallow every click and show the menu.
    // It is attached only while the legacy menu is on screen.
    item.menu = nil
    statusItem = item
    statusItemInstalledAt = ProcessInfo.processInfo.systemUptime

    // Draw the pre-snapshot state using the active string table.
    applyStaticTitles()
    renderedKey = ""
    render()
  }

  private func makeAudioProfileMenu() -> NSMenuItem {
    let submenu = NSMenu()
    submenu.autoenablesItems = false
    // The four modes come from the one option list the popover chips also
    // render, so both surfaces agree on the ids, titles and order.
    for option in MenuBarProfileOptions.all {
      let item = NSMenuItem(
        title: option.title,
        action: #selector(chooseAudioProfile(_:)),
        keyEquivalent: ""
      )
      item.target = self
      item.representedObject = option.id
      item.state = option.id == currentProfile ? .on : .off
      profileItems[option.id] = item
      submenu.addItem(item)
    }
    let root = NSMenuItem(title: strings.audioProfileMenuTitle, action: nil, keyEquivalent: "")
    root.submenu = submenu
    audioProfileRootItem = root
    return root
  }

  /// Re-applies every title that does not depend on the snapshot after a
  /// localization push swapped the active string table. The dynamic rows
  /// (status/device/battery/error/candidates) are rewritten by the forced
  /// `render()` that follows.
  private func applyStaticTitles() {
    disconnectItem?.title = strings.disconnectDevice
    bindItem?.title = strings.bindDevice
    unbindItem?.title = strings.unbindDevice
    startItem?.title = strings.startRecording
    pauseItem?.title = strings.pauseRecording
    resumeItem?.title = strings.resumeRecording
    stopItem?.title = strings.stopRecording
    showWindowItem?.title = strings.showMainWindow
    quitItem?.title = strings.quitApp
    connectRoot?.title = strings.connectDevice
    connectOfflineItem?.title = strings.connectMenuTitle
    scanItem?.title = strings.scanNearby
    stopScanItem?.title = strings.stopScan
    audioProfileRootItem?.title = strings.audioProfileMenuTitle
    for option in MenuBarProfileOptions.all {
      profileItems[option.id]?.title = option.title
    }
  }

  /// Builds the connection submenu once. Candidate devices use eight fixed
  /// slots; a snapshot only changes their title/representedObject/isHidden.
  private func makeConnectMenu() -> NSMenuItem {
    let submenu = NSMenu()
    submenu.autoenablesItems = false

    let offline = NSMenuItem(title: strings.connectMenuTitle, action: #selector(connectBoundDevice), keyEquivalent: "")
    offline.target = self
    offline.isHidden = true
    offline.isEnabled = false
    submenu.addItem(offline)

    submenu.addItem(.separator())
    let connectSeparatorBeforeCandidates = submenu.items.last

    var slots: [NSMenuItem] = []
    for _ in 0..<8 {
      let slot = NSMenuItem(title: "", action: #selector(connectDevice(_:)), keyEquivalent: "")
      slot.target = self
      slot.isHidden = true
      slot.isEnabled = false
      submenu.addItem(slot)
      slots.append(slot)
    }

    submenu.addItem(.separator())
    let connectSeparatorAfterCandidates = submenu.items.last

    let scan = makeItem(strings.scanNearby, #selector(startScan))
    scan.isEnabled = false
    submenu.addItem(scan)

    let stop = makeItem(strings.stopScan, #selector(stopScan))
    stop.isEnabled = false
    submenu.addItem(stop)

    let root = NSMenuItem(title: strings.connectDevice, action: nil, keyEquivalent: "")
    root.submenu = submenu

    candidatesSubmenu = submenu
    candidateSlots = slots
    connectOfflineItem = offline
    self.connectSeparatorBeforeCandidates = connectSeparatorBeforeCandidates
    self.connectSeparatorAfterCandidates = connectSeparatorAfterCandidates
    scanItem = scan
    stopScanItem = stop
    return root
  }

  // MARK: - Snapshot parsing

  /// Merges one `updateSnapshot` payload. Non-dictionary payloads are ignored;
  /// invalid fields/elements are skipped so the previous state survives.
  private func applySnapshot(_ dict: [String: Any]?) {
    guard let dict else { return }
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in
        self?.applySnapshot(dict)
      }
      return
    }

    mergeBool(dict, SnapshotKey.connected)
    mergeBool(dict, SnapshotKey.bound)
    mergeBool(dict, SnapshotKey.scanning)
    mergeBool(dict, SnapshotKey.busy)
    mergeBool(dict, SnapshotKey.recording)
    mergeBool(dict, SnapshotKey.paused)
    mergeNullableString(dict, SnapshotKey.deviceName)
    mergeNullableInt(dict, SnapshotKey.micBattery)
    mergeNullableInt(dict, SnapshotKey.boxBattery)
    mergeBool(dict, SnapshotKey.micCharging)
    mergeBool(dict, SnapshotKey.boxCharging)
    mergeString(dict, SnapshotKey.audioProfile)
    mergeString(dict, SnapshotKey.stateLabel)
    mergeNullableString(dict, SnapshotKey.status)
    mergeNullableString(dict, SnapshotKey.error)
    mergeDevices(dict)
    mergeBool(dict, SnapshotKey.canStart)
    mergeBool(dict, SnapshotKey.canPause)
    mergeBool(dict, SnapshotKey.canResume)
    mergeBool(dict, SnapshotKey.canStop)
    mergeBool(dict, SnapshotKey.canDisconnect)
    mergeBool(dict, SnapshotKey.canBind)
    mergeBool(dict, SnapshotKey.canUnbind)
    mergeBool(dict, SnapshotKey.canScan)
    mergeBool(dict, SnapshotKey.canStopScan)

    render()
    updatePopoverContext()
  }

  private func mergeBool(_ dict: [String: Any], _ key: String) {
    guard let raw = dict[key], let value = Self.boolValue(raw) else { return }
    snap[key] = value
  }

  private func mergeString(_ dict: [String: Any], _ key: String) {
    guard let value = dict[key] as? String else { return }
    snap[key] = value
  }

  /// `null` clears the field; any other type keeps the previous value.
  private func mergeNullableString(_ dict: [String: Any], _ key: String) {
    guard let raw = dict[key] else { return }
    if raw is NSNull {
      snap.removeValue(forKey: key)
      return
    }
    guard let value = raw as? String else { return }
    snap[key] = value
  }

  private func mergeNullableInt(_ dict: [String: Any], _ key: String) {
    guard let raw = dict[key] else { return }
    if raw is NSNull {
      snap.removeValue(forKey: key)
      return
    }
    guard let value = Self.intValue(raw) else { return }
    snap[key] = value
  }

  private func mergeDevices(_ dict: [String: Any]) {
    guard let raw = dict[SnapshotKey.devices] else { return }
    guard let list = raw as? [Any] else { return }
    var parsed: [[String: Any]] = []
    for element in list {
      if parsed.count == 8 { break }
      guard let entry = element as? [String: Any] else { continue }
      guard let id = entry[SnapshotKey.id] as? String else { continue }
      guard let name = entry[SnapshotKey.name] as? String else { continue }
      let rssi = Self.intValue(entry[SnapshotKey.rssi]) ?? 0
      let boundAdvertised = Self.boolValue(entry[SnapshotKey.boundAdvertised]) ?? false
      parsed.append([
        SnapshotKey.id: id,
        SnapshotKey.name: name,
        SnapshotKey.rssi: rssi,
        SnapshotKey.boundAdvertised: boundAdvertised,
      ])
    }
    snap[SnapshotKey.devices] = parsed
  }

  // MARK: - Localization

  /// Channel-facing entry for `updateLocalization`. A malformed payload is
  /// rejected as a whole with `bad_args` and leaves the menu untouched.
  func handleLocalizationCall(arguments: Any?, result: @escaping FlutterResult) {
    guard let payload = arguments as? [String: Any],
          let locale = payload["locale"] as? String,
          locale == "zh" || locale == "en",
          payload["strings"] is [String: Any] else {
      result(FlutterError(
        code: "bad_args",
        message: "updateLocalization expects {locale: zh|en, strings: map}",
        details: nil
      ))
      return
    }
    applyLocalization(payload)
    result(nil)
  }

  /// Channel-facing entry for `updateThemeMode`. The argument must be one of
  /// the three `MenuBarThemeMode` raw values; anything else is rejected with
  /// `bad_args` and leaves the popover appearance untouched. A valid mode is
  /// applied on the main thread and never re-measures the panel.
  func handleThemeModeCall(arguments: Any?, result: @escaping FlutterResult) {
    guard let raw = arguments as? String,
          let mode = MenuBarThemeMode(rawValue: raw) else {
      result(FlutterError(
        code: "bad_args",
        message: "updateThemeMode expects system|light|dark",
        details: nil
      ))
      return
    }
    if Thread.isMainThread {
      popoverController?.setThemeMode(mode)
      result(nil)
      return
    }
    DispatchQueue.main.async { [weak self] in
      self?.popoverController?.setThemeMode(mode)
      result(nil)
    }
  }

  /// Channel-facing entry for `updateLiveLevel`. The argument must be a
  /// finite `NSNumber` that is not a CFBoolean; booleans, strings, non-finite
  /// numbers and any other type are rejected with `bad_args`. A valid reading
  /// is forwarded on the main thread; clamping and the finite guard stay in
  /// `MenuBarPopoverController.updateLiveLevel(rmsDb:)`.
  func handleLiveLevelCall(arguments: Any?, result: @escaping FlutterResult) {
    guard let number = arguments as? NSNumber,
          CFGetTypeID(number) != CFBooleanGetTypeID(),
          number.doubleValue.isFinite else {
      result(FlutterError(
        code: "bad_args",
        message: "updateLiveLevel expects a finite number",
        details: nil
      ))
      return
    }
    let rmsDb = number.doubleValue
    if Thread.isMainThread {
      popoverController?.updateLiveLevel(rmsDb: rmsDb)
      result(nil)
      return
    }
    DispatchQueue.main.async { [weak self] in
      self?.popoverController?.updateLiveLevel(rmsDb: rmsDb)
      result(nil)
    }
  }

  /// Merges one `updateLocalization` payload into the active table. Invalid
  /// payloads are ignored as a whole; valid ones are applied on the main
  /// thread and repaint the menu, popover, alert timestamps and badge label.
  @discardableResult
  func applyLocalization(_ payload: [String: Any]) -> Bool {
    guard let locale = payload["locale"] as? String,
          locale == "zh" || locale == "en",
          let values = payload["strings"] as? [String: Any] else {
      return false
    }
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in
        self?.applyLocalization(payload)
      }
      return true
    }

    let merged = strings.merging(values)
    if merged == strings && locale == stringsLocale {
      return true
    }

    previousStrings = strings
    var next = merged
    next.revision = strings.revision + 1
    strings = next
    stringsLocale = locale
    MenuBarStrings.activate(next)
    applyStaticTitles()
    renderedKey = ""
    render()
    updatePopoverContext(force: true)

    let localeIdentifier = locale == "zh" ? "zh_CN" : "en_US"
    Task { @MainActor [weak self] in
      NotificationServiceAccess.setAlertLocale(localeIdentifier)
      self?.refreshAlertPresentation()
    }
    alertBadge?.setAccessibilityLabel(strings.badgeUnread)
    return true
  }

  /// Flutter decodes `bool` as a CFBoolean-backed NSNumber. Only that type is
  /// accepted so a numeric field can never flip a boolean by accident.
  private static func boolValue(_ any: Any?) -> Bool? {
    guard let number = any as? NSNumber else { return nil }
    guard CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
    return number.boolValue
  }

  /// Accepts integer-ish NSNumber values, rejecting booleans, NaN/infinity and
  /// absurd magnitudes (menu values are percentages / RSSI, so small).
  private static func intValue(_ any: Any?) -> Int? {
    guard let number = any as? NSNumber else { return nil }
    guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    let double = number.doubleValue
    guard double.isFinite else { return nil }
    guard abs(double) <= 1_000_000_000 else { return nil }
    return Int(double)
  }

  private func storedBool(_ key: String) -> Bool? {
    snap[key] as? Bool
  }

  private func storedInt(_ key: String) -> Int? {
    snap[key] as? Int
  }

  private func storedString(_ key: String) -> String? {
    snap[key] as? String
  }

  private func candidateDevices() -> [[String: Any]] {
    (snap[SnapshotKey.devices] as? [[String: Any]]) ?? []
  }

  /// State-driven template symbol for the status item. The 25-key snapshot has
  /// no dedicated "take state unknown" field, so that state is recognized by
  /// its frozen `stateLabel` text.
  private static func statusSymbolName(
    recording: Bool,
    paused: Bool,
    scanning: Bool,
    connecting: Bool,
    takeStateUnknown: Bool
  ) -> String {
    if recording { return "record.circle.fill" }
    if paused { return "pause.circle.fill" }
    if takeStateUnknown { return "exclamationmark.triangle" }
    if scanning || connecting { return "antenna.radiowaves.left.and.right" }
    return "waveform"
  }

  // MARK: - Rendering

  /// Template symbol for the status item, built once per name.
  ///
  /// `render()` runs on every snapshot, so constructing a fresh `NSImage` per
  /// frame would churn the status item for no visual change. The unread dot is
  /// a separate subview and is never baked into these images.
  private func statusSymbolImage(_ name: String) -> NSImage? {
    if let cached = symbolImages[name] { return cached }
    guard
      let image = NSImage(systemSymbolName: name,
                          accessibilityDescription: "soundcore Work")
    else { return nil }
    image.isTemplate = true
    symbolImages[name] = image
#if DEBUG
    symbolImageBuilds += 1
#endif
    return image
  }

  /// Applies the last snapshot to the stable menu items. Skips entirely when
  /// nothing that affects the menu changed.
  private func render() {
    let connected = storedBool(SnapshotKey.connected) ?? false
    let bound = storedBool(SnapshotKey.bound) ?? false
    let scanning = storedBool(SnapshotKey.scanning) ?? false
    let busy = storedBool(SnapshotKey.busy) ?? false
    let recording = storedBool(SnapshotKey.recording) ?? false
    let paused = storedBool(SnapshotKey.paused) ?? false
    let deviceName = storedString(SnapshotKey.deviceName) ?? ""
    let stateLabel = storedString(SnapshotKey.stateLabel) ?? strings.stateDisconnected
    let statusText = storedString(SnapshotKey.status) ?? ""
    let errorText = storedString(SnapshotKey.error) ?? ""
    let micBattery = storedInt(SnapshotKey.micBattery)
    let boxBattery = storedInt(SnapshotKey.boxBattery)
    let micCharging = storedBool(SnapshotKey.micCharging) ?? false
    let boxCharging = storedBool(SnapshotKey.boxCharging) ?? false
    let profile = storedString(SnapshotKey.audioProfile) ?? ""
    let devices = candidateDevices()

    let canStart = storedBool(SnapshotKey.canStart) ?? false
    let canPause = storedBool(SnapshotKey.canPause) ?? false
    let canResume = storedBool(SnapshotKey.canResume) ?? false
    let canStop = storedBool(SnapshotKey.canStop) ?? false
    let canDisconnect = storedBool(SnapshotKey.canDisconnect) ?? false
    let canBind = storedBool(SnapshotKey.canBind) ?? false
    let canUnbind = storedBool(SnapshotKey.canUnbind) ?? false
    let canScan = storedBool(SnapshotKey.canScan) ?? false
    let canStopScan = storedBool(SnapshotKey.canStopScan) ?? false

    var keyParts: [String] = [
      "rev\(strings.revision)",
      connected ? "c1" : "c0",
      bound ? "b1" : "b0",
      scanning ? "s1" : "s0",
      busy ? "busy1" : "busy0",
      recording ? "r1" : "r0",
      paused ? "p1" : "p0",
      stateLabel,
      statusText,
      errorText,
      deviceName,
      profile,
      micBattery.map { String($0) } ?? "-",
      boxBattery.map { String($0) } ?? "-",
      micCharging ? "mc1" : "mc0",
      boxCharging ? "bc1" : "bc0",
      canStart ? "1" : "0",
      canPause ? "1" : "0",
      canResume ? "1" : "0",
      canStop ? "1" : "0",
      canDisconnect ? "1" : "0",
      canBind ? "1" : "0",
      canUnbind ? "1" : "0",
      canScan ? "1" : "0",
      canStopScan ? "1" : "0",
      unbindAlertVisible ? "a1" : "a0",
      // Presentation mode: entering/leaving the footer menu must re-render
      // even when the snapshot itself did not change.
      popoverFooterMenuActive ? "pm1" : "pm0",
    ]
    for entry in devices {
      let id = entry[SnapshotKey.id] as? String ?? ""
      let name = entry[SnapshotKey.name] as? String ?? ""
      let rssi = entry[SnapshotKey.rssi] as? Int ?? 0
      let isBound = entry[SnapshotKey.boundAdvertised] as? Bool ?? false
      keyParts.append([id, name, String(rssi), isBound ? "1" : "0"].joined(separator: ","))
    }
    let key = keyParts.joined(separator: "\u{1F}")
    if key == renderedKey { return }
    renderedKey = key

    statusRow?.title = strings.stateRowPrefix.replacingOccurrences(of: "{value}", with: stateLabel)

    if statusText.isEmpty {
      statusDetailRow?.title = ""
      statusDetailRow?.isHidden = true
    } else {
      statusDetailRow?.title = statusText
      statusDetailRow?.isHidden = false
    }

    if errorText.isEmpty {
      errorRow?.title = ""
      errorRow?.isHidden = true
    } else {
      errorRow?.title = "⚠ " + errorText
      errorRow?.isHidden = false
    }

    if deviceName.isEmpty {
      deviceRow?.title = strings.deviceRowPrefix.replacingOccurrences(of: "{value}", with: "")
      deviceRow?.isHidden = true
    } else {
      deviceRow?.title = strings.deviceRowPrefix.replacingOccurrences(of: "{value}", with: deviceName)
      deviceRow?.isHidden = false
    }

    if connected {
      if let mic = micBattery {
        micBatteryRow?.title = strings.micBatteryPrefix.replacingOccurrences(of: "{value}", with: "\(mic)%" + (micCharging ? strings.batteryChargingSuffix : ""))
      } else {
        micBatteryRow?.title = strings.micBatteryPrefix.replacingOccurrences(of: "{value}", with: strings.batteryReading)
      }
      micBatteryRow?.isHidden = false

      if let box = boxBattery {
        boxBatteryRow?.title = strings.boxBatteryPrefix.replacingOccurrences(of: "{value}", with: "\(box)%" + (boxCharging ? strings.batteryChargingSuffix : ""))
        boxBatteryRow?.isHidden = false
      } else {
        boxBatteryRow?.isHidden = true
      }
    } else {
      micBatteryRow?.isHidden = true
      boxBatteryRow?.isHidden = true
    }

    // Connection region: the submenu when offline, a single item when online.
    connectRoot?.isHidden = connected
    disconnectItem?.isHidden = !connected
    disconnectItem?.isEnabled = connected && canDisconnect

    // A bound device that is currently advertising already appears as a
    // candidate row (marked 已绑定); the extra "连接 <name>" fallback is only
    // for the bound-but-silent case, so the two entries never duplicate.
    let hasBoundCandidate = devices.contains { entry in
      (entry[SnapshotKey.boundAdvertised] as? Bool) == true
    }
    let connectAllowed = !busy && !recording
    let offlineName = (bound && !connected && !hasBoundCandidate) ? deviceName : ""
    if offlineName.isEmpty {
      connectOfflineItem?.title = strings.connectMenuTitle
      connectOfflineItem?.representedObject = nil
      connectOfflineItem?.isHidden = true
      connectOfflineItem?.isEnabled = false
    } else {
      // No id is needed here: the Dart side resolves the persisted bound
      // device itself. Picking an id from `devices` used to connect whichever
      // bound-advertising device appeared first, and left the item disabled
      // when the real device was not advertising.
      connectOfflineItem?.title = strings.connectNamed.replacingOccurrences(of: "{name}", with: offlineName)
      connectOfflineItem?.representedObject = nil
      connectOfflineItem?.isHidden = false
      connectOfflineItem?.isEnabled = connectAllowed
    }

    for (index, slot) in candidateSlots.enumerated() {
      if index < devices.count {
        let entry = devices[index]
        let name = entry[SnapshotKey.name] as? String ?? ""
        let isBound = entry[SnapshotKey.boundAdvertised] as? Bool ?? false
        slot.title = isBound ? strings.boundSuffix.replacingOccurrences(of: "{name}", with: name) : name
        let id = entry[SnapshotKey.id] as? String
        slot.representedObject = id
        slot.isEnabled = id != nil && !busy && !recording && (!paused || isBound)
        slot.isHidden = false
      } else {
        slot.title = ""
        slot.representedObject = nil
        slot.isEnabled = false
        slot.isHidden = true
      }
    }

    scanItem?.isEnabled = canScan
    stopScanItem?.isEnabled = canStopScan

    // Pairing region: only the applicable action is shown.
    let showBind = connected && !bound
    bindItem?.isHidden = !showBind
    bindItem?.isEnabled = showBind && canBind

    let showUnbind = connected && bound
    unbindItem?.isHidden = !showUnbind
    unbindItem?.isEnabled = showUnbind && canUnbind && !unbindAlertVisible

    startItem?.isEnabled = canStart
    pauseItem?.isEnabled = canPause
    resumeItem?.isEnabled = canResume
    stopItem?.isEnabled = canStop

    // Compact footer menu ("更多…"): the popover already shows the status
    // header and the transport, so render() is the single writer that keeps
    // the duplicate rows hidden. It always recomputes from the latest
    // snapshot; the old path captured and replayed visibility from before the
    // menu opened, which resurrected rows that a mid-tracking snapshot had
    // shown.
    if popoverFooterMenuActive {
      statusRow?.isHidden = true
      statusDetailRow?.isHidden = true
      errorRow?.isHidden = true
      deviceRow?.isHidden = true
      micBatteryRow?.isHidden = true
      boxBatteryRow?.isHidden = true
      startItem?.isHidden = true
      pauseItem?.isHidden = true
      resumeItem?.isHidden = true
      stopItem?.isHidden = true
      showWindowItem?.isHidden = true
      separatorAfterStatus?.isHidden = true
      separatorBeforeTransport?.isHidden = true
      audioProfileRootItem?.isHidden = true
      separatorBeforeAudioProfile?.isHidden = true
    } else {
      // The five info rows above already have their content-driven values;
      // only the always-present rows and their separators need the full-menu
      // values restored here.
      statusRow?.isHidden = false
      startItem?.isHidden = false
      pauseItem?.isHidden = false
      resumeItem?.isHidden = false
      stopItem?.isHidden = false
      showWindowItem?.isHidden = false
      separatorAfterStatus?.isHidden = false
      separatorBeforeTransport?.isHidden = false
      audioProfileRootItem?.isHidden = false
      separatorBeforeAudioProfile?.isHidden = false
    }

    // Connection submenu separators follow the visible groups in both menu
    // modes. An empty group must not leave a leading or doubled separator in
    // the right-click menu either; the item order itself is unchanged.
    let hasCandidates = !devices.isEmpty
    connectSeparatorBeforeCandidates?.isHidden = !(hasCandidates && !offlineName.isEmpty)
    connectSeparatorAfterCandidates?.isHidden = !hasCandidates

    if !profile.isEmpty {
      selectProfile(profile)
    }

    let batterySuffix = (connected && micBattery != nil) ? String(format: " %3d%%", micBattery ?? 0) : ""
    if let button = statusItem?.button {
      button.title = ((button.image == nil) ? "SC" : "") + batterySuffix

      var toolTipParts: [String] = []
      if !deviceName.isEmpty { toolTipParts.append(deviceName) }
      if !stateLabel.isEmpty { toolTipParts.append(stateLabel) }
      if connected, let mic = micBattery {
        toolTipParts.append(strings.micBatteryTooltip.replacingOccurrences(of: "{value}", with: "\(mic)%" + (micCharging ? strings.batteryChargingSuffix : "")))
      }
      if connected, let box = boxBattery {
        toolTipParts.append(strings.boxBatteryTooltip.replacingOccurrences(of: "{value}", with: "\(box)%" + (boxCharging ? strings.batteryChargingSuffix : "")))
      }
      if !errorText.isEmpty { toolTipParts.append("⚠ " + errorText) }
      let toolTip = toolTipParts.joined(separator: " · ")
      button.toolTip = toolTip.isEmpty ? nil : toolTip

      let symbolName = Self.statusSymbolName(
        recording: recording,
        paused: paused,
        scanning: scanning,
        connecting: MenuBarFrozenLabels.isConnecting(stateLabel, current: strings, previous: previousStrings),
        takeStateUnknown: MenuBarFrozenLabels.isTakeStateUnknown(stateLabel, current: strings, previous: previousStrings)
      )
      if let image = statusSymbolImage(symbolName) {
        button.image = image
      }

      // Offline: the symbol must not read as an active device, but the button
      // stays functional so the menu can still be opened.
      button.appearsDisabled = !connected
      button.setAccessibilityLabel("soundcore Work")
      button.setAccessibilityValue(stateLabel)
      button.setAccessibilityHelp(toolTip)
      layoutAlertBadge()
    }
  }

  // MARK: - Popover and status item clicks

  /// Left mouse-up toggles the popover; right mouse-up and Control-click open
  /// the legacy menu. Both paths must agree on what closes the popover.
  @objc private func statusItemClicked(_ sender: Any?) {
    guard !legacyMenuVisible else { return }
    guard let button = statusItem?.button else { return }

    let event = NSApp.currentEvent
    let isControlClick = event?.type == .leftMouseUp
      && event?.modifierFlags.contains(.control) == true
    if event?.type == .rightMouseUp || isControlClick {
      closePopover(animated: false)
      showLegacyMenu()
      return
    }

    guard let popoverController else { return }
    if popoverController.isShown {
      popoverController.toggle(relativeTo: button)
      return
    }
    // The status-item click that follows a transient close is the same
    // gesture; reopening inside the suppression window would flicker.
    guard !popoverController.closedRecently else { return }
    popoverController.toggle(relativeTo: button)
  }

  /// Shows the frozen legacy menu anchored to the status item. The classic
  /// `statusItem.menu` path inherits AppKit's anchoring, highlight and
  /// multi-display behavior; it is wrapped in a re-entry guard because the
  /// button keeps its popover target/action.
  private func showLegacyMenu() {
    guard !legacyMenuVisible else { return }
    guard let statusItem = statusItem,
          let button = statusItem.button,
          let legacyMenu = legacyMenu else {
      return
    }
    legacyMenuVisible = true
    defer {
      statusItem.menu = nil
      legacyMenuVisible = false
    }
    statusItem.menu = legacyMenu
    button.performClick(nil)
  }

  /// "更多…" row: pop the advanced command menu from that row's AppKit anchor.
  ///
  /// The popover already owns the status header and the record transport, so
  /// this popup switches `render()` into the compact presentation mode instead
  /// of mutating `isHidden` itself. A right-click on the status item still
  /// opens the full legacy menu.
  private func showLegacyMenuFromPopover(
    anchoredTo anchorView: NSView,
    presenter: ((NSMenu, NSPoint, NSView) -> Void)? = nil
  ) {
    guard let legacyMenu, let popoverController else {
      return
    }
#if DEBUG
    if !popoverController.isShown && !allowsHeadlessFooterMenu {
      return
    }
#else
    guard popoverController.isShown else { return }
#endif
    // A nested footer presentation would leave the mode flag set when the
    // inner call returns; the popover only opens one menu at a time.
    guard !popoverFooterMenuActive else { return }
    popoverFooterMenuActive = true
    render()
    defer {
      popoverFooterMenuActive = false
      render()
    }
    popoverController.showMenu(legacyMenu, anchoredTo: anchorView, presenter: presenter)
  }

  private func closePopover(animated: Bool) {
    popoverController?.close(animated: animated)
  }

  /// Mirrors the frozen 25 keys plus the four device keys into the popover's
  /// value type (technical spec §2.4). Missing `can*` values default to false,
  /// `devices` is capped at eight by the context itself, and
  /// `takeStateUnknown` stays derived from `stateLabel` (technical spec §2.5).
  ///
  /// `defaultInputState` and `recentAlerts` are native-local: they add no key
  /// to the 25-key payload. While the popover is closed the controller stages
  /// this value and replays it when the panel opens.
  private func updatePopoverContext(force: Bool = false) {
    let devices = candidateDevices().compactMap { entry -> MenuBarPopoverDevice? in
      guard let id = entry[SnapshotKey.id] as? String else { return nil }
      return MenuBarPopoverDevice(
        id: id,
        name: entry[SnapshotKey.name] as? String ?? "",
        rssi: entry[SnapshotKey.rssi] as? Int ?? 0,
        boundAdvertised: entry[SnapshotKey.boundAdvertised] as? Bool ?? false
      )
    }
    let context = MenuBarPopoverContext(
      connected: storedBool(SnapshotKey.connected) ?? false,
      bound: storedBool(SnapshotKey.bound) ?? false,
      scanning: storedBool(SnapshotKey.scanning) ?? false,
      busy: storedBool(SnapshotKey.busy) ?? false,
      recording: storedBool(SnapshotKey.recording) ?? false,
      paused: storedBool(SnapshotKey.paused) ?? false,
      deviceName: storedString(SnapshotKey.deviceName),
      micBattery: storedInt(SnapshotKey.micBattery),
      boxBattery: storedInt(SnapshotKey.boxBattery),
      micCharging: storedBool(SnapshotKey.micCharging) ?? false,
      boxCharging: storedBool(SnapshotKey.boxCharging) ?? false,
      audioProfile: storedString(SnapshotKey.audioProfile) ?? "",
      stateLabel: storedString(SnapshotKey.stateLabel) ?? strings.stateDisconnected,
      status: storedString(SnapshotKey.status),
      error: storedString(SnapshotKey.error),
      devices: devices,
      canStart: storedBool(SnapshotKey.canStart) ?? false,
      canPause: storedBool(SnapshotKey.canPause) ?? false,
      canResume: storedBool(SnapshotKey.canResume) ?? false,
      canStop: storedBool(SnapshotKey.canStop) ?? false,
      canDisconnect: storedBool(SnapshotKey.canDisconnect) ?? false,
      canBind: storedBool(SnapshotKey.canBind) ?? false,
      canUnbind: storedBool(SnapshotKey.canUnbind) ?? false,
      canScan: storedBool(SnapshotKey.canScan) ?? false,
      canStopScan: storedBool(SnapshotKey.canStopScan) ?? false,
      defaultInputState: MenuBarDefaultInputState.from(
        isDefault: audioInputMonitor.status.isDefault
      ),
      recentAlerts: notificationRecent
    )
    if force {
      popoverController?.update(context: context, force: true)
    } else {
      popoverController?.update(context: context)
    }
  }

  /// Maps one typed popover command onto the existing menu actions. Every
  /// command reuses a frozen menu-bar channel method name except
  /// `.fixDefaultInput` (native-only, never enters the channel) and
  /// `.openSettings`, which sends `openSettings` to Dart for the brand-row
  /// gear.
  private func handlePopoverAction(_ action: MenuBarPopoverAction) {
    switch action {
    case .startRecording:
      startRecording()
    case .pauseRecording:
      pauseRecording()
    case .resumeRecording:
      resumeRecording()
    case .stopRecording:
      stopRecording()
    case .startScan:
      startScan()
    case .stopScan:
      stopScan()
    case .connectBoundDevice:
      connectBoundDevice()
    case .setAudioProfile(let id):
      applyAudioProfile(id)
    case .fixDefaultInput:
      fixDefaultInput()
    case .openSettings:
      openSettings()
    }
  }

  /// The brand-row gear: bring the workbench window back to the front (the
  /// non-animated popover close runs first) and ask Dart to open Settings.
  private func openSettings() {
    showMainWindow()
    invoke("openSettings")
  }

  /// Resolves the persisted bound device in Dart; the menu has only its name.
  @objc private func connectBoundDevice() {
    invoke("connectBoundDevice")
  }

  /// One native-only attempt to make the virtual microphone the system default
  /// input. A failure falls back to System Settings → Sound → Input; success
  /// is not promised by the UI copy, only by the refreshed probe reading. The
  /// switch runs on the probe's background queue, so a stalled HAL can never
  /// freeze the popover.
  private func fixDefaultInput() {
    audioInputMonitor.setAsDefaultAsync { [weak self] switched in
      DispatchQueue.main.async {
        guard let self else { return }
        if switched {
          NSLog("[MenuBar] default input switched")
        } else {
          self.openSoundInputSettings()
        }
        self.updatePopoverContext()
      }
    }
  }

  /// Deep link straight to the Sound settings pane. Used as the fallback when
  /// the one-shot HAL write is not permitted. The macOS 14 deployment target
  /// always ships the Sound-Settings extension pane.
  private func openSoundInputSettings() {
    let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    guard let url = AudioInputChannel.soundSettingsURL(macOSMajorVersion: major)
    else { return }
    NSWorkspace.shared.open(url)
  }

  private func selectProfile(_ id: String) {
    guard profileItems[id] != nil else { return }
    currentProfile = id
    for (key, item) in profileItems {
      item.state = key == id ? .on : .off
    }
  }

  /// Legacy menu entry: keep the legacy checkmark in sync and send the frozen
  /// method name.
  private func applyAudioProfile(_ id: String) {
    selectProfile(id)
    channel?.invokeMethod("setAudioProfile", arguments: id)
  }

  @objc private func chooseAudioProfile(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? String else { return }
    applyAudioProfile(id)
  }

  /// The dot sits on the icon's top-right corner.
  ///
  /// The battery title widens the status button, so the position is recomputed
  /// from the button cell's icon rectangle instead of being pinned once. When
  /// the cell cannot report one, the button bounds stand in.
  private func layoutAlertBadge() {
    guard let button = statusItem?.button, let alertBadge else { return }
    let buttonBounds = button.bounds
    let iconRect = (button.cell as? NSButtonCell)?
      .imageRect(forBounds: buttonBounds) ?? buttonBounds
    let diameter = alertBadge.frame.width
    alertBadge.frame = NSRect(
      x: iconRect.maxX - diameter,
      y: iconRect.maxY - diameter,
      width: diameter,
      height: diameter
    )
  }

  /// Installs the alert subscription exactly once and reads the current state.
  ///
  /// The service calls back on the main actor, but its closure type carries no
  /// actor annotation, so the receiver hops with `Task { @MainActor in … }`.
  /// No polling timer is involved: alerts arrive as change notifications.
  private func startAlertObservation() {
    guard !observingAlerts else { return }
    observingAlerts = true
    Task { @MainActor [weak self] in
      NotificationServiceAccess.setOnDidChange {
        Task { @MainActor in
          self?.refreshAlertPresentation()
        }
      }
      self?.refreshAlertPresentation()
    }
  }

  /// Reads the service snapshot on the main actor and projects it into the
  /// plain values the menu bar renders.
  @MainActor
  private func refreshAlertPresentation() {
    let snapshot = NotificationServiceAccess.snapshot()
    applyAlertState(
      unreadCount: snapshot.unreadCount,
      recent: snapshot.recent
    )
  }

  /// Writes the plain caches, toggles the dot and refreshes the popover.
  ///
  /// The dot sits on the icon as a sibling subview, so a new alert never
  /// rebuilds the cached template symbol.
  private func applyAlertState(
    unreadCount: Int,
    recent: [MenuBarAlertPresentation]
  ) {
    notificationUnreadCount = unreadCount
    notificationRecent = recent
    alertBadge?.isHidden = unreadCount == 0
    layoutAlertBadge()
    updatePopoverContext()
  }

  /// Opening the popover clears the unread badge. The recent list stays, so
  /// the panel does not open empty; the badge itself is hidden by the service
  /// callback that `markAllRead()` triggers.
  private func markAlertsReadIfNeeded() {
    guard notificationUnreadCount > 0 else { return }
    Task { @MainActor in
      NotificationServiceAccess.markAllRead()
    }
  }

  private func makeItem(_ title: String, _ action: Selector) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
    item.target = self
    return item
  }

  private func makeDisabledItem(_ title: String) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    item.isEnabled = false
    return item
  }

  // MARK: - Actions

  /// Single place that talks to Dart. Call sites still spell the method name
  /// out as a literal so the channel contract is grep-able. Debug builds
  /// record every name before the channel guard so a nil channel still shows
  /// the request in the native tests.
  private func invoke(_ name: String, arguments: Any? = nil) {
#if DEBUG
    invokedMethodsForTesting.append(name)
#endif
    guard let channel else {
      showMainWindow()
      return
    }
    channel.invokeMethod(name, arguments: arguments)
  }

  /// Main-menu 窗口 > 关闭窗口 (Cmd+W). Target the app delegate rather than
  /// the first responder so the shortcut still reaches the workbench when the
  /// menu-bar popover is the key window.
  @objc private func closeMainWindow(_ sender: Any?) {
    mainWindow?.performClose(sender)
  }

  /// AppDelegate's Cmd+W target forwards here; the private selector above
  /// stays the single implementation.
  func performCloseMainWindow(_ sender: Any?) {
    closeMainWindow(sender)
  }

  @objc private func showMainWindow() {
    // Close the popover first so the main window never fights it for key.
    closePopover(animated: false)
    guard let window = mainWindow else { return }
    presentMainWindow(window)
  }

  /// Orders the workbench window front, first bringing a frame remembered
  /// from an unplugged or resized display back onto a connected screen. A
  /// frame that still sits on a screen is left exactly where the user put it;
  /// `setFrameAutosaveName` keeps owning the normal restore.
  private func presentMainWindow(_ window: NSWindow) {
    if let adjusted = WindowPreferencePolicy.adjustedFrame(
      window.frame,
      visibleFrames: NSScreen.screens.map(\.visibleFrame)
    ) {
      window.setFrame(adjusted, display: false)
    }
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  /// Entry point for `applicationShouldHandleReopen`. Kept separate so the
  /// selector-pinned private `showMainWindow` used by the menus is unchanged.
  func showMainWindowForReopen() {
    showMainWindow()
  }

  @objc private func startRecording() {
    guard let channel else {
      showMainWindow()
      return
    }
    channel.invokeMethod("startRecording", arguments: nil)
  }

  @objc private func pauseRecording() {
    guard let channel else {
      showMainWindow()
      return
    }
    channel.invokeMethod("pauseRecording", arguments: nil)
  }

  @objc private func resumeRecording() {
    invoke("resumeRecording")
  }

  @objc private func stopRecording() {
    guard let channel else {
      showMainWindow()
      return
    }
    channel.invokeMethod("stopRecording", arguments: nil)
  }

  @objc private func disconnectDevice() {
    invoke("disconnectDevice")
  }

  @objc private func startScan() {
    invoke("startScan")
  }

  @objc private func stopScan() {
    invoke("stopScan")
  }

  @objc private func bindDevice() {
    invoke("bindDevice")
  }

  @objc private func connectDevice(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? String else { return }
    invoke("connectDevice", arguments: id)
  }

  @objc private func unbindDevice() {
    guard !unbindAlertVisible else { return }
    // Present after the current menu tracking turn ends; a modal alert must
    // not run while AppKit is still inside menu tracking.
    DispatchQueue.main.async { [weak self] in
      self?.presentUnbindConfirmation()
    }
  }

  private func presentUnbindConfirmation() {
    guard !unbindAlertVisible else { return }
    // The legacy menu can be opened from the popover footer; never leave the
    // transient popover under a modal alert (technical spec §2.13). When the
    // right-click menu invokes this path the popover is already closed, so
    // the call is idempotent.
    closePopover(animated: false)
    unbindAlertVisible = true
    render()
    defer {
      unbindAlertVisible = false
      render()
    }

    NSApp.activate(ignoringOtherApps: true)
    let alert = makeUnbindAlert()
    let response = alert.runModal()
    guard response == .alertSecondButtonReturn else { return }
    invoke("unbindDevice")
  }

  /// Shared wording and button order for both unbind entries (technical spec
  /// §2.13). 取消 is first and the explicit Escape target; 解绑 is second and
  /// destructive, so Return answers the alert with Cancel.
  private func makeUnbindAlert() -> NSAlert {
    let alert = NSAlert()
    alert.messageText = strings.unbindTitle
    alert.informativeText = [
      strings.unbindBody1,
      strings.unbindBody2,
      strings.unbindBody3,
      strings.unbindBody4,
    ].joined(separator: "\n")
    alert.addButton(withTitle: strings.cancel)
    alert.addButton(withTitle: strings.unbind)
    alert.buttons.first?.keyEquivalent = "\u{1b}"
    if alert.buttons.count > 1 {
      alert.buttons[1].hasDestructiveAction = true
    }
    return alert
  }

  @objc private func quit() {
    NSApp.terminate(nil)
  }

  /// Asks Dart to run its shutdown sequence over the existing menu bar channel.
  ///
  /// Returns `false` (and never calls `completion`) when the channel is not
  /// installed yet, so the caller can terminate immediately. Otherwise
  /// `completion` is called at most once, on the main thread, with `true` only
  /// when Dart answered `true`.
  @discardableResult
  func prepareForTermination(completion: @escaping (Bool) -> Void) -> Bool {
    // Tear the popover down before waiting on Dart; the quit must not be
    // blocked by a visible popover.
    closePopover(animated: false)
    guard let channel else { return false }
    channel.invokeMethod("prepareForTermination", arguments: nil) { result in
      if let error = result as? FlutterError {
        NSLog("[Terminate] dart prepareForTermination failed: %@", error.message ?? "unknown")
      }
      completion(result as? Bool ?? false)
    }
    return true
  }
}

#if DEBUG
/// Native test seam (Debug only; never compiled into Release).
///
/// `RunnerTests` own a dedicated `MenuBarController()` instance and call
/// `installForTesting()`/`uninstallForTesting()` in setUp/tearDown, so the
/// host app's own status item (`MenuBarController.shared`) is never touched.
/// The extension lives in this file because `private` members are only
/// reachable from the same file.
extension MenuBarController {
  func installForTesting() {
    // Start every test from the built-in zh table so a pushed language from
    // a previous test can never leak into the next one.
    strings = MenuBarStrings.zh
    previousStrings = MenuBarStrings.zh
    stringsLocale = "zh"
    MenuBarStrings.resetForTesting()
    if statusItem == nil {
      setupStatusItem()
    }
    if popoverController == nil {
      popoverController = MenuBarPopoverController()
    }
  }

  /// Stops menu tracking, closes the popover, removes the test-owned status
  /// item and drops every stable reference, so nothing leaks between tests.
  func uninstallForTesting() {
    popoverFooterMenuActive = false
    legacyMenuVisible = false
    unbindAlertVisible = false
    popoverController?.close(animated: false)
    popoverController = nil
    if let statusItem {
      NSStatusBar.system.removeStatusItem(statusItem)
      self.statusItem = nil
    }
    legacyMenu = nil
    snap = [:]
    renderedKey = ""
    statusRow = nil
    statusDetailRow = nil
    errorRow = nil
    deviceRow = nil
    micBatteryRow = nil
    boxBatteryRow = nil
    connectRoot = nil
    disconnectItem = nil
    bindItem = nil
    unbindItem = nil
    startItem = nil
    pauseItem = nil
    resumeItem = nil
    stopItem = nil
    separatorAfterStatus = nil
    separatorBeforeTransport = nil
    separatorBeforeAudioProfile = nil
    candidatesSubmenu = nil
    candidateSlots = []
    connectOfflineItem = nil
    connectSeparatorBeforeCandidates = nil
    connectSeparatorAfterCandidates = nil
    scanItem = nil
    stopScanItem = nil
    showWindowItem = nil
    quitItem = nil
    profileItems = [:]
    currentProfile = "shirt"
    audioProfileRootItem = nil
    strings = MenuBarStrings.zh
    previousStrings = MenuBarStrings.zh
    stringsLocale = "zh"
    MenuBarStrings.resetForTesting()
    symbolImages = [:]
    symbolImageBuilds = 0
    alertBadge = nil
    notificationUnreadCount = 0
    notificationRecent = []
    observingAlerts = false
    invokedMethodsForTesting = []
  }

  /// Associates a main window with a test-owned controller so a popover
  /// action that calls `showMainWindow()` can be observed bringing it
  /// forward. Production sets `mainWindow` only in `install`.
  func setMainWindowForTesting(_ window: NSWindow?) {
    mainWindow = window
  }

  /// True once `install(flutterViewController:window:)` has created the
  /// `soundcore/menubar` channel; test-owned controllers stay channel-less.
  var hasChannelForTesting: Bool { channel != nil }

  var statusItemForTesting: NSStatusItem? { statusItem }
  var legacyMenuForTesting: NSMenu? { legacyMenu }
  var popoverControllerForTesting: MenuBarPopoverController? { popoverController }
  var profileItemsForTesting: [String: NSMenuItem] { profileItems }
  var audioProfileRootItemForTesting: NSMenuItem? { audioProfileRootItem }
  var stringsForTesting: MenuBarStrings { strings }
  var previousStringsForTesting: MenuBarStrings { previousStrings }
  var stringsLocaleForTesting: String { stringsLocale }
  var renderedKeyForTesting: String { renderedKey }

  func alertBadgeAccessibilityLabelForTesting() -> String? {
    alertBadge?.accessibilityLabel()
  }

  var popoverForceApplyCountForTesting: Int {
    popoverController?.forceApplyCountForTesting ?? 0
  }
  var popoverLayoutMeasureCountForTesting: Int {
    popoverController?.layoutMeasureCountForTesting ?? 0
  }

  @MainActor
  func alertLocaleIdentifierForTesting() -> String {
    NotificationServiceAccess.alertLocaleIdentifier()
  }

  func makeUnbindAlertForTesting() -> NSAlert {
    makeUnbindAlert()
  }

  /// Routes one typed popover command through the production switch. The
  /// channel is nil in tests, so the command only moves local state (for
  /// example the legacy checkmark).
  func handlePopoverActionForTesting(_ action: MenuBarPopoverAction) {
    handlePopoverAction(action)
  }

  /// Injects alert values directly: a test-owned controller must never touch
  /// the shared alert service.
  func applyAlertStateForTesting(
    unreadCount: Int,
    recent: [MenuBarAlertPresentation]
  ) {
    applyAlertState(unreadCount: unreadCount, recent: recent)
  }

  var alertBadgeIsHiddenForTesting: Bool {
    alertBadge?.isHidden ?? true
  }

  var notificationRecentForTesting: [MenuBarAlertPresentation] {
    notificationRecent
  }

  var symbolImageBuildsForTesting: Int { symbolImageBuilds }

  func applySnapshotForTesting(_ snapshot: [String: Any]?) {
    applySnapshot(snapshot)
  }

  func showFooterMenuForTesting(
    anchoredTo anchorView: NSView,
    headless: Bool = true,
    presenter: @escaping (NSMenu, NSPoint, NSView) -> Void
  ) {
    if headless {
      allowsHeadlessFooterMenu = true
      popoverController?.allowsHeadlessMenuForTesting = true
    }
    defer {
      popoverController?.allowsHeadlessMenuForTesting = false
      allowsHeadlessFooterMenu = false
    }
    showLegacyMenuFromPopover(anchoredTo: anchorView, presenter: presenter)
  }
}
#endif
