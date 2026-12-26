import Cocoa
import FlutterMacOS

/// Native mirror of the two window-behaviour preferences owned by Dart.
///
/// Dart persists the user intent in `app_settings.json`. Native keeps this
/// tiny cache only because it has to decide whether to show the main window
/// before the Dart isolate has loaded that file. The cache is never the
/// semantic source: an initial `applyWindowPreferences` overwrites it.
struct WindowPreferences: Equatable {
  /// Visible window + close-to-menu-bar: the behaviour before this feature.
  static let defaults = WindowPreferences(silentStart: false, hideOnClose: true)

  /// Start with only the menu-bar icon and no main window.
  let silentStart: Bool

  /// Closing the main window hides it instead of terminating the app.
  let hideOnClose: Bool
}

/// What the red close button does.
enum WindowCloseAction: Equatable {
  case hide
  case quit
}

/// What double-clicking the unified titlebar strip does, following the macOS
/// `AppleActionOnDoubleClick` system preference.
enum TitlebarDoubleClickAction: Equatable {
  case none
  case minimize
  case zoom
}

/// Pure decision layer so RunnerTests can cover every branch without a real
/// window, a real close click, or a real app termination.
enum WindowPreferencePolicy {
  static func closeAction(for preferences: WindowPreferences) -> WindowCloseAction {
    preferences.hideOnClose ? .hide : .quit
  }

  static func titlebarDoubleClickAction(
    for preference: String?
  ) -> TitlebarDoubleClickAction {
    switch preference {
    case "None":
      return .none
    case "Minimize":
      return .minimize
    default:
      return .zoom
    }
  }

  static func shouldExitFullScreenBeforeHiding(
    styleMask: NSWindow.StyleMask
  ) -> Bool {
    styleMask.contains(.fullScreen)
  }

  static func shouldShowWindowAtLaunch(_ preferences: WindowPreferences) -> Bool {
    !preferences.silentStart
  }

  /// The first `applyWindowPreferences` from Dart may only *show* the window.
  ///
  /// It must never hide one: if the UserDefaults cache said "show" and the
  /// settings file says "silent", hiding here would flash a window. Later
  /// applies only refresh the cache; visibility is decided at the next launch.
  static func shouldShowOnInitialApply(
    _ preferences: WindowPreferences,
    windowVisible: Bool,
    userHiddenThisLaunch: Bool,
    initialAlreadyApplied: Bool
  ) -> Bool {
    guard !initialAlreadyApplied else { return false }
    guard !preferences.silentStart else { return false }
    guard !windowVisible else { return false }
    guard !userHiddenThisLaunch else { return false }
    return true
  }

  /// True only while the main window is on screen and not collapsed into the
  /// Dock. A hidden, closed or miniaturized window counts as not visible.
  static func isMainWindowVisible(
    isVisible: Bool,
    isMiniaturized: Bool
  ) -> Bool {
    isVisible && !isMiniaturized
  }
}

/// First-launch centering for the workbench window.
///
/// AppKit saves a window frame under `NSWindow Frame <autosaveName>` and
/// `setFrameAutosaveName` reports success even on the very first launch when
/// nothing was ever saved, so that return value cannot gate `center()`. The
/// existence of the defaults entry is the only honest "a frame was saved"
/// signal.
enum WorkbenchWindowFramePolicy {
  static let autosaveName = "soundcore.workbench.b1"
  static let autosaveDefaultsKey = "NSWindow Frame \(autosaveName)"

  /// The persisted frame string, or `nil` when this launch has none to restore.
  static func savedFrame(in defaults: UserDefaults) -> String? {
    guard let frame = defaults.string(forKey: autosaveDefaultsKey),
          !frame.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return nil }
    return frame
  }

  /// True only for a first launch (no saved frame).
  static func shouldCenter(savedFrame: String?) -> Bool {
    savedFrame == nil
  }
}

/// Injectable storage seam for RunnerTests (they use a throw-away
/// UserDefaults suite so the developer's real cache is never touched).
protocol WindowPreferencesStoring: AnyObject {
  var preferences: WindowPreferences { get }
  func update(_ preferences: WindowPreferences)
}

/// UserDefaults-backed cache. The keys are deliberately outside the
/// `soundcore.workbench.b1` frame-autosave key.
final class WindowPreferencesStore: WindowPreferencesStoring {
  static let shared = WindowPreferencesStore()

  static let silentStartKey = "soundcore.window.silentStart"
  static let hideOnCloseKey = "soundcore.window.hideOnClose"

  private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  /// `object(forKey:) as? Bool` is required. `bool(forKey:)` returns false for
  /// a missing key, which would turn the documented hide-on-close default
  /// into quit-on-close for every upgraded user.
  var preferences: WindowPreferences {
    WindowPreferences(
      silentStart: defaults.object(forKey: Self.silentStartKey) as? Bool ?? false,
      hideOnClose: defaults.object(forKey: Self.hideOnCloseKey) as? Bool ?? true
    )
  }

