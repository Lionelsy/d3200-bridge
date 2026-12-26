import Cocoa
import Combine
import SwiftUI

/// Layout constants pinned by the native `MenuBarLayoutTests`.
///
/// The panel is 300 pt wide and its height follows the hosting view's fitting
/// size, clamped to 120–360. The content is one status header (52 pt minimum),
/// one equal-height action row per command (34 pt, 2 pt apart), a permanent
/// sound-field chip row, a permanent default-input row and an optional recent
/// alerts block (16 pt caption + 38 pt per alert) between two 11 pt rules.
enum MenuBarPopoverMetrics {
  /// Menu-like panel: narrow, one row per action, a compact alerts block.
  static let width: CGFloat = 300
  static let minHeight: CGFloat = 120
  static let maxHeight: CGFloat = 360
  /// Two-line status block (title + state). The padding inside the block makes
  /// this the minimum height, so a wrapped value cannot clip the state line.
  static let headerHeight: CGFloat = 52
  /// Every action row is the same height; there is no primary/secondary
  /// button hierarchy. The list stays scannable like a native menu.
  static let rowHeight: CGFloat = 34
  /// Vertical gap between the rows of one group.
  static let rowGap: CGFloat = 2
  /// The 「最近提醒」 caption strip above the alert rows.
  static let alertCaptionHeight: CGFloat = 16
  /// One recent alert: time column plus a two-line title/body block.
  static let alertRowHeight: CGFloat = 38
  /// The panel shows the newest alerts only; the service keeps more.
  static let maxRecentAlerts = 5
  static let horizontalPadding: CGFloat = 10
  static let verticalPadding: CGFloat = 8
  /// Shared inset from the panel padding to the header and action-row content,
  /// so titles start at 18 pt and trailing controls end at 282 pt on every
  /// line (300 − 10 panel − 8 inset).
  static let rowInset: CGFloat = 8
  static let separatorHeight: CGFloat = 1
  /// Gap between the "更多…" row and the top edge of the popped-up menu.
  static let menuAnchorGap: CGFloat = 4
}

/// One scanned device as the popover renders it. Mirrors the frozen
/// `devices[]` entries of the menu bar snapshot (`id/name/rssi/boundAdvertised`)
/// and is capped at eight by `MenuBarPopoverContext`.
struct MenuBarPopoverDevice: Equatable, Identifiable {
  static let maxCount = 8

  var id: String
  var name: String
  var rssi: Int
  var boundAdvertised: Bool
}

/// One popover command. Raw values are deliberately absent: the controller
/// forwards the case and `MenuBarController.handlePopoverAction` maps it to the
/// existing menu bar channel method names. No new channel method is added.
///
/// `.setAudioProfile` carries one of the four frozen sound-field ids and
/// reuses the existing `setAudioProfile` channel method. `.fixDefaultInput` is
/// the one native-only case: it calls the HAL probe and the System Settings
/// deep link directly, never `soundcore/menubar`.
enum MenuBarPopoverAction: Equatable {
  case startRecording
  case pauseRecording
  case resumeRecording
  case stopRecording
  case startScan
  case stopScan
  case connectBoundDevice
  case setAudioProfile(String)
  case fixDefaultInput
}

/// The visual state classes shared by the status row and transport (technical
/// spec §2.5). The priority order is implemented once in
/// `MenuBarPopoverContext.presentationState`.
enum MenuBarPopoverPresentationState: Equatable {
  case disconnectedUnbound
  case disconnectedBound(name: String)
  case scanning
  case connecting(name: String?)
  case connectedIdle
  case recording
  case paused
  case takeUnknown
  case saving
}

/// Status-dot class derived only from `presentationState`, so the view cannot
/// re-implement the priority order (technical spec §2.5).
enum MenuBarPopoverStatusDot: Equatable {
  case record
  case warning
  case accent
  case muted
}

/// One ordered transport row as the popover renders it. `transportRowIDs`
/// owns the order; the view only maps each ID to its row spec. This is a read
/// contract inside the native view model: it adds no key to the frozen 25-key
/// snapshot, no stored field and no channel method.
enum MenuBarTransportRowID: Equatable {
  /// Disabled spinner while another operation owns the session.
  case wait
  case stopScan
  case stopRecording
  /// Offline take: the row reports the unknown state and does nothing.
  case takeStateUnknown
  /// A parked start: stop only cancels it.
  case cancelQueuedStart
  case startRecording
  /// Primary "连接 <name>" for a bound device that is not connected.
  case connectBoundDevice
  case scan
  case pauseRecording
  case resumeRecording
  /// Secondary "连接设备": paused-offline resume fallback and the offline
  /// take-unknown fallback.
  case connectDevice
}

/// The two frozen state labels have exactly one owner in the native source
/// set (technical spec §2.5); `AppDelegate` compares against these constants
/// instead of duplicating the literals. The transition helpers also consult
/// the previous table so a snapshot and a localization push crossing in
/// flight never misclassify the state.
enum MenuBarFrozenLabels {
  static let connecting = "正在连接…"
  static let takeStateUnknown = "录音状态待确认"

  static func isConnecting(
    _ stateLabel: String,
    current: MenuBarStrings,
    previous: MenuBarStrings
  ) -> Bool {
    stateLabel == current.stateConnecting
      || stateLabel == previous.stateConnecting
  }

  static func isTakeStateUnknown(
    _ stateLabel: String,
    current: MenuBarStrings,
    previous: MenuBarStrings
  ) -> Bool {
    stateLabel == current.stateTakeUnknown
      || stateLabel == previous.stateTakeUnknown
  }
}

/// One sound-field chip: the frozen id the command sends and its short label.
struct MenuBarProfileOption: Equatable {
  let id: String
  let title: String
}

/// The four sound-field modes in the order the chips and the legacy menu show
/// them. Both surfaces render this one list, so their ids, titles and order
/// cannot drift apart. The bypass mode stays last.
enum MenuBarProfileOptions {
  static var all: [MenuBarProfileOption] {
    let strings = MenuBarStrings.current
    return [
      MenuBarProfileOption(id: "far", title: strings.profileFar),
      MenuBarProfileOption(id: "shirt", title: strings.profileShirt),
      MenuBarProfileOption(id: "close", title: strings.profileClose),
      MenuBarProfileOption(id: "off", title: strings.profileOff),
    ]
  }

  /// The id a chip may highlight, or `nil` when the snapshot carries no known
  /// mode. An unknown or padded id highlights nothing instead of guessing.
  static func selectedID(_ id: String) -> String? {
    all.first { $0.id == id }?.id
  }
}

/// The default-input row's three-state model, derived from the HAL probe.
///
/// The row is permanent, so the value is a fail-closed mapping instead of a
/// suppressible warning: only an explicit `false` offers the switch action,
/// and an unreadable default (`nil`) never claims the microphone is already
/// the default. It is native-local and adds no snapshot key.
enum MenuBarDefaultInputState: Equatable {
  case isDefault
  case notDefault
  case unknown

  static func from(isDefault: Bool?) -> MenuBarDefaultInputState {
    guard let isDefault else { return .unknown }
    return isDefault ? .isDefault : .notDefault
  }

  var title: String {
    let strings = MenuBarStrings.current
    return self == .notDefault ? strings.setDefaultInput : strings.defaultInput
  }

  var detail: String {
    let strings = MenuBarStrings.current
    switch self {
    case .isDefault:
      return strings.defaultInputIsDefault
    case .notDefault:
      return strings.defaultInputNotDefault
    case .unknown:
      return strings.defaultInputUnknown
    }
  }

  /// Only a known different default is actionable; the switch itself falls
  /// back to the Sound settings pane when the HAL write is refused.
  var needsAction: Bool {
    self == .notDefault
  }

  var symbolName: String {
    switch self {
    case .isDefault:
      return "mic.fill"
    case .notDefault:
      return "mic.slash"
    case .unknown:
      return "questionmark.circle"
    }
  }
}

