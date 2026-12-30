import Cocoa
import Combine
import SwiftUI

/// Layout constants pinned by the native `MenuBarLayoutTests`.
///
/// The panel is 360 pt wide and its height follows the hosting view's fitting
/// size, clamped to 200 to 520; `expectedHeight` is the single arithmetic
/// model for that height. The content scrolls above a pinned footer.
enum MenuBarPopoverMetrics {
  // Panel
  static let width: CGFloat = 360
  static let minHeight: CGFloat = 200
  static let maxHeight: CGFloat = 520
  static let horizontalPadding: CGFloat = 19
  static let topPadding: CGFloat = 16
  static let bottomPadding: CGFloat = 8

  // Brand and device rows
  static let brandRowHeight: CGFloat = 28
  static let deviceRowTopPadding: CGFloat = 15
  static let deviceRowHeight: CGFloat = 18
  static let deviceRowBottomPadding: CGFloat = 13

  // Error banner
  static let errorBannerPadding: CGFloat = 5
  /// One line of the 11 pt error banner text, measured once on the live view
  /// and pinned by `MenuBarLayoutTests`.
  static let errorLineHeight: CGFloat = 14

  // Live card
  static let liveCardHeight: CGFloat = 90
  static let liveCardRadius: CGFloat = 10
  static let liveCardInset: CGFloat = 14
  static let timerColumnWidth: CGFloat = 116
  static let columnGap: CGFloat = 14
  static let levelBarCount = 24
  static let levelBarGap: CGFloat = 3
  static let levelBarMinHeight: CGFloat = 3
  static let levelPlotHeight: CGFloat = 56

  // Action cards
  static let opsMarginTop: CGFloat = 12
  static let opsHeight: CGFloat = 34
  static let opsGap: CGFloat = 10
  static let buttonRadius: CGFloat = 7
  static let actionRowHeight: CGFloat = 34
  static let actionRowGap: CGFloat = 8

  // Sound-field segmented control
  static let sectionMarginTop: CGFloat = 16
  static let sectionTitleHeight: CGFloat = 18
  static let sectionTitleGap: CGFloat = 8
  static let segmentHeight: CGFloat = 36
  static let segmentInset: CGFloat = 2
  static let segmentRadius: CGFloat = 8
  static let segmentThumbHeight: CGFloat = 32
  static let segmentThumbRadius: CGFloat = 6
  static let segmentAnimationDuration: Double = 0.16

  // Default-input row and recent alerts
  static let defaultInputMarginTop: CGFloat = 16
  static let defaultInputRowHeight: CGFloat = 40
  static let alertsMarginTop: CGFloat = 12
  static let alertCaptionHeight: CGFloat = 16
  static let alertRowHeight: CGFloat = 38
  static let alertRowGap: CGFloat = 2
  static let maxRecentAlerts = 5

  // Footer
  static let contentBottomPadding: CGFloat = 12
  static let separatorHeight: CGFloat = 1
  static let footerRowHeight: CGFloat = 40
  /// Gap between the footer row and the top edge of the popped-up menu.
  static let menuAnchorGap: CGFloat = 4

  /// The height arithmetic the live view must reproduce. Every block has an
  /// explicit height except the error banner, whose lines are measured.
  static func expectedHeight(
    isLive: Bool,
    rowCount: Int,
    errorLines: Int = 0,
    alertCount: Int = 0
  ) -> CGFloat {
    var height = topPadding + brandRowHeight
      + deviceRowTopPadding + deviceRowHeight + deviceRowBottomPadding
    if errorLines > 0 {
      height += CGFloat(errorLines) * errorLineHeight
        + 2 * errorBannerPadding + 10
    }
    if isLive {
      height += liveCardHeight + opsMarginTop + opsHeight
    } else {
      let rows = CGFloat(max(rowCount, 0))
      height += rows * actionRowHeight
        + CGFloat(max(rows - 1, 0)) * actionRowGap
    }
    height += sectionMarginTop + sectionTitleHeight + sectionTitleGap
      + segmentHeight
    height += defaultInputMarginTop + separatorHeight + defaultInputRowHeight
    if alertCount > 0 {
      let count = CGFloat(alertCount)
      height += alertsMarginTop + alertCaptionHeight
        + count * alertRowHeight + (count - 1) * alertRowGap
    }
    height += contentBottomPadding + separatorHeight + footerRowHeight
      + bottomPadding
    return min(max(height, minHeight), maxHeight)
  }
}

/// Geometry of the four-item sound-field segmented control.
enum MenuBarSegmentMetrics {
  /// Width of one slot inside a track of `width` with `inset` on both sides.
  static func slotWidth(count: Int, width: CGFloat, inset: CGFloat) -> CGFloat {
    guard count > 0 else { return 0 }
    return max(0, (width - 2 * inset) / CGFloat(count))
  }

  /// Leading x of the floating thumb for the segment at `index`.
  static func thumbOffset(
    index: Int,
    count: Int,
    width: CGFloat,
    inset: CGFloat
  ) -> CGFloat {
    guard count > 0 else { return inset }
    let slot = slotWidth(count: count, width: width, inset: inset)
    return inset + CGFloat(index) * slot
  }
}

/// Level-bar scale and opacity: -60 dB maps to the minimum bar height, -6 dB
/// to the full plot; the newest three bars are full strength while the older
/// ones recede, and a paused take dims the whole plot.
enum MenuBarLevelBarMetrics {
  static let plotFloorDb: Double = -60
  static let plotFullDb: Double = -6

  /// Bar height in points for one RMS reading in dB.
  static func height(db: Double) -> CGFloat {
    let fraction = db.isFinite
      ? (db - plotFloorDb) / (plotFullDb - plotFloorDb)
      : 0
    let clamped = min(max(fraction, 0), 1)
    return max(
      MenuBarPopoverMetrics.levelBarMinHeight,
      MenuBarPopoverMetrics.levelPlotHeight * CGFloat(clamped)
    )
  }

  /// Opacity for the bar at `index` (0 = oldest); paused dims every bar.
  static func opacity(index: Int, paused: Bool) -> Double {
    if paused { return 0.55 }
    return index >= MenuBarPopoverMetrics.levelBarCount - 3 ? 1.0 : 0.42
  }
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
/// forwards the case and `MenuBarController.handlePopoverAction` maps it to a
/// menu bar channel method.
///
/// `.setAudioProfile` carries one of the four frozen sound-field ids and
/// reuses the existing `setAudioProfile` channel method. `.fixDefaultInput` is
/// native-only: it calls the HAL probe and the System Settings deep link
/// directly, never `soundcore/menubar`. `.openSettings` is the brand-row gear
/// and sends the new `openSettings` method from native to Dart.
///
/// The popover also uses three dedicated channel methods: `updateThemeMode`
/// and `updateLiveLevel` from Dart to native, and `openSettings` from the
/// brand-row gear to Dart.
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
  case openSettings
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
/// re-implement the priority order (technical spec §2.5). `.success` is the
/// green connected dot; `.muted` stays the grey offline and scanning dot.
enum MenuBarPopoverStatusDot: Equatable {
  case record
  case warning
  case accent
  case success
  case muted
}

/// The theme mode pushed from Dart. `.system` leaves the popover appearance
/// inherited; `.light` and `.dark` force the matching AppKit appearance.
enum MenuBarThemeMode: String {
  case system
  case light
  case dark

