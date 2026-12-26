import CoreAudio
import Foundation

/// One HAL probe result.
///
/// Identity is decided by the HAL plug-in bundle ID plus an `AudioDeviceID`
/// comparison against `kAudioHardwarePropertyDefaultInputDevice`. Display
/// names are carried for the UI only: the Bluetooth peripheral and the virtual
/// microphone published by the driver can share a name, so no lookup or
/// comparison here may use one.
///
/// `isDefault == nil` means "the system default input could not be read". That
/// unknown must stay fail-closed: it is never treated as "not the default
/// input" for warning purposes.
struct AudioInputStatus: Equatable {
  /// True when the system HAL device/plug-in lists could be read at all.
  var supported: Bool
  /// True when the current driver's plug-in is present.
  var pluginInstalled: Bool
  /// First device of that plug-in that exposes input streams.
  var deviceID: AudioDeviceID?
  /// `deviceID == default input`. `nil` = the default input was unreadable.
  var isDefault: Bool?
  /// Display only; never participates in the identity decision.
  var defaultInputName: String?
  /// Internal comparison seam: the system default input device ID as read,
  /// or `nil` when it was unreadable / unsupported. Never sent over the
  /// channel and never part of the wire dictionary.
  var defaultDeviceID: AudioDeviceID? = nil

  static let unsupported = AudioInputStatus(
    supported: false,
    pluginInstalled: false,
    deviceID: nil,
    isDefault: nil,
    defaultInputName: nil
  )

  /// The one predicate behind every warning surface. A usable virtual
  /// microphone must exist and the system default input must be a *known*
  /// different device.
  var needsAttention: Bool {
    supported && pluginInstalled && deviceID != nil && isDefault == false
  }

  /// Channel reply for `soundcore/audioInput` `status`.
  ///
  /// `isDefault` is forwarded even when it is `false` and even when `deviceID`
  /// is missing (the driver is not installed, so the system default really is
  /// some other device). Omitting it would degrade the Dart side to "unknown".
  var dictionary: [String: Any] {
    var payload: [String: Any] = [
      "supported": supported,
      "pluginInstalled": pluginInstalled,
    ]
    if let deviceID {
      payload["deviceID"] = Int(deviceID)
    }
    if let isDefault {
      payload["isDefault"] = isDefault
    }
    if let defaultInputName {
      payload["defaultInputName"] = defaultInputName
    }
    return payload
  }
}

/// The probe surface `MenuBarController` and the channel talk to. Tests inject
/// a fake; production binds `AudioInputMonitor.shared`.
protocol AudioInputMonitoring: AnyObject {
  var status: AudioInputStatus { get }
  var isMonitoring: Bool { get }
  /// Synchronous snapshot read. Kept for the one-shot switch path and the
  /// tests; UI callers use `refreshAsync` so a stalled `coreaudiod` cannot
  /// freeze the main thread.
  @discardableResult func refresh() -> AudioInputStatus
  /// Asynchronous probe. The HAL read runs on one background serial queue and
  /// `completion` receives the result on the main queue.
  func refreshAsync(completion: @escaping (AudioInputStatus) -> Void)
  func startMonitoring(onChange: @escaping (AudioInputStatus) -> Void)
  func stopMonitoring()
  func setAsDefault() -> Bool
  /// Asynchronous switch attempt; `completion` runs on the main queue.
  func setAsDefaultAsync(completion: @escaping (Bool) -> Void)
  /// Applies the automatic-restore switch and returns the applied value.
  @discardableResult
  func setAutoRestoreEnabled(_ enabled: Bool) -> Bool
  /// Registers a push observer; the callback runs on the main queue.
  func addStatusObserver(
    _ observer: @escaping (AudioInputStatus) -> Void
  ) -> UUID
  func removeStatusObserver(_ id: UUID)
  /// Fires once per breaker trip when the guard pauses itself.
  var autoRestorePausedHandler: (() -> Void)? { get set }
}

extension AudioInputMonitoring {
  @discardableResult
  func setAutoRestoreEnabled(_ enabled: Bool) -> Bool { enabled }

  func addStatusObserver(
    _ observer: @escaping (AudioInputStatus) -> Void
  ) -> UUID { UUID() }

  func removeStatusObserver(_ id: UUID) {}

  var autoRestorePausedHandler: (() -> Void)? {
    get { nil }
    set {}
  }
}

/// Read-only HAL probe for the virtual microphone, plus a one-shot attempt to
/// make it the system default input.
///
/// No CoreAudio API runs in `init()`, so building a controller (including the
/// app-hosted test runner's host) never reads the sound system before the
/// first window exists. Every read goes through `refreshAsync`/
/// `setAsDefaultAsync`, which run on one background serial queue, or through
/// the synchronous `refresh()` snapshot used by the switch path. Every failure
/// degrades to a more conservative status instead of throwing or asserting.
final class AudioInputMonitor: AudioInputMonitoring {
  static let shared = AudioInputMonitor()

