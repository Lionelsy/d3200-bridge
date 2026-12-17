import CoreAudio
import XCTest
@testable import Soundcore_Manager

/// The automatic default-input guard: the pure four-condition decision engine
/// and the monitor glue around it.
///
/// Every reading comes from injected seams, so no test here reads or writes the
/// real system default input. The app-hosted runner would refuse a real write
/// anyway, and the truth table below pins that refusal.
final class AudioInputGuardTests: XCTestCase {
  // MARK: - Synthetic readings

  private let virtualDevice: AudioDeviceID = 42
  private let otherDevice: AudioDeviceID = 99

  /// Builds one synthetic reading field by field so the tests do not depend on
  /// the declaration order of the status struct.
  private func status(
    supported: Bool = true,
    pluginInstalled: Bool = true,
    deviceID: AudioDeviceID?,
    isDefault: Bool?,
    name: String? = nil,
    defaultDeviceID: AudioDeviceID?
  ) -> AudioInputStatus {
    var value = AudioInputStatus.unsupported
    value.supported = supported
    value.pluginInstalled = pluginInstalled
    value.deviceID = deviceID
    value.isDefault = isDefault
    value.defaultInputName = name
    value.defaultDeviceID = defaultDeviceID
    return value
  }

  private func ours() -> AudioInputStatus {
    status(
      deviceID: virtualDevice,
      isDefault: true,
      name: "Virtual Mic",
      defaultDeviceID: virtualDevice
    )
  }

  private func otherDefault(
    pluginInstalled: Bool = true,
    deviceID: AudioDeviceID? = 42,
    defaultDeviceID: AudioDeviceID? = 99
  ) -> AudioInputStatus {
    status(
      pluginInstalled: pluginInstalled,
      deviceID: deviceID,
      isDefault: false,
      name: "MacBook Pro Microphone",
      defaultDeviceID: defaultDeviceID
    )
  }

  private func settled(
    _ status: AudioInputStatus,
    appeared: Set<AudioDeviceID> = []
  ) -> AudioInputGuard.Event {
    .settled(
      AudioInputGuard.Reading(status: status, appearedDeviceIDs: appeared)
    )
  }

  private func isRestore(_ decision: AudioInputGuard.Decision) -> Bool {
    if case .restore = decision.action { return true }
    return false
  }

  private func isNone(_ decision: AudioInputGuard.Decision) -> Bool {
    if case .none = decision.action { return true }
    return false
  }

  /// Enable the guard (a real change) and arm it with one stable own reading.
  private func armedEngine() -> AudioInputGuard {
    var engine = AudioInputGuard()
    _ = engine.apply(.enabledChanged(true), at: 0)
    let decision = engine.apply(settled(ours()), at: 0.1)
    XCTAssertTrue(isNone(decision), "an own reading never restores by itself")
    XCTAssertTrue(engine.previousStableWasOurs)
    return engine
  }

  // MARK: - Four conditions

  func testAllFourConditionsProduceOneRestore() {
    var engine = armedEngine()

    _ = engine.apply(.deviceListChanged, at: 1.0)
    let decision = engine.apply(settled(otherDefault()), at: 1.1)

    XCTAssertTrue(isRestore(decision))
    XCTAssertFalse(decision.didTripBreaker)
    XCTAssertFalse(decision.isPaused)
  }

  func testTheSwitchOffIsTheOnlyMissingConditionThatNeverRestores() {
    var engine = AudioInputGuard()
    XCTAssertFalse(
      AudioInputGuard.defaultEnabled,
      "the guard is opt-in; a new install must not steal the input"
    )
    XCTAssertFalse(engine.isEnabled)

    _ = engine.apply(settled(ours()), at: 0.1)
    _ = engine.apply(.deviceListChanged, at: 1.0)
    XCTAssertTrue(isNone(engine.apply(settled(otherDefault()), at: 1.1)))
  }

