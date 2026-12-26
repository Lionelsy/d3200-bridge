import CoreAudio
import XCTest
@testable import Soundcore_Manager

/// Exact time-window boundaries of the pure default-input guard state machine.
///
/// Every event is synthetic and carries its own timestamp; no monitor, HAL
/// read/write or real clock is involved. Only the returned `Decision` fields
/// and the published `previousStableWasOurs` flag are asserted.
final class AudioInputGuardBoundaryTests: XCTestCase {
  // MARK: - Synthetic readings

  private let virtualDevice: AudioDeviceID = 42
  private let otherDevice: AudioDeviceID = 99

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

  /// Enable the guard and arm it with one stable own reading.
  private func armedEngine() -> AudioInputGuard {
    var engine = AudioInputGuard()
    _ = engine.apply(.enabledChanged(true), at: 0)
    let decision = engine.apply(settled(ours()), at: 0.1)
    XCTAssertTrue(isNone(decision), "an own reading never restores by itself")
    XCTAssertTrue(engine.previousStableWasOurs)
    return engine
  }

  // MARK: - Own-switch echo window

  /// The echo window is slightly under two seconds: 1.999998 s stays ignored,
  /// while exactly 2.000 s later the attributed reading restores. The
  /// device-list change at the manual switch still provides attribution at
  /// the exact 2.0 s attribution boundary.
  func testTheOwnSwitchWindowClosesAtExactlyTwoSeconds() {
    var engine = armedEngine()
    _ = engine.apply(.manualSwitchRequested, at: 1.0)
    _ = engine.apply(.deviceListChanged, at: 1.0)

    let echo = engine.apply(settled(otherDefault()), at: 2.999998)
    XCTAssertTrue(isNone(echo), "1.999998 s after the switch is still the echo")
    XCTAssertFalse(echo.isPaused)
    XCTAssertFalse(echo.didTripBreaker)

    let restored = engine.apply(settled(otherDefault()), at: 3.0)
    XCTAssertTrue(
      isRestore(restored),
      "exactly 2.0 s after the switch the echo window is closed"
    )
    XCTAssertFalse(restored.isPaused)
    XCTAssertFalse(restored.didTripBreaker)
  }

  /// A confirmed own reading after a restore clears the echo window. A later
  /// headphone-triggered device-list change and foreign reading must restore
  /// again instead of being swallowed as the first restore's echo.
  func testHeadphonePlugAfterAConfirmedRestoreRestoresAgain() {
    var engine = armedEngine()
    _ = engine.apply(.deviceListChanged, at: 1.0)
    let first = engine.apply(settled(otherDefault()), at: 1.1)
    XCTAssertTrue(isRestore(first))
    XCTAssertFalse(first.didTripBreaker)

    let confirmed = engine.apply(settled(ours()), at: 1.15)
    XCTAssertTrue(isNone(confirmed), "a confirmed own reading never restores")

    _ = engine.apply(.deviceListChanged, at: 1.3)
    let second = engine.apply(settled(otherDefault()), at: 1.4)
    XCTAssertTrue(
      isRestore(second),
      "the confirmed own reading must have cleared the echo window"
    )
    XCTAssertFalse(second.didTripBreaker)
    XCTAssertFalse(second.isPaused)
    XCTAssertTrue(engine.previousStableWasOurs)
  }

  // MARK: - Breaker window and pause

  /// The breaker prunes restores strictly older than ten seconds. A restore
  /// exactly 10.0 s after the first one is still kept, so the fourth restore
  /// trips the breaker and pauses the guard. The pause is derived from the
  /// triggering timestamp and the breaker pause; the last millisecond before
  /// the boundary stays paused, and the exact boundary restores again.
  func testTheBreakerKeepsARestoreExactlyTenSecondsOld() {
    var engine = armedEngine()
    for restoreAt in [1.0, 3.5, 6.0] {
      _ = engine.apply(.deviceListChanged, at: restoreAt - 0.1)
      let decision = engine.apply(settled(otherDefault()), at: restoreAt)
      XCTAssertTrue(isRestore(decision), "restore at \(restoreAt)")
      XCTAssertFalse(decision.didTripBreaker)
      XCTAssertFalse(decision.isPaused)
    }

    _ = engine.apply(.deviceListChanged, at: 10.9)
    let trip = engine.apply(settled(otherDefault()), at: 11.0)
    XCTAssertTrue(isRestore(trip))
    XCTAssertTrue(
      trip.didTripBreaker,
      "a restore exactly 10.0 s old must still count toward the breaker"
    )
    XCTAssertTrue(trip.isPaused)

    let pauseEndsAt = 11.0 + AudioInputGuard.breakerPause
    _ = engine.apply(.deviceListChanged, at: pauseEndsAt - 1.0)

    let stillPaused = engine.apply(
      settled(otherDefault()),
      at: pauseEndsAt - 0.001
    )
    XCTAssertTrue(isNone(stillPaused))
    XCTAssertTrue(stillPaused.isPaused)
    XCTAssertFalse(stillPaused.didTripBreaker)

    let resumed = engine.apply(settled(otherDefault()), at: pauseEndsAt)
    XCTAssertTrue(isRestore(resumed), "the pause ends at now == until")
    XCTAssertFalse(resumed.isPaused)
    XCTAssertFalse(resumed.didTripBreaker)
  }