  /// Injectable HAL read. `nil` (production) reads CoreAudio; RunnerTests pass
  /// a synthetic reader so they never touch the system default input.
  typealias StatusReader = () -> AudioInputStatus

  /// Injectable HAL write for one switch attempt. `nil` (production) writes
  /// the real system default input through CoreAudio; RunnerTests pass a
  /// synthetic writer so they never change the developer's sound input.
  typealias DefaultInputWriter = (AudioDeviceID) -> Bool

  /// Injectable plug-in lookup. `nil` (production) walks the HAL plug-in list;
  /// RunnerTests pass a synthetic lookup to observe the start path without an
  /// installed driver.
  typealias PluginObjectLookup = (String) -> AudioObjectID?

  /// Injectable audio device list read. `nil` (production) reads the real
  /// `kAudioHardwarePropertyDevices` list; RunnerTests pass a synthetic reader
  /// and a synthetic status reader so the HAL is never touched.
  typealias SystemDeviceListReader = () -> [AudioDeviceID]?

  /// Same value as the helper's `BridgeOptions.defaultPluginBundleID`. Cross-
  /// target constants cannot be shared, so the literal is repeated here.
  static let pluginBundleID = "io.github.lionelsy.d3200mic.driver"

  /// Coalesces bursts of HAL notifications before re-reading the status.
  static let debounceInterval: TimeInterval = 0.5

  private(set) var status: AudioInputStatus = .unsupported

  /// The monitor only reports "on" once the background listener setup
  /// finished. A start that is still resolving the plug-in reads `false`, and
  /// a stop during that window wins (see `monitorGeneration`).
  var isMonitoring: Bool {
    if case .running = phase { return true }
    return false
  }

  /// Where the listener setup currently is. The associated token ties a
  /// pending start to the generation that created it.
  private enum MonitoringPhase {
    case idle
    case starting(UInt64)
    case running
  }

  private var phase: MonitoringPhase = .idle
  /// Invalidates a start completion that lands after `stopMonitoring()` (or a
  /// newer start). A plain boolean cannot express this: the late completion
  /// would re-enable the monitor.
  private var monitorGeneration: UInt64 = 0

  private let statusReader: StatusReader?
  private let defaultInputWriter: DefaultInputWriter?
  private let pluginObjectLookup: PluginObjectLookup?
  private let systemDeviceListReader: SystemDeviceListReader?
  /// One serial queue for every HAL read: `coreaudiod` can stall, and neither
  /// the main thread nor overlapping probes may wait on it.
  private let halQueue = DispatchQueue(label: "soundcore.audioInput.hal")

  private var onChange: ((AudioInputStatus) -> Void)?
  private var statusObservers: [UUID: (AudioInputStatus) -> Void] = [:]
  var autoRestorePausedHandler: (() -> Void)?

  /// Pure decision engine; all reads and writes of its state happen on main.
  private var guardEngine = AudioInputGuard()
  /// A device-list notification arrived while monitoring; consumed by the next
  /// evaluation. Ignored while the monitor is still starting.
  private var pendingDeviceListChanged = false
  /// Baseline for "which devices just appeared", rebuilt after every settled
  /// evaluation while monitoring.
  private var lastKnownSystemDevices: Set<AudioDeviceID>?

  init(
    statusReader: StatusReader? = nil,
    defaultInputWriter: DefaultInputWriter? = nil,
    pluginObjectLookup: PluginObjectLookup? = nil,
    systemDeviceListReader: SystemDeviceListReader? = nil
  ) {
    self.statusReader = statusReader
    self.defaultInputWriter = defaultInputWriter
    self.pluginObjectLookup = pluginObjectLookup
    self.systemDeviceListReader = systemDeviceListReader
  }

  private var systemDefaultAddress = AudioObjectPropertyAddress(
    mSelector: kAudioHardwarePropertyDefaultInputDevice,
    mScope: kAudioObjectPropertyScopeGlobal,
    mElement: 0
  )
  private var pluginDeviceListAddress = AudioObjectPropertyAddress(
    mSelector: kAudioPlugInPropertyDeviceList,
    mScope: kAudioObjectPropertyScopeGlobal,
    mElement: 0
  )
  private var systemDeviceListAddress = AudioObjectPropertyAddress(
    mSelector: kAudioHardwarePropertyDevices,
    mScope: kAudioObjectPropertyScopeGlobal,
    mElement: 0
  )
  private var systemListenerBlock: AudioObjectPropertyListenerBlock?
  private var pluginListenerBlock: AudioObjectPropertyListenerBlock?
  private var systemDeviceListBlock: AudioObjectPropertyListenerBlock?
  private var pluginObjectID: AudioObjectID?
  private var debounceWorkItem: DispatchWorkItem?