  func testAnUnknownPreviousDefaultNeverRestores() {
    var engine = AudioInputGuard()
    _ = engine.apply(.enabledChanged(true), at: 0)

    // The first stable reading belongs to another device: we were not the
    // previous default, so the user was already on some other microphone.
    XCTAssertTrue(isNone(engine.apply(settled(otherDefault()), at: 0.1)))
    XCTAssertFalse(engine.previousStableWasOurs)

    _ = engine.apply(.deviceListChanged, at: 1.0)
    XCTAssertTrue(isNone(engine.apply(settled(otherDefault()), at: 1.1)))
  }

  func testAMissingTargetDeviceNeverRestores() {
    var engine = armedEngine()

    _ = engine.apply(.deviceListChanged, at: 1.0)
    XCTAssertTrue(
      isNone(
        engine.apply(
          settled(otherDefault(pluginInstalled: false, deviceID: nil)),
          at: 1.1
        )
      ),
      "only a bundle-ID verified virtual microphone may be restored to"
    )
  }

  func testNoAttributionNeverRestores() {
    var engine = armedEngine()

    // No device-list change and no brand-new default: the user picked another
    // microphone in System Settings, so the guard yields.
    XCTAssertTrue(isNone(engine.apply(settled(otherDefault()), at: 6.0)))
  }

  // MARK: - Yielding to a manual switch

  func testAManualSwitchYieldsAndIsNeverStolenBack() {
    var engine = armedEngine()

    XCTAssertTrue(isNone(engine.apply(settled(otherDefault()), at: 1.0)))
    XCTAssertFalse(
      engine.previousStableWasOurs,
      "an unattributable reading revokes the restore eligibility"
    )

    _ = engine.apply(.deviceListChanged, at: 5.0)
    XCTAssertTrue(isNone(engine.apply(settled(otherDefault()), at: 5.1)))
    _ = engine.apply(.deviceListChanged, at: 7.0)
    XCTAssertTrue(isNone(engine.apply(settled(otherDefault()), at: 7.1)))
  }

  // MARK: - Same-value pushes

  func testASameValueEnabledPushKeepsTheAttributionWindow() {
    var engine = AudioInputGuard()
    _ = engine.apply(.enabledChanged(true), at: 0.5)
    _ = engine.apply(settled(ours()), at: 1.0)
    _ = engine.apply(.deviceListChanged, at: 1.3)

    // The startup path pushes the persisted value again after a HAL change has
    // already opened the attribution window. A same-value push must not clear
    // that window, or the reading below loses its attribution.
    XCTAssertTrue(isNone(engine.apply(.enabledChanged(true), at: 1.35)))
    XCTAssertTrue(isRestore(engine.apply(settled(otherDefault()), at: 1.4)))
  }

  func testARealEnabledChangeClearsTheBreakerState() {
    var engine = armedEngine()

    for index in 0..<4 {
      let base = 1.0 + Double(index) * 2.0
      _ = engine.apply(.deviceListChanged, at: base)
      let decision = engine.apply(settled(otherDefault()), at: base + 0.1)
      XCTAssertTrue(isRestore(decision), "restore \(index + 1)")
      if index == 3 {
        XCTAssertTrue(decision.didTripBreaker)
      }
    }

    // Turning the switch off and on again is a real change: it clears the
    // restore history and the pause, so the next attributed change restores.
    XCTAssertTrue(isNone(engine.apply(.enabledChanged(false), at: 8.0)))
    XCTAssertTrue(isNone(engine.apply(.enabledChanged(true), at: 8.1)))
    _ = engine.apply(settled(ours()), at: 8.2)
    _ = engine.apply(.deviceListChanged, at: 9.0)
    let decision = engine.apply(settled(otherDefault()), at: 9.1)

    XCTAssertTrue(isRestore(decision))
    XCTAssertFalse(
      decision.didTripBreaker,
      "the trip counter must not survive a real switch change"
    )
    XCTAssertFalse(decision.isPaused)
  }

  // MARK: - Own-switch echo