  /// A restore 10.001 s after the first one prunes that first restore before
  /// counting, so the fourth attributed restore stays under the limit and
  /// does not trip the breaker.
  func testARestoreJustOutsideTheBreakerWindowDoesNotTrip() {
    var engine = armedEngine()
    for restoreAt in [1.0, 3.5, 6.0] {
      _ = engine.apply(.deviceListChanged, at: restoreAt - 0.1)
      let decision = engine.apply(settled(otherDefault()), at: restoreAt)
      XCTAssertTrue(isRestore(decision), "restore at \(restoreAt)")
      XCTAssertFalse(decision.didTripBreaker)
    }

    _ = engine.apply(.deviceListChanged, at: 10.901)
    let decision = engine.apply(settled(otherDefault()), at: 11.001)
    XCTAssertTrue(isRestore(decision))
    XCTAssertFalse(
      decision.didTripBreaker,
      "the restore 10.001 s old must be pruned, leaving three within the window"
    )
    XCTAssertFalse(decision.isPaused)
  }

  /// A fourth restore at 8.5 s trips the breaker and pauses the guard. The
  /// pause boundary is derived from that timestamp plus the breaker pause:
  /// 1 ms before it the guard reports paused without restoring, and exactly
  /// at the boundary it restores again without tripping or pausing.
  func testTheBreakerPauseEndsAtExactlySixtySeconds() {
    var engine = armedEngine()
    for restoreAt in [1.0, 3.5, 6.0] {
      _ = engine.apply(.deviceListChanged, at: restoreAt - 0.1)
      let decision = engine.apply(settled(otherDefault()), at: restoreAt)
      XCTAssertTrue(isRestore(decision), "restore at \(restoreAt)")
      XCTAssertFalse(decision.didTripBreaker)
      XCTAssertFalse(decision.isPaused)
    }

    let tripAt = 8.5
    _ = engine.apply(.deviceListChanged, at: tripAt - 0.1)
    let trip = engine.apply(settled(otherDefault()), at: tripAt)
    XCTAssertTrue(isRestore(trip))
    XCTAssertTrue(trip.didTripBreaker)
    XCTAssertTrue(trip.isPaused)

    let pauseEndsAt = tripAt + AudioInputGuard.breakerPause
    _ = engine.apply(.deviceListChanged, at: pauseEndsAt - 1.0)

    let stillPaused = engine.apply(
      settled(otherDefault()),
      at: pauseEndsAt - 0.001
    )
    XCTAssertTrue(isNone(stillPaused))
    XCTAssertTrue(stillPaused.isPaused)
    XCTAssertFalse(stillPaused.didTripBreaker)

    let resumed = engine.apply(settled(otherDefault()), at: pauseEndsAt)
    XCTAssertTrue(isRestore(resumed))
    XCTAssertFalse(resumed.isPaused)
    XCTAssertFalse(resumed.didTripBreaker)
    XCTAssertTrue(engine.previousStableWasOurs)
  }

  // MARK: - Eligibility and attribution guards