  /// Three-state lookup, so the UI can tell "the plug-in list itself could not
  /// be read" (未检测) from "the driver is not installed" (未安装).
  enum PluginDeviceLookup: Equatable {
    /// The system plug-in list could not be read.
    case unavailable
    /// The HAL answered, but no plug-in carries the driver bundle ID.
    case notInstalled
    /// The plug-in exists; the list may still be empty.
    case devices([AudioDeviceID])
  }

  /// Pure selector: the first device that reports at least one input stream.
  /// Kept free of CoreAudio so RunnerTests can drive it with synthetic IDs.
  static func selectInputDevice(
    from devices: [AudioDeviceID],
    hasInput: (AudioDeviceID) -> Bool
  ) -> AudioDeviceID? {
    for device in devices where hasInput(device) {
      return device
    }
    return nil
  }

  /// Device IDs owned by the HAL plug-in with `bundleID`.
  ///
  /// Resolution is two-step on purpose: plug-in list → bundle ID → the
  /// plug-in's own device list. A name scan would also match the Bluetooth
  /// peripheral that advertises the same name.
  static func pluginDevices(bundleID: String) -> PluginDeviceLookup {
    guard let plugins = matchingPluginObjects(bundleID: bundleID) else {
      return .unavailable
    }
    guard let plugin = plugins.first else { return .notInstalled }

    var address = AudioObjectPropertyAddress(
      mSelector: kAudioPlugInPropertyDeviceList,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: 0
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(plugin, &address, 0, nil, &size) == noErr
    else { return .devices([]) }
    let count = Int(size) / MemoryLayout<AudioDeviceID>.size
    guard count > 0 else { return .devices([]) }
    var devices = [AudioDeviceID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(
      plugin, &address, 0, nil, &size, &devices
    ) == noErr else { return .devices([]) }
    return .devices(devices)
  }

  /// True when the device exposes at least one input stream. Output-only
  /// devices of the same plug-in are skipped.
  static func hasInputStreams(_ device: AudioDeviceID) -> Bool {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyStreamConfiguration,
      mScope: kAudioObjectPropertyScopeInput,
      mElement: 0
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
          size > 0
    else { return false }

    let raw = UnsafeMutableRawPointer.allocate(
      byteCount: Int(size),
      alignment: MemoryLayout<AudioBufferList>.alignment
    )
    defer { raw.deallocate() }
    let bufferList = raw.assumingMemoryBound(to: AudioBufferList.self)
    guard AudioObjectGetPropertyData(
      device, &address, 0, nil, &size, bufferList
    ) == noErr else { return false }
    return UnsafeMutableAudioBufferListPointer(bufferList)
      .contains { $0.mNumberChannels > 0 }
  }

  /// The read behind both entry points. The injected reader wins so tests
  /// never touch the sound system; production reads CoreAudio.
  private func readStatus() -> AudioInputStatus {
    guard let statusReader else { return Self.probeStatus() }
    return statusReader()
  }

  /// One real HAL read of the plug-in/device/default-input state. Never throws.
  private static func probeStatus() -> AudioInputStatus {
    var next: AudioInputStatus
    switch Self.pluginDevices(bundleID: Self.pluginBundleID) {
    case .unavailable:
      // No readable HAL: report the conservative status and stop; treating
      // this as "driver not installed" would mislabel an unread system.
      return .unsupported
    case .notInstalled:
      next = AudioInputStatus(
        supported: true,
        pluginInstalled: false,
        deviceID: nil,
        isDefault: nil,
        defaultInputName: nil
      )
    case .devices(let devices):
      next = AudioInputStatus(
        supported: true,
        pluginInstalled: true,
        deviceID: Self.selectInputDevice(from: devices, hasInput: Self.hasInputStreams),
        isDefault: nil,
        defaultInputName: nil
      )
    }

    if let defaultID = Self.defaultInputDevice() {
      // A missing deviceID still compares as `false`: the system default is
      // some other device, and `needsAttention` keeps the warning gated on a
      // usable virtual microphone.
      next.isDefault = (next.deviceID == defaultID)
      next.defaultInputName = Self.deviceName(defaultID)
      next.defaultDeviceID = defaultID
    }
    return next
  }

  /// Re-reads the plug-in/device/default-input state synchronously. Never
  /// throws. UI callers should prefer `refreshAsync`, which keeps the HAL off
  /// the main thread.
  @discardableResult
  func refresh() -> AudioInputStatus {
    status = readStatus()
    return status
  }

  /// Background form of `refresh()`.
  ///
  /// The HAL read runs on the serial `halQueue`; the status update and
  /// `completion` are delivered on the main queue. A poll is also a settled
  /// reading for the automatic-restore guard, so the 60 s safety net keeps the
  /// guard armed across a lost HAL listener.
  func refreshAsync(completion: @escaping (AudioInputStatus) -> Void) {
    evaluate(deviceListChanged: false, completion: completion)
  }

  /// One attempt to make the virtual microphone the system default input.
  ///
  /// Writable-in-sandbox is unverified, so the caller must fall back to System
  /// Settings on `false`. No retry, no aggregate-device detour. Call on the
  /// main thread: the manual-switch event is recorded before the write so the
  /// guard ignores its own echo.
  func setAsDefault() -> Bool {
    precondition(Thread.isMainThread, "setAsDefault must run on the main thread")
    recordManualSwitchRequested()
    let current = readStatus()
    let attempt = attemptSwitch(from: current)
    status = attempt.status
    return attempt.switched
  }

  /// Background form of `setAsDefault()`: the caller's thread only hops to the
  /// main queue, the manual-switch event is recorded there, then one read and
  /// at most one write run on `halQueue`. The switch result and the refreshed
  /// status are delivered on the main queue.
  func setAsDefaultAsync(completion: @escaping (Bool) -> Void) {
    DispatchQueue.main.async { [weak self] in
      guard let self else {
        completion(false)
        return
      }
      self.recordManualSwitchRequested()
      self.halQueue.async { [self] in
        let attempt = self.attemptSwitch(from: self.readStatus())
        DispatchQueue.main.async { [self] in
          if self.isMonitoring {
            let reading = AudioInputGuard.Reading(
              status: attempt.status,
              appearedDeviceIDs: []
            )
            _ = self.guardEngine.apply(
              .settled(reading),
              at: Self.currentTime()
            )
          }
          self.publishReading(attempt.status)
          completion(attempt.switched)
        }
      }
    }
  }

  /// Records a user-initiated switch and pushes the resulting reading to the
  /// guard. Must run on the main thread, before the HAL write starts.
  private func recordManualSwitchRequested() {
    _ = guardEngine.apply(
      .manualSwitchRequested,
      at: Self.currentTime()
    )
  }

  /// Outcome of one one-shot switch attempt.
  private struct SwitchAttempt {
    var switched: Bool
    var status: AudioInputStatus
  }

  /// Decides and performs one switch over an already read status.
  ///
  /// A missing device or an unsettable property fails without a write; an
  /// already-default device succeeds without a second write. `noErr` from the
  /// write is not proof that the sandbox applied it: the default input is read
  /// again and the attempt only succeeds on a positive `isDefault == true`.
  /// An injected reader describes a synthetic environment and never writes the
  /// real system default input; an injected writer replaces the CoreAudio
  /// write even when both are present.
  private func attemptSwitch(from current: AudioInputStatus) -> SwitchAttempt {
    guard let deviceID = current.deviceID else {
      return SwitchAttempt(switched: false, status: current)
    }
    if current.isDefault == true {
      return SwitchAttempt(switched: true, status: current)
    }

    if let defaultInputWriter {
      guard defaultInputWriter(deviceID) else {
        return SwitchAttempt(switched: false, status: current)
      }
      return confirmedSwitchAttempt()
    }

    guard statusReader == nil else {
      // A synthetic environment without a writer: never touch the real HAL.
      return SwitchAttempt(switched: false, status: current)
    }

    guard wouldWriteRealHAL else {
      NSLog("%@", "[AudioInput] guard restore refused under XCTest")
      return SwitchAttempt(switched: false, status: current)
    }

    let systemObject = AudioObjectID(kAudioObjectSystemObject)
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultInputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: 0
    )
    var settable = DarwinBoolean(false)
    guard AudioObjectIsPropertySettable(systemObject, &address, &settable) == noErr,
          settable.boolValue
    else { return SwitchAttempt(switched: false, status: current) }

    var value = deviceID
    let size = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectSetPropertyData(
      systemObject, &address, 0, nil, size, &value
    ) == noErr else { return SwitchAttempt(switched: false, status: current) }
    return confirmedSwitchAttempt()
  }

  // MARK: - Test-host write refusal

  /// True only for the production combination: no injected reader, no
  /// injected writer and not running inside an XCTest host. Any injected seam
  /// is synthetic, and the app-hosted test runner must never change the
  /// developer's real default input.
  static func wouldWriteRealDefaultInput(
    hasStatusReader: Bool,
    hasWriter: Bool,
    underXCTest: Bool
  ) -> Bool {
    !underXCTest && !hasStatusReader && !hasWriter
  }

  /// Read-only truth for this monitor instance. RunnerTests assert this
  /// without ever attempting a real write.
  var wouldWriteRealHAL: Bool {
    Self.wouldWriteRealDefaultInput(
      hasStatusReader: statusReader != nil,
      hasWriter: defaultInputWriter != nil,
      underXCTest: Self.isRunningUnderXCTest
    )
  }

  static var isRunningUnderXCTest: Bool {
#if DEBUG
    NSClassFromString("XCTestCase") != nil
      || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
#else
    false
#endif
  }

  /// Re-reads the default input after a write reported success. Only a
  /// readable `isDefault == true` confirms it: `false` (the write was silently
  /// ignored) and `nil` (unreadable) both fail closed.
  private func confirmedSwitchAttempt() -> SwitchAttempt {
    let confirmed = readStatus()
    return SwitchAttempt(
      switched: confirmed.isDefault == true,
      status: confirmed
    )
  }

  /// Starts (or retargets) the property listeners. Idempotent: a second call
  /// only replaces the callback and never starts a second setup.
  ///
  /// Call on the main thread. All HAL work — the system listeners, the plug-in
  /// lookup and the plug-in listener — runs on the serial `halQueue`; only the
  /// finished snapshot is published back on the main queue, which is why
  /// `isMonitoring` turns true asynchronously.
  func startMonitoring(onChange: @escaping (AudioInputStatus) -> Void) {
    self.onChange = onChange
    switch phase {
    case .starting, .running:
      return
    case .idle:
      break
    }
    pendingDeviceListChanged = false

    monitorGeneration &+= 1
    let generation = monitorGeneration
    phase = .starting(generation)

    halQueue.async { [self] in
      let queue = DispatchQueue.main
      let systemObject = AudioObjectID(kAudioObjectSystemObject)
      let systemBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.scheduleCallback()
      }
      let addedSystem = AudioObjectAddPropertyListenerBlock(
        systemObject, &systemDefaultAddress, queue, systemBlock
      ) == noErr

      let deviceListBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.noteDeviceListChanged()
      }
      let addedDeviceList = AudioObjectAddPropertyListenerBlock(
        systemObject, &systemDeviceListAddress, queue, deviceListBlock
      ) == noErr

      // A driver (un)install needs a coreaudiod restart, so the plug-in list is
      // not watched; only the devices of an already-present plug-in. Status
      // changes are pushed natively; the Dart 60 s fallback poll plus the
      // guard's own evaluations are the outer safety net and also feed the
      // guard. The lookup is a HAL read and must stay off the main thread.
      var pluginObject: AudioObjectID?
      var listenerBlock: AudioObjectPropertyListenerBlock?
      if let plugin = resolvePluginObject(bundleID: Self.pluginBundleID) {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
          self?.scheduleCallback()
        }
        if AudioObjectAddPropertyListenerBlock(
          plugin, &pluginDeviceListAddress, queue, block
        ) == noErr {
          pluginObject = plugin
          listenerBlock = block
        }
      }

      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        guard case .starting(let token) = self.phase,
              token == generation
        else {
          // A stop landed while this setup ran, so the monitor is already
          // idle again. Drop the handles instead of publishing them; the
          // listeners themselves are harmless but must not outlive the start.
          if addedSystem {
            AudioObjectRemovePropertyListenerBlock(
              systemObject, &self.systemDefaultAddress, queue, systemBlock
            )
          }
          if addedDeviceList {
            AudioObjectRemovePropertyListenerBlock(
              systemObject, &self.systemDeviceListAddress, queue, deviceListBlock
            )
          }
          if let pluginObject, let listenerBlock {
            AudioObjectRemovePropertyListenerBlock(
              pluginObject, &self.pluginDeviceListAddress, queue, listenerBlock
            )
          }
          return
        }
        if addedSystem {
          self.systemListenerBlock = systemBlock
        }
        if addedDeviceList {
          self.systemDeviceListBlock = deviceListBlock
        }
        if let pluginObject, let listenerBlock {
          self.pluginListenerBlock = listenerBlock
          self.pluginObjectID = pluginObject
        }
        self.phase = .running
        // Establish the baseline and arm the guard on start, but only when the
        // switch is on: a disabled guard must not probe the HAL at startup.
        if self.guardEngine.isEnabled {
          self.pendingDeviceListChanged = false
          self.runEvaluation(deviceListChanged: false)
        }
      }
    }
  }

  /// Stops every listener this monitor added. Idempotent; call on the main
  /// thread. Bumping the generation makes an in-flight start completion
  /// discard itself instead of re-enabling the monitor.
  func stopMonitoring() {
    monitorGeneration &+= 1
    phase = .idle
    debounceWorkItem?.cancel()
    debounceWorkItem = nil
    pendingDeviceListChanged = false
    lastKnownSystemDevices = nil
    let queue = DispatchQueue.main
    if let block = systemListenerBlock {
      AudioObjectRemovePropertyListenerBlock(
        AudioObjectID(kAudioObjectSystemObject),
        &systemDefaultAddress,
        queue,
        block
      )
      systemListenerBlock = nil
    }
    if let block = systemDeviceListBlock {
      AudioObjectRemovePropertyListenerBlock(
        AudioObjectID(kAudioObjectSystemObject),
        &systemDeviceListAddress,
        queue,
        block
      )
      systemDeviceListBlock = nil
    }
    if let block = pluginListenerBlock, let objectID = pluginObjectID {
      AudioObjectRemovePropertyListenerBlock(
        objectID, &pluginDeviceListAddress,
        queue,
        block
      )
      pluginListenerBlock = nil
    }
    pluginObjectID = nil
  }

  deinit {
    // Safety net only: the app stops the listener explicitly on quit, and the
    // test seam never starts one on the shared probe.
    stopMonitoring()
  }

  // MARK: - Status publication, observers and the automatic guard

  /// Monotonic clock for the guard's attribution and breaker windows.
  static func currentTime() -> TimeInterval {
    ProcessInfo.processInfo.systemUptime
  }

  /// Applies the automatic-restore switch. A same-value call is a no-op and
  /// does not re-read the HAL; a real change records the transition and, when
  /// enabling while monitoring, evaluates once to arm the guard. Returns the
  /// value actually applied.
  @discardableResult
  func setAutoRestoreEnabled(_ enabled: Bool) -> Bool {
    if enabled == guardEngine.isEnabled {
      return guardEngine.isEnabled
    }
    _ = guardEngine.apply(.enabledChanged(enabled), at: Self.currentTime())
    // A real switch change clears the appearance window: devices that arrived
    // while the guard was off must not be attributed after it turns on.
    lastKnownSystemDevices = nil
    NSLog("%@", "[AudioInput] auto-restore \(enabled ? "on" : "off")")
    if enabled, isMonitoring {
      pendingDeviceListChanged = false
      runEvaluation(deviceListChanged: false)
    }
    return guardEngine.isEnabled
  }

  func addStatusObserver(
    _ observer: @escaping (AudioInputStatus) -> Void
  ) -> UUID {
    let token = UUID()
    statusObservers[token] = observer
    return token
  }

  func removeStatusObserver(_ id: UUID) {
    statusObservers.removeValue(forKey: id)
  }

  /// Records a device-list HAL notification. Only a running monitor may set
  /// the pending flag: a notification seen while the start is still resolving
  /// its plug-in must not authorize a later steal.
  func noteDeviceListChanged() {
    guard isMonitoring else { return }
    pendingDeviceListChanged = true
    scheduleCallback()
  }

  /// Test/driver entry for one evaluation. A pending device-list notification
  /// is consumed once at entry and cleared.
  func runEvaluation(deviceListChanged: Bool) {
    evaluate(deviceListChanged: deviceListChanged, completion: nil)
  }

  /// The single read → guard → publish path.
  ///
  /// The HAL reads (`statusReader` and the device list) run on `halQueue`;
  /// the guard, `status`, observers, `onChange` and `completion` all run on
  /// the main queue. `pendingDeviceListChanged` is consumed once and cleared.
  private func evaluate(
    deviceListChanged: Bool,
    completion: ((AudioInputStatus) -> Void)?
  ) {
    let calledOnMain = Thread.isMainThread
    var entryHint = deviceListChanged
    if calledOnMain {
      let pending = pendingDeviceListChanged
      pendingDeviceListChanged = false
      entryHint = entryHint || pending
    }

    halQueue.async { [self] in
      let next = readStatus()
      let devices = readSystemDevices()
      DispatchQueue.main.async { [self] in
        var listChanged = entryHint
        if !calledOnMain {
          let pending = pendingDeviceListChanged
          pendingDeviceListChanged = false
          listChanged = listChanged || pending
        }

        if isMonitoring {
          let now = Self.currentTime()
          if listChanged {
            _ = guardEngine.apply(.deviceListChanged, at: now)
          }
          let appeared: Set<AudioDeviceID>
          if let devices, let lastKnown = lastKnownSystemDevices {
            appeared = Set(devices).subtracting(lastKnown)
          } else {
            appeared = []
          }
          let reading = AudioInputGuard.Reading(
            status: next,
            appearedDeviceIDs: appeared
          )
          let decision = guardEngine.apply(.settled(reading), at: now)
          if let devices {
            // Every settled reading rebuilds the device baseline, including
            // the initial one, so the first real device change has an
            // `appeared` set.
            lastKnownSystemDevices = Set(devices)
          }
          if decision.didTripBreaker {
            NSLog("%@", "[AudioInput] input guard paused 60 s")
            autoRestorePausedHandler?()
          }
          if case .restore = decision.action, let target = next.deviceID {
            NSLog("%@", "[AudioInput] guard restore -> device \(target)")
            restoreDefaultInput(from: next)
          }
        }

        publishReading(next)
        completion?(next)
      }
    }
  }

  /// Runs one guard-initiated switch attempt off the main thread, then feeds
  /// the post-write reading back into the guard as a settled reading and
  /// publishes it. The guard's own-switch echo window ignores a failed write's
  /// reading, so a failure is never retried automatically.
  private func restoreDefaultInput(from current: AudioInputStatus) {
    halQueue.async { [self] in
      let attempt = attemptSwitch(from: current)
      DispatchQueue.main.async { [self] in
        if isMonitoring {
          let reading = AudioInputGuard.Reading(
            status: attempt.status,
            appearedDeviceIDs: []
          )
          _ = guardEngine.apply(.settled(reading), at: Self.currentTime())
        }
        publishReading(attempt.status)
      }
    }
  }

  private func publishReading(_ next: AudioInputStatus) {
    status = next
    for observer in statusObservers.values {
      observer(next)
    }
    onChange?(next)
  }

  /// Reads the full audio device list. The injected reader wins; otherwise a
  /// synthetic status reader without a list seam returns nil (tests never
  /// touch the HAL) and production reads CoreAudio.
  private func readSystemDevices() -> [AudioDeviceID]? {
    if let systemDeviceListReader {
      return systemDeviceListReader()
    }
    if statusReader != nil { return nil }
    return Self.systemDevices()
  }

  private static func systemDevices() -> [AudioDeviceID]? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: 0
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size
    ) == noErr else { return nil }
    let count = Int(size) / MemoryLayout<AudioDeviceID>.size
    guard count > 0 else { return [] }
    var devices = [AudioDeviceID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject),
      &address,
      0,
      nil,
      &size,
      &devices
    ) == noErr else { return nil }
    return devices
  }

  // MARK: - CoreAudio helpers

  /// Plug-in object IDs whose bundle ID equals `bundleID`.
  ///
  /// `nil` = the system plug-in list could not be read; `[]` = HAL answered
  /// but nothing matched.
  private static func matchingPluginObjects(bundleID: String) -> [AudioObjectID]? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyPlugInList,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: 0
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size
    ) == noErr else { return nil }
    let count = Int(size) / MemoryLayout<AudioObjectID>.size
    guard count > 0 else { return [] }
    var plugins = [AudioObjectID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject),
      &address,
      0,
      nil,
      &size,
      &plugins
    ) == noErr else { return nil }

    var matches: [AudioObjectID] = []
    for plugin in plugins {
      var bundleAddress = AudioObjectPropertyAddress(
        mSelector: kAudioPlugInPropertyBundleID,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: 0
      )
      var bundle: Unmanaged<CFString>?
      var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
      guard AudioObjectGetPropertyData(
        plugin, &bundleAddress, 0, nil, &bundleSize, &bundle
      ) == noErr,
        let value = bundle?.takeRetainedValue(),
        (value as String) == bundleID
      else { continue }
      matches.append(plugin)
    }
    return matches
  }

  private static func pluginObjectID(bundleID: String) -> AudioObjectID? {
    matchingPluginObjects(bundleID: bundleID)?.first
  }

  /// The plug-in lookup seam. Production walks the HAL plug-in list; the
  /// injected form runs on the same background queue so a test observes the
  /// production threading, not a main-thread shortcut.
  private func resolvePluginObject(bundleID: String) -> AudioObjectID? {
    if let pluginObjectLookup {
      return pluginObjectLookup(bundleID)
    }
    return Self.pluginObjectID(bundleID: bundleID)
  }

  private static func defaultInputDevice() -> AudioDeviceID? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultInputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: 0
    )
    var device = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device
    ) == noErr else { return nil }
    return device
  }

  private static func deviceName(_ device: AudioDeviceID) -> String? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyDeviceNameCFString,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: 0
    )
    var name: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(
      device, &address, 0, nil, &size, &name
    ) == noErr, let value = name?.takeRetainedValue() else { return nil }
    let text = (value as String).trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? nil : text
  }

  /// Debounced notification: HAL can fire several blocks for one change.
  private func scheduleCallback() {
    guard isMonitoring else { return }
    debounceWorkItem?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.debounceWorkItem = nil
      guard self.isMonitoring else { return }
      // The evaluation runs its HAL read off the main thread and publishes the
      // status, observers and guard decision back on the main queue.
      self.runEvaluation(deviceListChanged: false)
    }
    debounceWorkItem = work
    DispatchQueue.main.asyncAfter(
      deadline: .now() + Self.debounceInterval,
      execute: work
    )
  }
}