  func update(_ preferences: WindowPreferences) {
    defaults.set(preferences.silentStart, forKey: Self.silentStartKey)
    defaults.set(preferences.hideOnClose, forKey: Self.hideOnCloseKey)
  }
}

/// Remembers whether the user hid the window during this process launch.
///
/// Only the *first* Dart apply may show the window. Without this flag a very
/// late initial apply could reopen a window the user had just closed.
final class WindowSessionState {
  static let shared = WindowSessionState()

  private(set) var userHiddenThisLaunch = false

  func markUserHidden() {
    userHiddenThisLaunch = true
  }
}

/// Applies one Dart payload and performs the one allowed initial show.
final class WindowPreferencesController {
  typealias ShowWindow = (NSWindow) -> Void

  private weak var window: NSWindow?
  private let store: WindowPreferencesStoring
  private let session: WindowSessionState
  private let showWindow: ShowWindow

  /// Set by the first `initial: true` apply, whether or not it showed the
  /// window. A second initial apply must not reopen a hidden window.
  private(set) var initialApplyHandled = false

  /// The window this controller drives, or `nil` once it has been released.
  var mainWindow: NSWindow? { window }

  /// Whether the main window is currently on screen and not miniaturized.
  var isMainWindowVisible: Bool {
    guard let window else { return false }
    return WindowPreferencePolicy.isMainWindowVisible(
      isVisible: window.isVisible,
      isMiniaturized: window.isMiniaturized
    )
  }

  init(
    window: NSWindow,
    store: WindowPreferencesStoring = WindowPreferencesStore.shared,
    session: WindowSessionState = .shared,
    showWindow: @escaping ShowWindow = WindowPreferencesController.orderFront
  ) {
    self.window = window
    self.store = store
    self.session = session
    self.showWindow = showWindow
  }

  /// Returns whether this call made the main window visible.
  @discardableResult
  func apply(silentStart: Bool, hideOnClose: Bool, initial: Bool) -> Bool {
    let preferences = WindowPreferences(
      silentStart: silentStart,
      hideOnClose: hideOnClose
    )
    store.update(preferences)

    guard initial else { return false }
    let alreadyApplied = initialApplyHandled
    initialApplyHandled = true

    guard let window,
          WindowPreferencePolicy.shouldShowOnInitialApply(
            preferences,
            windowVisible: window.isVisible,
            userHiddenThisLaunch: session.userHiddenThisLaunch,
            initialAlreadyApplied: alreadyApplied
          )
    else {
      return false
    }
    showWindow(window)
    return true
  }

  /// Accessory apps do not activate on their own. Bring a frame remembered
  /// from an unplugged or resized display back onto a connected screen before
  /// ordering the window front, matching `MenuBarController.presentMainWindow`.
  static func orderFront(_ window: NSWindow) {
    orderFront(window, visibleFrames: NSScreen.screens.map(\.visibleFrame))
  }

  static func orderFront(
    _ window: NSWindow,
    visibleFrames: [NSRect],
    activate: () -> Void = { NSApp.activate(ignoringOtherApps: true) }
  ) {
    if let adjusted = WindowPreferencePolicy.adjustedFrame(
      window.frame,
      visibleFrames: visibleFrames
    ) {
      window.setFrame(adjusted, display: false)
    }
    window.makeKeyAndOrderFront(nil)
    activate()
  }
}

/// `soundcore/window` channel. See `lib/platform/window_preferences_service.dart`
/// for the Dart contract:
/// `applyWindowPreferences {silentStart, hideOnClose, initial}` → nil,
/// `startWindowDrag` → bool, `titlebarDoubleClick` → bool.
/// It also mirrors the real main-window visibility (see
/// `lib/platform/main_window_visibility.dart`):
/// `mainWindowVisible` → `{visible: bool}` and the push
/// `windowVisibilityChanged {visible: bool}`.
final class WindowPreferencesChannel {
  typealias CurrentEventProvider = () -> NSEvent?
  typealias PerformWindowDrag = (NSWindow, NSEvent) -> Void
  typealias WindowAction = (NSWindow) -> Void

  static let channelName = "soundcore/window"
  static let applyMethod = "applyWindowPreferences"
  static let mainWindowVisibleMethod = "mainWindowVisible"
  static let startWindowDragMethod = "startWindowDrag"
  static let titlebarDoubleClickMethod = "titlebarDoubleClick"
  static let visibilityChangedEvent = "windowVisibilityChanged"
  static let doubleClickActionDefaultsKey = "AppleActionOnDoubleClick"

  private let controller: WindowPreferencesController
  private let currentEventProvider: CurrentEventProvider
  private let doubleClickDefaults: UserDefaults
  private let performWindowDrag: PerformWindowDrag
  private let performWindowMiniaturize: WindowAction
  private let performWindowZoom: WindowAction
  /// Retains the Flutter channel; the messenger only keeps the handler.
  private var channel: FlutterMethodChannel?
  /// Minimize/restore observers scoped to the main window only. Replaced on
  /// every `install` and removed on `deinit`.
  private var visibilityObservers: [NSObjectProtocol] = []
  /// Pushes stay silent until Dart asks for the visibility once, so a silent
  /// start can never send to an isolate that has not started yet.
  private var hasDartClient = false
  private var lastReportedVisibility: Bool?

