import Cocoa
import XCTest
@testable import Soundcore_Manager

/// Native truth tables for the phase 3B popover value type: the presentation
/// state priority, candidate connection rules, battery/row wording, label
/// derivation and the eight-device cap (technical spec §2.4/§2.5, visual
/// spec §7.3/§7.4). These are pure value tests; the Dart source contract only
/// pins the source shape and is never a substitute.
final class MenuBarPopoverContextTests: XCTestCase {
  private func device(
    _ id: String,
    name: String = "",
    rssi: Int = -50,
    bound: Bool = false
  ) -> MenuBarPopoverDevice {
    MenuBarPopoverDevice(
      id: id,
      name: name.isEmpty ? id : name,
      rssi: rssi,
      boundAdvertised: bound
    )
  }

  // MARK: - presentationState

  func testEveryPresentationStateIsReachable() {
    XCTAssertEqual(
      MenuBarPopoverContext().presentationState,
      .disconnectedUnbound
    )
    XCTAssertEqual(
      MenuBarPopoverContext(bound: true).presentationState,
      .disconnectedBound(name: "")
    )
    XCTAssertEqual(
      MenuBarPopoverContext(bound: true, deviceName: "Anker").presentationState,
      .disconnectedBound(name: "Anker")
    )
    XCTAssertEqual(
      MenuBarPopoverContext(scanning: true).presentationState,
      .scanning
    )
    XCTAssertEqual(
      MenuBarPopoverContext(stateLabel: "正在连接…").presentationState,
      .connecting(name: nil)
    )
    XCTAssertEqual(
      MenuBarPopoverContext(
        deviceName: "Anker",
        stateLabel: "正在连接…"
      ).presentationState,
      .connecting(name: "Anker")
    )
    XCTAssertEqual(
      MenuBarPopoverContext(connected: true).presentationState,
      .connectedIdle
    )
    XCTAssertEqual(
      MenuBarPopoverContext(connected: true, busy: true).presentationState,
      .saving
    )
    XCTAssertEqual(
      MenuBarPopoverContext(recording: true).presentationState,
      .recording
    )
    XCTAssertEqual(
      MenuBarPopoverContext(paused: true).presentationState,
      .paused
    )
    XCTAssertEqual(
      MenuBarPopoverContext(
        connected: true,
        stateLabel: "录音状态待确认"
      ).presentationState,
      .takeUnknown
    )
  }

  /// Priority must match Dart `MenuBarSnapshot._stateLabel`: recording >
  /// paused > connecting > scanning > takeUnknown > connected > bound >
  /// disconnected. The stale-label case is the merge scenario from
  /// technical spec §2.5.
  func testPresentationStatePriorityMatchesTheDartStateLabel() {
    XCTAssertEqual(
      MenuBarPopoverContext(recording: true, paused: true).presentationState,
      .recording,
      "recording must beat paused"
    )
    XCTAssertEqual(
      MenuBarPopoverContext(
        recording: true,
        stateLabel: "正在连接…"
      ).presentationState,
      .recording,
      "recording must beat connecting"
    )
    XCTAssertEqual(
      MenuBarPopoverContext(
        scanning: true,
        stateLabel: "正在连接…"
      ).presentationState,
      .connecting(name: nil),
      "connecting must beat scanning"
    )
    XCTAssertEqual(
      MenuBarPopoverContext(
        scanning: true,
        stateLabel: "录音状态待确认"
      ).presentationState,
      .scanning,
      "a stale take-unknown label must not hide a fresh scanning snapshot"
    )
    XCTAssertEqual(
      MenuBarPopoverContext(
        connected: true,
        stateLabel: "录音状态待确认"
      ).presentationState,
      .takeUnknown,
      "takeUnknown must beat connected"
    )
    XCTAssertEqual(
      MenuBarPopoverContext(connected: true, bound: true).presentationState,
      .connectedIdle,
      "connected must beat bound"
    )
    XCTAssertEqual(
      MenuBarPopoverContext(bound: true, deviceName: "Anker").presentationState,
      .disconnectedBound(name: "Anker"),
      "bound must beat disconnected"
    )
  }

  func testDerivedFlagsOnlyRecognizeTheFrozenLabels() {
    XCTAssertTrue(
      MenuBarPopoverContext(stateLabel: "正在连接…").isConnecting
    )
    XCTAssertFalse(
      MenuBarPopoverContext(stateLabel: "正在连接").isConnecting
    )
    XCTAssertTrue(
      MenuBarPopoverContext(stateLabel: "录音状态待确认").isTakeStateUnknown
    )
    XCTAssertTrue(
      MenuBarPopoverContext(stateLabel: "录音状态待确认").takeStateUnknown
    )
    XCTAssertFalse(
      MenuBarPopoverContext(stateLabel: "录音中").isTakeStateUnknown
    )
    XCTAssertFalse(MenuBarPopoverContext().isTakeStateUnknown)
  }

  // MARK: - Candidate rules

  /// Four truth-table groups: busy, recording, paused (only a bound-advertising
  /// candidate) and the free case. This is the exact legacy-menu rule, so the
  /// popover and the right-click menu can never disagree.
  func testCandidateConnectionTruthTable() {
    let candidate = device("d", bound: false)
    let boundCandidate = device("d", bound: true)

    XCTAssertTrue(MenuBarPopoverContext().connectAllowed)
    XCTAssertTrue(MenuBarPopoverContext().canConnect(candidate))
    XCTAssertTrue(MenuBarPopoverContext().canConnect(boundCandidate))

    XCTAssertFalse(MenuBarPopoverContext(busy: true).connectAllowed)
    XCTAssertFalse(MenuBarPopoverContext(busy: true).canConnect(candidate))

    XCTAssertFalse(MenuBarPopoverContext(recording: true).connectAllowed)
    XCTAssertFalse(
      MenuBarPopoverContext(recording: true).canConnect(boundCandidate)
    )

    let paused = MenuBarPopoverContext(paused: true)
    XCTAssertFalse(paused.canConnect(candidate))
    XCTAssertTrue(paused.canConnect(boundCandidate))

    let pausedBusy = MenuBarPopoverContext(busy: true, paused: true)
    XCTAssertFalse(pausedBusy.canConnect(boundCandidate))

    let pausedRecording = MenuBarPopoverContext(recording: true, paused: true)
    XCTAssertFalse(pausedRecording.canConnect(boundCandidate))
  }