/// One recent alert as the popover renders it: the time, the title and the
/// body are already formatted plain values. The view never names the service
/// or the event type that produced them.
struct MenuBarAlertPresentation: Identifiable, Equatable {
  let id: UUID
  let timeText: String
  let title: String
  let body: String
}

/// The fields that can change section visibility or the popover height.
/// Battery, profile, default-input text, alert copy and `can*` updates only
/// refresh rendered values and must not trigger a re-measure (technical spec
/// §2.6).
struct MenuBarPopoverLayoutKey: Equatable {
  var connected: Bool
  var bound: Bool
  var scanning: Bool
  var busy: Bool
  var recording: Bool
  var paused: Bool
  var takeStateUnknown: Bool
  var hasStatus: Bool
  /// The normalized error text, not just its presence: growing from one line
  /// to four while the banner is already visible must re-measure the popover
  /// (technical spec §2.6).
  var errorText: String
  /// Only the number of visible alerts changes the height; their copy is
  /// clipped to fixed rows and must not re-measure.
  var alertCount: Int
  var deviceCount: Int
  var hasBoundCandidate: Bool
}

/// Full value-type mirror of the frozen 25-key menu bar snapshot plus the four
/// device keys (technical spec §2.4/§2.5). `takeStateUnknown` is derived from
/// `stateLabel`; it is never carried over the channel.
///
/// `defaultInputState` and `recentAlerts` are the only native-local fields:
/// the HAL probe and the in-app alert service supply them. They add no key to
/// the 25-key payload and no channel method.
struct MenuBarPopoverContext: Equatable {
  var connected: Bool
  var bound: Bool
  var scanning: Bool
  var busy: Bool
  var recording: Bool
  var paused: Bool
  var deviceName: String?
  var micBattery: Int?
  var boxBattery: Int?
  var micCharging: Bool
  var boxCharging: Bool
  var audioProfile: String
  var stateLabel: String
  var status: String?
  var error: String?
  /// Capped at `MenuBarPopoverDevice.maxCount`, order preserved.
  private(set) var devices: [MenuBarPopoverDevice]
  var canStart: Bool
  var canPause: Bool
  var canResume: Bool
  var canStop: Bool
  var canDisconnect: Bool
  var canBind: Bool
  var canUnbind: Bool
  var canScan: Bool
  var canStopScan: Bool
  /// Native-local default-input state; the row renders in every state.
  var defaultInputState: MenuBarDefaultInputState
  /// Native-local recent alerts, newest first, capped at
  /// `MenuBarPopoverMetrics.maxRecentAlerts` by the initializer.
  var recentAlerts: [MenuBarAlertPresentation]

  init(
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
    stateLabel: String = "",
    status: String? = nil,
    error: String? = nil,
    devices: [MenuBarPopoverDevice] = [],
    canStart: Bool = false,
    canPause: Bool = false,
    canResume: Bool = false,
    canStop: Bool = false,
    canDisconnect: Bool = false,
    canBind: Bool = false,
    canUnbind: Bool = false,
    canScan: Bool = false,
    canStopScan: Bool = false,
    defaultInputState: MenuBarDefaultInputState = .unknown,
    recentAlerts: [MenuBarAlertPresentation] = []
  ) {
    self.connected = connected
    self.bound = bound
    self.scanning = scanning
    self.busy = busy
    self.recording = recording
    self.paused = paused
    self.deviceName = deviceName
    self.micBattery = micBattery
    self.boxBattery = boxBattery
    self.micCharging = micCharging
    self.boxCharging = boxCharging
    self.audioProfile = audioProfile
    self.stateLabel = stateLabel
    self.status = status
    self.error = error
    self.devices = Array(devices.prefix(MenuBarPopoverDevice.maxCount))
    self.canStart = canStart
    self.canPause = canPause
    self.canResume = canResume
    self.canStop = canStop
    self.canDisconnect = canDisconnect
    self.canBind = canBind
    self.canUnbind = canUnbind
    self.canScan = canScan
    self.canStopScan = canStopScan
    self.defaultInputState = defaultInputState
    self.recentAlerts = Array(
      recentAlerts.prefix(MenuBarPopoverMetrics.maxRecentAlerts)
    )
  }

  /// Shown until the first `updateSnapshot` arrives. The empty `stateLabel`
  /// falls back to the active table's disconnected copy.
  static let preSnapshot = MenuBarPopoverContext()

  // MARK: - State model (technical spec §2.5)

  /// Comparisons use `MenuBarFrozenLabels` with the current and previous
  /// tables so the transition window stays stable (technical spec §2.5).
  var isConnecting: Bool {
    MenuBarFrozenLabels.isConnecting(stateLabel, current: MenuBarStrings.current, previous: MenuBarStrings.previous)
  }

  /// Same for the frozen unknown-take label (technical spec §2.5).
  /// `takeStateUnknown` below is its snapshot-facing alias.
  var isTakeStateUnknown: Bool {
    MenuBarFrozenLabels.isTakeStateUnknown(stateLabel, current: MenuBarStrings.current, previous: MenuBarStrings.previous)
  }

  /// Derived field of the contract; never stored or sent over the channel.
  var takeStateUnknown: Bool { isTakeStateUnknown }

  /// A start parked behind the previous take's save (Dart `startQueued`).
  ///
  /// The frozen 25-key contract carries no `startQueued`, so it is derived
  /// from the capability it does expose: Dart `canStop` includes `startQueued`,
  /// while `recording`/`paused`/`takeStateUnknown` each still own their row.
  /// A stop-capable context with no visible take is therefore exactly a queued
  /// start.
  var isStartQueued: Bool {
    connected && canStop && !recording && !paused && !isTakeStateUnknown
  }

  /// Priority per technical spec §2.5 and Dart `MenuBarSnapshot._stateLabel`:
  /// recording > paused > connecting > scanning > takeUnknown > connected
  /// (> saving while busy) > bound offline > disconnected.
  var presentationState: MenuBarPopoverPresentationState {
    if recording { return .recording }
    if paused { return .paused }
    if isConnecting { return .connecting(name: deviceName) }
    if scanning { return .scanning }
    if isTakeStateUnknown { return .takeUnknown }
    if connected { return busy ? .saving : .connectedIdle }
    if bound { return .disconnectedBound(name: deviceName ?? "") }
    return .disconnectedUnbound
  }

  /// Candidate rule shared with the legacy menu (`connectAllowed`).
  var connectAllowed: Bool { !busy && !recording }

  func canConnect(_ candidate: MenuBarPopoverDevice) -> Bool {
    connectAllowed && (!paused || candidate.boundAdvertised)
  }

  /// Spec §2.5 / legacy `connectAllowed`: the offline fallback stays enabled
  /// whenever a connect command is not already in flight. `hasBoundCandidate`
  /// is a display dedup handled by `showsOfflineConnect`, not a capability.
  var canConnectBoundDevice: Bool {
    bound && !connected && !recording && !busy
  }

  /// Legacy `hasBoundCandidate`: a bound device that is advertising already
  /// has a candidate row, so the extra offline "连接 <name>" entry is hidden.
  var hasBoundCandidate: Bool {
    devices.contains { $0.boundAdvertised }
  }

  var showsOfflineConnect: Bool {
    bound && !connected && !hasBoundCandidate
  }

  /// Single source for the dot colour. Deriving it from `presentationState`
  /// makes scanning outrank a stale take-unknown label, as the spec requires.
  var statusDot: MenuBarPopoverStatusDot {
    switch presentationState {
    case .recording:
      return .record
    case .takeUnknown:
      return .warning
    case .connecting:
      return .accent
    case .paused, .scanning, .connectedIdle, .saving,
         .disconnectedBound, .disconnectedUnbound:
      return .muted
    }
  }