  func testAConfirmedOwnReadingClosesTheEchoWindow() {
    var engine = AudioInputGuard()
    _ = engine.apply(.enabledChanged(true), at: 19.0)

    // The user clicks "set as default"; the write lands 0.5 s later.
    _ = engine.apply(.manualSwitchRequested, at: 20.0)
    _ = engine.apply(settled(ours()), at: 20.5)

    // 21.1 − 20.0 = 1.1 s would still sit inside the settle window; the
    // confirmed own reading has to end it, otherwise this change is swallowed.
    _ = engine.apply(.deviceListChanged, at: 21.0)
    XCTAssertTrue(isRestore(engine.apply(settled(otherDefault()), at: 21.1)))
  }

  func testTheOwnSwitchEchoIsIgnoredUntilTheWindowCloses() {
    var engine = armedEngine()
    _ = engine.apply(.deviceListChanged, at: 1.0)
    XCTAssertTrue(isRestore(engine.apply(settled(otherDefault()), at: 1.1)))

    // The engine wrote at 1.1; the same reading arriving 1.0 s later is the
    // echo of the device list settling, not a user action.
    XCTAssertTrue(isNone(engine.apply(settled(otherDefault()), at: 2.1)))
    XCTAssertTrue(
      engine.previousStableWasOurs,
      "an echo must not revoke the restore eligibility"
    )

    // A confirmed own reading ends the window; the next attributed change
    // restores again.
    _ = engine.apply(settled(ours()), at: 2.3)
    _ = engine.apply(.deviceListChanged, at: 3.0)
    XCTAssertTrue(isRestore(engine.apply(settled(otherDefault()), at: 3.1)))
  }

  func testADeviceListChangeInsideTheEchoWindowDoesNotShortenIt() {
    var engine = armedEngine()
    _ = engine.apply(.deviceListChanged, at: 1.0)
    XCTAssertTrue(isRestore(engine.apply(settled(otherDefault()), at: 1.1)))

    // 0.4 s after the restore the device list settles again; the foreign
    // reading 0.1 s later is still the echo of our own write.
    _ = engine.apply(.deviceListChanged, at: 1.5)
    let echo = engine.apply(settled(otherDefault()), at: 1.6)
    XCTAssertTrue(isNone(echo))
    XCTAssertFalse(echo.didTripBreaker)
    XCTAssertFalse(echo.isPaused)
    XCTAssertTrue(
      engine.previousStableWasOurs,
      "an echo must not revoke the restore eligibility"
    )

    // A burst of device-list events inside the same 2.0 s window must stay
    // ignored and must not trip the breaker.
    var restores = 1
    var tripped = echo.didTripBreaker
    var paused = echo.isPaused
    for step in 0..<3 {
      let listTime = 1.8 + Double(step) * 0.3
      _ = engine.apply(.deviceListChanged, at: listTime)
      let decision = engine.apply(settled(otherDefault()), at: listTime + 0.1)
      XCTAssertTrue(isNone(decision), "burst step \(step + 2)")
      if isRestore(decision) { restores += 1 }
      if decision.didTripBreaker { tripped = true }
      if decision.isPaused { paused = true }
    }
    XCTAssertEqual(restores, 1)
    XCTAssertFalse(
      tripped,
      "a burst inside the echo window must not trip the breaker"
    )
    XCTAssertFalse(paused)

    // Once the 2.0 s window has passed, a fresh attributed change restores.
    _ = engine.apply(.deviceListChanged, at: 3.2)
    let afterWindow = engine.apply(settled(otherDefault()), at: 3.3)
    XCTAssertTrue(isRestore(afterWindow))
    XCTAssertFalse(afterWindow.didTripBreaker)
  }

  // MARK: - Breaker