  /// Spec §2.5 / legacy `connectAllowed`: only busy and recording disable the
  /// offline fallback; paused and scanning keep the legacy value. The
  /// `hasBoundCandidate` dedup is a display concern, not a capability.
  func testCanConnectBoundDeviceMatchesTheLegacyOfflineFallback() {
    XCTAssertFalse(MenuBarPopoverContext().canConnectBoundDevice)
    XCTAssertFalse(
      MenuBarPopoverContext(bound: false).canConnectBoundDevice
    )
    XCTAssertTrue(MenuBarPopoverContext(bound: true).canConnectBoundDevice)

    // busy × recording × paused × scanning, all against !busy && !recording.
    for busy in [false, true] {
      for recording in [false, true] {
        for paused in [false, true] {
          for scanning in [false, true] {
            let context = MenuBarPopoverContext(
              bound: true,
              scanning: scanning,
              busy: busy,
              recording: recording,
              paused: paused
            )
            XCTAssertEqual(
              context.canConnectBoundDevice,
              !busy && !recording,
              "legacy connectAllowed, busy=\(busy) recording=\(recording) "
                + "paused=\(paused) scanning=\(scanning)"
            )
          }
        }
      }
    }

    XCTAssertFalse(
      MenuBarPopoverContext(connected: true, bound: true).canConnectBoundDevice
    )
  }

  func testOfflineConnectDedupsTheBoundCandidate() {
    let candidate = device("d", bound: true)
    XCTAssertFalse(
      MenuBarPopoverContext(bound: true, devices: [candidate])
        .showsOfflineConnect,
      "a bound-advertising candidate already provides the row"
    )
    XCTAssertTrue(
      MenuBarPopoverContext(bound: true, devices: [device("plain")])
        .showsOfflineConnect
    )
    XCTAssertTrue(MenuBarPopoverContext(bound: true).showsOfflineConnect)
    XCTAssertFalse(
      MenuBarPopoverContext(connected: true, bound: true).showsOfflineConnect
    )
    XCTAssertTrue(
      MenuBarPopoverContext(bound: true, devices: [candidate])
        .hasBoundCandidate
    )
    XCTAssertFalse(MenuBarPopoverContext(bound: true).hasBoundCandidate)
  }

  // MARK: - Ordered transport rows

  /// `transportRowIDs` is the only order/presence contract the view
  /// renders. While recording the visible first row must be 结束录音 and the
  /// second 暂停录音; the exact array comparison also catches a reversed,
  /// duplicated or missing row.
  func testRecordingPutsStopFirstAndPauseSecond() {
    let recording = MenuBarPopoverContext(
      connected: true,
      recording: true,
      canPause: true,
      canStop: true
    )
    XCTAssertEqual(
      recording.transportRowIDs,
      [.stopRecording, .pauseRecording]
    )
    XCTAssertEqual(recording.transportRowIDs.first, .stopRecording)
    XCTAssertEqual(
      recording.transportRowIDs.dropFirst().first,
      .pauseRecording
    )

    // The row contract is flag-driven: a stale offline snapshot must not move
    // 暂停 above 结束.
    XCTAssertEqual(
      MenuBarPopoverContext(recording: true).transportRowIDs,
      [.stopRecording, .pauseRecording]
    )
    // Recording wins over paused inside the secondary slot, matching
    // `presentationState`.
    XCTAssertEqual(
      MenuBarPopoverContext(recording: true, paused: true).transportRowIDs,
      [.stopRecording, .pauseRecording]
    )
  }

  /// Paused keeps the stop-first primary row. The second row is 继续录音 while
  /// connected; offline it still renders 连接设备 (disabled unless the device
  /// is bound), matching the previous layout.
  func testPausedPutsStopFirstAndResumeOrOfflineConnectSecond() {
    XCTAssertEqual(
      MenuBarPopoverContext(connected: true, paused: true).transportRowIDs,
      [.stopRecording, .resumeRecording]
    )
    XCTAssertEqual(
      MenuBarPopoverContext(paused: true).transportRowIDs,
      [.stopRecording, .connectDevice]
    )
    XCTAssertEqual(
      MenuBarPopoverContext(bound: true, paused: true).transportRowIDs,
      [.stopRecording, .connectDevice]
    )
  }

  /// Busy owns the first row for recording, paused, queued and scanning
  /// combinations alike; the take row can never appear above 请稍候.
  func testBusyLeadsWithTheDisabledWaitRowInEveryCombination() {
    let busyRecording = MenuBarPopoverContext(
      connected: true,
      busy: true,
      recording: true
    )
    let busyPausedConnected = MenuBarPopoverContext(
      connected: true,
      busy: true,
      paused: true
    )
    let busyPausedOffline = MenuBarPopoverContext(busy: true, paused: true)
    let busyQueued = MenuBarPopoverContext(
      connected: true,
      busy: true,
      stateLabel: "正在保存上一段…",
      canStart: true,
      canStop: true
    )
    let busyScanning = MenuBarPopoverContext(scanning: true, busy: true)
    let busyTakeUnknown = MenuBarPopoverContext(
      connected: true,
      busy: true,
      stateLabel: "录音状态待确认"
    )

    let cases: [(String, MenuBarPopoverContext)] = [
      ("busy idle", MenuBarPopoverContext(connected: true, busy: true)),
      ("busy recording", busyRecording),
      ("busy paused connected", busyPausedConnected),
      ("busy paused offline", busyPausedOffline),
      ("busy queued", busyQueued),
      ("busy scanning", busyScanning),
      ("busy takeUnknown", busyTakeUnknown),
    ]
    for (name, context) in cases {
      XCTAssertEqual(context.transportRowIDs.first, .wait, name)
    }

    XCTAssertEqual(
      busyRecording.transportRowIDs,
      [.wait, .pauseRecording]
    )
    XCTAssertEqual(
      busyPausedConnected.transportRowIDs,
      [.wait, .resumeRecording]
    )
    XCTAssertEqual(
      busyPausedOffline.transportRowIDs,
      [.wait, .connectDevice],
      "the offline paused second row still renders, disabled"
    )
    XCTAssertEqual(busyQueued.transportRowIDs, [.wait])
    XCTAssertEqual(busyScanning.transportRowIDs, [.wait])
    XCTAssertEqual(busyTakeUnknown.transportRowIDs, [.wait])
  }

  /// A parked start keeps exactly one row and it cancels instead of starting.
  /// Busy and scanning keep their higher priority.
  func testQueuedStartCancelsInsteadOfStarting() {
    let queued = MenuBarPopoverContext(
      connected: true,
      stateLabel: "正在保存上一段…",
      status: "正在保存上一段，将自动开始",
      canStart: true,
      canStop: true
    )
    XCTAssertTrue(queued.isStartQueued)
    XCTAssertEqual(queued.transportRowIDs, [.cancelQueuedStart])

    let busyQueued = MenuBarPopoverContext(
      connected: true,
      busy: true,
      stateLabel: "正在保存上一段…",
      canStop: true
    )
    XCTAssertEqual(busyQueued.transportRowIDs, [.wait])

    let scanningQueued = MenuBarPopoverContext(
      connected: true,
      scanning: true,
      stateLabel: "正在保存上一段…",
      canStop: true
    )
    XCTAssertEqual(scanningQueued.transportRowIDs, [.stopScan])
  }