  deinit {
    removeVisibilityObservers()
  }

  convenience init(
    window: NSWindow,
    store: WindowPreferencesStoring = WindowPreferencesStore.shared,
    session: WindowSessionState = .shared
  ) {
    self.init(controller: WindowPreferencesController(
      window: window,
      store: store,
      session: session
    ))
  }

  init(
    controller: WindowPreferencesController,
    currentEventProvider: @escaping CurrentEventProvider = { NSApp.currentEvent },
    doubleClickDefaults: UserDefaults = .standard,
    performWindowDrag: @escaping PerformWindowDrag = { window, event in
      window.performDrag(with: event)
    },
    performWindowMiniaturize: @escaping WindowAction = { window in
      window.performMiniaturize(nil)
    },
    performWindowZoom: @escaping WindowAction = { window in
      window.performZoom(nil)
    }
  ) {
    self.controller = controller
    self.currentEventProvider = currentEventProvider
    self.doubleClickDefaults = doubleClickDefaults
    self.performWindowDrag = performWindowDrag
    self.performWindowMiniaturize = performWindowMiniaturize
    self.performWindowZoom = performWindowZoom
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
    observeMainWindowVisibility()
  }

  /// Replaces the minimize/restore observers with a fresh pair scoped to the
  /// controller's current main window. Without a live window nothing is
  /// registered (never `object: nil`, which would listen to every window).
  private func observeMainWindowVisibility() {
    removeVisibilityObservers()
    guard let window = controller.mainWindow else { return }
    let center = NotificationCenter.default
    let names: [Notification.Name] = [
      NSWindow.didMiniaturizeNotification,
      NSWindow.didDeminiaturizeNotification,
    ]
    for name in names {
      let observer = center.addObserver(
        forName: name,
        object: window,
        queue: nil
      ) { [weak self] _ in
        self?.publishMainWindowVisibility()
      }
      visibilityObservers.append(observer)
    }
  }

  private func removeVisibilityObservers() {
    let center = NotificationCenter.default
    for observer in visibilityObservers {
      center.removeObserver(observer)
    }
    visibilityObservers.removeAll()
  }

  /// Reports the current main-window visibility to Dart when it changed.
  ///
  /// Safe to call from any thread: AppKit state is read on the main thread.
  /// Nothing is sent before Dart's first `mainWindowVisible` query, and the
  /// same visibility is never pushed twice in a row.
  func publishMainWindowVisibility() {
    if Thread.isMainThread {
      sendVisibilityIfChanged()
    } else {
      DispatchQueue.main.async { [weak self] in
        self?.sendVisibilityIfChanged()
      }
    }
  }

  private func sendVisibilityIfChanged() {
    guard hasDartClient else { return }
    let visible = controller.isMainWindowVisible
    guard visible != lastReportedVisibility else { return }
    lastReportedVisibility = visible
    channel?.invokeMethod(
      Self.visibilityChangedEvent,
      arguments: ["visible": visible]
    )
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    // AppKit work must stay on the main thread; platform channel handlers
    // normally already run there.
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in
        self?.handle(call, result: result)
      }
      return
    }

    switch call.method {
    case Self.applyMethod:
      // A malformed payload is ignored as a whole: the previous cache and the
      // window visibility survive, and Dart treats the call as best effort.
      guard
        let arguments = call.arguments as? [String: Any],
        let silentStart = arguments["silentStart"] as? Bool,
        let hideOnClose = arguments["hideOnClose"] as? Bool
      else {
        result(nil)
        return
      }
      let initial = arguments["initial"] as? Bool ?? false
      controller.apply(
        silentStart: silentStart,
        hideOnClose: hideOnClose,
        initial: initial
      )
      result(nil)
    case Self.mainWindowVisibleMethod:
      let visible = controller.isMainWindowVisible
      // The first query arms pushes and establishes the dedupe baseline; the
      // reply itself is not also echoed as a push.
      hasDartClient = true
      lastReportedVisibility = visible
      result(["visible": visible])
    case Self.startWindowDragMethod:
      guard let window = controller.mainWindow,
            let event = currentEventProvider()
      else {
        result(false)
        return
      }
      performWindowDrag(window, event)
      result(true)
    case Self.titlebarDoubleClickMethod:
      guard let window = controller.mainWindow else {
        result(false)
        return
      }
      let preference = doubleClickDefaults.string(
        forKey: Self.doubleClickActionDefaultsKey
      )
      switch WindowPreferencePolicy.titlebarDoubleClickAction(for: preference) {
      case .none:
        result(false)
      case .minimize:
        performWindowMiniaturize(window)
        result(true)
      case .zoom:
        performWindowZoom(window)
        result(true)
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}