  /// A reading from an uninstalled plug-in is never treated as ours, even when
  /// the default device ID matches the reported device ID.
  func testAnUninstalledPluginIsNeverTreatedAsOurs() {
    var engine = AudioInputGuard()
    _ = engine.apply(.enabledChanged(true), at: 0)

    let first = engine.apply(
      settled(
        status(
          pluginInstalled: false,
          deviceID: virtualDevice,
          isDefault: true,
          defaultDeviceID: virtualDevice
        )
      ),
      at: 0.1
    )
    XCTAssertTrue(isNone(first))
    XCTAssertFalse(first.isPaused)
    XCTAssertFalse(first.didTripBreaker)
    XCTAssertFalse(engine.previousStableWasOurs)

    _ = engine.apply(.deviceListChanged, at: 1.0)
    let foreign = engine.apply(settled(otherDefault()), at: 1.1)
    XCTAssertTrue(
      isNone(foreign),
      "an uninstalled plug-in never arms the restore eligibility"
    )
    XCTAssertFalse(foreign.isPaused)
    XCTAssertFalse(foreign.didTripBreaker)
  }

  /// An attributed foreign reading with no target device ID cannot restore,
  /// but it also must not revoke the eligibility; the next attributed change
  /// with a target still restores.
  func testAnAttributedReadingWithoutATargetKeepsEligibility() {
    var engine = armedEngine()
    _ = engine.apply(.deviceListChanged, at: 1.0)

    let noTarget = engine.apply(
      settled(otherDefault(deviceID: nil, defaultDeviceID: otherDevice)),
      at: 1.1
    )
    XCTAssertTrue(isNone(noTarget))
    XCTAssertFalse(noTarget.isPaused)
    XCTAssertFalse(noTarget.didTripBreaker)
    XCTAssertTrue(
      engine.previousStableWasOurs,
      "a missing target device must not revoke the eligibility"
    )

    _ = engine.apply(.deviceListChanged, at: 2.0)
    let restored = engine.apply(settled(otherDefault()), at: 2.1)
    XCTAssertTrue(isRestore(restored))
    XCTAssertFalse(restored.isPaused)
    XCTAssertFalse(restored.didTripBreaker)
  }

  /// A device-list change recorded while the guard was disabled must not
  /// attribute a reading after the guard is enabled. The stale change is
  /// cleared on the real enabled transition.
  func testEnablingClearsADeviceListChangeSeenWhileDisabled() {
    var engine = AudioInputGuard()
    XCTAssertFalse(engine.isEnabled)

    _ = engine.apply(.deviceListChanged, at: 1.0)
    _ = engine.apply(.enabledChanged(true), at: 1.1)
    XCTAssertTrue(engine.isEnabled)

    _ = engine.apply(settled(ours()), at: 1.2)
    XCTAssertTrue(engine.previousStableWasOurs)

    let foreign = engine.apply(settled(otherDefault()), at: 1.3)
    XCTAssertTrue(
      isNone(foreign),
      "the pre-enable device-list change must not authorize a restore"
    )
    XCTAssertFalse(foreign.isPaused)
    XCTAssertFalse(foreign.didTripBreaker)
    XCTAssertFalse(
      engine.previousStableWasOurs,
      "an unattributed foreign reading still revokes eligibility"
    )
  }

  /// Once a guard-initiated restore settles on our device, the triggering
  /// device-list change has been consumed. An immediate manual user switch
  /// away (within 2 s, without a new device-list change) must yield instead
  /// of stealing the microphone back.
  func testManualOverrideImmediatelyAfterConfirmedRestoreIsNotFought() {
    var engine = armedEngine()
    _ = engine.apply(.deviceListChanged, at: 1.0)
    let restored = engine.apply(settled(otherDefault()), at: 1.1)
    XCTAssertTrue(isRestore(restored))

    // Restore lands on our device 50 ms later.
    let settledOurs = engine.apply(settled(ours()), at: 1.15)
    XCTAssertTrue(isNone(settledOurs))
    XCTAssertTrue(engine.previousStableWasOurs)

    // 0.35 s later (still inside the original 2.0 s attribution window from
    // t=1.0), the user manually selects their headset with no new device-list
    // change. The guard must yield and revoke eligibility.
    let manualOverride = engine.apply(settled(otherDefault()), at: 1.5)
    XCTAssertTrue(
      isNone(manualOverride),
      "immediate manual switch after a settled restore must not be reverted"
    )
    XCTAssertFalse(manualOverride.isPaused)
    XCTAssertFalse(manualOverride.didTripBreaker)
    XCTAssertFalse(
      engine.previousStableWasOurs,
      "manual user override must revoke restore eligibility"
    )
  }
}