  /// An unresolved take stops when connected; offline it reports the honest
  /// unknown state and offers 连接设备 only when the persisted device is
  /// connectable.
  func testTakeUnknownRowsKeepTheStopOrHonestUnknownState() {
    XCTAssertEqual(
      MenuBarPopoverContext(
        connected: true,
        stateLabel: "录音状态待确认"
      ).transportRowIDs,
      [.stopRecording]
    )
    XCTAssertEqual(
      MenuBarPopoverContext(
        bound: true,
        stateLabel: "录音状态待确认"
      ).transportRowIDs,
      [.takeStateUnknown, .connectDevice]
    )
    XCTAssertEqual(
      MenuBarPopoverContext(stateLabel: "录音状态待确认").transportRowIDs,
      [.takeStateUnknown]
    )
    XCTAssertEqual(
      MenuBarPopoverContext(
        connected: true,
        busy: true,
        stateLabel: "录音状态待确认"
      ).transportRowIDs,
      [.wait],
      "busy outranks the unresolved take"
    )
  }

  /// Idle, scanning and the offline fallbacks each stay a single row. The
  /// scanning+recording pair is unreachable from the controller, but the row
  /// order must keep the existing `primarySpec` priority (scanning first).
  func testIdleScanningAndOfflineFallbacksKeepTheirSingleRowShape() {
    XCTAssertEqual(
      MenuBarPopoverContext(connected: true).transportRowIDs,
      [.startRecording]
    )
    XCTAssertEqual(
      MenuBarPopoverContext(scanning: true).transportRowIDs,
      [.stopScan]
    )
    XCTAssertEqual(
      MenuBarPopoverContext(bound: true).transportRowIDs,
      [.connectBoundDevice]
    )
    XCTAssertEqual(MenuBarPopoverContext().transportRowIDs, [.scan])
    XCTAssertEqual(
      MenuBarPopoverContext.preSnapshot.transportRowIDs,
      [.scan]
    )
    XCTAssertEqual(
      MenuBarPopoverContext(scanning: true, recording: true).transportRowIDs,
      [.stopScan, .pauseRecording]
    )
  }

  /// Exhaustive capability matrix (scanning has its own priority above):
  /// busy always leads with `.wait`, a recording/paused take always leads
  /// with 结束录音, and a queued start always replaces 开始录音.
  func testTransportRowOrderInvariantsAcrossFlagCombinations() {
    for busy in [false, true] {
      for recording in [false, true] {
        for paused in [false, true] {
          for connected in [false, true] {
            for bound in [false, true] {
              for canStop in [false, true] {
                let context = MenuBarPopoverContext(
                  connected: connected,
                  bound: bound,
                  busy: busy,
                  recording: recording,
                  paused: paused,
                  canStop: canStop
                )
                let rows = context.transportRowIDs
                let name = "busy=\(busy) recording=\(recording) "
                  + "paused=\(paused) connected=\(connected) "
                  + "bound=\(bound) canStop=\(canStop)"
                XCTAssertTrue((1...2).contains(rows.count), name)

                if busy {
                  XCTAssertEqual(rows.first, .wait, name)
                  if recording {
                    XCTAssertEqual(
                      rows,
                      [.wait, .pauseRecording],
                      name
                    )
                  } else if paused {
                    XCTAssertEqual(
                      rows,
                      [
                        .wait,
                        connected ? .resumeRecording : .connectDevice,
                      ],
                      name
                    )
                  } else {
                    XCTAssertEqual(rows, [.wait], name)
                  }
                } else if recording || paused {
                  XCTAssertEqual(rows.first, .stopRecording, name)
                  XCTAssertEqual(
                    rows.dropFirst().first,
                    recording
                      ? .pauseRecording
                      : (connected ? .resumeRecording : .connectDevice),
                    name
                  )
                } else if connected && canStop {
                  XCTAssertEqual(rows, [.cancelQueuedStart], name)
                } else if connected {
                  XCTAssertEqual(rows, [.startRecording], name)
                } else if bound {
                  XCTAssertEqual(rows, [.connectBoundDevice], name)
                } else {
                  XCTAssertEqual(rows, [.scan], name)
                }
              }
            }
          }
        }
      }
    }
  }

  // MARK: - Queued start (derived from canStop, no extra key)

  /// The frozen contract has no `startQueued`; Dart `canStop` now also covers
  /// a parked start. A stop-capable context with no visible take is exactly
  /// that queued start, and every take-owning state keeps its own row.
  func testQueuedStartIsDerivedFromCanStopWithoutANewKey() {
    let queued = MenuBarPopoverContext(
      connected: true,
      stateLabel: "正在保存上一段…",
      status: "正在保存上一段，将自动开始",
      canStart: true,
      canStop: true
    )
    XCTAssertTrue(queued.isStartQueued)

    XCTAssertFalse(
      MenuBarPopoverContext(connected: true).isStartQueued,
      "an idle connected context is not stop-capable"
    )
    XCTAssertFalse(
      MenuBarPopoverContext(
        connected: true,
        recording: true,
        canStop: true
      ).isStartQueued,
      "recording owns the 结束录音 row"
    )
    XCTAssertFalse(
      MenuBarPopoverContext(
        connected: true,
        paused: true,
        canStop: true
      ).isStartQueued,
      "paused owns the 结束录音 row"
    )
    XCTAssertFalse(
      MenuBarPopoverContext(
        connected: true,
        stateLabel: "录音状态待确认",
        canStop: true
      ).isStartQueued,
      "an unresolved take keeps 结束录音"
    )
    XCTAssertFalse(
      MenuBarPopoverContext(canStop: true).isStartQueued,
      "offline can never be a queued start"
    )
  }

  /// The queued row replaces the start row: no new presentation case, no
  /// second row and no layout-key change. A connected idle context shows the
  /// green connected dot.
  func testQueuedStartKeepsTheSinglePrimaryRowShape() {
    let queued = MenuBarPopoverContext(
      connected: true,
      stateLabel: "正在保存上一段…",
      status: "正在保存上一段，将自动开始",
      canStart: true,
      canStop: true
    )
    XCTAssertEqual(queued.presentationState, .connectedIdle)
    XCTAssertEqual(queued.statusDot, .success)
  }

  func testStatusDotFollowsPresentationPriority() {
    XCTAssertEqual(MenuBarPopoverContext().statusDot, .muted)
    XCTAssertEqual(
      MenuBarPopoverContext(recording: true).statusDot,
      .record
    )
    XCTAssertEqual(
      MenuBarPopoverContext(stateLabel: "正在连接…").statusDot,
      .accent
    )
    XCTAssertEqual(
      MenuBarPopoverContext(
        connected: true,
        stateLabel: "录音状态待确认"
      ).statusDot,
      .warning
    )
    XCTAssertEqual(
      MenuBarPopoverContext(
        scanning: true,
        stateLabel: "录音状态待确认"
      ).statusDot,
      .muted,
      "scanning must beat a stale take-unknown label"
    )
  }