  /// The appearance forced on the popover, or `nil` to follow the system.
  var nsAppearance: NSAppearance? {
    switch self {
    case .system:
      return nil
    case .light:
      return NSAppearance(named: .aqua)
    case .dark:
      return NSAppearance(named: .darkAqua)
    }
  }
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
  /// Recording is vermilion, paused and an unknown take are amber, connecting
  /// is cobalt, connected and saving are green, and everything else is grey.
  var statusDot: MenuBarPopoverStatusDot {
    switch presentationState {
    case .recording:
      return .record
    case .paused, .takeUnknown:
      return .warning
    case .connecting:
      return .accent
    case .connectedIdle, .saving:
      return .success
    case .scanning, .disconnectedBound, .disconnectedUnbound:
      return .muted
    }
  }

  /// The live card (timer column plus level bars) replaces the stacked action
  /// cards only while a take is recording or paused.
  var showsLiveCard: Bool { recording || paused }

  /// The first `mm:ss` or `h:mm:ss` clock embedded in `status`, e.g. the
  /// elapsed time in the localized recorded-elapsed line. `nil` when the
  /// status carries no clock (device-button take, paused, busy or idle).
  var elapsedClockText: String? {
    guard let status, !status.isEmpty else { return nil }
    let range = NSRange(status.startIndex..<status.endIndex, in: status)
    guard let match = Self.elapsedClockRegex.firstMatch(in: status, range: range),
          let matchRange = Range(match.range, in: status) else { return nil }
    return String(status[matchRange])
  }

  private static let elapsedClockRegex = try! NSRegularExpression(
    pattern: "(?:[0-9]{1,2}:)?[0-9]{2}:[0-9]{2}"
  )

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
  /// stays in the battery tooltip because the 360 pt header cannot fit two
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

/// Rolling RMS history for the live card's level bars: 24 samples, oldest at
/// index 0 and newest at index `count - 1`. The controller feeds it from the
/// live level channel and the view observes it only inside the small bars
/// subview, so a level update never re-measures or redraws the whole popover.
///
/// `push` and `reset` always update the private buffer, but `samples` is only
/// republished while `publishes` is true (the controller keeps it equal to
/// `popover.isShown`). Opening the popover calls `publish()` once to copy the
/// buffered history into the observable property.
final class MenuBarLevelHistory: ObservableObject {
  /// Number of bars; the buffer always holds exactly this many samples.
  static let count = 24
  /// The Dart meter's floor in dB; silent bars sit here.
  static let floorDb: Double = -96

  /// Oldest to newest, all `floorDb` at start.
  @Published private(set) var samples: [Double]
  /// When false, `push` and `reset` only update the private buffer.
  var publishes: Bool = false

  private var buffer: [Double]

  init() {
    let floor = [Double](repeating: Self.floorDb, count: Self.count)
    buffer = floor
    samples = floor
  }

  /// Appends one RMS value in dB, dropping the oldest, and republishes the
  /// samples only while `publishes` is true.
  func push(_ rmsDb: Double) {
    buffer.removeFirst()
    buffer.append(rmsDb)
    publishIfNeeded()
  }

  /// Returns the history to all-floor; follows the same publish rule.
  func reset() {
    buffer = [Double](repeating: Self.floorDb, count: Self.count)
    publishIfNeeded()
  }

  /// Copies the buffered history into `samples`; called once per show.
  func publish() {
    samples = buffer
  }