  /// Single source for the popover's transport row order.
  ///
  /// Primary row priority (stop first): busy → scanning → recording/paused →
  /// takeUnknown (connected stops, offline reports the unknown state) → queued
  /// start → connected starts → bound offline connect → scan. The secondary
  /// row follows only while recording (暂停), paused (继续/连接设备) or offline
  /// take-unknown with a bound device (连接设备); an offline paused context
  /// still renders the row even when `canConnectBoundDevice` is false.
  var transportRowIDs: [MenuBarTransportRowID] {
    var rows: [MenuBarTransportRowID] = []
    if busy {
      rows.append(.wait)
    } else if scanning {
      rows.append(.stopScan)
    } else if recording || paused {
      rows.append(.stopRecording)
    } else if isTakeStateUnknown {
      rows.append(connected ? .stopRecording : .takeStateUnknown)
    } else if isStartQueued {
      rows.append(.cancelQueuedStart)
    } else if connected {
      rows.append(.startRecording)
    } else if canConnectBoundDevice {
      rows.append(.connectBoundDevice)
    } else {
      rows.append(.scan)
    }

    if recording {
      rows.append(.pauseRecording)
    } else if paused {
      rows.append(connected ? .resumeRecording : .connectDevice)
    } else if isTakeStateUnknown, !connected, canConnectBoundDevice {
      rows.append(.connectDevice)
    }
    return rows
  }

  /// Only these fields change a section's visibility or the popover height.
  var layoutKey: MenuBarPopoverLayoutKey {
    MenuBarPopoverLayoutKey(
      connected: connected,
      bound: bound,
      scanning: scanning,
      busy: busy,
      recording: recording,
      paused: paused,
      takeStateUnknown: isTakeStateUnknown,
      hasStatus: displayStatus != nil,
      errorText: error?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
      alertCount: recentAlerts.count,
      deviceCount: devices.count,
      hasBoundCandidate: hasBoundCandidate
    )
  }

  // MARK: - Display text (technical spec §2.4, visual spec §7.3/§7.4)

  var deviceTitle: String {
    let name = deviceName?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return name.isEmpty ? "soundcore Work" : name
  }

  var displayStateLabel: String {
    let label = stateLabel.trimmingCharacters(in: .whitespacesAndNewlines)
    return label.isEmpty ? MenuBarStrings.current.stateDisconnected : label
  }

  /// Separators the snapshot puts right after `stateLabel` when the second
  /// line continues it ("已暂停，设备仍保留本次录音").
  private static let statusSeparators: Set<Character> = [
    "，", ",", "、", "：", ":", "·", ";",
  ]

  /// The second state line; hidden when empty, identical to the first line, or
  /// only a prefix re-statement of it. The snapshot composes 已暂停 and the
  /// queued-start line as "state，detail", so stripping the repeated state
  /// keeps the header one line tall instead of rendering it twice.
  var displayStatus: String? {
    let detail = status?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !detail.isEmpty, detail != displayStateLabel else { return nil }
    var base = displayStateLabel
    if base.hasSuffix("…") {
      base.removeLast()
    }
    guard !base.isEmpty, detail.hasPrefix(base) else { return detail }
    let rest = detail.dropFirst(base.count)
    guard let next = rest.first else { return nil }
    guard next.isWhitespace || Self.statusSeparators.contains(next) else {
      return detail
    }
    let stripped = rest.drop(while: {
      $0.isWhitespace || Self.statusSeparators.contains($0)
    })
    return stripped.isEmpty ? nil : String(stripped)
  }

  /// Unknown while connected reads the localized reading label; unknown while
  /// offline reads —. A cached last-known value stays visible offline.
  var micBatteryText: String {
    let strings = MenuBarStrings.current
    if let micBattery {
      return "\(micBattery)%" + (micCharging ? strings.batteryChargingShort : "")
    }
    return connected ? strings.batteryReading : "—"
  }

  /// The whole box segment is hidden when the box battery is unknown; it never
  /// renders — (kept asymmetric on purpose so the box row stays optional).
  var boxBatteryText: String? {
    let strings = MenuBarStrings.current
    guard let boxBattery else { return nil }
    return "\(boxBattery)%" + (boxCharging ? strings.batteryChargingShort : "")
  }

  var deviceRowText: String {
    let strings = MenuBarStrings.current
    guard connected else { return strings.stateDisconnected }
    var parts = [
      strings.stateConnected,
      strings.micBatteryShort.replacingOccurrences(of: "{value}", with: micBatteryText),
    ]
    if let boxBatteryText {
      parts.append(strings.boxBatteryShort.replacingOccurrences(of: "{value}", with: boxBatteryText))
    }
    return parts.joined(separator: " · ")
  }

  /// Combined Device/State label (technical spec §2.10): the battery segment
  /// is omitted when unknown instead of reading the reading label or —. The
  /// box battery is announced at the same granularity; its visible segment
  /// stays in the battery tooltip because the 300 pt header cannot fit two
  /// percentages.
  var accessibilityLabel: String {
    let strings = MenuBarStrings.current
    var parts = [
      strings.axDevice.replacingOccurrences(of: "{name}", with: deviceTitle),
      displayStateLabel,
    ]
    if let status = displayStatus {
      parts.append(status)
    }
    if let micBattery {
      parts.append(strings.micBatteryShort.replacingOccurrences(of: "{value}", with: "\(micBattery)%"))
    }
    if let boxBattery {
      parts.append(strings.boxBatteryShort.replacingOccurrences(of: "{value}", with: "\(boxBattery)%"))
    }
    return parts.joined(separator: strings.axListSeparator)
  }
}

/// Holds the live AppKit view behind the SwiftUI footer button. A SwiftUI
/// `Button` has no AppKit view of its own, so the representable below
/// publishes the backing `NSView`; `NSMenu.popUp` anchors to that view.
final class MenuBarMenuAnchor {
  weak var view: NSView?
}

/// The anchor only supplies a coordinate space for `NSMenu.popUp`; it must
/// never swallow the click that opens the menu.
///
/// The view is flipped so it shares the SwiftUI row's top-left origin: the
/// footer places the menu at `bounds.maxY + menuAnchorGap`, which in the
/// default bottom-left space would be *above* the row and let the menu cover
/// 「更多…」 and 「打开工作台」. In the flipped space `maxY` is the row's bottom
/// edge, so the menu opens just below it.
private final class MenuBarMenuAnchorNSView: NSView {
  override var isFlipped: Bool { true }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct MenuBarMenuAnchorView: NSViewRepresentable {
  let anchor: MenuBarMenuAnchor

  func makeNSView(context: Context) -> NSView {
    let view = MenuBarMenuAnchorNSView(frame: .zero)
    anchor.view = view
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    anchor.view = nsView
  }
}

/// Observable bridge so `update(context:)` can replace the SwiftUI state
/// without rebuilding the hosting controller. `ObservableObject`/`@Published`
/// drive the model; newer observation macros are not used.
final class MenuBarPopoverModel: ObservableObject {
  @Published var context: MenuBarPopoverContext
  /// The active copy table the view renders. A localization push republishes
  /// it so every row re-reads the new titles.
  @Published var strings: MenuBarStrings

  init(
    context: MenuBarPopoverContext,
    strings: MenuBarStrings = MenuBarStrings.current
  ) {
    self.context = context
    self.strings = strings
  }
}

/// Owns the NSPopover shell: anchoring, transient dismissal, ESC, the local
/// event monitor and the status-item highlight. This type never talks to
/// Flutter, BLE or the bridge; it only receives a value-type context and
/// forwards typed actions.
final class MenuBarPopoverController: NSObject, NSPopoverDelegate {
  /// Only mouse-down is watched; the event is always passed through so a
  /// dismissing click still reaches its target.
  static let monitoredEventMask: NSEvent.EventTypeMask = [
    .leftMouseDown, .rightMouseDown,
  ]
  /// A transient close and the status-item mouse-up can arrive for the same
  /// click; reopening inside this window would make the popover flicker.
  static let reopenSuppressionInterval: TimeInterval = 0.2