  func testLayoutKeyTracksOnlyVisibilityAffectingFields() {
    let base = MenuBarPopoverContext()
    XCTAssertEqual(
      base.layoutKey,
      MenuBarPopoverContext(
        micBattery: 82,
        boxBattery: 64,
        audioProfile: "shirt",
        canStart: true
      ).layoutKey,
      "battery/profile/capability updates must not re-measure"
    )
    XCTAssertNotEqual(
      base.layoutKey,
      MenuBarPopoverContext(error: "连接失败").layoutKey
    )
    XCTAssertNotEqual(
      base.layoutKey,
      MenuBarPopoverContext(status: "可以开始录音").layoutKey
    )
    XCTAssertNotEqual(
      base.layoutKey,
      MenuBarPopoverContext(devices: [device("d")]).layoutKey
    )
    XCTAssertNotEqual(
      base.layoutKey,
      MenuBarPopoverContext(connected: true).layoutKey
    )
  }

  /// The error banner's height follows its text (up to four lines), so a
  /// longer error arriving after the banner is already visible must trigger a
  /// fresh measurement (technical spec §2.6).
  func testLayoutKeyTracksErrorTextGrowthWhileBannerIsVisible() {
    let short = MenuBarPopoverContext(error: "连接失败")
    let long = MenuBarPopoverContext(
      error: "连接失败\n请确认设备已开机\n并确认蓝牙已开启\n然后重试"
    )
    XCTAssertNotEqual(short.layoutKey, long.layoutKey)
    XCTAssertEqual(short.layoutKey.errorText, "连接失败")
    XCTAssertEqual(
      MenuBarPopoverContext(error: "  \n ").layoutKey.errorText,
      "",
      "whitespace-only errors must normalize to no banner"
    )
  }

  // MARK: - default-input state

  private func alert(
    time: String = "10:24",
    title: String = "设备已断开",
    body: String = "录音已停止"
  ) -> MenuBarAlertPresentation {
    MenuBarAlertPresentation(
      id: UUID(),
      timeText: time,
      title: title,
      body: body
    )
  }

  /// The row is permanent now, so the value is a fail-closed three-state
  /// mapping instead of a suppressible warning: only an explicit `false`
  /// offers the switch action, and a missing driver (`nil`) never claims the
  /// microphone is already the default.
  func testDefaultInputStateMappingIsFailClosed() {
    XCTAssertEqual(
      MenuBarDefaultInputState.from(isDefault: nil),
      .unknown
    )
    XCTAssertEqual(
      MenuBarDefaultInputState.from(isDefault: true),
      .isDefault
    )
    XCTAssertEqual(
      MenuBarDefaultInputState.from(isDefault: false),
      .notDefault
    )

    let rows: [(
      state: MenuBarDefaultInputState,
      title: String,
      detail: String,
      needsAction: Bool,
      symbolName: String
    )] = [
      (.isDefault, "默认输入", "已设为默认", false, "mic.fill"),
      (.notDefault, "设为默认输入", "非默认", true, "mic.slash"),
      (.unknown, "默认输入", "未知", false, "questionmark.circle"),
    ]
    for row in rows {
      XCTAssertEqual(row.state.title, row.title, row.detail)
      XCTAssertEqual(row.state.detail, row.detail)
      XCTAssertEqual(row.state.needsAction, row.needsAction, row.detail)
      XCTAssertEqual(row.state.symbolName, row.symbolName, row.detail)
    }

    // A driver that is present but not the default is still actionable; an
    // unknown state must not fabricate a clickable switch.
    XCTAssertTrue(
      MenuBarDefaultInputState.from(isDefault: false).needsAction
    )
    XCTAssertFalse(
      MenuBarDefaultInputState.from(isDefault: nil).needsAction
    )
  }

  /// The default-input row renders in every state, so its text and action do
  /// not change the panel height: the layout key must ignore them.
  func testLayoutKeyIgnoresTheDefaultInputStateText() {
    let base = MenuBarPopoverContext()
    XCTAssertEqual(base.defaultInputState, .unknown)
    for state in [
      MenuBarDefaultInputState.isDefault,
      .notDefault,
      .unknown,
    ] {
      XCTAssertEqual(
        MenuBarPopoverContext(defaultInputState: state).layoutKey,
        base.layoutKey,
        "\(state)"
      )
    }
    XCTAssertNotEqual(
      base.layoutKey,
      MenuBarPopoverContext(error: "连接失败").layoutKey,
      "the error banner still changes the height"
    )
  }

  /// Only the number of recent alerts changes the panel height. Row texts are
  /// clipped by line limits, so new copy must not trigger a re-measure.
  func testAlertCountChangesTheLayoutKeyButTextDoesNot() {
    let base = MenuBarPopoverContext()
    XCTAssertTrue(base.recentAlerts.isEmpty)
    XCTAssertEqual(base.layoutKey.alertCount, 0)

    let one = MenuBarPopoverContext(recentAlerts: [alert()])
    XCTAssertEqual(one.recentAlerts.count, 1)
    XCTAssertEqual(one.layoutKey.alertCount, 1)
    XCTAssertNotEqual(base.layoutKey, one.layoutKey)

    let two = MenuBarPopoverContext(recentAlerts: [alert(), alert()])
    XCTAssertEqual(two.layoutKey.alertCount, 2)
    XCTAssertNotEqual(one.layoutKey, two.layoutKey)

    XCTAssertEqual(
      one.layoutKey,
      MenuBarPopoverContext(
        recentAlerts: [
          alert(time: "23:59", title: "电量低", body: "充电盒电量 10%"),
        ]
      ).layoutKey,
      "text-only alert changes must not re-measure"
    )
  }

  /// The popover keeps at most five recent alerts: the initializer clamps an
  /// overlong list instead of trusting the caller.
  func testRecentAlertsAreCappedAtFive() {
    let eleven = (0..<11).map { alert(title: "提醒 \($0)") }
    let context = MenuBarPopoverContext(recentAlerts: eleven)
    XCTAssertEqual(context.recentAlerts.count, 5)
    XCTAssertEqual(
      context.recentAlerts.map(\.title),
      (0..<5).map { "提醒 \($0)" },
      "the newest-first order is preserved"
    )
    XCTAssertEqual(context.layoutKey.alertCount, 5)
  }

  // MARK: - Sound-field options