  private func publishIfNeeded() {
    guard publishes else { return }
    samples = buffer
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
  /// `showsLiveCard` of the most recently received context. The live to idle
  /// edge resets the level history for every received context, including one
  /// that is only staged while the popover is closed.
  private var lastReceivedShowsLiveCard = false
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
  /// Theme appearance forced on the popover; `.system` leaves it inherited.
  private(set) var themeMode: MenuBarThemeMode = .system
  /// Rolling RMS history for the live card. Writing it never measures or
  /// reapplies the context; the bars subview observes it alone.
  let levelHistory = MenuBarLevelHistory()
#if DEBUG
  /// Native tests run without a status-item window. The legacy-menu path must
  /// still run its real showMenu guard/tracking code instead of XCTSkip.
  /// Never compiled into Release.
  var allowsHeadlessMenuForTesting = false
#endif

  private lazy var hostingController: PopoverHostingController = {
    let root = MenuBarPopoverView(
      model: model,
      levelHistory: levelHistory,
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

  /// Applies a pushed theme mode. An unchanged mode is a no-op; a change only
  /// swaps the popover's appearance, and never re-measures the panel.
  func setThemeMode(_ mode: MenuBarThemeMode) {
    guard mode != themeMode else { return }
    themeMode = mode
    popover.appearance = mode.nsAppearance
  }

  /// Technical spec §2.6: the popover height follows the hosting view's
  /// fitting size, clamped to 200–520. The size is pushed explicitly rather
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
  /// marks the staged value for a forced re-measure on open. Every received
  /// context is tracked by its live-card state, and a live to idle edge
  /// resets the level history whether the context is shown or only staged.
  func update(context: MenuBarPopoverContext, force: Bool = false) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in
        self?.update(context: context, force: force)
      }
      return
    }
    let showsLive = context.showsLiveCard
    if lastReceivedShowsLiveCard && !showsLive {
      levelHistory.reset()
    }
    lastReceivedShowsLiveCard = showsLive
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

  /// Feeds one meter window into the live-level history. The hop keeps the
  /// Combine publication on the main thread; a non-finite reading is ignored
  /// and everything else is clamped to the meter's `[floorDb, 0]` range.
  /// It never touches the context, the content size or the layout.
  func updateLiveLevel(rmsDb: Double) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in
        self?.updateLiveLevel(rmsDb: rmsDb)
      }
      return
    }
    guard rmsDb.isFinite else { return }
    let clamped = min(max(rmsDb, MenuBarLevelHistory.floorDb), 0)
    levelHistory.push(clamped)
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
  /// publish the buffered level history once, measure against the current
  /// model so the first frame does not jump, then fire the will-show hook
  /// exactly once.
  func popoverWillShow(_ notification: Notification) {
    isAboutToShow = true
    flushPendingContext()
    levelHistory.publishes = true
    levelHistory.publish()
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
    levelHistory.publishes = false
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

/// Fixed Linen Cobalt palette for the whole panel. Every token has an
/// `NSColor` companion named `<token>Color`, resolved per appearance through
/// `appearanceResolved(light:dark:)`, and a SwiftUI `Color` built from that
/// companion. The `*Color` values are exposed for the native tests, which
/// resolve them under an explicit `NSAppearance` for the hex pins and the WCAG
/// contrast pairs.
enum MenuBarPalette {
  // Surfaces and rules.
  static let popoverBackgroundColor = appearanceResolved(
    light: hex(0xF4ECE3),
    dark: hex(0x24211D)
  )
  static let popoverBackground = Color(nsColor: popoverBackgroundColor)

  static let cardSurfaceColor = appearanceResolved(
    light: hex(0xF1E7DE),
    dark: hex(0x26231F)
  )
  static let cardSurface = Color(nsColor: cardSurfaceColor)

  static let raisedSurfaceColor = appearanceResolved(
    light: hex(0xE9DFD5),
    dark: hex(0x312D28)
  )
  static let raisedSurface = Color(nsColor: raisedSurfaceColor)

  static let trackColor = appearanceResolved(
    light: hex(0xE6DBD0),
    dark: hex(0x191714)
  )
  static let track = Color(nsColor: trackColor)

  static let thumbColor = appearanceResolved(
    light: hex(0xFFFBF6),
    dark: hex(0x453F39)
  )
  static let thumb = Color(nsColor: thumbColor)

  static let lineColor = appearanceResolved(
    light: hex(0xE2D7CB),
    dark: hex(0x3A352F)
  )
  static let line = Color(nsColor: lineColor)

  // Ink and text.
  static let inkColor = appearanceResolved(
    light: inkLight,
    dark: inkDark
  )
  static let ink = Color(nsColor: inkColor)

  static let bodyColor = appearanceResolved(
    light: hex(0x3A3631),
    dark: hex(0xDDD6CC)
  )
  static let body = Color(nsColor: bodyColor)

  static let textSecondaryColor = appearanceResolved(
    light: hex(0x595149),
    dark: hex(0xDDD6CC)
  )
  static let textSecondary = Color(nsColor: textSecondaryColor)

  static let textMutedColor = appearanceResolved(
    light: hex(0x645C53),
    dark: hex(0xA39C92)
  )
  static let textMuted = Color(nsColor: textMutedColor)

  // Cobalt and selection.
  static let accentColor = appearanceResolved(
    light: hex(0x2E5AD8),
    dark: hex(0x86A4FF)
  )
  static let accent = Color(nsColor: accentColor)

  static let accentHoverColor = appearanceResolved(
    light: hex(0x254FC1),
    dark: hex(0xA2BAFF)
  )
  static let accentHover = Color(nsColor: accentHoverColor)

  static let selectedColor = appearanceResolved(
    light: hex(0xDFE4F1),
    dark: hex(0x30394F)
  )
  static let selected = Color(nsColor: selectedColor)

  // Recording, success and warning.
  static let recordColor = appearanceResolved(
    light: hex(0xC54635),
    dark: hex(0xFF7060)
  )
  static let record = Color(nsColor: recordColor)

  static let recordTextColor = appearanceResolved(
    light: hex(0xB53729),
    dark: hex(0xFF8273)
  )
  static let recordText = Color(nsColor: recordTextColor)

  static let recordTextOnThumbColor = appearanceResolved(
    light: hex(0xB53729),
    dark: hex(0xFF9488)
  )
  static let recordTextOnThumb = Color(nsColor: recordTextOnThumbColor)

  static let successColor = appearanceResolved(
    light: hex(0x23734B),
    dark: hex(0x75D4A2)
  )
  static let success = Color(nsColor: successColor)

  static let warningTextColor = appearanceResolved(
    light: warningLight,
    dark: warningDark
  )
  static let warningText = Color(nsColor: warningTextColor)

  /// Translucent fill for the error banner. Light mode uses a 6% amber wash so
  /// `warningText` over the composited `#F4ECE3` surface stays above 4.5:1
  /// (WCAG AA); dark mode uses 14% over `#24211D` (7.3:1).
  static let errorBannerFillColor = appearanceResolved(
    light: warningLight.withAlphaComponent(0.06),
    dark: warningDark.withAlphaComponent(0.14)
  )
  static let errorBannerFill = Color(nsColor: errorBannerFillColor)

  static let onAccentColor = appearanceResolved(
    light: hex(0xFFFFFF),
    dark: hex(0x10182D)
  )
  static let onAccent = Color(nsColor: onAccentColor)

  // Ink-derived washes.
  static let hoverColor = appearanceResolved(
    light: inkLight.withAlphaComponent(0.06),
    dark: inkDark.withAlphaComponent(0.06)
  )
  static let hover = Color(nsColor: hoverColor)

  static let textDisabledColor = appearanceResolved(
    light: inkLight.withAlphaComponent(0.38),
    dark: inkDark.withAlphaComponent(0.38)
  )
  static let textDisabled = Color(nsColor: textDisabledColor)

  static let dividerColor = appearanceResolved(
    light: inkLight.withAlphaComponent(0.21),
    dark: inkDark.withAlphaComponent(0.21)
  )
  static let divider = Color(nsColor: dividerColor)

  private static let inkLight = hex(0x1E1C19)
  private static let inkDark = hex(0xF3EDE4)
  private static let warningLight = hex(0x8F5A12)
  private static let warningDark = hex(0xFFC479)

  private static func hex(_ value: Int, alpha: CGFloat = 1) -> NSColor {
    NSColor(
      srgbRed: CGFloat((value >> 16) & 0xFF) / 255.0,
      green: CGFloat((value >> 8) & 0xFF) / 255.0,
      blue: CGFloat(value & 0xFF) / 255.0,
      alpha: alpha
    )
  }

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
/// is exactly `caption + n x (row + gap)` per alert.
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
    .frame(height: MenuBarPopoverMetrics.alertRowHeight)
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }
}

/// One action row's content, resolved once from `MenuBarPopoverContext`.
private struct MenuBarRowSpec {
  var icon: String
  var title: String
  var action: MenuBarPopoverAction?
  var enabled: Bool
  var progress: Bool = false
}

/// Visual style of one action card: cobalt primary, neutral thumb, neutral
/// with the recording red label, informational or disabled.
private enum MenuBarActionStyle {
  case primary
  case neutral
  case dangerNeutral
  case informational
  case disabled

