import Cocoa
import FlutterMacOS
import Security

class MainFlutterWindow: NSWindow {
  private let asrKeychain = AsrKeychainChannel()
  private let loginItemChannel = LoginItemChannel()
  /// Retains the window-preferences channel; the messenger only keeps the
  /// handler closure.
  private var windowPreferencesChannel: WindowPreferencesChannel?
  /// Retains the cold-start channel; Dart queries it once right after main.
  private var startupChannel: FlutterMethodChannel?
  /// Retains the default-input channel; Dart subscribes to native pushes and
  /// keeps a 60 s fallback poll.
  private let audioInputChannel = AudioInputChannel()
  /// Retains the in-app alert channel; the messenger only keeps the handler.
  private let notificationChannel = SystemNotificationChannel()
  /// Retains the Wi-Fi capability channel for the same reason. App-hosted
  /// RunnerTests receive no-op Wi-Fi/command backends so a test process can
  /// never touch the developer's real CoreWLAN state or run networksetup.
  private let wifiChannel = MainFlutterWindow.makeDefaultWifiChannel()
  /// Retains the BLE channel; the central manager itself is created lazily on
  /// the first legal BLE call or notification subscription.
  private let bleChannel = BleChannel()
  /// Retains the model-transfer channel; Dart reads volume capacity and system
  /// proxy settings and holds sleep-prevention tokens for the local engine.
  private let modelTransferChannel = ModelTransferChannel()

  /// True only while running inside the app-hosted RunnerTests process.
  static var isRunningUnderXCTest: Bool {
#if DEBUG
    NSClassFromString("XCTestCase") != nil
      || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
#else
    false
#endif
  }

  static func defaultWifiManager() -> WiFiManaging {
    isRunningUnderXCTest ? DisabledWiFiManager() : CoreWLANWiFiManager()
  }

  static func defaultWifiCommandRunner() -> WifiCommandRunning {
    isRunningUnderXCTest ? DisabledWifiCommandRunner() : WifiCommandRunner()
  }

  static func makeDefaultWifiChannel() -> WifiNetworkChannel {
    WifiNetworkChannel(
      runner: defaultWifiCommandRunner(),
      wifi: defaultWifiManager()
    )
  }

  /// Test seams. RunnerTests replace the store so they never read/write the
  /// developer's defaults, and set `terminateHandler` so exercising the
  /// close-to-quit branch cannot kill the app-hosted test process.
  var preferencesStore: WindowPreferencesStoring = WindowPreferencesStore.shared
  var windowSession: WindowSessionState = .shared
  var terminateHandler: (() -> Void)?
  var fullScreenProvider: (() -> Bool)?
  var exitFullScreenHandler: (() -> Void)?

  /// Set when closing a fullscreen window in `.hide` mode so `orderOut(nil)`
  /// waits for AppKit to exit the fullscreen Space instead of leaving a black
  /// empty Space behind.
  private(set) var pendingHideAfterExitFullScreen = false
  private var exitFullScreenObserver: NSObjectProtocol?

  deinit {
    if let exitFullScreenObserver {
      NotificationCenter.default.removeObserver(exitFullScreenObserver)
    }
  }

  // The main window's real visibility drives the in-window alert banner.
  // `orderOut` covers closing into the menu bar and the silent-start hide;
  // `makeKeyAndOrderFront` covers showing from the menu bar and the first
  // apply. The channel is nil until `awakeFromNib` installs it, so these
  // overrides are safe no-ops before then.
  override func orderOut(_ sender: Any?) {
    pendingHideAfterExitFullScreen = false
    super.orderOut(sender)
    windowPreferencesChannel?.publishMainWindowVisibility()
  }

  override func makeKeyAndOrderFront(_ sender: Any?) {
    // Reopening the window while a fullscreen exit is still animating cancels
    // the deferred hide so the window stays visible once it returns.
    pendingHideAfterExitFullScreen = false
    super.makeKeyAndOrderFront(sender)
    windowPreferencesChannel?.publishMainWindowVisibility()
  }