  /// The four frozen sound-field ids are the only values a chip can send, in
  /// the visible chip order; a missing or unknown id highlights nothing
  /// instead of guessing.
  func testProfileOptionsKeepTheFourFrozenIDsAndSelectionRule() {
    XCTAssertEqual(
      MenuBarProfileOptions.all.map(\.id),
      ["far", "shirt", "close", "off"]
    )
    XCTAssertEqual(
      MenuBarProfileOptions.all.map(\.title),
      ["远端", "衣领", "贴嘴", "原声"]
    )
    for option in MenuBarProfileOptions.all {
      XCTAssertEqual(MenuBarProfileOptions.selectedID(option.id), option.id)
    }
    XCTAssertNil(MenuBarProfileOptions.selectedID(""))
    XCTAssertNil(MenuBarProfileOptions.selectedID("bogus"))
    XCTAssertNil(MenuBarProfileOptions.selectedID("off "))
  }

  // MARK: - Battery and row wording

  func testBatteryTextsKeepTheAsymmetricContract() {
    let connectedUnknown = MenuBarPopoverContext(connected: true)
    XCTAssertEqual(connectedUnknown.micBatteryText, "读取中…")
    XCTAssertEqual(
      connectedUnknown.deviceRowText,
      "已连接 · 麦克风 读取中…"
    )
    XCTAssertNil(
      connectedUnknown.boxBatteryText,
      "an unknown box battery hides the whole segment"
    )

    let offline = MenuBarPopoverContext()
    XCTAssertEqual(offline.micBatteryText, "—")
    XCTAssertEqual(offline.deviceRowText, "未连接")
    XCTAssertNil(offline.boxBatteryText)

    let full = MenuBarPopoverContext(
      connected: true,
      micBattery: 82,
      boxBattery: 64
    )
    XCTAssertEqual(full.micBatteryText, "82%")
    XCTAssertEqual(full.boxBatteryText, "64%")
    XCTAssertEqual(
      full.deviceRowText,
      "已连接 · 麦克风 82% · 充电盒 64%"
    )

    let charging = MenuBarPopoverContext(
      connected: true,
      micBattery: 10,
      boxBattery: 20,
      micCharging: true,
      boxCharging: true
    )
    XCTAssertEqual(charging.micBatteryText, "10% 充电中")
    XCTAssertEqual(charging.boxBatteryText, "20% 充电中")
    XCTAssertEqual(
      charging.deviceRowText,
      "已连接 · 麦克风 10% 充电中 · 充电盒 20% 充电中"
    )

    // A cached last-known value stays visible while offline.
    XCTAssertEqual(
      MenuBarPopoverContext(micBattery: 30).micBatteryText,
      "30%"
    )
  }

  func testStateAndStatusTextRules() {
    XCTAssertEqual(MenuBarPopoverContext().displayStateLabel, "未连接")
    XCTAssertEqual(
      MenuBarPopoverContext(stateLabel: "已连接").displayStateLabel,
      "已连接"
    )
    XCTAssertNil(
      MenuBarPopoverContext(stateLabel: "已连接", status: "已连接").displayStatus,
      "repeating stateLabel as the second line is noise"
    )
    XCTAssertNil(
      MenuBarPopoverContext(stateLabel: "已连接", status: "  ").displayStatus
    )
    XCTAssertEqual(
      MenuBarPopoverContext(
        stateLabel: "已连接",
        status: "可以开始录音"
      ).displayStatus,
      "可以开始录音"
    )
    XCTAssertEqual(
      MenuBarPopoverContext(deviceName: "  ").deviceTitle,
      "soundcore Work"
    )
    XCTAssertEqual(
      MenuBarPopoverContext(deviceName: "Anker").deviceTitle,
      "Anker"
    )
  }

  /// The snapshot composes the paused/queued second line as
  /// "state，detail" (menu_bar_snapshot.dart `_statusText`). The header renders
  /// 「state · detail」, so an unstripped prefix would print the state twice and
  /// truncate the sentence. Every separator the snapshot can join with must
  /// strip; a shared prefix without a separator is a different sentence.
  func testDisplayStatusStripsARepeatedStatePrefix() {
    let paused = MenuBarPopoverContext(
      paused: true,
      stateLabel: "已暂停",
      status: "已暂停，设备仍保留本次录音"
    )
    XCTAssertEqual(paused.displayStatus, "设备仍保留本次录音")
    XCTAssertEqual(
      paused.accessibilityLabel,
      "设备 soundcore Work，已暂停，设备仍保留本次录音",
      "VoiceOver must hear the state once, not twice"
    )

    XCTAssertEqual(
      MenuBarPopoverContext(
        connected: true,
        stateLabel: "正在保存上一段…",
        status: "正在保存上一段，将自动开始"
      ).displayStatus,
      "将自动开始",
      "the queued state keeps its ellipsis, the detail does not repeat it"
    )

    for separator in ["，", ",", "、", "：", ":", "·", " "] {
      XCTAssertEqual(
        MenuBarPopoverContext(
          stateLabel: "已暂停",
          status: "已暂停\(separator)设备仍保留本次录音"
        ).displayStatus,
        "设备仍保留本次录音",
        "separator \(separator)"
      )
    }

    // A shared prefix with no separator is a different sentence and stays.
    XCTAssertEqual(
      MenuBarPopoverContext(
        stateLabel: "已暂停",
        status: "已暂停播放"
      ).displayStatus,
      "已暂停播放"
    )
    // A bare separator or whitespace is noise, not a second line.
    XCTAssertNil(
      MenuBarPopoverContext(
        stateLabel: "已暂停",
        status: "已暂停，"
      ).displayStatus
    )
    XCTAssertNil(
      MenuBarPopoverContext(
        stateLabel: "已暂停",
        status: "已暂停  "
      ).displayStatus
    )
  }

  func testAccessibilityLabelOmitsTheBatteryWhenUnknown() {
    XCTAssertEqual(
      MenuBarPopoverContext(
        deviceName: "Anker",
        stateLabel: "已连接"
      ).accessibilityLabel,
      "设备 Anker，已连接"
    )
    XCTAssertEqual(
      MenuBarPopoverContext(
        deviceName: "Anker",
        micBattery: 82,
        stateLabel: "已连接"
      ).accessibilityLabel,
      "设备 Anker，已连接，麦克风 82%"
    )
  }