  var onShowWindow: (() -> Void)?
  var onShowAllCommands: ((NSView) -> Void)?
  /// Typed popover commands. The controller never invokes the channel itself.
  var onAction: ((MenuBarPopoverAction) -> Void)?
  /// Called once on the show path before the first frame. The menu-bar owner
  /// marks the in-app alerts read there.
  var onWillShow: (() -> Void)?

  /// Exposed to the native tests via `@testable`; the shell still owns every
  /// mutation.
  let popover: NSPopover
  private let model: MenuBarPopoverModel
  private var localEventMonitor: Any?
  /// The view the popover is positioned against: the status item button in
  /// production, an ordinary host-window button in the native tests.
  private weak var anchorView: NSView?
  private var lastContext = MenuBarPopoverContext.preSnapshot
  private var lastLayoutKey = MenuBarPopoverContext.preSnapshot.layoutKey
  /// The newest context received while the popover was closed. It is replayed
  /// on the show path, so a closed panel costs no SwiftUI update.
  private var pendingContext: MenuBarPopoverContext?
  /// Set by a localization push while the popover is closed; the staged
  /// context is applied with `force` and re-measured when the panel opens.
  private var pendingForce = false
  /// True between `popoverWillShow` and `popoverDidShow`. Updates that land in
  /// that window are applied instead of staged.
  private var isAboutToShow = false
#if DEBUG
  /// Native-test counters for the force-apply / measurement seams.
  private var forceApplyCount = 0
  private var layoutMeasureCount = 0
#endif
  /// Monotonic `ProcessInfo.systemUptime` of the last close. Wall-clock time
  /// must not decide the reopen window: an NTP or manual clock jump could
  /// otherwise disable the status-item click.
  private(set) var lastCloseUptime: TimeInterval?
  /// True while `NSMenu.popUp` runs its nested tracking loop. The local event
  /// monitor and `.transient` must ignore menu clicks so the popover stays
  /// open after a command is chosen or the menu is dismissed.
  private(set) var isMenuTracking = false
#if DEBUG
  /// Native tests run without a status-item window. The legacy-menu path must
  /// still run its real showMenu guard/tracking code instead of XCTSkip.
  /// Never compiled into Release.
  var allowsHeadlessMenuForTesting = false
#endif

  private lazy var hostingController: PopoverHostingController = {
    let root = MenuBarPopoverView(
      model: model,
      onAction: { [weak self] action in self?.dispatch(action) },
      onShowWindow: { [weak self] in self?.onShowWindow?() },
      onShowAllCommands: { [weak self] anchor in
        self?.onShowAllCommands?(anchor)
      },
      onClose: { [weak self] in self?.close(animated: true) },
      onLayoutChange: { [weak self] in self?.updateContentSizeDeferred() }
    )
    let controller = PopoverHostingController(rootView: root)
    controller.popover = popover
    return controller
  }()

  override init() {
    model = MenuBarPopoverModel(context: .preSnapshot)
    popover = NSPopover()
    super.init()

    popover.contentViewController = hostingController
    popover.contentSize = NSSize(
      width: MenuBarPopoverMetrics.width,
      height: MenuBarPopoverMetrics.minHeight
    )
    popover.behavior = .transient
    popover.delegate = self
    updateContentSize()
    installLocalEventMonitor()
  }

  deinit {
    if let localEventMonitor {
      NSEvent.removeMonitor(localEventMonitor)
    }
  }

  var isShown: Bool {
    popover.isShown
  }

  var closedRecently: Bool {
    closedRecently(atUptime: ProcessInfo.processInfo.systemUptime)
  }

  /// Deterministic form of the 0.2 s arbitration, shared by the status-item
  /// click path and the native tests (technical spec §2.8). Strictly shorter
  /// than the interval: exactly 0.2 s after a close is already outside.
  func closedRecently(atUptime now: TimeInterval) -> Bool {
    guard let lastCloseUptime else { return false }
    return now
      < lastCloseUptime + MenuBarPopoverController.reopenSuppressionInterval
  }

  /// Technical spec §2.6: the popover height follows the hosting view's
  /// fitting size, clamped to 120–360. The size is pushed explicitly rather
  /// than relying on NSHostingController content sizing.
  func updateContentSize() {
    guard let view = popover.contentViewController?.view else { return }
#if DEBUG
    layoutMeasureCount += 1
#endif
    view.layoutSubtreeIfNeeded()
    let height = MenuBarPopoverController.clampedHeight(
      fitting: view.fittingSize.height
    )
    guard popover.contentSize.height != height else { return }
    popover.animates = false
    popover.contentSize = NSSize(
      width: MenuBarPopoverMetrics.width,
      height: height
    )
  }

  /// SwiftUI applies a model change during the next layout pass, so a
  /// same-turn `fittingSize` would measure the previous tree. Measuring one
  /// run-loop turn later avoids that; a same-turn measurement happens to work
  /// in some cases but is not relied on here.
  private func updateContentSizeDeferred() {
    DispatchQueue.main.async { [weak self] in
      self?.updateContentSize()
    }
  }

  static func clampedHeight(fitting: CGFloat) -> CGFloat {
    min(
      max(fitting, MenuBarPopoverMetrics.minHeight),
      MenuBarPopoverMetrics.maxHeight
    )
  }

  /// Stages the context while the popover is closed and applies it only on the
  /// show path, so a closed panel costs no SwiftUI update. The newest value
  /// always overwrites the staged one, and a value equal to the applied one
  /// clears the stage instead of leaving a redundant replay behind. `force`
  /// (used by a localization push) bypasses the equality short-circuit and
  /// marks the staged value for a forced re-measure on open.
  func update(context: MenuBarPopoverContext, force: Bool = false) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in
        self?.update(context: context, force: force)
      }
      return
    }
    if popover.isShown || isAboutToShow {
      apply(context, force: force)
    } else {
      if force || context != lastContext || pendingForce {
        pendingContext = context
        pendingForce = pendingForce || force
      } else {
        pendingContext = nil
      }
    }
  }

  /// Replaces the SwiftUI state only when the full 25+4-key context actually
  /// changed, so repeated snapshots never re-layout the popover. A change
  /// re-measures the fitting height only when a section's visibility or the
  /// content height changed (technical spec §2.6); battery/profile/can*
  /// updates skip the expensive `fittingSize` pass. A localization push sets
  /// `force` so the new table and a fresh measurement are applied even when
  /// the context value itself is unchanged.
  private func apply(_ context: MenuBarPopoverContext, force: Bool = false) {
    let nextStrings = MenuBarStrings.current
    let stringsChanged = model.strings != nextStrings
    guard force || stringsChanged || context != lastContext else { return }
    let layoutChanged = context.layoutKey != lastLayoutKey
    lastContext = context
    lastLayoutKey = context.layoutKey
    model.strings = nextStrings
    model.context = context
#if DEBUG
    if force {
      forceApplyCount += 1
    }
#endif
    guard force || layoutChanged || stringsChanged else { return }
    updateContentSizeDeferred()
  }

  /// Replays the staged context once the popover is about to show.
  private func flushPendingContext() {
    let force = pendingForce
    pendingForce = false
    guard pendingContext != nil || force else { return }
    let pending = pendingContext ?? lastContext
    pendingContext = nil
    apply(pending, force: force)
  }

#if DEBUG
  /// Native-test seams for the staging state machine. Debug builds only.
  var contextForTesting: MenuBarPopoverContext {
    lastContext
  }

  var pendingContextForTesting: MenuBarPopoverContext? {
    pendingContext
  }

  var stringsForTesting: MenuBarStrings {
    model.strings
  }

  var pendingForceForTesting: Bool {
    pendingForce
  }

  var forceApplyCountForTesting: Int {
    forceApplyCount
  }

  var layoutMeasureCountForTesting: Int {
    layoutMeasureCount
  }

  func flushPendingContextForTesting() {
    flushPendingContext()
    updateContentSize()
  }