  var isInteractive: Bool {
    switch self {
    case .primary, .neutral, .dangerNeutral:
      return true
    case .informational, .disabled:
      return false
    }
  }

  var hasBorder: Bool {
    switch self {
    case .neutral, .dangerNeutral, .disabled:
      return true
    case .primary, .informational:
      return false
    }
  }

  var labelColor: Color {
    switch self {
    case .primary:
      return MenuBarPalette.onAccent
    case .neutral:
      return MenuBarPalette.ink
    case .dangerNeutral:
      return MenuBarPalette.recordTextOnThumb
    case .informational:
      return MenuBarPalette.textSecondary
    case .disabled:
      return MenuBarPalette.textDisabled
    }
  }

  func fill(hovering: Bool, pressed: Bool) -> Color {
    switch self {
    case .primary:
      return hovering || pressed
        ? MenuBarPalette.accentHover
        : MenuBarPalette.accent
    case .neutral, .dangerNeutral:
      if pressed { return MenuBarPalette.selected }
      return hovering ? MenuBarPalette.hover : MenuBarPalette.thumb
    case .informational, .disabled:
      return MenuBarPalette.raisedSurface
    }
  }
}

/// Draws an interactive action card with hover and pressed washes.
private struct MenuBarActionButtonStyle: ButtonStyle {
  let style: MenuBarActionStyle
  let hovering: Bool
  let height: CGFloat

  func makeBody(configuration: Configuration) -> some View {
    let radius = MenuBarPopoverMetrics.buttonRadius
    return configuration.label
      .frame(maxWidth: .infinity)
      .frame(height: height)
      .background(
        RoundedRectangle(cornerRadius: radius)
          .fill(style.fill(hovering: hovering, pressed: configuration.isPressed))
      )
      .overlay(
        RoundedRectangle(cornerRadius: radius)
          .strokeBorder(MenuBarPalette.line, lineWidth: style.hasBorder ? 1 : 0)
      )
      .contentShape(RoundedRectangle(cornerRadius: radius))
  }
}

/// One transport action card. Interactive styles are buttons; informational
/// and disabled rows render the same shape without an action.
private struct MenuBarActionCard: View {
  let spec: MenuBarRowSpec
  let style: MenuBarActionStyle
  let identifier: String
  let unavailableSuffix: String
  let height: CGFloat
  let onTap: () -> Void

  @State private var hovering = false

  var body: some View {
    if style.isInteractive || style == .disabled {
      Button(action: onTap) {
        content
      }
      .buttonStyle(
        MenuBarActionButtonStyle(
          style: style,
          hovering: style.isInteractive && hovering,
          height: height
        )
      )
      .disabled(!style.isInteractive || !spec.enabled)
      .onHover { inside in
        hovering = inside && style.isInteractive
      }
      .help(style == .disabled ? spec.title + unavailableSuffix : spec.title)
      .accessibilityIdentifier(identifier)
    } else {
      staticContent
        .accessibilityElement(children: .combine)
        .accessibilityLabel(spec.title)
        .accessibilityIdentifier(identifier)
    }
  }

  private var staticContent: some View {
    let radius = MenuBarPopoverMetrics.buttonRadius
    return content
      .frame(maxWidth: .infinity)
      .frame(height: height)
      .background(
        RoundedRectangle(cornerRadius: radius)
          .fill(style.fill(hovering: false, pressed: false))
      )
      .overlay(
        RoundedRectangle(cornerRadius: radius)
          .strokeBorder(MenuBarPalette.line, lineWidth: style.hasBorder ? 1 : 0)
      )
      .contentShape(RoundedRectangle(cornerRadius: radius))
  }

  private var content: some View {
    HStack(spacing: 6) {
      if spec.progress {
        ProgressView()
          .controlSize(.small)
          .frame(width: 16, height: 16)
      } else {
        Image(systemName: spec.icon)
          .font(.system(size: 12, weight: .medium))
          .accessibilityHidden(true)
      }
      Text(spec.title)
        .font(.system(size: 13, weight: .medium))
        .lineLimit(1)
        .truncationMode(.tail)
    }
    .foregroundColor(style.labelColor)
    .padding(.horizontal, 8)
  }
}

/// The brand-row gear. The action is wired with the `openSettings` command;
/// `label` is both the tooltip and the accessibility label.
private struct MenuBarGearButton: View {
  let label: String
  let action: () -> Void

  @State private var hovering = false

  var body: some View {
    let radius = MenuBarPopoverMetrics.buttonRadius
    Button(action: action) {
      Image(systemName: "gearshape")
        .font(.system(size: 14, weight: .medium))
        .foregroundColor(MenuBarPalette.textSecondary)
        .frame(width: 28, height: 28)
        .background(
          RoundedRectangle(cornerRadius: radius)
            .fill(hovering ? MenuBarPalette.hover : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: radius))
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .help(label)
    .accessibilityLabel(label)
    .accessibilityIdentifier("menubar.popover.settings")
  }
}

/// One item of the sound-field segmented control. The selected item is the
/// ink medium label on top of the floating thumb; unselected items get the
/// hover wash and a 1 x 16 pt divider before a second unselected neighbour.
private struct MenuBarSegmentButton: View {
  let option: MenuBarProfileOption
  let selected: Bool
  let showsLeadingDivider: Bool
  let action: () -> Void

  @State private var hovering = false

  var body: some View {
    if selected {
      buttonContent
        .accessibilityAddTraits(.isSelected)
    } else {
      buttonContent
    }
  }

  private var buttonContent: some View {
    let id = option.id
    return Button(action: action) {
      Text(option.title)
        .font(.system(size: 13, weight: selected ? .medium : .regular))
        .foregroundColor(selected ? MenuBarPalette.ink : MenuBarPalette.body)
        .lineLimit(1)
        .truncationMode(.tail)
        .frame(maxWidth: .infinity)
        .frame(height: MenuBarPopoverMetrics.segmentThumbHeight)
        .background(
          RoundedRectangle(cornerRadius: MenuBarPopoverMetrics.segmentThumbRadius)
            .fill(hovering && !selected ? MenuBarPalette.hover : Color.clear)
        )
        .overlay(alignment: .leading) {
          if showsLeadingDivider {
            Rectangle()
              .fill(MenuBarPalette.divider)
              .frame(width: 1, height: 16)
              .offset(x: -0.5)
              .accessibilityHidden(true)
          }
        }
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .help(option.title)
    .accessibilityIdentifier("menubar.popover.profile." + id)
  }
}

/// One footer link: plain button with a title and a trailing chevron.
private struct MenuBarFooterButton: View {
  let title: String
  let identifier: String
  let action: () -> Void