  /// The visible header only has room for the mic percentage (the box
  /// value stays in the battery tooltip), but VoiceOver must hear the box at
  /// the same granularity as the mic — the frozen snapshot already carries it.
  func testAccessibilityLabelAnnouncesTheBoxBattery() {
    XCTAssertEqual(
      MenuBarPopoverContext(
        connected: true,
        deviceName: "Anker",
        micBattery: 82,
        boxBattery: 64,
        stateLabel: "已连接"
      ).accessibilityLabel,
      "设备 Anker，已连接，麦克风 82%，充电盒 64%"
    )
    // A mic-less box value is still announced instead of being dropped.
    XCTAssertEqual(
      MenuBarPopoverContext(
        deviceName: "Anker",
        boxBattery: 64,
        stateLabel: "已连接"
      ).accessibilityLabel,
      "设备 Anker，已连接，充电盒 64%"
    )
    // Charging stays a visible suffix; the AX label keeps the percentage
    // grammar used by the mic segment.
    let charging = MenuBarPopoverContext(
      connected: true,
      micBattery: 10,
      boxBattery: 20,
      micCharging: true,
      boxCharging: true,
      stateLabel: "已连接"
    )
    XCTAssertEqual(charging.boxBatteryText, "20% 充电中")
    XCTAssertEqual(
      charging.accessibilityLabel,
      "设备 soundcore Work，已连接，麦克风 10%，充电盒 20%"
    )
  }

  /// An offline busy operation keeps 「未连接」 as the first line, so the
  /// detail line must be announced as well. A connected busy save owns the
  /// first line and leaves the detail empty, so the operation is read once.
  func testAccessibilityLabelCarriesTheBusyDetailLine() {
    XCTAssertEqual(
      MenuBarPopoverContext(
        deviceName: "Anker",
        stateLabel: "未连接",
        status: "正在导出…"
      ).accessibilityLabel,
      "设备 Anker，未连接，正在导出…"
    )
    XCTAssertEqual(
      MenuBarPopoverContext(
        deviceName: "Anker",
        micBattery: 64,
        stateLabel: "未连接",
        status: "正在下载…"
      ).accessibilityLabel,
      "设备 Anker，未连接，正在下载…，麦克风 64%"
    )

    let saving = MenuBarPopoverContext(
      connected: true,
      busy: true,
      deviceName: "Anker",
      stateLabel: "正在保存…"
    )
    XCTAssertEqual(saving.presentationState, .saving)
    XCTAssertNil(saving.displayStatus)
    XCTAssertEqual(saving.accessibilityLabel, "设备 Anker，正在保存…")
  }

  /// Every operation label the Dart snapshot can put in `stateLabel` keeps the
  /// existing native state mapping: only the frozen connecting literal enters
  /// `.connecting`; the rest stay `.saving` while connected and busy.
  func testConnectedBusyLabelsKeepTheSavingPresentationState() {
    for label in [
      MenuBarFrozenLabels.connecting,
      "正在同步…",
      "正在导出…",
      "正在下载…",
      "正在删除…",
      "正在保存…",
      "正在处理…",
    ] {
      let context = MenuBarPopoverContext(
        connected: true,
        busy: true,
        stateLabel: label
      )
      if label == MenuBarFrozenLabels.connecting {
        XCTAssertEqual(
          context.presentationState,
          .connecting(name: nil),
          label
        )
      } else {
        XCTAssertEqual(context.presentationState, .saving, label)
      }
      XCTAssertEqual(context.displayStateLabel, label)
      XCTAssertNil(context.displayStatus, label)
      XCTAssertEqual(context.accessibilityLabel, "设备 soundcore Work，\(label)")
    }
  }

  // MARK: - Error overlay

  func testErrorIsAnOverlayAndChangesNoStateOrCapability() {
    let base = MenuBarPopoverContext(
      connected: true,
      stateLabel: "已连接",
      canStart: true,
      canDisconnect: true
    )
    let withError = MenuBarPopoverContext(
      connected: true,
      stateLabel: "已连接",
      error: "连接失败",
      canStart: true,
      canDisconnect: true
    )

    XCTAssertEqual(withError.error, "连接失败")
    XCTAssertEqual(withError.presentationState, base.presentationState)
    XCTAssertEqual(withError.canStart, base.canStart)
    XCTAssertEqual(withError.canDisconnect, base.canDisconnect)
    XCTAssertEqual(withError.canStop, base.canStop)
  }

  // MARK: - Device cap

  func testDevicesAreCappedAtEightAndKeepTheirOrder() {
    let devices = (0..<12).map {
      device("d\($0)", name: "Device \($0)", rssi: -40 - $0)
    }
    let context = MenuBarPopoverContext(devices: devices)

    XCTAssertEqual(MenuBarPopoverDevice.maxCount, 8)
    XCTAssertEqual(context.devices.count, 8)
    XCTAssertEqual(context.devices.map(\.id), (0..<8).map { "d\($0)" })
    XCTAssertEqual(
      context.devices.map(\.rssi),
      (0..<8).map { -40 - $0 },
      "order must be preserved, not sorted or de-duplicated here"
    )
  }

  func testPreSnapshotIsDisconnectedAndNeverFabricatesState() {
    let pre = MenuBarPopoverContext.preSnapshot
    XCTAssertEqual(pre.presentationState, .disconnectedUnbound)
    XCTAssertEqual(pre.displayStateLabel, "未连接")
    XCTAssertEqual(pre.micBatteryText, "—")
    XCTAssertNil(pre.boxBatteryText)
    XCTAssertFalse(pre.canStart)
    XCTAssertFalse(pre.canConnectBoundDevice)
    XCTAssertTrue(pre.devices.isEmpty)
    XCTAssertEqual(
      pre.defaultInputState,
      .unknown,
      "before the first snapshot the default-input state is unknown"
    )
    XCTAssertTrue(pre.recentAlerts.isEmpty)
  }

  // MARK: - Frozen value surface

  /// The test-only secondary row helper and the popover unbind sheet are
  /// gone, but no channel payload changed: `MenuBarPopoverContext` still
  /// mirrors the frozen 25-key snapshot plus the four device keys. Mirror sees
  /// every stored property, so a silently added or removed field fails here
  /// instead of only in the Dart source contract.
  ///
  /// The default-input state and the recent-alert list add exactly two
  /// native-local fields, `defaultInputState` and `recentAlerts`. They are
  /// not snapshot keys: the 25-key payload (and the 29 `SnapshotKey`
  /// literals) stay unchanged.
  func testKeepsTheTwentyFiveFieldSnapshotMirrorPlusTheNativeLocalFields() {
    let fields = Mirror(reflecting: MenuBarPopoverContext())
      .children.compactMap(\.label)
    XCTAssertEqual(fields.count, 27)
    XCTAssertEqual(
      Set(fields),
      Set([
        "connected", "bound", "scanning", "busy", "recording", "paused",
        "deviceName", "micBattery", "boxBattery", "micCharging", "boxCharging",
        "audioProfile", "stateLabel", "status", "error", "devices",
        "canStart", "canPause", "canResume", "canStop", "canDisconnect",
        "canBind", "canUnbind", "canScan", "canStopScan",
        "defaultInputState", "recentAlerts",
      ])
    )
  }

  // MARK: - Live card context