  override func awakeFromNib() {
    // Silent start must not be undone by AppKit restoring last session's
    // visible window. Frame autosave (`soundcore.workbench.b1`) is separate
    // and keeps working.
    self.isRestorable = false

    // Unified macOS titlebar: traffic lights sit cleanly inside the top-left
    // of the sidebar without a separate titlebar strip.
    self.styleMask.insert(.fullSizeContentView)
    self.titleVisibility = .hidden
    self.titlebarAppearsTransparent = true

    // Do not rely on FlutterViewController's implicit engine. Its engine only
    // starts once the view is attached to a visible window; with silent start
    // the window is ordered out in MenuBarController.install before that
    // happens, so Dart (menu-bar channel, PcmTap) would never run. Create the
    // engine explicitly and only run it after every native channel is
    // installed, so an early Dart main cannot miss a handler. The controller
    // attaches to this engine but does not start it.
    let flutterEngine = FlutterEngine(name: "soundcore.workbench", project: nil)
    let flutterViewController = FlutterViewController(
      engine: flutterEngine,
      nibName: nil,
      bundle: nil
    )
    self.contentViewController = flutterViewController

    // Workbench window: 1180x760 by default, 720x560 minimum. Frame
    // autosave is keyed to soundcore.workbench.b1. AppKit restores a saved
    // frame when the autosave name is registered and reports success even when
    // nothing was ever saved, so center only when the defaults really hold no
    // frame for this window.
    self.contentMinSize = NSSize(width: 720, height: 560)
    // The default 1180x760 must never open partly off a small built-in
    // display: apply the default size first, then shrink it to the main
    // screen's visible area. The window frame adds the title bar on top of the
    // content, so the budget subtracts that chrome. A saved frame keeps its
    // own size and is handled when the window is ordered front.
    self.setContentSize(NSSize(width: 1180, height: 760))
    let defaultContentSize = self.contentRect(forFrameRect: self.frame).size
    let chromeHeight = self.frameRect(
      forContentRect: NSRect(origin: .zero, size: defaultContentSize)
    ).height - defaultContentSize.height
    let contentBudget = NSScreen.main.map { screen -> NSRect in
      let visible = screen.visibleFrame
      return NSRect(
        x: visible.minX,
        y: visible.minY,
        width: visible.width,
        height: max(visible.height - chromeHeight, 1)
      )
    }
    let fittedContentSize = WorkbenchWindowFramePolicy.fittedContentSize(
      defaultContentSize,
      visibleFrame: contentBudget
    )
    if fittedContentSize != defaultContentSize {
      self.setContentSize(fittedContentSize)
    }
    let savedFrame = WorkbenchWindowFramePolicy.savedFrame(in: .standard)
    _ = self.setFrameAutosaveName(WorkbenchWindowFramePolicy.autosaveName)
    if WorkbenchWindowFramePolicy.shouldCenter(savedFrame: savedFrame) {
      self.center()
    }

    RegisterGeneratedPlugins(registry: flutterViewController)

    // ASR API key storage. Ad-hoc signed sandbox builds usually get
    // errSecMissingEntitlement (-34018) from the Data Protection Keychain; the
    // Dart side then falls back to a 0600 file inside the App container
    // (support/AnkerRecorder/asr_api_key), and only uses process memory when
    // that file is also unwritable.
    let messenger = flutterViewController.engine.binaryMessenger
    asrKeychain.install(messenger: messenger)

    // The settings page applies the window preferences over this channel.
    // Installed here, before Dart main, so a very early apply cannot miss it.
    // Native only caches the values; `app_settings.json` stays the source of
    // user intent.
    let windowPreferencesChannel = WindowPreferencesChannel(
      window: self,
      store: preferencesStore,
      session: windowSession
    )
    windowPreferencesChannel.install(messenger: messenger)
    self.windowPreferencesChannel = windowPreferencesChannel

    // Login-item state is always read from the system. This channel is the
    // only native entry point for login-item control; registering happens only
    // when the user explicitly flips the settings switch.
    loginItemChannel.install(messenger: messenger)

    // Cold-start timeline: Dart asks how long ago the NSStatusItem was
    // installed. The handler must exist before `flutterEngine.run`, otherwise
    // that first query would be a MissingPluginException and the native
    // segment would be missing on every launch. No timer and no polling: the
    // reply is computed from the monotonic uptime clock at call time.
    let startupChannel = FlutterMethodChannel(
      name: "soundcore/startup",
      binaryMessenger: messenger
    )
    startupChannel.setMethodCallHandler { call, result in
      guard call.method == "statusItem" else {
        result(FlutterMethodNotImplemented)
        return
      }
      // MenuBarController.statusItemTiming() stays private; the channel-safe
      // accessor forwards it without exposing the stored install timestamp.
      if let agoMs = MenuBarController.shared.statusItemTimingForChannel() {
        result(["statusItemAgoMs": agoMs])
      } else {
        result(["installed": false])
      }
    }
    self.startupChannel = startupChannel

    // Default-input probe. Same rule as the startup channel: Dart polls the
    // status right after main, so a handler installed later is a miss on every
    // launch. The probe lives on the menu-bar controller, so the popover and
    // this channel always read one instance.
    audioInputChannel.install(messenger: messenger)

    // In-app alerts and the Wi-Fi capability service. Same rule again: Dart
    // may notify or read Wi-Fi right after main, so both handlers must exist
    // before `flutterEngine.run`.
    notificationChannel.install(messenger: messenger)
    wifiChannel.install(messenger: messenger)
    // Native BLE channels. Registration only: the CoreBluetooth central is
    // created lazily on first use, so launch never prompts for Bluetooth.
    bleChannel.install(messenger: messenger)

    // Local model transfer support: read-only volume capacity and system
    // proxy settings plus the sleep-prevention activity token used while the
    // local transcription engine runs. Same rule again: install before
    // `flutterEngine.run` so an early Dart call cannot miss the handler.
    modelTransferChannel.install(messenger: messenger)

    super.awakeFromNib()

    MenuBarController.shared.install(
      flutterViewController: flutterViewController,
      window: self
    )

    // Every native channel is registered by now; start Dart once. This also
    // runs for a silent start, where no window is ever shown.
    flutterEngine.run(withEntrypoint: nil)
  }

