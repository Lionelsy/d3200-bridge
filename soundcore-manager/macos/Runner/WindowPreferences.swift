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

/// Pure decision layer so RunnerTests can cover every branch without a real
/// window, a real close click, or a real app termination.
enum WindowPreferencePolicy {
  static func closeAction(for preferences: WindowPreferences) -> WindowCloseAction {
    preferences.hideOnClose ? .hide : .quit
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

  /// Accessory apps do not activate on their own.
  static func orderFront(_ window: NSWindow) {
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }
}

/// `soundcore/window` channel. See `lib/platform/window_preferences_service.dart`
/// for the Dart contract:
/// `applyWindowPreferences {silentStart, hideOnClose, initial}` → nil.
final class WindowPreferencesChannel {
  static let channelName = "soundcore/window"
  static let applyMethod = "applyWindowPreferences"

  private let controller: WindowPreferencesController
  /// Retains the Flutter channel; the messenger only keeps the handler.
  private var channel: FlutterMethodChannel?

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

  init(controller: WindowPreferencesController) {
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
    // AppKit work must stay on the main thread; platform channel handlers
    // normally already run there.
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in
        self?.handle(call, result: result)
      }
      return
    }

    guard call.method == Self.applyMethod else {
      result(FlutterMethodNotImplemented)
      return
    }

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
  }
}