  /// The live card prints the elapsed clock large, so the context extracts the
  /// first `mm:ss` / `h:mm:ss` token from the localized status line and
  /// returns nil when the status carries no clock (device-button take, paused,
  /// busy or idle).
  func testElapsedClockTextExtractsTheFirstClockFromTheStatus() {
    // The zh template prefixes the clock with its word for "recorded"; the
    // escapes keep the added source lines ASCII while exercising that shape.
    let zhRecorded = "\u{5DF2}\u{5F55}"
    XCTAssertEqual(
      MenuBarPopoverContext(status: "\(zhRecorded) 01:23").elapsedClockText,
      "01:23"
    )
    XCTAssertEqual(
      MenuBarPopoverContext(status: "\(zhRecorded) 1:02:03").elapsedClockText,
      "1:02:03"
    )
    XCTAssertEqual(
      MenuBarPopoverContext(status: "Recorded 05:07").elapsedClockText,
      "05:07",
      "the English template keeps the same clock shape"
    )
    XCTAssertEqual(
      MenuBarPopoverContext(status: "Recorded 00:00").elapsedClockText,
      "00:00",
      "a zero-length take still carries a clock"
    )
    XCTAssertNil(
      MenuBarPopoverContext(status: "Receiving audio").elapsedClockText,
      "a device-button take has no start time to print"
    )
    XCTAssertNil(
      MenuBarPopoverContext(status: "\(zhRecorded) 1:2").elapsedClockText
    )
    XCTAssertNil(MenuBarPopoverContext(status: "").elapsedClockText)
    XCTAssertNil(MenuBarPopoverContext().elapsedClockText)
  }

  func testShowsLiveCardOnlyWhileRecordingOrPaused() {
    XCTAssertTrue(MenuBarPopoverContext(recording: true).showsLiveCard)
    XCTAssertTrue(
      MenuBarPopoverContext(connected: true, paused: true).showsLiveCard
    )
    XCTAssertTrue(
      MenuBarPopoverContext(recording: true, paused: true).showsLiveCard,
      "recording wins inside the live state as it does for presentationState"
    )
    let idleStates: [(String, MenuBarPopoverContext)] = [
      ("pre-snapshot", .preSnapshot),
      ("disconnected", MenuBarPopoverContext()),
      ("bound offline", MenuBarPopoverContext(bound: true)),
      ("scanning", MenuBarPopoverContext(scanning: true)),
      (
        "connecting",
        MenuBarPopoverContext(stateLabel: MenuBarFrozenLabels.connecting)
      ),
      ("connected idle", MenuBarPopoverContext(connected: true)),
      ("saving", MenuBarPopoverContext(connected: true, busy: true)),
      (
        "take unknown",
        MenuBarPopoverContext(
          connected: true,
          stateLabel: MenuBarFrozenLabels.takeStateUnknown
        )
      ),
    ]
    for (name, context) in idleStates {
      XCTAssertFalse(context.showsLiveCard, name)
    }
  }

  /// The status dot follows the presentation-state table: vermilion while
  /// recording, amber while paused or when the take is unknown, cobalt while
  /// connecting, green when connected (idle or saving), and grey for the
  /// offline and scanning states.
  func testStatusDotMapsEveryPresentationStateToItsLinenCobaltDot() {
    let cases: [(
      name: String,
      context: MenuBarPopoverContext,
      dot: MenuBarPopoverStatusDot
    )] = [
      ("recording", MenuBarPopoverContext(recording: true), .record),
      (
        "paused",
        MenuBarPopoverContext(connected: true, paused: true),
        .warning
      ),
      (
        "take unknown",
        MenuBarPopoverContext(
          connected: true,
          stateLabel: MenuBarFrozenLabels.takeStateUnknown
        ),
        .warning
      ),
      (
        "connecting",
        MenuBarPopoverContext(stateLabel: MenuBarFrozenLabels.connecting),
        .accent
      ),
      ("connected idle", MenuBarPopoverContext(connected: true), .success),
      (
        "saving",
        MenuBarPopoverContext(connected: true, busy: true),
        .success
      ),
      ("bound offline", MenuBarPopoverContext(bound: true), .muted),
      ("disconnected", MenuBarPopoverContext(), .muted),
      ("scanning", MenuBarPopoverContext(scanning: true), .muted),
    ]
    for entry in cases {
      XCTAssertEqual(entry.context.statusDot, entry.dot, entry.name)
    }

    // Priority still comes only from presentationState: a higher state keeps
    // its dot and scanning outranks a stale take-unknown label.
    XCTAssertEqual(
      MenuBarPopoverContext(recording: true, paused: true).statusDot,
      .record,
      "recording beats paused"
    )
    XCTAssertEqual(
      MenuBarPopoverContext(
        paused: true,
        stateLabel: MenuBarFrozenLabels.connecting
      ).statusDot,
      .warning,
      "paused beats connecting"
    )
    XCTAssertEqual(
      MenuBarPopoverContext(
        scanning: true,
        stateLabel: MenuBarFrozenLabels.takeStateUnknown
      ).statusDot,
      .muted,
      "scanning beats a stale take-unknown label"
    )
    XCTAssertEqual(
      MenuBarPopoverContext(
        connected: true,
        busy: true,
        stateLabel: MenuBarFrozenLabels.connecting
      ).statusDot,
      .accent,
      "connecting outranks saving"
    )
  }

  // MARK: - Read-only takes (device button or unconfirmed)