  @State private var hovering = false

  var body: some View {
    let radius = MenuBarPopoverMetrics.buttonRadius
    Button(action: action) {
      HStack(spacing: 4) {
        Text(title)
          .font(.system(size: 12, weight: .medium))
          .foregroundColor(MenuBarPalette.ink)
          .lineLimit(1)
          .truncationMode(.tail)
        Image(systemName: "chevron.right")
          .font(.system(size: 9, weight: .semibold))
          .foregroundColor(MenuBarPalette.textMuted)
          .accessibilityHidden(true)
      }
      .frame(maxWidth: .infinity)
      .frame(height: MenuBarPopoverMetrics.footerRowHeight)
      .background(
        RoundedRectangle(cornerRadius: radius)
          .fill(hovering ? MenuBarPalette.hover : Color.clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .accessibilityIdentifier(identifier)
  }
}

/// The 24 live level bars. This is the only observer of the rolling history,
/// so a level update redraws the capsules without re-measuring or rebuilding
/// the rest of the popover.
private struct MenuBarLevelBars: View {
  @ObservedObject var history: MenuBarLevelHistory
  let paused: Bool

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var columnWidth: CGFloat {
    let content = MenuBarPopoverMetrics.width
      - 2 * MenuBarPopoverMetrics.horizontalPadding
    let inner = content - 2 * MenuBarPopoverMetrics.liveCardInset
    return inner - MenuBarPopoverMetrics.timerColumnWidth
      - MenuBarPopoverMetrics.columnGap
  }

  private var barWidth: CGFloat {
    let count = MenuBarPopoverMetrics.levelBarCount
    let gap = MenuBarPopoverMetrics.levelBarGap
    return (columnWidth - CGFloat(count - 1) * gap) / CGFloat(count)
  }

  var body: some View {
    HStack(alignment: .bottom, spacing: MenuBarPopoverMetrics.levelBarGap) {
      ForEach(0..<MenuBarPopoverMetrics.levelBarCount, id: \.self) { index in
        Capsule()
          .fill(MenuBarPalette.accent)
          .frame(
            width: barWidth,
            height: MenuBarLevelBarMetrics.height(db: sample(at: index))
          )
          .opacity(MenuBarLevelBarMetrics.opacity(index: index, paused: paused))
          .accessibilityHidden(true)
      }
    }
    .frame(
      height: MenuBarPopoverMetrics.levelPlotHeight,
      alignment: .bottom
    )
    .animation(
      reduceMotion ? nil : .easeOut(duration: 0.1),
      value: history.samples
    )
    .accessibilityElement(children: .ignore)
    .accessibilityIdentifier("menubar.popover.level")
  }

  private func sample(at index: Int) -> Double {
    let samples = history.samples
    guard samples.indices.contains(index) else {
      return MenuBarLevelHistory.floorDb
    }
    return samples[index]
  }
}

// MARK: - Popover

/// Linen Cobalt menu-bar panel: brand row with the settings gear, device row
/// with the state word and battery, optional error banner, the live card and
/// ops row (or stacked action cards), the sound-field segmented control, the
/// default-input row, optional recent alerts and the pinned footer.
struct MenuBarPopoverView: View {
  @ObservedObject var model: MenuBarPopoverModel
  let levelHistory: MenuBarLevelHistory
  var onAction: (MenuBarPopoverAction) -> Void
  var onShowWindow: () -> Void
  var onShowAllCommands: (NSView) -> Void
  var onClose: () -> Void
  var onLayoutChange: () -> Void

  @State private var menuAnchor = MenuBarMenuAnchor()
  @State private var connectingPulseOn = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var colorScheme

  private var context: MenuBarPopoverContext { model.context }
  private var strings: MenuBarStrings { model.strings }

  private var contentWidth: CGFloat {
    MenuBarPopoverMetrics.width - 2 * MenuBarPopoverMetrics.horizontalPadding
  }

  private var errorText: String? {
    let text = context.error?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return text.isEmpty ? nil : text
  }

  /// Native-local default-input state; the row renders in every state.
  private var defaultInputState: MenuBarDefaultInputState {
    context.defaultInputState
  }

  private var selectedProfileID: String? {
    MenuBarProfileOptions.selectedID(context.audioProfile)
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
      return MenuBarPalette.warningText
    case .accent:
      return MenuBarPalette.accent
    case .success:
      return MenuBarPalette.success
    case .muted:
      return MenuBarPalette.textMuted
    }
  }

  private var showsDeviceBattery: Bool {
    context.connected || context.micBattery != nil
  }

  private var deviceBatteryHelp: String {
    var parts = [
      strings.micBatteryTooltip.replacingOccurrences(
        of: "{value}",
        with: context.micBatteryText
      ),
    ]
    if let box = context.boxBatteryText {
      parts.append(
        strings.boxBatteryTooltip.replacingOccurrences(of: "{value}", with: box)
      )
    }
    return parts.joined(separator: strings.axListSeparator)
  }

  var body: some View {
    VStack(spacing: 0) {
      ScrollView(.vertical, showsIndicators: true) {
        VStack(spacing: 0) {
          brandRow
          deviceRow
          // A failure is the first thing under the device row, above the
          // transport area: it must not read as a footnote after the actions.
          if let errorText {
            errorBanner(errorText)
          }
          if context.showsLiveCard {
            liveSection
          } else {
            stackedActionRows
          }
          soundFieldSection
          defaultInputSection
          if !context.recentAlerts.isEmpty {
            alertsSection
          }
        }
        .padding(.bottom, MenuBarPopoverMetrics.contentBottomPadding)
        .frame(width: contentWidth)
      }
      footer
    }
    .padding(.horizontal, MenuBarPopoverMetrics.horizontalPadding)
    .padding(.top, MenuBarPopoverMetrics.topPadding)
    .padding(.bottom, MenuBarPopoverMetrics.bottomPadding)
    .frame(width: MenuBarPopoverMetrics.width)
    .frame(maxHeight: MenuBarPopoverMetrics.maxHeight)
    .background(MenuBarPalette.popoverBackground)
    .onExitCommand { onClose() }
    .onChange(of: context.isConnecting) { _, connecting in
      restartConnectingPulse(connecting)
    }
    .onAppear {
      restartConnectingPulse(context.isConnecting)
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("menubar.popover")
  }

  // MARK: Brand and device rows

  private var brandRow: some View {
    HStack(spacing: 8) {
      ZStack {
        RoundedRectangle(cornerRadius: 8)
          .fill(MenuBarPalette.accent)
          .frame(width: 28, height: 28)
        Image(systemName: "waveform")
          .font(.system(size: 15, weight: .medium))
          .foregroundColor(MenuBarPalette.onAccent)
          .accessibilityHidden(true)
      }
      .frame(width: 28, height: 28)

      Text(verbatim: "D3200 Bridge")
        .font(.system(size: 15, weight: .semibold))
        .kerning(-0.25)
        .foregroundColor(MenuBarPalette.ink)
        .lineLimit(1)

      Spacer(minLength: 8)

      // The gear carries `menubar.popover.settings`; its action is wired with
      // the `openSettings` command and its tooltip and accessibility label
      // reuse the show-main-window copy.
      MenuBarGearButton(
        label: strings.showMainWindow,
        action: { onAction(.openSettings) }
      )
    }
    .frame(height: MenuBarPopoverMetrics.brandRowHeight)
  }

  private var deviceRow: some View {
    let row = HStack(spacing: 8) {
      Circle()
        .fill(stateDotColor)
        .frame(width: 7, height: 7)
        .opacity(stateDotOpacity)
        .animation(stateDotAnimation, value: connectingPulseOn)
        .accessibilityHidden(true)

      Text(context.deviceTitle)
        .font(.system(size: 13, weight: .semibold))
        .foregroundColor(MenuBarPalette.ink)
        .lineLimit(1)
        .truncationMode(.tail)
        // Device name outranks the state label (1) and trailing status (0), so
        // long status text truncates before `soundcore Work`.
        .layoutPriority(2)

      if !context.recording && !context.paused {
        Text(context.displayStateLabel)
          .font(.system(size: 11))
          .foregroundColor(
            context.statusDot == .warning
              ? MenuBarPalette.warningText
              : MenuBarPalette.textMuted
          )
          .lineLimit(1)
          // The state word outranks trailing status text (priority 0).
          .layoutPriority(1)

        if let status = context.displayStatus {
          Text(verbatim: "·")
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

      Spacer(minLength: 8)

      if showsDeviceBattery {
        batteryGlyph
        Text(context.micBatteryText)
          .font(.system(size: 11).monospacedDigit())
          .foregroundColor(MenuBarPalette.textSecondary)
          .lineLimit(1)
      }
    }
    .frame(height: MenuBarPopoverMetrics.deviceRowHeight)
    .padding(.top, MenuBarPopoverMetrics.deviceRowTopPadding)
    .padding(.bottom, MenuBarPopoverMetrics.deviceRowBottomPadding)

    return Group {
      if showsDeviceBattery {
        row.help(deviceBatteryHelp)
      } else {
        row
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(context.accessibilityLabel)
    .accessibilityIdentifier("menubar.popover.header")
  }

  private var batteryGlyph: some View {
    let fraction = min(max(CGFloat(context.micBattery ?? 0) / 100, 0), 1)
    return HStack(spacing: 0.5) {
      ZStack(alignment: .leading) {
        RoundedRectangle(cornerRadius: 3)
          .strokeBorder(MenuBarPalette.textMuted, lineWidth: 1)
          .frame(width: 17, height: 10)
        RoundedRectangle(cornerRadius: 1.5)
          .fill(MenuBarPalette.textSecondary)
          .frame(width: 13 * fraction, height: 6)
          .padding(.leading, 2)
      }
      .frame(width: 17, height: 10)
      RoundedRectangle(cornerRadius: 0.75)
        .fill(MenuBarPalette.textMuted)
        .frame(width: 1.5, height: 4)
    }
    .frame(width: 19, height: 10)
    .accessibilityHidden(true)
  }

  // MARK: Error banner

  private func errorBanner(_ text: String) -> some View {
    let lineHeight = MenuBarPopoverMetrics.errorLineHeight
    return Button(action: onShowWindow) {
      HStack(alignment: .top, spacing: 6) {
        Image(systemName: "exclamationmark.triangle.fill")
          .font(.system(size: 11))
          .foregroundColor(MenuBarPalette.warningText)
          .frame(height: lineHeight)
          .accessibilityHidden(true)
        Text(text)
          .font(.system(size: 11))
          .foregroundColor(MenuBarPalette.warningText)
          .lineLimit(2)
          .multilineTextAlignment(.leading)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
        Image(systemName: "chevron.right")
          .font(.system(size: 9, weight: .semibold))
          .foregroundColor(MenuBarPalette.warningText)
          .frame(height: lineHeight)
          .accessibilityHidden(true)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, MenuBarPopoverMetrics.errorBannerPadding)
      .background(
        RoundedRectangle(cornerRadius: 8)
          .fill(MenuBarPalette.errorBannerFill)
      )
      .contentShape(RoundedRectangle(cornerRadius: 8))
    }
    .buttonStyle(.plain)
    .padding(.bottom, 10)
    .help(text)
    .accessibilityLabel(strings.axError.replacingOccurrences(of: "{text}", with: text))
    .accessibilityIdentifier("menubar.popover.error")
  }

  // MARK: Live card and actions

  private var liveSection: some View {
    VStack(spacing: 0) {
      liveCard
      liveOpsRow
    }
  }

  private var liveCard: some View {
    HStack(alignment: .center, spacing: MenuBarPopoverMetrics.columnGap) {
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 6) {
          Circle()
            .fill(
              context.recording
                ? MenuBarPalette.record
                : MenuBarPalette.warningText
            )
            .frame(width: 8, height: 8)
            .accessibilityHidden(true)
          Text(context.displayStateLabel)
            .font(.system(size: 13, weight: .medium))
            .foregroundColor(MenuBarPalette.ink)
            .lineLimit(1)
            .truncationMode(.tail)
        }
        if let clock = context.elapsedClockText {
          Text(clock)
            .font(.system(size: 20, weight: .medium).monospacedDigit())
            .foregroundColor(MenuBarPalette.ink)
            .lineLimit(1)
        } else if let status = context.displayStatus {
          Text(status)
            .font(.system(size: 11))
            .foregroundColor(MenuBarPalette.textSecondary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .frame(width: MenuBarPopoverMetrics.timerColumnWidth, alignment: .leading)
      .overlay(alignment: .trailing) {
        Rectangle()
          .fill(MenuBarPalette.line)
          .frame(width: 1, height: MenuBarPopoverMetrics.levelPlotHeight)
      }

      MenuBarLevelBars(history: levelHistory, paused: context.paused)
    }
    .padding(.horizontal, MenuBarPopoverMetrics.liveCardInset)
    .frame(width: contentWidth, height: MenuBarPopoverMetrics.liveCardHeight)
    .background(
      RoundedRectangle(cornerRadius: MenuBarPopoverMetrics.liveCardRadius)
        .fill(MenuBarPalette.cardSurface)
    )
    .overlay(
      RoundedRectangle(cornerRadius: MenuBarPopoverMetrics.liveCardRadius)
        .strokeBorder(MenuBarPalette.line, lineWidth: 1)
    )
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("menubar.popover.liveCard")
  }

  private var liveOpsRow: some View {
    let rows = context.transportRowIDs
    let primary = rows.first
    let secondary = rows.count > 1 ? rows[1] : nil
    return HStack(spacing: MenuBarPopoverMetrics.opsGap) {
      if let secondary {
        actionCard(
          for: secondary,
          identifier: transportRowIdentifier(at: 1),
          height: MenuBarPopoverMetrics.opsHeight
        )
      } else {
        Color.clear.frame(maxWidth: .infinity)
      }
      if let primary {
        actionCard(
          for: primary,
          identifier: transportRowIdentifier(at: 0),
          height: MenuBarPopoverMetrics.opsHeight
        )
      }
    }
    .padding(.top, MenuBarPopoverMetrics.opsMarginTop)
  }

  private var stackedActionRows: some View {
    VStack(spacing: MenuBarPopoverMetrics.actionRowGap) {
      ForEach(Array(context.transportRowIDs.enumerated()), id: \.offset) { index, id in
        actionCard(
          for: id,
          identifier: transportRowIdentifier(at: index),
          height: MenuBarPopoverMetrics.actionRowHeight
        )
      }
    }
  }

  private func actionCard(
    for id: MenuBarTransportRowID,
    identifier: String,
    height: CGFloat
  ) -> some View {
    let rowSpec = spec(for: id)
    return MenuBarActionCard(
      spec: rowSpec,
      style: actionStyle(for: id, spec: rowSpec),
      identifier: identifier,
      unavailableSuffix: strings.rowUnavailableSuffix,
      height: height,
      onTap: {
        if let action = rowSpec.action {
          onAction(action)
        }
      }
    )
  }

  /// Resolves the card style from the row id and its spec. Informational rows
  /// have no action; a disabled command renders the disabled style.
  private func actionStyle(
    for id: MenuBarTransportRowID,
    spec: MenuBarRowSpec
  ) -> MenuBarActionStyle {
    guard spec.action != nil else { return .informational }
    guard spec.enabled else { return .disabled }
    switch id {
    case .startRecording, .connectBoundDevice:
      return .primary
    case .stopRecording, .cancelQueuedStart:
      return .dangerNeutral
    case .wait, .takeStateUnknown, .pauseRecording, .resumeRecording,
         .connectDevice, .scan, .stopScan:
      return .neutral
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

  /// Resolves one transport row. `transportRowIDs` owns order and presence;
  /// this switch keeps each row's icon, title, action, enabled state and
  /// progress spinner in one place.
  private func spec(for id: MenuBarTransportRowID) -> MenuBarRowSpec {
    switch id {
    case .wait:
      // The operation itself (connect/sync/export/save/delete/download) is
      // already in the device state line via Dart `stateLabel`/`status`; a
      // second hard-coded operation name here would mislabel every non-save
      // busy window and repeat the state line for saves.
      return MenuBarRowSpec(
        icon: "hourglass",
        title: strings.busyPleaseWait,
        action: nil,
        enabled: false,
        progress: true
      )
    case .stopScan:
      return MenuBarRowSpec(
        icon: "stop.circle",
        title: strings.stopScan,
        action: .stopScan,
        enabled: context.canStopScan
      )
    case .stopRecording:
      return MenuBarRowSpec(
        icon: "stop.fill",
        title: strings.stopRecording,
        action: .stopRecording,
        enabled: context.canStop
      )
    case .takeStateUnknown:
      return MenuBarRowSpec(
        icon: "exclamationmark.triangle.fill",
        title: strings.stateTakeUnknown,
        action: nil,
        enabled: false
      )
    case .cancelQueuedStart:
      // No take to end: stop only cancels the parked start, and the row says
      // so. It *replaces* the start row, so the row count and layout key stay
      // unchanged.
      return MenuBarRowSpec(
        icon: "xmark.circle",
        title: strings.cancelQueuedStart,
        action: .stopRecording,
        enabled: context.canStop
      )
    case .startRecording:
      return MenuBarRowSpec(
        icon: "mic.fill",
        title: strings.startRecording,
        action: .startRecording,
        enabled: context.canStart
      )
    case .connectBoundDevice:
      return MenuBarRowSpec(
        icon: "link",
        title: strings.connectNamed.replacingOccurrences(of: "{name}", with: context.deviceTitle),
        action: .connectBoundDevice,
        enabled: true
      )
    case .scan:
      return MenuBarRowSpec(
        icon: "dot.radiowaves.left.and.right",
        title: strings.scanNearby,
        action: .startScan,
        enabled: context.canScan
      )
    case .pauseRecording:
      return MenuBarRowSpec(
        icon: "pause.fill",
        title: strings.pauseRecording,
        action: .pauseRecording,
        enabled: context.canPause
      )
    case .resumeRecording:
      return MenuBarRowSpec(
        icon: "play.fill",
        title: strings.resumeRecording,
        action: .resumeRecording,
        enabled: context.canResume
      )
    case .connectDevice:
      // The offline take-unknown path only emits this row together with
      // `canConnectBoundDevice == true`, so the shared enabled value matches
      // the old unconditional `enabled: true` branch there.
      return MenuBarRowSpec(
        icon: "link",
        title: strings.connectDevice,
        action: .connectBoundDevice,
        enabled: context.canConnectBoundDevice
      )
    }
  }

  // MARK: Sound-field segmented control

  private var soundFieldSection: some View {
    VStack(alignment: .leading, spacing: MenuBarPopoverMetrics.sectionTitleGap) {
      Text(strings.audioProfileMenuTitle)
        .font(.system(size: 12, weight: .semibold))
        .foregroundColor(MenuBarPalette.ink)
        .lineLimit(1)
        .frame(height: MenuBarPopoverMetrics.sectionTitleHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
      soundFieldSegmentedControl
    }
    .padding(.top, MenuBarPopoverMetrics.sectionMarginTop)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var soundFieldSegmentedControl: some View {
    let options = MenuBarProfileOptions.all
    let width = contentWidth
    let selected = selectedProfileID
    let selectedIndex = options.firstIndex { $0.id == selected }
    return ZStack(alignment: .topLeading) {
      RoundedRectangle(cornerRadius: MenuBarPopoverMetrics.segmentRadius)
        .fill(MenuBarPalette.track)
      if let selectedIndex {
        segmentThumb(
          index: selectedIndex,
          count: options.count,
          width: width
        )
      }
      HStack(spacing: 0) {
        ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
          let isSelected = option.id == selected
          MenuBarSegmentButton(
            option: option,
            selected: isSelected,
            showsLeadingDivider: !isSelected
              && index > 0
              && options[index - 1].id != selected,
            action: { onAction(.setAudioProfile(option.id)) }
          )
        }
      }
      .padding(MenuBarPopoverMetrics.segmentInset)
    }
    .frame(width: width, height: MenuBarPopoverMetrics.segmentHeight)
    .accessibilityElement(children: .contain)
    .accessibilityLabel(Text(strings.soundFieldLabel))
    .accessibilityIdentifier("menubar.popover.profile")
  }

  private func segmentThumb(
    index: Int,
    count: Int,
    width: CGFloat
  ) -> some View {
    let inset = MenuBarPopoverMetrics.segmentInset
    let slot = MenuBarSegmentMetrics.slotWidth(
      count: count,
      width: width,
      inset: inset
    )
    let offset = MenuBarSegmentMetrics.thumbOffset(
      index: index,
      count: count,
      width: width,
      inset: inset
    )
    let ringColor: Color = colorScheme == .dark
      ? Color.white.opacity(0.09)
      : Color.black.opacity(0.07)
    let shadowColor: Color = colorScheme == .dark
      ? Color.black.opacity(0.20)
      : Color.black.opacity(0.13)
    return RoundedRectangle(cornerRadius: MenuBarPopoverMetrics.segmentThumbRadius)
      .fill(MenuBarPalette.thumb)
      .overlay(
        RoundedRectangle(cornerRadius: MenuBarPopoverMetrics.segmentThumbRadius)
          .strokeBorder(ringColor, lineWidth: 0.5)
      )
      .frame(width: slot, height: MenuBarPopoverMetrics.segmentThumbHeight)
      .shadow(color: shadowColor, radius: 3, x: 0, y: 1)
      .offset(x: offset, y: inset)
      .animation(
        reduceMotion
          ? nil
          : .easeOut(duration: MenuBarPopoverMetrics.segmentAnimationDuration),
        value: index
      )
      .accessibilityHidden(true)
  }

  // MARK: Default input, recent alerts and footer

  private var defaultInputSection: some View {
    VStack(spacing: 0) {
      Rectangle()
        .fill(MenuBarPalette.line)
        .frame(height: MenuBarPopoverMetrics.separatorHeight)
      defaultInputRow
        .frame(height: MenuBarPopoverMetrics.defaultInputRowHeight)
    }
    .padding(.top, MenuBarPopoverMetrics.defaultInputMarginTop)
  }

  private var defaultInputRow: some View {
    let state = defaultInputState
    return Group {
      switch state {
      case .isDefault, .unknown:
        defaultInputContent(state)
          .accessibilityElement(children: .combine)
      case .notDefault:
        Button(action: { onAction(.fixDefaultInput) }) {
          defaultInputContent(state)
        }
        .buttonStyle(.plain)
        .help(state.title)
      }
    }
    .accessibilityIdentifier("menubar.popover.defaultInput")
  }

  /// The row's leading name. `MenuBarDefaultInputState.title` is the action
  /// label for `.notDefault`, so the leading label is the row name in every
  /// state and the trailing action text carries the command.
  private func defaultInputTitle(_ state: MenuBarDefaultInputState) -> String {
    switch state {
    case .isDefault, .unknown:
      return state.title
    case .notDefault:
      return strings.defaultInput
    }
  }

  private func defaultInputContent(_ state: MenuBarDefaultInputState) -> some View {
    HStack(spacing: 8) {
      Image(systemName: state.symbolName)
        .font(.system(size: 14))
        .foregroundColor(MenuBarPalette.textSecondary)
        .frame(width: 18, height: 18)
        .accessibilityHidden(true)
      Text(defaultInputTitle(state))
        .font(.system(size: 12))
        .foregroundColor(MenuBarPalette.ink)
        .lineLimit(1)
        .truncationMode(.tail)
      Spacer(minLength: 8)
      defaultInputTrailing(state)
    }
    .frame(maxWidth: .infinity)
    .frame(height: MenuBarPopoverMetrics.defaultInputRowHeight)
    .contentShape(Rectangle())
  }

  @ViewBuilder
  private func defaultInputTrailing(
    _ state: MenuBarDefaultInputState
  ) -> some View {
    switch state {
    case .isDefault:
      HStack(spacing: 6) {
        Circle()
          .fill(MenuBarPalette.success)
          .frame(width: 6, height: 6)
          .accessibilityHidden(true)
        Text(strings.defaultInputIsDefault)
          .font(.system(size: 12))
          .foregroundColor(MenuBarPalette.success)
      }
    case .notDefault:
      HStack(spacing: 4) {
        Text(strings.setDefaultInput)
          .font(.system(size: 12))
          .foregroundColor(MenuBarPalette.warningText)
        Image(systemName: "chevron.right")
          .font(.system(size: 9, weight: .semibold))
          .foregroundColor(MenuBarPalette.textMuted)
          .accessibilityHidden(true)
      }
    case .unknown:
      Text(strings.defaultInputUnknown)
        .font(.system(size: 12))
        .foregroundColor(MenuBarPalette.textMuted)
    }
  }

  private var alertsSection: some View {
    VStack(spacing: 0) {
      Text(strings.recentAlerts)
        .font(.system(size: 11))
        .foregroundColor(MenuBarPalette.textMuted)
        .lineLimit(1)
        .frame(height: MenuBarPopoverMetrics.alertCaptionHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
      VStack(spacing: MenuBarPopoverMetrics.alertRowGap) {
        ForEach(context.recentAlerts) { alert in
          MenuBarAlertRow(alert: alert)
        }
      }
    }
    .padding(.top, MenuBarPopoverMetrics.alertsMarginTop)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("menubar.popover.alerts")
  }

  private var footer: some View {
    VStack(spacing: 0) {
      Rectangle()
        .fill(MenuBarPalette.line)
        .frame(height: MenuBarPopoverMetrics.separatorHeight)
      HStack(spacing: 0) {
        MenuBarFooterButton(
          title: strings.openWorkbench,
          identifier: "menubar.popover.workbench",
          action: onShowWindow
        )
        Rectangle()
          .fill(MenuBarPalette.line)
          .frame(width: 1, height: 16)
        MenuBarFooterButton(
          title: strings.more,
          identifier: "menubar.popover.more",
          action: {
            guard let anchor = menuAnchor.view else {
              NSLog("[MenuBar] more menu anchor missing; skip legacy menu")
              return
            }
            onShowAllCommands(anchor)
          }
        )
        .background(MenuBarMenuAnchorView(anchor: menuAnchor))
      }
      .frame(height: MenuBarPopoverMetrics.footerRowHeight)
    }
    .accessibilityElement(children: .contain)
  }
}