#endif

  private func dispatch(_ action: MenuBarPopoverAction) {
    onAction?(action)
  }

  /// Left-click entry point. A missing window means the status item is
  /// hidden/overflowed; log and keep the right-click menu path instead of
  /// surprising the user with the main window.
  ///
  /// `animated` defaults to the production animation; native tests pass
  /// `false` because the test runner's window server may not advance the
  /// popover close animation.
  func toggle(relativeTo button: NSStatusBarButton, animated: Bool = true) {
    anchorView = button

    guard button.window != nil else {
      NSLog("[MenuBar] status item has no window; skip popover")
      return
    }

    let wasShown = popover.isShown
    performToggle(relativeTo: button, animated: animated)
    if !wasShown {
      button.highlight(true)
    }
  }

#if DEBUG
  /// Native-test seam: host the popover on a real `NSView` inside a regular
  /// `NSWindow`. The system status item's window is not a dependable
  /// positioning view for a test process: `NSPopover.show` against it can
  /// leave `isShown == false` when the test host is not active, so a second
  /// toggle takes the show path again instead of closing. The host-window
  /// anchor shares the production show/close path; only the status-item window
  /// guard and highlight are skipped. Internal + Debug only (reached via
  /// `@testable import`), never compiled into Release.
  func toggleForTesting(relativeTo anchor: NSView, animated: Bool = true) {
    guard anchor.window != nil else {
      NSLog("[MenuBar] test anchor has no window; skip popover")
      return
    }
    anchorView = anchor
    performToggle(relativeTo: anchor, animated: animated)
  }
#endif

  /// Shared show/close path. Production resolves the status-item window and
  /// the highlight in `toggle(relativeTo:)` before delegating here.
  private func performToggle(relativeTo anchor: NSView, animated: Bool) {
    if popover.isShown {
      close(animated: animated)
      return
    }

    NSApp.activate(ignoringOtherApps: true)
    popover.animates = animated
    popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    popover.contentViewController?.view.window?.makeKey()
  }

  /// Used by "打开工作台", the legacy menu path and termination. Non-animated
  /// closes are synchronous, so callers can order window/key changes after it.
  func close(animated: Bool) {
    if popover.isShown {
      popover.animates = animated
      popover.performClose(nil)
    }
    if !animated {
      (anchorView as? NSStatusBarButton)?.highlight(false)
    }
  }

  // MARK: - Local event monitor

  private func installLocalEventMonitor() {
    localEventMonitor = NSEvent.addLocalMonitorForEvents(
      matching: MenuBarPopoverController.monitoredEventMask
    ) { [weak self] event in
      // The event is always passed through: the popover must not swallow the
      // click that closes it.
      self?.handleLocalEvent(event) ?? event
    }
  }

  /// Returns the same event in every branch. Internal so the native tests can
  /// drive the dismissal logic without synthesizing a global click.
  @discardableResult
  func handleLocalEvent(_ event: NSEvent, animated: Bool = true) -> NSEvent {
    guard popover.isShown, !isMenuTracking else {
      return event
    }

    if let popoverWindow = popover.contentViewController?.view.window,
       event.window === popoverWindow {
      return event
    }
    // The status item button owns the click; `sendAction` decides toggle vs
    // right-click menu in `MenuBarController.statusItemClicked`.
    if let anchorWindow = anchorView?.window,
       event.window === anchorWindow {
      return event
    }
    guard event.window != nil else { return event }

    // Any other window of this app: dismiss and let the window become key.
    close(animated: animated)
    return event
  }

  /// "更多…" row: pops the frozen legacy menu from that row's AppKit anchor.
  /// The popover stays open while the menu tracks and after it closes
  /// (technical spec §2.8/§2.9); only a menu action can close it.
  /// `presenter` is injectable so native tests can verify the anchor without
  /// opening a real menu.
  func showMenu(
    _ menu: NSMenu,
    anchoredTo anchorView: NSView,
    presenter: ((NSMenu, NSPoint, NSView) -> Void)? = nil
  ) {
#if DEBUG
    let canPresent = popover.isShown || allowsHeadlessMenuForTesting
#else
    let canPresent = popover.isShown
#endif
    guard canPresent, !isMenuTracking else { return }
    isMenuTracking = true
    defer { isMenuTracking = false }

    let point = NSPoint(
      x: anchorView.bounds.minX,
      y: anchorView.bounds.maxY + MenuBarPopoverMetrics.menuAnchorGap
    )
    if let presenter {
      presenter(menu, point, anchorView)
    } else {
      menu.popUp(positioning: nil, at: point, in: anchorView)
    }
  }

  // MARK: - NSPopoverDelegate

  /// A click on the status item must not let `.transient` close the popover
  /// before the button action runs, otherwise the same click closes and then
  /// immediately reopens it. Only mouse-down is vetoed; programmatic closes
  /// during the following mouse-up still go through. Menu tracking is also
  /// exempt.
  func popoverShouldClose(_ popover: NSPopover) -> Bool {
    if isMenuTracking { return false }
    guard let event = NSApp.currentEvent else { return true }
    guard event.type == .leftMouseDown || event.type == .rightMouseDown else {
      return true
    }
    guard let anchorWindow = anchorView?.window else { return true }
    return event.window !== anchorWindow
  }

  /// The show path: replay whatever was staged while the panel was closed,
  /// measure once against the current model so the first frame does not jump,
  /// then fire the will-show hook exactly once.
  func popoverWillShow(_ notification: Notification) {
    isAboutToShow = true
    flushPendingContext()
    updateContentSize()
    onWillShow?()
  }

  func popoverDidShow(_ notification: Notification) {
    isAboutToShow = false
    updateContentSize()
  }

  func popoverDidClose(_ notification: Notification) {
    isAboutToShow = false
    lastCloseUptime = ProcessInfo.processInfo.systemUptime
    (anchorView as? NSStatusBarButton)?.highlight(false)
  }
}

/// ESC goes through the responder chain. `.onExitCommand` on the root view is
/// the SwiftUI fallback; this override is the AppKit path.
final class PopoverHostingController: NSHostingController<MenuBarPopoverView> {
  weak var popover: NSPopover?

  override func cancelOperation(_ sender: Any?) {
    if let popover {
      popover.performClose(nil)
    } else {
      super.cancelOperation(sender)
    }
  }
}

/// Popover: Header / optional error banner / rule / transport + sound-field +
/// default-input rows / optional recent alerts / rule / footer. The take timer
/// reuses `status` (1 Hz from MenuBarPresenter). The recent alerts are a
/// native-local block fed by the in-app alert service: they are not part of
/// the frozen 25-key snapshot and never reserve height when empty.
// MARK: - Row design system

/// One palette for the whole panel. No custom success/record fills: the row
/// list keeps native menu semantics and only tints the state/record glyphs.
///
/// Text colours are resolved per appearance on purpose: AppKit's
/// `secondaryLabelColor`/`tertiaryLabelColor` sit at 3.95:1 and 1.88:1 on the
/// light panel, below the 4.5:1 floor for semantic text (visual spec §3 原则 5),
/// so the Aqua branch pins darker warm greys and Dark Aqua keeps the system
/// labels. `textDisabled` is the old tertiary colour and is only for genuinely
/// disabled rows. The `*Color` values are exposed for the native contrast
/// tests, which resolve them with an explicit `NSAppearance`.
enum MenuBarPalette {
  static let record = Color(nsColor: .systemRed)
  static let warning = Color(nsColor: .systemOrange)
  static let accent = Color(nsColor: .controlAccentColor)
  static let surface = Color(nsColor: .windowBackgroundColor)
  static let separator = Color(nsColor: .separatorColor)
  static let hover = Color.primary.opacity(0.07)