  // With LSUIElement the app lives in the menu bar. By default closing the
  // window hides it, not tear down the Flutter engine or quit. When the user
  // turns hide-on-close off, reuse the regular quit path so
  // `AppDelegate.applicationShouldTerminate` can stop a running take and
  // disconnect BLE before the process exits (never `exit(0)` here).
  override func performClose(_ sender: Any?) {
    switch WindowPreferencePolicy.closeAction(for: preferencesStore.preferences) {
    case .hide:
      windowSession.markUserHidden()
      let isFullScreen = fullScreenProvider?()
        ?? WindowPreferencePolicy.shouldExitFullScreenBeforeHiding(
          styleMask: styleMask
        )
      if isFullScreen {
        if !pendingHideAfterExitFullScreen {
          pendingHideAfterExitFullScreen = true
          ensureExitFullScreenObserverInstalled()
          if let exitFullScreenHandler {
            exitFullScreenHandler()
          } else {
            toggleFullScreen(nil)
          }
        }
      } else {
        pendingHideAfterExitFullScreen = false
        orderOut(nil)
      }
    case .quit:
      pendingHideAfterExitFullScreen = false
      if let terminateHandler {
        terminateHandler()
      } else {
        // Same entry point as the menu's quit action: AppDelegate.applicationShouldTerminate
        // runs prepareForTermination (stop recording, disconnect) before the
        // process exits.
        NSApp.terminate(nil)
      }
    }
  }

  private func ensureExitFullScreenObserverInstalled() {
    guard exitFullScreenObserver == nil else { return }
    exitFullScreenObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didExitFullScreenNotification,
      object: self,
      queue: nil
    ) { [weak self] _ in
      guard let self else { return }
      if Thread.isMainThread {
        self.handleDidExitFullScreen()
      } else {
        DispatchQueue.main.async { [weak self] in
          self?.handleDidExitFullScreen()
        }
      }
    }
  }

  private func handleDidExitFullScreen() {
    guard pendingHideAfterExitFullScreen else { return }
    pendingHideAfterExitFullScreen = false
    orderOut(nil)
  }
}

// MARK: - Visible-frame recovery and first-launch sizing

extension WindowPreferencePolicy {
  /// Share of the window that must stay inside one connected screen's visible
  /// area. Below it the title bar and most of the content are unreachable, so
  /// the frame is treated as belonging to a display that is gone.
  static let minimumVisibleFraction: CGFloat = 0.5