  func testTheBreakerPausesAfterTheFourthRestoreWithinTenSeconds() {
    var engine = armedEngine()

    for index in 0..<4 {
      let base = 1.0 + Double(index) * 2.0
      _ = engine.apply(.deviceListChanged, at: base)
      let decision = engine.apply(settled(otherDefault()), at: base + 0.1)
      XCTAssertTrue(isRestore(decision), "restore \(index + 1)")
      if index < 3 {
        XCTAssertFalse(decision.isPaused)
        XCTAssertFalse(decision.didTripBreaker)
      } else {
        XCTAssertTrue(decision.isPaused, "the fourth restore pauses the guard")
        XCTAssertTrue(decision.didTripBreaker)
      }
    }

    // Still inside the 60 s pause, and outside the own-switch window: no steal.
    _ = engine.apply(.deviceListChanged, at: 9.4)
    let paused = engine.apply(settled(otherDefault()), at: 9.5)
    XCTAssertTrue(isNone(paused))
    XCTAssertTrue(paused.isPaused)

    // After the pause expires a confirmed own reading re-arms the guard.
    _ = engine.apply(settled(ours()), at: 68.0)
    _ = engine.apply(.deviceListChanged, at: 68.5)
    let resumed = engine.apply(settled(otherDefault()), at: 68.6)
    XCTAssertTrue(isRestore(resumed))
    XCTAssertFalse(resumed.isPaused)
    XCTAssertFalse(
      resumed.didTripBreaker,
      "the old restores are outside the ten second window and must be pruned"
    )
  }

  // MARK: - Attribution sources

  func testANewlyAppearedDefaultDeviceRestoresWithoutAListChangeEvent() {
    var engine = armedEngine()

    // The new default input is a device that did not exist on the previous
    // stable reading; that alone attributes the change to the system.
    let decision = engine.apply(
      settled(otherDefault(), appeared: [otherDevice]),
      at: 5.0
    )
    XCTAssertTrue(isRestore(decision))
  }

  func testAnUnreadableDefaultInputNeverRestoresAndKeepsEligibility() {
    var engine = armedEngine()

    let unknown = engine.apply(
      settled(otherDefault(defaultDeviceID: nil)),
      at: 1.0
    )
    XCTAssertTrue(isNone(unknown), "an unreadable default fails closed")
    XCTAssertTrue(
      engine.previousStableWasOurs,
      "an unreadable reading must not revoke the eligibility"
    )

    _ = engine.apply(.deviceListChanged, at: 1.5)
    XCTAssertTrue(isRestore(engine.apply(settled(otherDefault()), at: 1.6)))
  }

  func testTheFirstReadingOnlyEstablishesTheBaseline() {
    var engine = AudioInputGuard()
    _ = engine.apply(.enabledChanged(true), at: 0)

    XCTAssertTrue(isNone(engine.apply(settled(otherDefault()), at: 1.0)))
    XCTAssertFalse(engine.previousStableWasOurs)

    _ = engine.apply(.deviceListChanged, at: 2.0)
    XCTAssertTrue(isNone(engine.apply(settled(otherDefault()), at: 2.1)))
  }

  func testEligibilityFollowsEveryStableReading() {
    var engine = armedEngine()

    // A manual switch revokes the eligibility …
    XCTAssertTrue(isNone(engine.apply(settled(otherDefault()), at: 3.0)))
    XCTAssertFalse(engine.previousStableWasOurs)

    // … and a later own reading arms it again.
    XCTAssertTrue(isNone(engine.apply(settled(ours()), at: 4.0)))
    XCTAssertTrue(engine.previousStableWasOurs)

    _ = engine.apply(.deviceListChanged, at: 5.0)
    XCTAssertTrue(isRestore(engine.apply(settled(otherDefault()), at: 5.1)))
  }

  // MARK: - Synthetic environment for the monitor glue

  /// Thread-safe HAL seams: the monitor reads them on its serial queue and
  /// writes through the injected writer.
  private final class SyntheticEnvironment {
    private let lock = NSLock()
    private var currentStatus: AudioInputStatus
    private var currentDevices: [AudioDeviceID]?
    private var writeRecords: [AudioDeviceID] = []
    private var statusReads = 0
    private var writesSucceed = true
    private var writesApply = false

    init(status: AudioInputStatus, devices: [AudioDeviceID]?) {
      self.currentStatus = status
      self.currentDevices = devices
    }

    var status: AudioInputStatus {
      get {
        lock.lock()
        defer { lock.unlock() }
        return currentStatus
      }
      set {
        lock.lock()
        currentStatus = newValue
        lock.unlock()
      }
    }

    var devices: [AudioDeviceID]? {
      get {
        lock.lock()
        defer { lock.unlock() }
        return currentDevices
      }
      set {
        lock.lock()
        currentDevices = newValue
        lock.unlock()
      }
    }

