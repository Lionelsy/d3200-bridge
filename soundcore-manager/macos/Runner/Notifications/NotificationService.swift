import AppKit
import FlutterMacOS

/// The five in-app alert kinds. The raw values are the wire vocabulary shared
/// with `lib/platform/system_notification.dart`; kind 5 may never be reused for
/// a different meaning. New kinds may only be appended after it.
enum AppAlertKind: Int {
  case recordingDisconnected = 1
  case lowBattery
  case bridgeUnhealthy
  case transcriptionDone
  case inputGuardPaused = 5

  /// Parses the Dart enum name. An unknown name is rejected rather than
  /// mapped to a default, so a future kind cannot be silently mislabelled.
  init?(wireName: String) {
    switch wireName {
    case "recordingDisconnected":
      self = .recordingDisconnected
    case "lowBattery":
      self = .lowBattery
    case "bridgeUnhealthy":
      self = .bridgeUnhealthy
    case "transcriptionDone":
      self = .transcriptionDone
    case "inputGuardPaused":
      self = .inputGuardPaused
    default:
      return nil
    }
  }
}

/// One alert as the menu-bar presenter renders it.
struct AppAlertEvent: Identifiable, Equatable {
  let id: UUID
  let kind: AppAlertKind
  let date: Date
  let title: String
  let body: String
}

/// Presentation backend. Returns whether the alert was actually visible; an
/// undelivered alert still counts for the unread badge and the recent list.
protocol NotificationDelivering {
  func deliver(_ event: AppAlertEvent) -> Bool
}

/// In-app presentation: the event reaching the unread counter and the recent
/// list *is* the presentation, because the menu-bar popover renders both. There
/// is no window and no system notification centre — the sandboxed, ad-hoc
/// signed app cannot use the latter at all.
final class InAppAlertDelivery: NotificationDelivering {
  func deliver(_ event: AppAlertEvent) -> Bool {
    true
  }
}

/// One parsed `send` request.
struct SystemNotificationMessage {
  /// Scalar limits shared with the Dart side.
  static let maximumTitleScalars = 120
  static let maximumBodyScalars = 500

  let kind: AppAlertKind
  let title: String
  let body: String

  /// Parses and validates the channel arguments. A missing field, a wrong
  /// type, an unknown kind, or whitespace-only copy yields `nil`; overlong
  /// copy is truncated by Unicode scalars, never by UTF-16 units.
  init?(arguments: Any?) {
    guard
      let dictionary = arguments as? [String: Any],
      let rawKind = dictionary["kind"] as? String,
      let kind = AppAlertKind(wireName: rawKind),
      let rawTitle = dictionary["title"] as? String,
      let rawBody = dictionary["body"] as? String
    else {
      return nil
    }
    guard
      !rawTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      !rawBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
      return nil
    }
    self.kind = kind
    self.title = Self.truncated(rawTitle, limit: Self.maximumTitleScalars)
    self.body = Self.truncated(rawBody, limit: Self.maximumBodyScalars)
  }

  private static func truncated(_ value: String, limit: Int) -> String {
    let scalars = value.unicodeScalars
    guard scalars.count > limit else { return value }
    var view = String.UnicodeScalarView()
    view.append(contentsOf: scalars.prefix(limit))
    return String(view)
  }
}

/// Two-second minimum between alert sounds, measured on the monotonic clock so
/// a wall-clock change can neither stack nor mute alerts.
enum NotificationSoundGate {
  static func shouldPlay(
    enabled: Bool,
    lastPlayedAt: TimeInterval?,
    now: TimeInterval,
    minimumInterval: TimeInterval = 2
  ) -> Bool {
    guard enabled else { return false }
    guard let lastPlayedAt else { return true }
    return now - lastPlayedAt >= minimumInterval
  }
}

/// Alert state for the menu-bar presenter: unread count, the recent list and
/// the alert sound.
///
/// The state is deliberately memory-only — no file, no `UserDefaults` — so a
/// relaunch starts from zero. Construction has no side effects: no window, no
/// sound, no screen access. `onDidChange` is a single slot owned by the
/// presenter; the service never uses it internally.
@MainActor
final class NotificationService {
  /// The process-wide service. Every dependency is injected so tests never
  /// touch this instance.
  static let shared = NotificationService(
    delivery: InAppAlertDelivery(),
    now: { ProcessInfo.processInfo.systemUptime },
    makeID: { UUID() },
    playSound: { NotificationService.playSystemSound() }
  )

  /// The recent list is capped; the unread counter keeps growing until
  /// `markAllRead()`.
  static let maximumRecent = 20