  /// Returns a frame to apply before showing the window, or `nil` to keep the
  /// current one.
  ///
  /// A frame that keeps at least `minimumVisibleFraction` of its area on any
  /// connected screen is the user's own placement and stays untouched. A frame
  /// remembered from an unplugged display (or reduced to a sliver, or larger
  /// than the current screen) is re-centered on the screen it overlapped most
  /// — the first entry, the main screen, wins ties — and shrunk to that
  /// screen's visible area when needed. An unreadable screen list fails open:
  /// moving the window to an invented origin would be worse than leaving it.
  static func adjustedFrame(
    _ frame: NSRect,
    visibleFrames: [NSRect]
  ) -> NSRect? {
    let screens = visibleFrames.filter { $0.width > 0 && $0.height > 0 }
    guard !screens.isEmpty, frame.width > 0, frame.height > 0 else {
      return nil
    }
    let frameArea = frame.width * frame.height
    let threshold = frameArea * minimumVisibleFraction
    for screen in screens where intersectionArea(frame, screen) >= threshold {
      return nil
    }

    var target = screens[0]
    var bestArea = intersectionArea(frame, target)
    for screen in screens.dropFirst() {
      let area = intersectionArea(frame, screen)
      if area > bestArea {
        bestArea = area
        target = screen
      }
    }
    let width = min(frame.width, target.width)
    let height = min(frame.height, target.height)
    // Clamp so floating-point centering can never push an edge outside the
    // target rect; a same-size window lands exactly on the screen's edges.
    let x = min(max(target.midX - width / 2, target.minX), target.maxX - width)
    let y = min(max(target.midY - height / 2, target.minY), target.maxY - height)
    return NSRect(x: x, y: y, width: width, height: height)
  }

  static func intersectionArea(_ lhs: NSRect, _ rhs: NSRect) -> CGFloat {
    let intersection = lhs.intersection(rhs)
    guard !intersection.isNull, !intersection.isEmpty else { return 0 }
    return intersection.width * intersection.height
  }
}

extension WorkbenchWindowFramePolicy {
  /// Caps a first-launch content size to the screen's visible area.
  ///
  /// `nil` (no readable screen) and an already fitting size keep the desired
  /// value; only a size that would overflow a smaller screen is reduced, and
  /// never below one point so the window stays usable.
  static func fittedContentSize(
    _ desired: NSSize,
    visibleFrame: NSRect?
  ) -> NSSize {
    guard let visibleFrame,
          visibleFrame.width > 0,
          visibleFrame.height > 0
    else { return desired }
    return NSSize(
      width: max(min(desired.width, visibleFrame.width), 1),
      height: max(min(desired.height, visibleFrame.height), 1)
    )
  }
}

/// `soundcore/keychain`: the only native piece of the ASR client.
///
/// Stores generic-password items in the App's ASR service. The legacy
/// default account is `api-key` (must match `KeychainAsrSecretStore` in
/// lib/platform/asr_secret_store.dart); profile-scoped accounts are
/// `profile.<profileId>`. Queries pin `kSecUseDataProtectionKeychain` so the
/// probe fails deterministically instead of silently landing in the legacy
/// file-based keychain. Secrets are never logged.
final class AsrKeychainChannel {
  static let channelName = "soundcore/keychain"
  static let service = "io.github.lionelsy.d3200bridge.asr"
  /// Keychain services written by earlier builds. They are read once to
  /// migrate an existing API key into `service` when the default account is
  /// requested; the default delete path removes every one of them. Newest
  /// first: a user who upgraded through every generation and changed the key
  /// in the middle must get the preview-era key instead of the oldest one.
  /// The oldest value is assembled from parts so that namespace is not
  /// reintroduced as a literal.
  static let legacyServices = [
    "dev.d3200.bridge.asr",
    ["com", "anker", "ankerRecorder", "asr"].joined(separator: "."),
  ]
  static let account = "api-key"
  static let defaultAccount = "api-key"

  /// Injectable Keychain calls for RunnerTests; production uses `.live`.
  struct Operations {
    var copyMatching: ([String: Any], Bool) -> (OSStatus, Data?)
    var add: ([String: Any]) -> OSStatus
    var update: ([String: Any], [String: Any]) -> OSStatus
    var delete: ([String: Any]) -> OSStatus