  /// State line and battery value: Aqua #565A52, 7.0:1 on white;
  /// `labelColor` in Dark Aqua.
  static let textSecondaryColor = appearanceResolved(
    light: NSColor(
      srgbRed: 0x56 / 255.0,
      green: 0x5A / 255.0,
      blue: 0x52 / 255.0,
      alpha: 1
    ),
    dark: .labelColor
  )
  static let textSecondary = Color(nsColor: textSecondaryColor)

  /// Detail line, the 「·」 separator, chevrons and the muted state dot:
  /// Aqua #64685F, 5.7:1 on white; `secondaryLabelColor` in Dark Aqua.
  static let textMutedColor = appearanceResolved(
    light: NSColor(
      srgbRed: 0x64 / 255.0,
      green: 0x68 / 255.0,
      blue: 0x5F / 255.0,
      alpha: 1
    ),
    dark: .secondaryLabelColor
  )
  static let textMuted = Color(nsColor: textMutedColor)

  /// Pending/warning state name: Aqua #8F5A12, 5.8:1 on white;
  /// `systemOrange` in Dark Aqua.
  static let warningTextColor = appearanceResolved(
    light: NSColor(
      srgbRed: 0x8F / 255.0,
      green: 0x5A / 255.0,
      blue: 0x12 / 255.0,
      alpha: 1
    ),
    dark: .systemOrange
  )
  static let warningText = Color(nsColor: warningTextColor)

  /// Disabled rows only; never used for readable body text.
  static let textDisabled = Color(nsColor: .tertiaryLabelColor)

  private static func appearanceResolved(
    light: NSColor,
    dark: NSColor
  ) -> NSColor {
    NSColor(name: nil) { appearance in
      appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
    }
  }
}

/// One recent alert: the send time in a narrow left column, the title on one
/// line and the body on up to two. Rows are a fixed 38 pt so the panel height
/// is exactly `caption + n × (row + gap)` per alert.
private struct MenuBarAlertRow: View {
  let alert: MenuBarAlertPresentation

  var body: some View {
    HStack(alignment: .top, spacing: 8) {
      Text(alert.timeText)
        .font(.system(size: 10).monospacedDigit())
        .foregroundColor(MenuBarPalette.textMuted)
        .lineLimit(1)

      VStack(alignment: .leading, spacing: 1) {
        Text(alert.title)
          .font(.system(size: 11, weight: .medium))
          .foregroundColor(MenuBarPalette.textSecondary)
          .lineLimit(1)
          .truncationMode(.tail)
        Text(alert.body)
          .font(.system(size: 10))
          .foregroundColor(MenuBarPalette.textMuted)
          .lineLimit(2)
          .truncationMode(.tail)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.horizontal, MenuBarPopoverMetrics.rowInset)
    .frame(height: MenuBarPopoverMetrics.alertRowHeight)
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }
}

/// A native-menu-like row: 34 pt tall, 18 pt icon column, one 13 pt title and
/// an optional 11 pt trailing value. Every action uses this row, so there is no
/// primary/secondary button hierarchy left to drift apart.
private struct MenuBarRow: View {
  let icon: String
  let title: String
  var detail: String? = nil
  var showsChevron = false
  var tint: Color? = nil
  var isEnabled = true
  var showsProgress = false
  var unavailableSuffix: String = MenuBarStrings.current.rowUnavailableSuffix
  var action: (() -> Void)? = nil
  var identifier: String? = nil

  @State private var hovering = false

  var body: some View {
    if let action {
      Button(action: action) {
        content
      }
      .buttonStyle(.plain)
      .disabled(!isEnabled)
      .onHover { inside in hovering = inside && isEnabled }
      .accessibilityIdentifier(identifier ?? "menubar.popover.row")
      .help(isEnabled ? title : title + unavailableSuffix)
    } else {
      // Read-only rows are addressable too: the permanent default-input row
      // renders its title/detail without an action in two of three states.
      content
        .accessibilityIdentifier(identifier ?? "menubar.popover.row")
    }
  }

  private var content: some View {
    HStack(spacing: 8) {
      ZStack {
        if showsProgress {
          // A small control in a 16 pt slot stays a readable spinner; the old
          // 0.6 scale factor turned it into an unreadable smudge.
          ProgressView()
            .controlSize(.small)
            .frame(width: 16, height: 16)
        } else {
          Image(systemName: icon)
            .font(.system(size: 13, weight: .regular))
        }
      }
      .frame(width: 18, height: 18)
      .foregroundColor(iconColor)

      Text(title)
        .font(.system(size: 13))
        .foregroundColor(titleColor)
        .lineLimit(1)
        .truncationMode(.tail)

      Spacer(minLength: 8)

      if let detail {
        Text(detail)
          .font(.system(size: 11).monospacedDigit())
          .foregroundColor(MenuBarPalette.textMuted)
          .lineLimit(1)
      }
      if showsChevron {
        Image(systemName: "chevron.right")
          .font(.system(size: 9, weight: .semibold))
          .foregroundColor(MenuBarPalette.textMuted)
      }
    }
    .padding(.horizontal, 8)
    .frame(height: MenuBarPopoverMetrics.rowHeight)
    .background(
      RoundedRectangle(cornerRadius: 6)
        .fill(hovering && action != nil ? MenuBarPalette.hover : Color.clear)
    )
    .contentShape(Rectangle())
  }

  /// Informational rows (no action) are read-only status lines, not disabled
  /// commands: they keep readable secondary text instead of the disabled grey.
  private var titleColor: Color {
    if action == nil {
      return MenuBarPalette.textSecondary
    }
    return isEnabled ? Color.primary : MenuBarPalette.textDisabled
  }

  private var iconColor: Color {
    if action == nil {
      return tint ?? MenuBarPalette.textMuted
    }
    guard isEnabled else { return MenuBarPalette.textDisabled }
    return tint ?? Color.secondary
  }
}

/// One action row's content, resolved once from `MenuBarPopoverContext`.
private struct MenuBarRowSpec {
  var icon: String
  var title: String
  var action: MenuBarPopoverAction?
  var enabled: Bool
  var tint: Color?
  var progress: Bool = false
  /// Optional trailing 11 pt value, forwarded to `MenuBarRow.detail`.
  var detail: String? = nil
}

// MARK: - Popover

/// Compact status panel: one two-line status header, then one row per action
/// (结束/开始, 暂停/继续, 更多…, 打开工作台) plus a sound-field chip row, a
/// permanent default-input row and an optional recent-alerts block. Advanced
/// device management stays in the "更多…" native menu and the workbench; the
/// popover adds no picker and no footer toolbar.
struct MenuBarPopoverView: View {
  @ObservedObject var model: MenuBarPopoverModel
  var onAction: (MenuBarPopoverAction) -> Void
  var onShowWindow: () -> Void
  var onShowAllCommands: (NSView) -> Void
  var onClose: () -> Void
  var onLayoutChange: () -> Void

  @State private var menuAnchor = MenuBarMenuAnchor()
  @State private var connectingPulseOn = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var context: MenuBarPopoverContext { model.context }
  private var strings: MenuBarStrings { model.strings }

  private var errorText: String? {
    let text = context.error?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return text.isEmpty ? nil : text
  }

  /// Native-local default-input state; the row renders in every state.
  private var defaultInputState: MenuBarDefaultInputState {
    context.defaultInputState
  }

  /// The connecting dot breathes between 55% and 100% opacity on a 600 ms
  /// cycle; Reduce Motion keeps it static.
  private var stateDotOpacity: Double {
    guard context.isConnecting, !reduceMotion else { return 1 }
    return connectingPulseOn ? 1 : 0.55
  }

  private var stateDotAnimation: Animation? {
    context.isConnecting && !reduceMotion
      ? .easeInOut(duration: 0.6).repeatForever(autoreverses: true)
      : .default
  }

  private func restartConnectingPulse(_ connecting: Bool) {
    guard connecting else {
      connectingPulseOn = false
      return
    }
    connectingPulseOn = false
    DispatchQueue.main.async {
      connectingPulseOn = true
    }
  }