    var readCount: Int {
      lock.lock()
      defer { lock.unlock() }
      return statusReads
    }

    var writeCount: Int {
      lock.lock()
      defer { lock.unlock() }
      return writeRecords.count
    }

    var writeTargets: [AudioDeviceID] {
      lock.lock()
      defer { lock.unlock() }
      return writeRecords
    }

    func configureWrites(succeed: Bool, apply: Bool) {
      lock.lock()
      writesSucceed = succeed
      writesApply = apply
      lock.unlock()
    }

    func read() -> AudioInputStatus {
      lock.lock()
      statusReads += 1
      let value = currentStatus
      lock.unlock()
      return value
    }

    func readDevices() -> [AudioDeviceID]? {
      lock.lock()
      defer { lock.unlock() }
      return currentDevices
    }

    func write(_ device: AudioDeviceID) -> Bool {
      lock.lock()
      writeRecords.append(device)
      let succeeds = writesSucceed
      if succeeds && writesApply {
        currentStatus.isDefault = true
        currentStatus.defaultDeviceID = device
      }
      lock.unlock()
      return succeeds
    }
  }

  private func makeMonitor(
    _ environment: SyntheticEnvironment,
    pluginObjectLookup: ((String) -> AudioObjectID?)? = { _ in nil }
  ) -> AudioInputMonitor {
    let monitor = AudioInputMonitor(
      statusReader: environment.read,
      defaultInputWriter: environment.write,
      pluginObjectLookup: pluginObjectLookup,
      systemDeviceListReader: environment.readDevices
    )
    monitor.startMonitoring { _ in }
    addTeardownBlock { monitor.stopMonitoring() }
    XCTAssertTrue(spinRunLoop { monitor.isMonitoring })
    return monitor
  }