  /// A device-button recording is read-only: all three transport
  /// capabilities are false, yet the two transport rows stay so the disabled
  /// cards can show why. The reason sentence carries no clock to promote and
  /// is shown whole (the state label is not one of its prefixes).
  func testReadOnlyRecordingTakeKeepsRowsAndShowsTheStatusWhole() {
    let en = MenuBarPopoverContext(
      connected: true,
      recording: true,
      stateLabel: "Recording",
      status: "Device button · End on recorder",
      canPause: false,
      canResume: false,
      canStop: false
    )
    // Capabilities are part of the context's value: a rebuild that differs in
    // one capability is a different context, and an identical rebuild is
    // equal (the popover skips re-applying a context equal to the shown one).
    let enRebuild = { (canPause: Bool, canResume: Bool, canStop: Bool) in
      MenuBarPopoverContext(
        connected: true,
        recording: true,
        stateLabel: "Recording",
        status: "Device button · End on recorder",
        canPause: canPause,
        canResume: canResume,
        canStop: canStop
      )
    }
    XCTAssertEqual(
      enRebuild(false, false, false),
      en,
      "an identical rebuild is equal"
    )
    XCTAssertNotEqual(
      enRebuild(true, false, false),
      en,
      "canPause is part of the context's value"
    )
    XCTAssertNotEqual(
      enRebuild(false, true, false),
      en,
      "canResume is part of the context's value"
    )
    XCTAssertNotEqual(
      enRebuild(false, false, true),
      en,
      "canStop is part of the context's value"
    )
    XCTAssertEqual(en.transportRowIDs, [.stopRecording, .pauseRecording])
    XCTAssertNil(en.elapsedClockText, "the reason sentence has no clock")
    XCTAssertEqual(en.displayStatus, "Device button · End on recorder")
    XCTAssertEqual(en.presentationState, .recording)
    XCTAssertFalse(en.isStartQueued)

    let zh = MenuBarPopoverContext(
      connected: true,
      recording: true,
      stateLabel: "录音中",
      status: "设备按键发起，请在录音豆上按键结束",
      canPause: false,
      canResume: false,
      canStop: false
    )
    let zhRebuild = { (canPause: Bool, canResume: Bool, canStop: Bool) in
      MenuBarPopoverContext(
        connected: true,
        recording: true,
        stateLabel: "录音中",
        status: "设备按键发起，请在录音豆上按键结束",
        canPause: canPause,
        canResume: canResume,
        canStop: canStop
      )
    }
    XCTAssertEqual(
      zhRebuild(false, false, false),
      zh,
      "an identical rebuild is equal"
    )
    XCTAssertNotEqual(
      zhRebuild(true, false, false),
      zh,
      "canPause is part of the context's value"
    )
    XCTAssertNotEqual(
      zhRebuild(false, true, false),
      zh,
      "canResume is part of the context's value"
    )
    XCTAssertNotEqual(
      zhRebuild(false, false, true),
      zh,
      "canStop is part of the context's value"
    )
    XCTAssertEqual(zh.transportRowIDs, [.stopRecording, .pauseRecording])
    XCTAssertNil(zh.elapsedClockText)
    XCTAssertEqual(zh.displayStatus, "设备按键发起，请在录音豆上按键结束")
    XCTAssertEqual(zh.presentationState, .recording)
    XCTAssertFalse(zh.isStartQueued)
  }

  /// A read-only recording that is not proven to be a device-button take
  /// reads the unconfirmed sentence instead; the popover shape is the same.
  func testUnconfirmedReadOnlyRecordingTakeShowsTheStatusWhole() {
    let en = MenuBarPopoverContext(
      connected: true,
      recording: true,
      stateLabel: "Recording",
      status: "Unconfirmed · End on recorder",
      canPause: false,
      canResume: false,
      canStop: false
    )
    XCTAssertEqual(en.transportRowIDs, [.stopRecording, .pauseRecording])
    XCTAssertNil(en.elapsedClockText)
    XCTAssertEqual(en.displayStatus, "Unconfirmed · End on recorder")
    XCTAssertEqual(en.presentationState, .recording)
    XCTAssertFalse(en.isStartQueued)

    // The zh sentence starts with the frozen take-unknown label, which is
    // not this context's state label ("录音中"), so it stays whole too.
    let zh = MenuBarPopoverContext(
      connected: true,
      recording: true,
      stateLabel: "录音中",
      status: "录音状态待确认，请在录音豆上按键结束",
      canPause: false,
      canResume: false,
      canStop: false
    )
    XCTAssertEqual(zh.transportRowIDs, [.stopRecording, .pauseRecording])
    XCTAssertNil(zh.elapsedClockText)
    XCTAssertEqual(zh.displayStatus, "录音状态待确认，请在录音豆上按键结束")
    XCTAssertEqual(zh.presentationState, .recording)
    XCTAssertFalse(zh.isStartQueued)
  }

  /// A device-button take paused on the recorder is read-only as well: the
  /// paused sentence has no clock and is shown whole ("Paused" is not its
  /// prefix).
  func testReadOnlyPausedTakeKeepsRowsAndShowsTheStatusWhole() {
    let en = MenuBarPopoverContext(
      connected: true,
      paused: true,
      stateLabel: "Paused",
      status: "Device button · Use the recorder",
      canPause: false,
      canResume: false,
      canStop: false
    )
    // Capabilities are part of the context's value: a rebuild that differs in
    // one capability is a different context, and an identical rebuild is
    // equal (the popover skips re-applying a context equal to the shown one).
    let enRebuild = { (canPause: Bool, canResume: Bool, canStop: Bool) in
      MenuBarPopoverContext(
        connected: true,
        paused: true,
        stateLabel: "Paused",
        status: "Device button · Use the recorder",
        canPause: canPause,
        canResume: canResume,
        canStop: canStop
      )
    }
    XCTAssertEqual(
      enRebuild(false, false, false),
      en,
      "an identical rebuild is equal"
    )
    XCTAssertNotEqual(
      enRebuild(true, false, false),
      en,
      "canPause is part of the context's value"
    )
    XCTAssertNotEqual(
      enRebuild(false, true, false),
      en,
      "canResume is part of the context's value"
    )
    XCTAssertNotEqual(
      enRebuild(false, false, true),
      en,
      "canStop is part of the context's value"
    )
    XCTAssertEqual(en.transportRowIDs, [.stopRecording, .resumeRecording])
    XCTAssertNil(en.elapsedClockText, "the paused reason has no clock")
    XCTAssertEqual(en.displayStatus, "Device button · Use the recorder")
    XCTAssertEqual(en.presentationState, .paused)
    XCTAssertFalse(en.isStartQueued)

    let zh = MenuBarPopoverContext(
      connected: true,
      paused: true,
      stateLabel: "已暂停",
      status: "设备按键发起，请在录音豆上继续或结束",
      canPause: false,
      canResume: false,
      canStop: false
    )
    let zhRebuild = { (canPause: Bool, canResume: Bool, canStop: Bool) in
      MenuBarPopoverContext(
        connected: true,
        paused: true,
        stateLabel: "已暂停",
        status: "设备按键发起，请在录音豆上继续或结束",
        canPause: canPause,
        canResume: canResume,
        canStop: canStop
      )
    }
    XCTAssertEqual(
      zhRebuild(false, false, false),
      zh,
      "an identical rebuild is equal"
    )
    XCTAssertNotEqual(
      zhRebuild(true, false, false),
      zh,
      "canPause is part of the context's value"
    )
    XCTAssertNotEqual(
      zhRebuild(false, true, false),
      zh,
      "canResume is part of the context's value"
    )
    XCTAssertNotEqual(
      zhRebuild(false, false, true),
      zh,
      "canStop is part of the context's value"
    )
    XCTAssertEqual(zh.transportRowIDs, [.stopRecording, .resumeRecording])
    XCTAssertNil(zh.elapsedClockText)
    XCTAssertEqual(zh.displayStatus, "设备按键发起，请在录音豆上继续或结束")
    XCTAssertEqual(zh.presentationState, .paused)
    XCTAssertFalse(zh.isStartQueued)
  }
}