// MARK: - Pure guard engine

/// The automatic default-input guard decision, isolated from CoreAudio and
/// from the clock: callers pass the time with each event, so every rule is
/// unit-testable with synthetic readings.
struct AudioInputGuard {
  static let attributionWindow: TimeInterval = 2.0
  static let ownSwitchSettleWindow: TimeInterval = 2.0
  static let breakerWindow: TimeInterval = 10.0
  static let breakerLimit: Int = 3
  static let breakerPause: TimeInterval = 60.0
  static let defaultEnabled = false
  /// Floating-point slack for window boundaries: subtracting two timestamps can
  /// land a few ULPs below an exact interval (for example
  /// `5.1 - 3.1 == 1.9999999999999996`).
  private static let boundaryTolerance: TimeInterval = 1e-6

  struct Reading {
    var status: AudioInputStatus
    var appearedDeviceIDs: Set<AudioDeviceID>
  }

  enum Event {
    case settled(Reading)
    case deviceListChanged
    case enabledChanged(Bool)
    case manualSwitchRequested
  }

  enum Action {
    case none
    case restore
  }

  struct Decision {
    var action: Action
    var isPaused: Bool
    var didTripBreaker: Bool

    static let none = Decision(
      action: .none,
      isPaused: false,
      didTripBreaker: false
    )
  }