  private var stateDotColor: Color {
    switch context.statusDot {
    case .record:
      return MenuBarPalette.record
    case .warning:
      return MenuBarPalette.warning
    case .accent:
      return MenuBarPalette.accent
    case .muted:
      return MenuBarPalette.textMuted
    }
  }

  private var stateSymbol: String {
    switch context.presentationState {
    case .recording:
      return "record.circle.fill"
    case .paused:
      return "pause.circle.fill"
    case .takeUnknown:
      return "exclamationmark.triangle.fill"
    case .connecting, .scanning:
      return "dot.radiowaves.left.and.right"
    case .connectedIdle, .saving, .disconnectedBound, .disconnectedUnbound:
      return "waveform"
    }
  }

  private var stateSymbolColor: Color {
    switch context.presentationState {
    case .recording:
      return MenuBarPalette.record
    case .paused, .takeUnknown:
      return MenuBarPalette.warning
    case .connecting, .scanning:
      return MenuBarPalette.accent
    case .connectedIdle, .saving, .disconnectedBound, .disconnectedUnbound:
      return Color.secondary
    }
  }

  private var headerBatteryText: String? {
    guard context.connected || context.micBattery != nil else { return nil }
    return context.micBatteryText
  }

  private var headerBatteryHelp: String {
    var parts = [strings.micBatteryShort.replacingOccurrences(of: "{value}", with: context.micBatteryText)]
    if let box = context.boxBatteryText {
      parts.append(strings.boxBatteryShort.replacingOccurrences(of: "{value}", with: box))
    }
    return parts.joined(separator: strings.axListSeparator)
  }

  var body: some View {
    VStack(spacing: 0) {
      ScrollView(.vertical, showsIndicators: true) {
        VStack(spacing: 0) {
          header
          // A failure is the first thing under the header, above the transport
          // rule: it must not read as a footnote after the action rows.
          if let errorText {
            errorRow(errorText)
          }
          separator
          VStack(spacing: MenuBarPopoverMetrics.rowGap) {
            ForEach(Array(context.transportRowIDs.enumerated()), id: \.offset) { index, id in
              row(spec(for: id), identifier: transportRowIdentifier(at: index))
            }
            profileRow
            defaultInputRow
          }
          if !context.recentAlerts.isEmpty {
            alertSection
          }
        }
        .padding(.horizontal, MenuBarPopoverMetrics.horizontalPadding)
        .padding(.top, MenuBarPopoverMetrics.verticalPadding)
        .frame(width: MenuBarPopoverMetrics.width)
      }
      VStack(spacing: 0) {
        separator
        VStack(spacing: MenuBarPopoverMetrics.rowGap) {
          moreRow
          workbenchRow
        }
      }
      .padding(.horizontal, MenuBarPopoverMetrics.horizontalPadding)
      .padding(.bottom, MenuBarPopoverMetrics.verticalPadding)
      .frame(width: MenuBarPopoverMetrics.width)
    }
    .frame(width: MenuBarPopoverMetrics.width)
    .frame(maxHeight: MenuBarPopoverMetrics.maxHeight)
    .background(MenuBarPalette.surface)
    .onExitCommand { onClose() }
    .onChange(of: context.isConnecting) { connecting in
      restartConnectingPulse(connecting)
    }
    .onAppear {
      restartConnectingPulse(context.isConnecting)
    }
    .accessibilityIdentifier("menubar.popover")
  }

  // MARK: Header

  private var header: some View {
    HStack(spacing: 8) {
      Image(systemName: stateSymbol)
        .font(.system(size: 15, weight: .regular))
        .foregroundColor(stateSymbolColor)
        .frame(width: 18, height: 18)
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 4) {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text(context.deviceTitle)
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(Color.primary)
            .lineLimit(1)
            .truncationMode(.tail)

          Spacer(minLength: 8)

          if let battery = headerBatteryText {
            Text(battery)
              .font(.system(size: 11).monospacedDigit())
              .foregroundColor(MenuBarPalette.textSecondary)
              .lineLimit(1)
              .help(headerBatteryHelp)
          }
        }

        HStack(spacing: 4) {
          Circle()
            .fill(stateDotColor)
            .frame(width: 6, height: 6)
            .opacity(stateDotOpacity)
            .animation(stateDotAnimation, value: connectingPulseOn)
            .accessibilityHidden(true)

          Text(context.displayStateLabel)
            .font(.system(size: 11))
            .foregroundColor(
              context.statusDot == .warning
                ? MenuBarPalette.warningText
                : MenuBarPalette.textSecondary
            )
            .lineLimit(1)
            // The state line outranks the trailing battery so a long device
            // name can never truncate it.
            .layoutPriority(1)

          if let status = context.displayStatus {
            Text("·")
              .font(.system(size: 11))
              .foregroundColor(MenuBarPalette.textMuted)
              .accessibilityHidden(true)
            Text(status)
              .font(.system(size: 11))
              .foregroundColor(MenuBarPalette.textMuted)
              .lineLimit(1)
              .truncationMode(.tail)
          }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.horizontal, MenuBarPopoverMetrics.rowInset)
    .padding(.vertical, 8)
    .frame(minHeight: MenuBarPopoverMetrics.headerHeight)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(context.accessibilityLabel)
    .accessibilityIdentifier("menubar.popover.header")
  }

  // MARK: Action rows

  /// Resolves one transport row. `transportRowIDs` owns order and presence;
  /// this switch keeps the existing icon/title/action/enabled/tint/progress
  /// values verbatim.
  private func spec(for id: MenuBarTransportRowID) -> MenuBarRowSpec {
    switch id {
    case .wait:
      // The operation itself (连接/同步/导出/保存/删除/下载) is already in the
      // header state line via Dart `stateLabel`/`status`; a second hard-coded
      // operation name here would mislabel every non-save busy window and
      // repeat the header for saves.
      return MenuBarRowSpec(
        icon: "hourglass",
        title: strings.busyPleaseWait,
        action: nil,
        enabled: false,
        tint: nil,
        progress: true
      )
    case .stopScan:
      return MenuBarRowSpec(
        icon: "stop.circle",
        title: strings.stopScan,
        action: .stopScan,
        enabled: context.canStopScan,
        tint: nil
      )
    case .stopRecording:
      return MenuBarRowSpec(
        icon: "stop.fill",
        title: strings.stopRecording,
        action: .stopRecording,
        enabled: context.canStop,
        tint: MenuBarPalette.record
      )
    case .takeStateUnknown:
      return MenuBarRowSpec(
        icon: "exclamationmark.triangle.fill",
        title: strings.stateTakeUnknown,
        action: nil,
        enabled: false,
        tint: MenuBarPalette.warning
      )
    case .cancelQueuedStart:
      // No take to end: stop only cancels the parked start, and the row says
      // so. It *replaces* the start row, so the row count and layout key stay
      // unchanged.
      return MenuBarRowSpec(
        icon: "xmark.circle",
        title: strings.cancelQueuedStart,
        action: .stopRecording,
        enabled: context.canStop,
        tint: nil
      )
    case .startRecording:
      return MenuBarRowSpec(
        icon: "mic.fill",
        title: strings.startRecording,
        action: .startRecording,
        enabled: context.canStart,
        tint: MenuBarPalette.record
      )
    case .connectBoundDevice:
      return MenuBarRowSpec(
        icon: "link",
        title: strings.connectNamed.replacingOccurrences(of: "{name}", with: context.deviceTitle),
        action: .connectBoundDevice,
        enabled: true,
        tint: nil
      )
    case .scan:
      return MenuBarRowSpec(
        icon: "dot.radiowaves.left.and.right",
        title: strings.scanNearby,
        action: .startScan,
        enabled: context.canScan,
        tint: nil
      )
    case .pauseRecording:
      return MenuBarRowSpec(
        icon: "pause.fill",
        title: strings.pauseRecording,
        action: .pauseRecording,
        enabled: context.canPause,
        tint: nil
      )
    case .resumeRecording:
      return MenuBarRowSpec(
        icon: "play.fill",
        title: strings.resumeRecording,
        action: .resumeRecording,
        enabled: context.canResume,
        tint: nil
      )
    case .connectDevice:
      // The offline take-unknown path only emits this row together with
      // `canConnectBoundDevice == true`, so the shared enabled value matches
      // the old unconditional `enabled: true` branch there.
      return MenuBarRowSpec(
        icon: "link",
        title: strings.connectDevice,
        action: .connectBoundDevice,
        enabled: context.canConnectBoundDevice,
        tint: nil
      )
    }
  }