    static let live = Operations(
      copyMatching: { query, returnData in
        var q = query
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        q[kSecReturnData as String] = returnData
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        return (status, item as? Data)
      },
      add: { query in
        SecItemAdd(query as CFDictionary, nil)
      },
      update: { query, attributes in
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
      },
      delete: { query in
        SecItemDelete(query as CFDictionary)
      }
    )
  }

  /// How a method call's optional `account` argument is interpreted.
  ///
  /// Missing account -> default `api-key` with legacy migration enabled.
  /// Explicit account -> only that account, no legacy migration/deletion.
  struct AccountSelection: Equatable {
    let account: String
    let usesLegacyMigration: Bool
  }

  /// Delivers a platform-channel reply. Production replies on the main
  /// thread; tests inject a synchronous scheduler so no main run loop pumping
  /// is required.
  typealias ReplyScheduler = (@escaping () -> Void) -> Void

  private let queue = DispatchQueue(label: "soundcore.asr.keychain")
  private let operations: Operations
  private let replyScheduler: ReplyScheduler
  private var channel: FlutterMethodChannel?

  init(
    operations: Operations = .live,
    replyScheduler: @escaping ReplyScheduler = { block in
      DispatchQueue.main.async(execute: block)
    }
  ) {
    self.operations = operations
    self.replyScheduler = replyScheduler
  }