  private(set) var isEnabled: Bool
  /// "The last stable default input was ours". Not sticky: an unattributable
  /// foreign reading revokes it until an own reading or an explicit manual
  /// switch request re-arms it.
  private(set) var previousStableWasOurs = false

  private var lastOwnSwitchAt: TimeInterval?
  private var lastDeviceListChangeAt: TimeInterval?
  private var restoreTimes: [TimeInterval] = []
  private var pausedUntil: TimeInterval?
  private var lastObservedDefaultDeviceID: AudioDeviceID?

  init(isEnabled: Bool = AudioInputGuard.defaultEnabled) {
    self.isEnabled = isEnabled
  }

  @discardableResult
  mutating func apply(_ event: Event, at now: TimeInterval) -> Decision {
    switch event {
    case .enabledChanged(let value):
      guard value != isEnabled else {
        // A same-value push (startup seeding, repeated UI calls) must not clear
        // the attribution window or any other timing state.
        return Decision.none
      }
      isEnabled = value
      lastDeviceListChangeAt = nil
      lastOwnSwitchAt = nil
      restoreTimes.removeAll()
      pausedUntil = nil
      return Decision.none

    case .deviceListChanged:
      lastDeviceListChangeAt = now
      return Decision.none

    case .manualSwitchRequested:
      lastOwnSwitchAt = now
      previousStableWasOurs = true
      return Decision.none

    case .settled(let reading):
      return applySettled(reading, at: now)
    }
  }