  @discardableResult
  private func spinRunLoop(
    timeout: TimeInterval = 2,
    until condition: () -> Bool
  ) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    return condition()
  }

  // MARK: - Write guard

  func testTheWriteGuardRefusesTheRealHalInsideATestHost() {
    for hasStatusReader in [false, true] {
      for hasWriter in [false, true] {
        XCTAssertFalse(
          AudioInputMonitor.wouldWriteRealDefaultInput(
            hasStatusReader: hasStatusReader,
            hasWriter: hasWriter,
            underXCTest: true
          ),
          "reader=\(hasStatusReader) writer=\(hasWriter): a test host never writes the real HAL"
        )
      }
    }
    XCTAssertTrue(
      AudioInputMonitor.wouldWriteRealDefaultInput(
        hasStatusReader: false,
        hasWriter: false,
        underXCTest: false
      ),
      "the production monitor is the one combination that writes the real HAL"
    )
  }

  func testTheUnseamedMonitorWouldNotWriteTheRealHalUnderXCTest() {
    let monitor = AudioInputMonitor()

    XCTAssertFalse(
      monitor.wouldWriteRealHAL,
      "the app-hosted runner must never change the developer's default input"
    )
  }

  func testAnInjectedWriterStillSwitchesUnderXCTest() {
    var current = otherDefault()
    let monitor = AudioInputMonitor(
      statusReader: { current },
      defaultInputWriter: { device in
        current.isDefault = true
        current.defaultDeviceID = device
        return true
      }
    )

    XCTAssertTrue(
      monitor.setAsDefault(),
      "the synthetic writer path stays usable inside the test host"
    )
    XCTAssertEqual(current.defaultDeviceID, virtualDevice)
  }

  // MARK: - Glue: enabling the guard

  func testEnablingTheGuardIsIdempotent() {
    let environment = SyntheticEnvironment(status: ours(), devices: [virtualDevice])
    let monitor = makeMonitor(environment)

    XCTAssertTrue(monitor.setAutoRestoreEnabled(true))
    XCTAssertTrue(spinRunLoop { monitor.status.defaultDeviceID == self.virtualDevice })
    let readsAfterEnable = environment.readCount

    XCTAssertTrue(
      monitor.setAutoRestoreEnabled(true),
      "the call answers with the applied value, not the argument"
    )
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    XCTAssertEqual(
      environment.readCount,
      readsAfterEnable,
      "a same-value push must not re-read the HAL"
    )

    XCTAssertFalse(monitor.setAutoRestoreEnabled(false))
  }

  // MARK: - Glue: one pending list change, one write

  func testOnePendingDeviceListChangeWritesAtMostOnce() {
    let environment = SyntheticEnvironment(status: ours(), devices: [virtualDevice])
    let monitor = makeMonitor(environment)
    XCTAssertTrue(monitor.setAutoRestoreEnabled(true))
    XCTAssertTrue(spinRunLoop { monitor.status.defaultDeviceID == self.virtualDevice })

    environment.status = otherDefault()
    monitor.noteDeviceListChanged()
    monitor.runEvaluation(deviceListChanged: false)
    XCTAssertTrue(spinRunLoop { environment.writeCount == 1 })
    XCTAssertEqual(environment.writeTargets, [virtualDevice])

    monitor.runEvaluation(deviceListChanged: false)
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    XCTAssertEqual(
      environment.writeCount,
      1,
      "a consumed device-list change must not restore a second time"
    )
  }

  func testAFailedRestoreIsNotRetried() {
    let environment = SyntheticEnvironment(status: ours(), devices: [virtualDevice])
    environment.configureWrites(succeed: false, apply: false)
    let monitor = makeMonitor(environment)
    XCTAssertTrue(monitor.setAutoRestoreEnabled(true))
    XCTAssertTrue(spinRunLoop { monitor.status.defaultDeviceID == virtualDevice })

    environment.status = otherDefault()
    monitor.noteDeviceListChanged()
    monitor.runEvaluation(deviceListChanged: false)
    XCTAssertTrue(spinRunLoop { environment.writeCount == 1 })

    monitor.runEvaluation(deviceListChanged: false)
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    XCTAssertEqual(
      environment.writeCount,
      1,
      "a failed write must not be retried inside the same change"
    )
  }

  // MARK: - Glue: stale pending flags

  func testAListChangeDuringAMonitorStartIsNotRemembered() {
    let environment = SyntheticEnvironment(status: ours(), devices: [virtualDevice])
    let lookupBlocked = NSLock()
    var blockLookups = false
    let lookupStarted = expectation(description: "plugin lookup started")
    let releaseLookup = DispatchSemaphore(value: 0)

    let monitor = makeMonitor(
      environment,
      pluginObjectLookup: { _ in
        lookupBlocked.lock()
        let blocked = blockLookups
        lookupBlocked.unlock()
        if blocked {
          lookupStarted.fulfill()
          _ = releaseLookup.wait(timeout: .now() + 2)
        }
        return nil
      }
    )
    XCTAssertTrue(monitor.setAutoRestoreEnabled(true))
    XCTAssertTrue(spinRunLoop { monitor.status.defaultDeviceID == self.virtualDevice })

    monitor.stopMonitoring()
    XCTAssertFalse(monitor.isMonitoring)

    lookupBlocked.lock()
    blockLookups = true
    lookupBlocked.unlock()
    // Snapshot before the restart: the start completion publishes `running`
    // and dispatches its initial evaluation in the same main-queue block, so a
    // snapshot taken after `isMonitoring` turns true can already include that
    // reading and then wait forever for a second one.
    let readsBeforeRestart = environment.readCount
    monitor.startMonitoring { _ in }
    wait(for: [lookupStarted], timeout: 3)

    // The monitor is still starting: a HAL notification arriving now must not
    // survive the start and authorize a steal later.
    monitor.noteDeviceListChanged()

    releaseLookup.signal()
    XCTAssertTrue(spinRunLoop { monitor.isMonitoring })

    XCTAssertTrue(
      spinRunLoop { environment.readCount > readsBeforeRestart },
      "the restart settles its first reading before the next change"
    )

    environment.status = otherDefault()
    environment.devices = [virtualDevice]
    monitor.runEvaluation(deviceListChanged: false)
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))

    XCTAssertEqual(
      environment.writeCount,
      0,
      "a device-list change seen while starting must not authorize a restore"
    )
  }

  // MARK: - Glue: baseline and attribution

  func testTheFirstDeviceListChangeAfterEnablingRestores() {
    let environment = SyntheticEnvironment(status: ours(), devices: [virtualDevice])
    let monitor = makeMonitor(environment)

    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    XCTAssertEqual(
      environment.readCount,
      0,
      "a disabled guard must not probe the HAL when monitoring starts"
    )

    XCTAssertTrue(monitor.setAutoRestoreEnabled(true))
    XCTAssertTrue(spinRunLoop { monitor.status.defaultDeviceID == self.virtualDevice })

    environment.status = otherDefault()
    environment.devices = [virtualDevice, otherDevice]
    monitor.noteDeviceListChanged()
    XCTAssertTrue(
      spinRunLoop { environment.writeCount == 1 },
      "a default input that just appeared must authorize one restore"
    )
    XCTAssertEqual(environment.writeTargets, [virtualDevice])
  }

  // MARK: - Glue: breaker reporting

  func testTheBreakerHandlerFiresOncePerTrip() {
    let environment = SyntheticEnvironment(status: ours(), devices: [virtualDevice])
    let monitor = makeMonitor(environment)
    var pauses = 0
    monitor.autoRestorePausedHandler = { pauses += 1 }
    XCTAssertTrue(monitor.setAutoRestoreEnabled(true))
    XCTAssertTrue(spinRunLoop { monitor.status.defaultDeviceID == virtualDevice })

    for index in 1...4 {
      environment.status = otherDefault()
      monitor.runEvaluation(deviceListChanged: true)
      XCTAssertTrue(
        spinRunLoop(timeout: 3) { environment.writeCount == index },
        "restore \(index)"
      )
      if index < 4 {
        XCTAssertEqual(pauses, 0, "the breaker must not trip before the fourth restore")
      }

      // The default input returns to the virtual microphone: a confirmed own
      // reading re-arms the guard without waiting out the settle window.
      environment.status = ours()
      let readsBeforeConfirm = environment.readCount
      monitor.runEvaluation(deviceListChanged: false)
      XCTAssertTrue(spinRunLoop { environment.readCount > readsBeforeConfirm })
      XCTAssertTrue(spinRunLoop { monitor.status.defaultDeviceID == self.virtualDevice })
    }

    XCTAssertEqual(environment.writeCount, 4)
    XCTAssertEqual(pauses, 1, "one trip reports exactly one pause")

    // The pause blocks further restores; the handler must not fire again.
    environment.status = otherDefault()
    monitor.runEvaluation(deviceListChanged: true)
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    XCTAssertEqual(environment.writeCount, 4, "a paused guard stops restoring")
    XCTAssertEqual(pauses, 1, "a pause reports once per trip")
  }

  // MARK: - Glue: observers

  func testStatusObserversReceivePublishedReadingsUntilRemoved() {
    let environment = SyntheticEnvironment(status: ours(), devices: [virtualDevice])
    let monitor = makeMonitor(environment)

    var received: [AudioInputStatus] = []
    var sawOffMain = false
    let token = monitor.addStatusObserver { status in
      if !Thread.isMainThread { sawOffMain = true }
      received.append(status)
    }

    XCTAssertTrue(monitor.setAutoRestoreEnabled(true))
    XCTAssertTrue(spinRunLoop { !received.isEmpty })
    XCTAssertFalse(
      sawOffMain,
      "observers feed the UI and must be called on the main queue"
    )
    XCTAssertEqual(received.last, environment.status)

    monitor.removeStatusObserver(token)
    let countAfterRemoval = received.count
    environment.status = otherDefault()
    let readsBefore = environment.readCount
    monitor.runEvaluation(deviceListChanged: false)
    // Wait for the evaluation to publish a *different* reading, so the check
    // below proves the delivery stage ran and the removed observer was skipped.
    XCTAssertTrue(
      spinRunLoop {
        environment.readCount > readsBefore &&
          monitor.status.defaultDeviceID == self.otherDevice
      },
      "the evaluation after the removal must still settle"
    )
    XCTAssertEqual(
      received.count,
      countAfterRemoval,
      "a removed observer must not receive further readings"
    )
  }
}