  /// Frozen accessibility identifiers stay index-based: row 0 is `primary`
  /// and row 1 is `secondary`. `transportRowIDs` yields at most two rows, so
  /// the identifier set and the view hierarchy count are unchanged.
  private func transportRowIdentifier(at index: Int) -> String {
    index == 0
      ? "menubar.popover.transport.primary"
      : "menubar.popover.transport.secondary"
  }

  private func row(_ spec: MenuBarRowSpec, identifier: String) -> some View {
    MenuBarRow(
      icon: spec.icon,
      title: spec.title,
      detail: spec.detail,
      tint: spec.tint,
      isEnabled: spec.action != nil && spec.enabled,
      showsProgress: spec.progress,
      unavailableSuffix: strings.rowUnavailableSuffix,
      action: spec.action.map { action in
        { onAction(action) }
      },
      identifier: identifier
    )
  }

  private var moreRow: some View {
    MenuBarRow(
      icon: "ellipsis.circle",
      title: strings.more,
      showsChevron: true,
      unavailableSuffix: strings.rowUnavailableSuffix,
      action: {
        guard let anchor = menuAnchor.view else {
          NSLog("[MenuBar] more menu anchor missing; skip legacy menu")
          return
        }
        onShowAllCommands(anchor)
      },
      identifier: "menubar.popover.more"
    )
    .background(MenuBarMenuAnchorView(anchor: menuAnchor))
  }

  private var workbenchRow: some View {
    MenuBarRow(
      icon: "macwindow",
      title: strings.openWorkbench,
      unavailableSuffix: strings.rowUnavailableSuffix,
      action: onShowWindow,
      identifier: "menubar.popover.workbench"
    )
  }

  // MARK: Error

  private func errorRow(_ text: String) -> some View {
    Button(action: onShowWindow) {
      HStack(alignment: .top, spacing: 6) {
        Image(systemName: "exclamationmark.triangle.fill")
          .font(.system(size: 11))
          .foregroundColor(MenuBarPalette.warning)
          .padding(.top, 1)
          .accessibilityHidden(true)
        Text(text)
          .font(.system(size: 11))
          .foregroundColor(MenuBarPalette.warningText)
          .lineLimit(2)
          .frame(maxWidth: .infinity, alignment: .leading)
        Image(systemName: "chevron.right")
          .font(.system(size: 9, weight: .semibold))
          .foregroundColor(MenuBarPalette.textMuted)
          .padding(.top, 2)
          .accessibilityHidden(true)
      }
      .padding(.horizontal, MenuBarPopoverMetrics.rowInset)
      .padding(.vertical, 5)
      // A 10% warning wash keeps the two-line error from reading like a muted
      // detail line between the actions.
      .background(
        RoundedRectangle(cornerRadius: 6)
          .fill(MenuBarPalette.warning.opacity(0.1))
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(text)
    .accessibilityLabel(strings.axError.replacingOccurrences(of: "{text}", with: text))
    .accessibilityIdentifier("menubar.popover.error")
  }

  private var separator: some View {
    Rectangle()
      .fill(MenuBarPalette.separator)
      .frame(height: MenuBarPopoverMetrics.separatorHeight)
      .padding(.vertical, 5)
  }

  // MARK: Sound field, default input and recent alerts

  /// The four frozen sound-field modes as one chip row. The current mode is
  /// highlighted; tapping a chip sends `.setAudioProfile` with the frozen id,
  /// so the legacy menu checkmark moves exactly as it does from that menu.
  ///
  /// The caption is the first layout candidate and drops out when the
  /// localized caption and the four chips would not fit in the fixed row.
  private var profileRow: some View {
    profileRowLayout
      .padding(.horizontal, MenuBarPopoverMetrics.rowInset)
      .frame(height: MenuBarPopoverMetrics.rowHeight)
      .accessibilityIdentifier("menubar.popover.profile")
  }

  /// The caption is attempted first and the chip-only row is the fallback;
  /// every label is still capped at one line.
  private var profileRowLayout: some View {
    ViewThatFits(in: .horizontal) {
      profileRowContent(showLabel: true)
      profileRowContent(showLabel: false)
    }
  }

  private func profileRowContent(showLabel: Bool) -> some View {
    HStack(spacing: 4) {
      if showLabel {
        Text(strings.soundFieldLabel)
          .font(.system(size: 11))
          .foregroundColor(MenuBarPalette.textMuted)
          .lineLimit(1)
      }
      Spacer(minLength: 8)
      ForEach(MenuBarProfileOptions.all, id: \.id) { option in
        profileChip(option)
      }
    }
  }

  @ViewBuilder
  private func profileChip(_ option: MenuBarProfileOption) -> some View {
    let id = option.id
    if MenuBarProfileOptions.selectedID(context.audioProfile) == id {
      chip(option, id: id, selected: true)
        .accessibilityAddTraits(.isSelected)
    } else {
      chip(option, id: id, selected: false)
    }
  }

  /// One mode chip: the selected one is accented and bold, the others use the
  /// readable secondary ink. No disabled or system-graphic colour is added, so
  /// the palette keeps its pinned light/dark branches.
  private func chip(
    _ option: MenuBarProfileOption,
    id: String,
    selected: Bool
  ) -> some View {
    Button(action: { onAction(.setAudioProfile(id)) }) {
      Text(option.title)
        .font(.system(size: 11, weight: selected ? .semibold : .regular))
        .foregroundColor(
          selected ? MenuBarPalette.accent : MenuBarPalette.textSecondary
        )
        .lineLimit(1)
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(
          RoundedRectangle(cornerRadius: 5)
            .fill(selected ? MenuBarPalette.accent.opacity(0.18) : Color.clear)
        )
        // The 5 pt above and below keep the pill 24 pt tall while the whole
        // 34 pt row stays clickable.
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(option.title)
    .accessibilityIdentifier("menubar.popover.profile." + id)
  }

  /// The permanent default-input row. The three fail-closed states all render;
  /// only a known different default offers the switch command.
  private var defaultInputRow: some View {
    let state = defaultInputState
    return row(
      MenuBarRowSpec(
        icon: state.symbolName,
        title: state.title,
        action: state.needsAction ? .fixDefaultInput : nil,
        enabled: state.needsAction,
        tint: state.needsAction ? MenuBarPalette.warning : nil,
        detail: state.detail
      ),
      identifier: "menubar.popover.defaultInput"
    )
  }

  /// The newest alerts, newest first. Rendered only when the list is
  /// non-empty: an empty alert service leaves no placeholder strip behind.
  private var alertSection: some View {
    VStack(spacing: MenuBarPopoverMetrics.rowGap) {
      Text(strings.recentAlerts)
        .font(.system(size: 11))
        .foregroundColor(MenuBarPalette.textMuted)
        .frame(height: MenuBarPopoverMetrics.alertCaptionHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, MenuBarPopoverMetrics.rowInset)
      ForEach(context.recentAlerts) { alert in
        MenuBarAlertRow(alert: alert)
      }
    }
    .padding(.top, MenuBarPopoverMetrics.rowGap)
    .accessibilityIdentifier("menubar.popover.alerts")
  }
}