  private mutating func applySettled(
    _ reading: Reading,
    at now: TimeInterval
  ) -> Decision {
    let status = reading.status
    // An unreadable default input fails closed: no restore and no revocation.
    guard let defaultID = status.defaultDeviceID else {
      return Decision.none
    }
    defer { lastObservedDefaultDeviceID = defaultID }

    let isOurs = status.pluginInstalled
      && status.deviceID != nil
      && defaultID == status.deviceID
    if isOurs {
      previousStableWasOurs = true
      // Once our own restore/switch settles on our device, the triggering
      // device-list change has been consumed; clear it so an immediate manual
      // switch away within the 2 s attribution window is not misattributed as
      // another system-caused change.
      if lastOwnSwitchAt != nil {
        lastDeviceListChangeAt = nil
      }
      // A confirmed own reading ends the own-switch echo window.
      lastOwnSwitchAt = nil
      return Decision.none
    }

    if let lastOwnSwitchAt,
       now - lastOwnSwitchAt
         < Self.ownSwitchSettleWindow - Self.boundaryTolerance {
      // The system is still settling after our own write (or reporting a
      // failed write). Until a confirmed own reading arrives or the 2 s window
      // expires, this reading neither restores nor revokes eligibility. A
      // device-list change inside the window is still the echo of that write
      // and must not shorten it.
      return Decision.none
    }

    let defaultChanged =
      lastObservedDefaultDeviceID != nil
      && defaultID != lastObservedDefaultDeviceID
    let listChangedRecently =
      lastDeviceListChangeAt.map { now - $0 <= Self.attributionWindow } ?? false
    let appearedNewDefault =
      defaultChanged && reading.appearedDeviceIDs.contains(defaultID)
    let systemCaused = listChangedRecently || appearedNewDefault

    guard systemCaused else {
      // An unattributable foreign default reading is a manual switch: yield
      // and revoke eligibility until an own reading or manual request re-arms.
      previousStableWasOurs = false
      return Decision.none
    }

    guard isEnabled,
          previousStableWasOurs,
          status.pluginInstalled,
          status.deviceID != nil
    else {
      return Decision.none
    }

    if let until = pausedUntil {
      if now < until {
        return Decision(action: .none, isPaused: true, didTripBreaker: false)
      }
      pausedUntil = nil
    }

    restoreTimes.removeAll { now - $0 > Self.breakerWindow }
    restoreTimes.append(now)
    var didTrip = false
    if restoreTimes.count > Self.breakerLimit {
      pausedUntil = now + Self.breakerPause
      restoreTimes.removeAll()
      didTrip = true
    }
    lastOwnSwitchAt = now
    let pausedNow = pausedUntil.map { now < $0 } ?? false
    return Decision(
      action: .restore,
      isPaused: pausedNow,
      didTripBreaker: didTrip
    )
  }
}