  func install(messenger: FlutterBinaryMessenger) {
    let methodChannel = FlutterMethodChannel(
      name: Self.channelName,
      binaryMessenger: messenger
    )
    methodChannel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handle(call, result: result)
    }
    channel = methodChannel
  }

  static func query(
    service: String,
    account: String = AsrKeychainChannel.account
  ) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecUseDataProtectionKeychain as String: true,
    ]
  }

  /// Parses the optional `account` argument. Returns nil for a malformed
  /// arguments object or an empty/non-string/control-character account.
  static func resolveAccount(_ arguments: Any?) -> AccountSelection? {
    guard let arguments else {
      return AccountSelection(account: account, usesLegacyMigration: true)
    }
    guard let map = arguments as? [String: Any] else { return nil }
    guard let raw = map["account"] else {
      return AccountSelection(account: account, usesLegacyMigration: true)
    }
    guard let value = raw as? String, !value.isEmpty else { return nil }
    guard value.unicodeScalars.allSatisfy({ scalar in
      scalar.value >= 0x20 && scalar.value != 0x7F
    }) else { return nil }
    return AccountSelection(account: value, usesLegacyMigration: false)
  }

  private var baseQuery: [String: Any] {
    Self.query(service: Self.service, account: Self.account)
  }

  /// Reads one generic-password item and reports the raw OSStatus so the
  /// caller can distinguish "not found" (migrate) from a real failure.
  private static func readSecret(
    service: String,
    account: String = AsrKeychainChannel.account,
    operations: Operations
  ) -> (status: OSStatus, data: Data?) {
    let query = Self.query(service: service, account: account)
    return operations.copyMatching(query, true)
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let baseQuery = self.baseQuery
    let operations = self.operations
    switch call.method {
    case "probe":
      queue.async {
        let (status, _) = operations.copyMatching(baseQuery, false)
        // errSecItemNotFound still means the keychain is usable.
        let available = status == errSecSuccess || status == errSecItemNotFound
        let reply: [String: Any] = [
          "available": available,
          "status": Int(status),
          "message": Self.message(for: status) as Any,
        ]
        self.reply(result, reply)
      }
    case "get":
      guard let selection = Self.resolveAccount(call.arguments) else {
        self.replyError(
          result,
          code: "bad_args",
          message: "get requires a non-empty string account"
        )
        return
      }
      queue.async {
        if !selection.usesLegacyMigration {
          let current = Self.readSecret(
            service: Self.service,
            account: selection.account,
            operations: operations
          )
          switch current.status {
          case errSecSuccess:
            guard let data = current.data else {
              self.reply(result, nil)
              return
            }
            self.reply(result, String(data: data, encoding: .utf8))
          case errSecItemNotFound:
            self.reply(result, nil)
          default:
            self.replyError(
              result,
              code: "keychain_get_failed",
              status: current.status
            )
          }
          return
        }
        let current = Self.readSecret(
          service: Self.service,
          account: Self.account,
          operations: operations
        )
        switch current.status {
        case errSecSuccess:
          guard let data = current.data else {
            self.reply(result, nil)
            return
          }
          self.reply(result, String(data: data, encoding: .utf8))
        case errSecItemNotFound:
          for legacyService in Self.legacyServices {
            let legacy = Self.readSecret(
              service: legacyService,
              account: Self.account,
              operations: operations
            )
            if legacy.status == errSecItemNotFound {
              continue
            }
            guard legacy.status == errSecSuccess, let data = legacy.data else {
              self.replyError(
                result,
                code: "keychain_get_failed",
                status: legacy.status
              )
              return
            }
            // Migrate the pre-rename item into the new service. A failed add
            // must not hide the user's key, so it is returned either way.
            var migrated = Self.query(
              service: Self.service,
              account: Self.account
            )
            migrated[kSecValueData as String] = data
            migrated[kSecAttrAccessible as String] =
              kSecAttrAccessibleAfterFirstUnlock
            _ = operations.add(migrated)
            self.reply(result, String(data: data, encoding: .utf8))
            return
          }
          self.reply(result, nil)
        default:
          self.replyError(
            result,
            code: "keychain_get_failed",
            status: current.status
          )
        }
      }
    case "set":
      guard
        let arguments = call.arguments as? [String: Any],
        let value = arguments["value"] as? String,
        !value.isEmpty
      else {
        result(FlutterError(
          code: "bad_args",
          message: "set requires a non-empty value",
          details: nil
        ))
        return
      }
      guard let selection = Self.resolveAccount(arguments) else {
        self.replyError(
          result,
          code: "bad_args",
          message: "set requires a non-empty string account"
        )
        return
      }
      let secret = Data(value.utf8)
      queue.async {
        var query = Self.query(
          service: Self.service,
          account: selection.account
        )
        let attributes = [kSecValueData as String: secret]
        var status = operations.update(query, attributes)
        if status == errSecItemNotFound {
          query[kSecValueData as String] = secret
          query[kSecAttrAccessible as String] =
            kSecAttrAccessibleAfterFirstUnlock
          status = operations.add(query)
        }
        if status == errSecSuccess {
          self.reply(result, true)
        } else {
          self.replyError(result, code: "keychain_set_failed", status: status)
        }
      }
    case "delete":
      guard let selection = Self.resolveAccount(call.arguments) else {
        self.replyError(
          result,
          code: "bad_args",
          message: "delete requires a non-empty string account"
        )
        return
      }
      queue.async {
        var statuses = [
          operations.delete(
            Self.query(service: Self.service, account: selection.account)
          ),
        ]
        if selection.usesLegacyMigration {
          // Also forget the migrated-from items: otherwise a stale copy would
          // keep coming back through the migration path.
          for legacyService in Self.legacyServices {
            statuses.append(
              operations.delete(
                Self.query(service: legacyService, account: Self.account)
              )
            )
          }
        }
        let ok = statuses.allSatisfy {
          $0 == errSecSuccess || $0 == errSecItemNotFound
        }
        if ok {
          self.reply(result, nil)
        } else {
          let failure = statuses.first {
            $0 != errSecSuccess && $0 != errSecItemNotFound
          } ?? errSecInternalError
          self.replyError(
            result,
            code: "keychain_delete_failed",
            status: failure
          )
        }
      }
    case "exists":
      guard let selection = Self.resolveAccount(call.arguments) else {
        self.replyError(
          result,
          code: "bad_args",
          message: "exists requires a non-empty string account"
        )
        return
      }
      queue.async {
        // Default account keeps the legacy lookup: an existing pre-rename
        // item counts as present without migrating or reading its secret.
        var services = [Self.service]
        if selection.usesLegacyMigration {
          services.append(contentsOf: Self.legacyServices)
        }
        for service in services {
          let query = Self.query(
            service: service,
            account: selection.account
          )
          let (status, _) = operations.copyMatching(query, false)
          switch status {
          case errSecSuccess:
            self.reply(result, true)
            return
          case errSecItemNotFound:
            continue
          default:
            self.replyError(
              result,
              code: "keychain_exists_failed",
              status: status
            )
            return
          }
        }
        self.reply(result, false)
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private static func message(for status: OSStatus) -> String? {
    return SecCopyErrorMessageString(status, nil) as String?
  }

  /// Replies through the configured scheduler (main thread in production).
  private func reply(_ result: @escaping FlutterResult, _ value: Any?) {
    replyScheduler { result(value) }
  }

  private func replyError(
    _ result: @escaping FlutterResult,
    code: String,
    status: OSStatus
  ) {
    let detail = Self.message(for: status) ?? "OSStatus \(status)"
    replyScheduler {
      result(FlutterError(
        code: code,
        message: detail,
        details: Int(status)
      ))
    }
  }

  private func replyError(
    _ result: @escaping FlutterResult,
    code: String,
    message: String
  ) {
    replyScheduler {
      result(FlutterError(code: code, message: message, details: nil))
    }
  }
}

final class AudioInputChannel {
  static let channelName = "soundcore/audioInput"

  /// The macOS 14 deployment target always ships the System Settings
  /// Sound-Settings extension pane, so there is no legacy preference-pane
  /// fallback. The major-version parameter is kept for existing call sites.
  static func soundSettingsURL(macOSMajorVersion _: Int) -> URL? {
    URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension")
  }

  private let controller: MenuBarController
  private var channel: FlutterMethodChannel?
  private var statusObserver: UUID?

  init(controller: MenuBarController = MenuBarController.shared) {
    self.controller = controller
  }

  func install(messenger: FlutterBinaryMessenger) {
    let methodChannel = FlutterMethodChannel(
      name: Self.channelName,
      binaryMessenger: messenger
    )
    methodChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handle(call, result: result)
    }
    channel = methodChannel
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "status":
      // The poll doubles as the recovery path for a HAL listener lost to a
      // coreaudiod restart: the popover row converges on this reply.
      controller.audioInputMonitor.refreshAsync { [weak self] status in
        DispatchQueue.main.async {
          self?.controller.refreshDefaultInputPresentation()
          result(status.dictionary)
        }
      }
    case "setDefault":
      controller.audioInputMonitor.setAsDefaultAsync { [weak self] switched in
        DispatchQueue.main.async {
          self?.controller.refreshDefaultInputPresentation()
          result(switched)
        }
      }
    case "openSettings":
      let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
      guard let url = Self.soundSettingsURL(macOSMajorVersion: major) else {
        result(false)
        return
      }
      result(NSWorkspace.shared.open(url))
    case "setAutoRestore":
      guard let enabled = call.arguments as? Bool else {
        result(false)
        return
      }
      result(controller.audioInputMonitor.setAutoRestoreEnabled(enabled))
    case "subscribe":
      subscribeToPushes()
      result(true)
    case "unsubscribe":
      unsubscribeFromPushes()
      result(true)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func subscribeToPushes() {
    guard statusObserver == nil else { return }
    let monitor = controller.audioInputMonitor
    statusObserver = monitor.addStatusObserver { [weak self] status in
      self?.pushStatus(status)
    }
    monitor.autoRestorePausedHandler = { [weak self] in
      self?.pushAutoRestorePaused()
    }
  }

  private func unsubscribeFromPushes() {
    guard let token = statusObserver else { return }
    statusObserver = nil
    controller.audioInputMonitor.removeStatusObserver(token)
    controller.audioInputMonitor.autoRestorePausedHandler = nil
  }

  private func pushStatus(_ status: AudioInputStatus) {
    guard statusObserver != nil else { return }
    deliverOnMain { [weak self] in
      self?.channel?.invokeMethod("statusChanged", arguments: status.dictionary)
    }
  }

  private func pushAutoRestorePaused() {
    guard statusObserver != nil else { return }
    deliverOnMain { [weak self] in
      self?.channel?.invokeMethod("autoRestorePaused", arguments: nil)
    }
  }

  private func deliverOnMain(_ block: @escaping () -> Void) {
    if Thread.isMainThread {
      block()
    } else {
      DispatchQueue.main.async(execute: block)
    }
  }
}