  private let delivery: NotificationDelivering
  private let now: () -> TimeInterval
  private let makeID: () -> UUID
  private let playSound: @MainActor () -> Void

  private(set) var unreadCount = 0
  private(set) var recent: [AppAlertEvent] = []

  /// Called on the main actor after every accepted alert and after a
  /// non-zero unread badge is cleared. Single slot by contract.
  var onDidChange: (() -> Void)?

  /// Whether an alert may play the built-in sound. Only the channel changes
  /// this; muting never affects counting or the change callback.
  var soundEnabled = true

  private var lastSoundAt: TimeInterval?

  init(
    delivery: NotificationDelivering,
    now: @escaping () -> TimeInterval,
    makeID: @escaping () -> UUID,
    playSound: @escaping @MainActor () -> Void
  ) {
    self.delivery = delivery
    self.now = now
    self.makeID = makeID
    self.playSound = playSound
  }

  /// Records one alert and presents it.
  ///
  /// The counters are updated before delivery, so a backend that reports
  /// "not presented" still leaves the alert in the recent list. The sound is
  /// played at most once per two seconds; `unreadCount` and `onDidChange` are
  /// unaffected by muting.
  @discardableResult
  func present(_ message: SystemNotificationMessage) -> Bool {
    let event = AppAlertEvent(
      id: makeID(),
      kind: message.kind,
      date: Date(),
      title: message.title,
      body: message.body
    )
    recent.insert(event, at: 0)
    if recent.count > Self.maximumRecent {
      recent.removeLast(recent.count - Self.maximumRecent)
    }
    unreadCount += 1

    let delivered = delivery.deliver(event)

    let now = self.now()
    if NotificationSoundGate.shouldPlay(
      enabled: soundEnabled,
      lastPlayedAt: lastSoundAt,
      now: now
    ) {
      lastSoundAt = now
      playSound()
    }

    onDidChange?()
    return delivered
  }

  /// Clears the unread badge, keeping the recent list so the popover does not
  /// go empty the moment it opens.
  func markAllRead() {
    guard unreadCount != 0 else { return }
    unreadCount = 0
    onDidChange?()
  }

  /// Built-in alert sound; no bundled audio asset.
  static func playSystemSound() {
    if let sound = NSSound(named: "Glass") {
      sound.play()
      return
    }
    if let fallback = NSSound(named: "Submarine") {
      fallback.play()
      return
    }
    NSSound.beep()
  }
}

/// Outcome of one channel call, computed on the main actor and replied with on
/// the main thread.
enum NotificationChannelOutcome {
  case success(Any?)
  case badArguments(String)
  case notImplemented
}

/// `soundcore/notifications` channel.
///
/// Non-isolated so the non-isolated `MainFlutterWindow.awakeFromNib` can hold
/// it; every call hops to the main actor with `Task { @MainActor in … }`.
final class SystemNotificationChannel {
  static let channelName = "soundcore/notifications"

  private var channel: FlutterMethodChannel?

  /// Installs the handler and keeps the channel instance alive: the messenger
  /// only retains the handler, not the channel object.
  func install(messenger: FlutterBinaryMessenger) {
    let methodChannel = FlutterMethodChannel(
      name: Self.channelName,
      binaryMessenger: messenger
    )
    methodChannel.setMethodCallHandler { call, result in
      // macOS 12 has no MainActor.assumeIsolated; a task hop is the portable
      // way to reach the main actor from this callback.
      Task { @MainActor in
        let outcome = SystemNotificationChannel.dispatch(
          service: NotificationService.shared,
          method: call.method,
          arguments: call.arguments
        )
        switch outcome {
        case let .success(value):
          result(value)
        case .notImplemented:
          result(FlutterMethodNotImplemented)
        case let .badArguments(message):
          result(
            FlutterError(code: "bad_args", message: message, details: nil)
          )
        }
      }
    }
    channel = methodChannel
  }

  /// Pure dispatch used by the handler and by the unit tests.
  @MainActor
  static func dispatch(
    service: NotificationService,
    method: String,
    arguments: Any?
  ) -> NotificationChannelOutcome {
    switch method {
    case "send":
      guard let message = SystemNotificationMessage(arguments: arguments)
      else {
        return .badArguments("send requires a kind, a title and a body")
      }
      return .success(service.present(message))
    case "setSoundEnabled":
      guard
        let dictionary = arguments as? [String: Any],
        let enabled = dictionary["enabled"] as? Bool
      else {
        return .badArguments("setSoundEnabled requires a boolean enabled")
      }
      service.soundEnabled = enabled
      return .success(true)
    default:
      return .notImplemented
    }
  }
}
