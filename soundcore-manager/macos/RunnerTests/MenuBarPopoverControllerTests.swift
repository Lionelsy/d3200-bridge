import Cocoa
import XCTest
@testable import Soundcore_Manager

/// Native coverage for the phase 3A/3B `NSPopover` shell: toggle, ESC, outside
/// clicks, the transient-close veto, the 0.2 s reopen window and the footer
/// "全部命令" menu anchor. The Dart source-contract test remains a supplement,
/// not a substitute for these AppKit assertions.
final class MenuBarPopoverControllerTests: XCTestCase {
  private var controller: MenuBarPopoverController!
  /// A regular window + button host. `NSPopover.show` against a programmatic
  /// `NSStatusItem` is not reliable in a test process: the status-bar window
  /// is not an ordinary app window and `isShown` can stay false when the test
  /// host is not active. An ordinary key window lets the popover use the same
  /// production show/close path without depending on the system status bar.
  private var hostWindow: NSWindow!
  private var hostButton: NSButton!

  override func setUpWithError() throws {
    try super.setUpWithError()
    controller = MenuBarPopoverController()
    hostWindow = NSWindow(
      contentRect: NSRect(x: 120, y: 120, width: 320, height: 200),
      styleMask: [.titled],
      backing: .buffered,
      defer: false
    )
    hostButton = NSButton(title: "anchor", target: nil, action: nil)
    hostButton.frame = NSRect(x: 24, y: 24, width: 120, height: 28)
    hostWindow.contentView?.addSubview(hostButton)
  }

  override func tearDownWithError() throws {
    if controller.isShown {
      controller.close(animated: false)
    }
    controller = nil
    hostWindow?.orderOut(nil)
    hostWindow = nil
    hostButton = nil
    try super.tearDownWithError()
  }

  // MARK: - Helpers

  /// Orders the host window front, makes it key and activates the test host.
  /// Unlike the old status-item helper this is synchronous window state, so a
  /// missing GUI session surfaces as a failed `isShown` assertion instead of
  /// a skip that could hide the regression.
  private func prepareHostAnchor() {
    hostWindow.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    _ = spinRunLoop(until: { NSApp.isActive }, timeout: 1)
    hostWindow.makeKey()
  }

  @discardableResult
  private func showPopover() -> Bool {
    prepareHostAnchor()
    controller.toggleForTesting(relativeTo: hostButton, animated: false)
    return controller.isShown
  }

  private func mouseDown(in window: NSWindow) throws -> NSEvent {
    try XCTUnwrap(
      NSEvent.mouseEvent(
        with: .leftMouseDown,
        location: NSPoint(x: 10, y: 10),
        modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber,
        context: nil,
        eventNumber: 1,
        clickCount: 1,
        pressure: 1
      ),
      "synthesized mouse event should exist"
    )
  }

  @discardableResult
  private func spinRunLoop(
    until condition: () -> Bool,
    timeout: TimeInterval = 2
  ) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    return condition()
  }

  private func makeOtherWindow() -> NSWindow {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 160, height: 120),
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    window.orderFront(nil)
    return window
  }

  // MARK: - Toggle and ESC

  /// The first toggle must show and the second must close. The popover is
  /// anchored to a button in a regular host window (see `hostWindow`) instead
  /// of a programmatic `NSStatusItem`, whose status-bar window is not a stable
  /// positioning view for a test process.
  func testToggleShowsThenClosesThePopover() {
    XCTAssertFalse(controller.isShown)
    prepareHostAnchor()

    controller.toggleForTesting(relativeTo: hostButton, animated: false)
    XCTAssertTrue(controller.isShown, "the first toggle should show the popover")

    controller.toggleForTesting(relativeTo: hostButton, animated: false)
    XCTAssertTrue(
      spinRunLoop { !self.controller.isShown },
      "the second toggle should close the popover"
    )
  }

  func testCancelOperationClosesThePopover() throws {
    XCTAssertTrue(
      showPopover(),
      "the host-anchored popover should show"
    )
    let hosting = try XCTUnwrap(
      controller.popover.contentViewController as? PopoverHostingController
    )
    // Avoid depending on the close animation in a unit-test run loop.
    controller.popover.animates = false
    hosting.cancelOperation(nil)
    XCTAssertFalse(
      controller.isShown,
      "popover ref=\(String(describing: hosting.popover)) "
        + "shown=\(controller.isShown) "
        + "currentEvent=\(String(describing: NSApp.currentEvent))"
    )
  }

  // MARK: - Delegate and event mask

  func testPopoverIsTransientAndControlledByTheDelegate() {
    XCTAssertEqual(controller.popover.behavior, .transient)
    XCTAssertTrue(controller.popover.delegate === controller)
    XCTAssertEqual(
      MenuBarPopoverController.monitoredEventMask,
      [.leftMouseDown, .rightMouseDown]
    )
    XCTAssertFalse(controller.isMenuTracking)
  }

  // MARK: - Outside clicks

  func testOutsideClickClosesThePopoverAndPassesTheEventThrough() throws {
    XCTAssertTrue(
      showPopover(),
      "the host-anchored popover should show"
    )

    let otherWindow = makeOtherWindow()
    defer { otherWindow.orderOut(nil) }
    let event = try mouseDown(in: otherWindow)

    XCTAssertTrue(controller.handleLocalEvent(event, animated: false) === event)
    XCTAssertTrue(spinRunLoop { !self.controller.isShown })
  }

  func testClickInsideThePopoverWindowKeepsItOpen() throws {
    XCTAssertTrue(
      showPopover(),
      "the host-anchored popover should show"
    )
    let popoverWindow = try XCTUnwrap(
      controller.popover.contentViewController?.view.window
    )
    let event = try mouseDown(in: popoverWindow)

    XCTAssertTrue(controller.handleLocalEvent(event, animated: false) === event)
    XCTAssertTrue(controller.isShown)
    controller.close(animated: false)
  }

  func testClickOnTheAnchorWindowIsLeftToTheButtonAction() throws {
    XCTAssertTrue(
      showPopover(),
      "the host-anchored popover should show"
    )
    let anchorWindow = try XCTUnwrap(hostButton.window)
    let event = try mouseDown(in: anchorWindow)

    XCTAssertTrue(controller.handleLocalEvent(event, animated: false) === event)
    XCTAssertTrue(controller.isShown)
    controller.close(animated: false)
  }

  func testEventWithoutAWindowIsPassedThroughWithoutClosing() {
    let event = NSEvent.mouseEvent(
      with: .leftMouseDown,
      location: .zero,
      modifierFlags: [],
      timestamp: ProcessInfo.processInfo.systemUptime,
      windowNumber: 0,
      context: nil,
      eventNumber: 1,
      clickCount: 1,
      pressure: 1
    )
    XCTAssertNotNil(event)
    XCTAssertTrue(controller.handleLocalEvent(event!, animated: false) === event)
  }

  // MARK: - 0.2 s reopen suppression

  func testReopenSuppressionIsStrictlyShorterThanPointTwoSeconds() throws {
    XCTAssertFalse(controller.closedRecently)

    controller.popoverDidClose(
      Notification(name: NSPopover.didCloseNotification, object: nil)
    )
    let closedAt = try XCTUnwrap(controller.lastCloseAt)

    XCTAssertTrue(controller.closedRecently(at: closedAt))
    XCTAssertTrue(
      controller.closedRecently(at: closedAt.addingTimeInterval(0.199))
    )
    XCTAssertFalse(
      controller.closedRecently(at: closedAt.addingTimeInterval(0.2))
    )
    XCTAssertFalse(
      controller.closedRecently(at: closedAt.addingTimeInterval(0.201))
    )
  }

  // MARK: - Context updates (phase 3B)

  func testContextUpdateKeepsThePopoverInsideTheHeightBudget() {
    let devices = (0..<8).map {
      MenuBarPopoverDevice(
        id: "d\($0)",
        name: "Device \($0)",
        rssi: -40 - $0,
        boundAdvertised: $0 == 0
      )
    }
    let context = MenuBarPopoverContext(
      stateLabel: "未连接",
      error: "连接失败",
      devices: devices
    )
    controller.update(context: context)
    // `update(context:)` re-measures on the next layout pass.
    _ = spinRunLoop(until: { false }, timeout: 0.1)

    XCTAssertEqual(controller.popover.contentSize.width, 300)
    XCTAssertGreaterThanOrEqual(controller.popover.contentSize.height, 120)
    XCTAssertLessThanOrEqual(controller.popover.contentSize.height, 360)
  }

  /// The live hosting view owns the row budget: one transport row plus the two
  /// fixed footer rows is 174 pt, two transport rows are 204 pt. Measuring the
  /// view (instead of only recomputing the constants) catches a row that
  /// wraps, gains padding or loses its fixed frame.
  func testEachTransportRowAddsExactlyTheRowHeight() {
    let oneRow = MenuBarPopoverContext(
      connected: true,
      stateLabel: "已连接",
      canStart: true
    )
    let twoRows = MenuBarPopoverContext(
      connected: true,
      recording: true,
      stateLabel: "录音中"
    )
    XCTAssertEqual(oneRow.transportRowIDs, [.startRecording])
    XCTAssertEqual(
      twoRows.transportRowIDs,
      [.stopRecording, .pauseRecording]
    )

    controller.update(context: oneRow)
    _ = spinRunLoop(until: { false }, timeout: 0.1)
    XCTAssertEqual(controller.popover.contentSize.width, 300)
    let oneRowHeight = controller.popover.contentSize.height

    controller.update(context: twoRows)
    _ = spinRunLoop(until: { false }, timeout: 0.1)
    XCTAssertEqual(controller.popover.contentSize.width, 300)
    let twoRowHeight = controller.popover.contentSize.height

    XCTAssertEqual(
      oneRowHeight,
      174,
      accuracy: 0.5,
      "idle panel must use the 174 pt header + row + rule budget"
    )
    XCTAssertEqual(
      twoRowHeight,
      204,
      accuracy: 0.5,
      "recording panel must add exactly one 30 pt row"
    )
    XCTAssertEqual(
      twoRowHeight - oneRowHeight,
      MenuBarPopoverMetrics.rowHeight,
      accuracy: 0.5
    )
    for height in [oneRowHeight, twoRowHeight] {
      XCTAssertGreaterThanOrEqual(height, MenuBarPopoverMetrics.minHeight)
      XCTAssertLessThanOrEqual(height, MenuBarPopoverMetrics.maxHeight)
    }
  }

  // MARK: - "更多…" row anchor

  func testFooterMenuAnchorsToTheProvidedViewWithoutClosing() {
    // The menu-anchor assertions do not require a shown popover. When the
    // window server refuses to show one (headless runs), fall back to the
    // DEBUG-only opening seam; the popover stays closed in that case and
    // `wasShown` keeps the "does not close" assertion meaningful.
    if !showPopover() {
      controller.allowsHeadlessMenuForTesting = true
    }
    defer { controller.allowsHeadlessMenuForTesting = false }
    let wasShown = controller.isShown

    let anchor = NSView(frame: NSRect(x: 0, y: 0, width: 88, height: 18))
    let menu = NSMenu(title: "更多…")
    menu.addItem(NSMenuItem(title: "退出", action: nil, keyEquivalent: "q"))

    var presentedMenu: NSMenu?
    var presentedPoint: NSPoint?
    var presentedView: NSView?
    controller.showMenu(menu, anchoredTo: anchor) { menu, point, view in
      presentedMenu = menu
      presentedPoint = point
      presentedView = view
    }

    XCTAssertTrue(presentedMenu === menu)
    XCTAssertTrue(presentedView === anchor)
    XCTAssertEqual(presentedPoint?.x, anchor.bounds.minX)
    XCTAssertEqual(
      presentedPoint?.y,
      anchor.bounds.maxY + MenuBarPopoverMetrics.menuAnchorGap
    )
    XCTAssertEqual(
      controller.isShown,
      wasShown,
      "showing the legacy menu must not close the popover"
    )
    if wasShown { controller.close(animated: false) }
  }

  func testOutsideClickDuringMenuTrackingDoesNotCloseThePopover() throws {
    XCTAssertTrue(
      showPopover(),
      "the host-anchored popover should show"
    )

    let anchor = NSView(frame: NSRect(x: 0, y: 0, width: 88, height: 18))
    let menu = NSMenu(title: "更多…")
    let otherWindow = makeOtherWindow()
    defer { otherWindow.orderOut(nil) }
    let event = try mouseDown(in: otherWindow)

    controller.showMenu(menu, anchoredTo: anchor) { _, _, _ in
      XCTAssertTrue(self.controller.isMenuTracking)
      XCTAssertTrue(self.controller.handleLocalEvent(event, animated: false) === event)
      XCTAssertTrue(
        self.controller.isShown,
        "menu tracking must suspend the outside-click dismissal"
      )
    }
    XCTAssertFalse(controller.isMenuTracking)
    XCTAssertTrue(controller.isShown)
    controller.close(animated: false)
  }

  /// Exercises the real `NSMenu.popUp` path (not the injected presenter):
  /// the menu tracks, is cancelled by a timer, and the popover is still open
  /// afterwards.
  func testRealMenuPopupLeavesThePopoverOpen() throws {
    XCTAssertTrue(
      showPopover(),
      "the host-anchored popover should show"
    )
    let host = try XCTUnwrap(
      controller.popover.contentViewController?.view
    )
    let anchor = NSView(frame: NSRect(x: 40, y: 40, width: 88, height: 18))
    host.addSubview(anchor)
    defer { anchor.removeFromSuperview() }

    let menu = NSMenu(title: "更多…")
    menu.addItem(NSMenuItem(title: "退出", action: nil, keyEquivalent: "q"))

    let dismissed = expectation(description: "menu dismissed")
    let timer = Timer(timeInterval: 0.25, repeats: false) { _ in
      menu.cancelTracking()
      dismissed.fulfill()
    }
    RunLoop.main.add(timer, forMode: .common)

    controller.showMenu(menu, anchoredTo: anchor)
    wait(for: [dismissed], timeout: 2)
    XCTAssertFalse(controller.isMenuTracking)
    XCTAssertTrue(
      controller.isShown,
      "the popover must stay open after the footer menu closes"
    )
    controller.close(animated: false)
  }
}

/// B1: the "更多…" footer menu is a compact presentation of the frozen legacy
/// menu. These tests drive the real `NSMenu` through the Debug-only seam and
/// assert that `render()` is the only visibility writer: duplicates stay
/// hidden while the menu tracks, and closing it recomputes the full menu from
/// the latest snapshot instead of replaying pre-open values.
final class MenuBarLegacyMenuPresentationTests: XCTestCase {
  private var controller: MenuBarController!

  override func setUpWithError() throws {
    try super.setUpWithError()
    // A dedicated instance keeps the host app's `MenuBarController.shared`
    // status item untouched.
    controller = MenuBarController()
    controller.installForTesting()
  }

  override func tearDownWithError() throws {
    controller.uninstallForTesting()
    controller = nil
    try super.tearDownWithError()
  }

  // MARK: - Helpers

  private func snapshot(
    connected: Bool = false,
    bound: Bool = false,
    stateLabel: String = "未连接",
    deviceName: String? = nil,
    status: String? = nil,
    error: String? = nil,
    micBattery: Int? = nil,
    boxBattery: Int? = nil,
    devices: [[String: Any]] = [],
    audioProfile: String = "",
    canStart: Bool = false,
    canStop: Bool = false,
    canDisconnect: Bool = false,
    canBind: Bool = false,
    canUnbind: Bool = false
  ) -> [String: Any] {
    [
      "connected": NSNumber(value: connected),
      "bound": NSNumber(value: bound),
      "scanning": NSNumber(value: false),
      "busy": NSNumber(value: false),
      "recording": NSNumber(value: false),
      "paused": NSNumber(value: false),
      "deviceName": unwrapOrNull(deviceName),
      "micBattery": unwrapOrNull(micBattery.map { NSNumber(value: $0) }),
      "boxBattery": unwrapOrNull(boxBattery.map { NSNumber(value: $0) }),
      "micCharging": NSNumber(value: false),
      "boxCharging": NSNumber(value: false),
      "audioProfile": audioProfile,
      "stateLabel": stateLabel,
      "status": unwrapOrNull(status),
      "error": unwrapOrNull(error),
      "devices": devices,
      "canStart": NSNumber(value: canStart),
      "canPause": NSNumber(value: false),
      "canResume": NSNumber(value: false),
      "canStop": NSNumber(value: canStop),
      "canDisconnect": NSNumber(value: canDisconnect),
      "canBind": NSNumber(value: canBind),
      "canUnbind": NSNumber(value: canUnbind),
      "canScan": NSNumber(value: false),
      "canStopScan": NSNumber(value: false),
    ]
  }

  private func unwrapOrNull<T>(_ value: T?) -> Any {
    value.map { $0 as Any } ?? NSNull()
  }

  private func candidate(
    _ id: String,
    name: String = "soundcore Work",
    bound: Bool = false
  ) -> [String: Any] {
    [
      "id": id,
      "name": name,
      "rssi": NSNumber(value: -40),
      "boundAdvertised": NSNumber(value: bound),
    ]
  }

  private func visibleIndices(in menu: NSMenu) -> [Int] {
    menu.items.enumerated()
      .filter { !$0.element.isHidden }
      .map(\.offset)
  }

  private func assertNoOrphanSeparators(
    _ menu: NSMenu,
    _ label: String,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    let visible = menu.items.filter { !$0.isHidden }
    XCTAssertFalse(
      visible.first?.isSeparatorItem ?? false,
      "\(label): the visible menu starts with a separator",
      file: file,
      line: line
    )
    XCTAssertFalse(
      visible.last?.isSeparatorItem ?? false,
      "\(label): the visible menu ends with a separator",
      file: file,
      line: line
    )
    for (previous, next) in zip(visible, visible.dropFirst())
    where previous.isSeparatorItem && next.isSeparatorItem {
      XCTFail("\(label): adjacent separators", file: file, line: line)
    }
  }

  private func assertCompactDuplicatesHidden(
    _ menu: NSMenu,
    _ label: String,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    for index in [0, 1, 2, 3, 4, 5, 6, 11, 12, 13, 14, 15, 19] {
      XCTAssertTrue(
        menu.items[index].isHidden,
        "\(label): items[\(index)] must stay hidden in the footer menu",
        file: file,
        line: line
      )
    }
  }

  private func assertFullMenuAfterDisconnect(
    _ menu: NSMenu,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    XCTAssertFalse(menu.items[0].isHidden, file: file, line: line)
    XCTAssertEqual(
      menu.items[0].title,
      "状态：未连接",
      file: file,
      line: line
    )
    for index in [1, 2, 3, 4, 5, 8, 9, 10] {
      XCTAssertTrue(
        menu.items[index].isHidden,
        "items[\(index)] must be hidden after disconnecting",
        file: file,
        line: line
      )
    }
    for index in [6, 7, 11, 12, 13, 14, 15, 19] {
      XCTAssertFalse(
        menu.items[index].isHidden,
        "items[\(index)] must be visible after disconnecting",
        file: file,
        line: line
      )
    }
  }

  // MARK: - Tests

  func testPreSnapshotAndFullMenuHaveNoOrphanSeparators() throws {
    let menu = try XCTUnwrap(controller.legacyMenuForTesting)
    assertNoOrphanSeparators(menu, "pre-snapshot")

    controller.applySnapshotForTesting(
      snapshot(
        connected: true,
        bound: true,
        stateLabel: "已连接",
        deviceName: "soundcore Work",
        status: "录音中 · 00:12",
        micBattery: 88,
        boxBattery: 64
      )
    )
    assertNoOrphanSeparators(menu, "connected")
  }

  func testFooterMenuKeepsDuplicatesHiddenAndRestoresFromLatestSnapshot() throws {
    let menu = try XCTUnwrap(controller.legacyMenuForTesting)
    // Start connected with a status/battery block: the post-close snapshot is
    // disconnected, so replaying the pre-open visibility would fail
    // assertFullMenuAfterDisconnect instead of matching it accidentally.
    controller.applySnapshotForTesting(
      snapshot(
        connected: true,
        bound: true,
        stateLabel: "已连接",
        deviceName: "soundcore Work",
        status: "同步中",
        micBattery: 42,
        boxBattery: 77
      )
    )
    let before = menu.items.map(\.isHidden)
    let anchor = NSView(frame: NSRect(x: 0, y: 0, width: 88, height: 18))
    var presenterRan = false

    controller.showFooterMenuForTesting(anchoredTo: anchor) { [unowned self] menu, _, _ in
      presenterRan = true
      XCTAssertTrue(
        self.controller.popoverControllerForTesting?.isMenuTracking == true
      )
      self.assertCompactDuplicatesHidden(menu, "opening")
      XCTAssertTrue(
        !menu.items[7].isHidden || !menu.items[8].isHidden,
        "the connect area keeps exactly one entry"
      )

      // The old implementation would re-show statusDetailRow/micBatteryRow
      // here; render() must keep the compact mode authoritative.
      self.controller.applySnapshotForTesting(
        self.snapshot(
          connected: true,
          bound: true,
          stateLabel: "已连接",
          deviceName: "soundcore Work",
          status: "同步中",
          micBattery: 42,
          boxBattery: 77
        )
      )
      self.assertCompactDuplicatesHidden(menu, "connected snapshot")

      // A disconnect during tracking changes the connect area but must not
      // resurrect any duplicate row.
      self.controller.applySnapshotForTesting(self.snapshot())
      self.assertCompactDuplicatesHidden(menu, "disconnect snapshot")
      XCTAssertFalse(
        menu.items[7].isHidden,
        "connectRoot must follow the latest snapshot"
      )
    }

    XCTAssertTrue(presenterRan)
    XCTAssertFalse(
      controller.popoverControllerForTesting?.isMenuTracking ?? true,
      "menu tracking must end when the presenter returns"
    )

    assertFullMenuAfterDisconnect(menu)
    XCTAssertNotEqual(
      menu.items.map(\.isHidden),
      before,
      "the restored menu must follow the latest snapshot, not the pre-open one"
    )
    // Re-applying the same snapshot must not change the restored menu (A2).
    controller.applySnapshotForTesting(snapshot())
    assertFullMenuAfterDisconnect(menu)
  }

  func testConnectSubmenuSeparatorsFollowTheVisibleGroups() throws {
    let menu = try XCTUnwrap(controller.legacyMenuForTesting)
    let submenu = try XCTUnwrap(menu.items[7].submenu)
    let anchor = NSView(frame: NSRect(x: 0, y: 0, width: 88, height: 18))

    let cases: [(String, [String: Any], [Int])] = [
      ("no groups", snapshot(), [11, 12]),
      (
        "candidates only",
        snapshot(devices: [candidate("d1")]),
        [2, 10, 11, 12]
      ),
      (
        "offline only",
        snapshot(bound: true, deviceName: "soundcore Work"),
        [0, 11, 12]
      ),
      (
        "offline and candidates",
        snapshot(
          bound: true,
          deviceName: "soundcore Work",
          devices: [candidate("d1")]
        ),
        [0, 1, 2, 10, 11, 12]
      ),
      (
        "bound device is a candidate",
        snapshot(
          bound: true,
          deviceName: "soundcore Work",
          devices: [candidate("d1", bound: true)]
        ),
        [2, 10, 11, 12]
      ),
    ]

    for (label, snapshot, expected) in cases {
      controller.applySnapshotForTesting(snapshot)
      var presenterRan = false
      controller.showFooterMenuForTesting(anchoredTo: anchor) { _, _, _ in
        presenterRan = true
        XCTAssertEqual(self.visibleIndices(in: submenu), expected, label)
        self.assertNoOrphanSeparators(submenu, label)
      }
      XCTAssertTrue(presenterRan, label)
      // Back in the full-menu mode the same visibility is derived; no orphan
      // separator may remain there either.
      XCTAssertEqual(
        self.visibleIndices(in: submenu),
        expected,
        "\(label) (full menu)"
      )
      self.assertNoOrphanSeparators(submenu, "\(label) (full menu)")
    }

    // A bound-advertising candidate marks its slot and suppresses the extra
    // offline entry: [slot][separator][扫描][停止].
    controller.applySnapshotForTesting(
      snapshot(
        bound: true,
        deviceName: "soundcore Work",
        devices: [candidate("d1", bound: true)]
      )
    )
    var sawBoundSlot = false
    controller.showFooterMenuForTesting(anchoredTo: anchor) { _, _, _ in
      sawBoundSlot = submenu.items[2].title == "soundcore Work 已绑定"
      XCTAssertTrue(submenu.items[0].isHidden)
    }
    XCTAssertTrue(sawBoundSlot)
  }

  func testRightClickFullMenuHidesOrphanConnectSeparators() throws {
    let menu = try XCTUnwrap(controller.legacyMenuForTesting)
    let submenu = try XCTUnwrap(menu.items[7].submenu)

    controller.applySnapshotForTesting(snapshot())
    XCTAssertEqual(visibleIndices(in: submenu), [11, 12])
    assertNoOrphanSeparators(submenu, "pre-snapshot full menu")

    controller.applySnapshotForTesting(
      snapshot(bound: true, deviceName: "soundcore Work")
    )
    XCTAssertTrue(submenu.items[1].isHidden)
    XCTAssertTrue(submenu.items[10].isHidden)
    XCTAssertEqual(visibleIndices(in: submenu), [0, 11, 12])
    assertNoOrphanSeparators(submenu, "offline-only full menu")

    controller.applySnapshotForTesting(
      snapshot(devices: [candidate("d1")])
    )
    XCTAssertTrue(submenu.items[1].isHidden)
    XCTAssertFalse(submenu.items[10].isHidden)
    XCTAssertEqual(visibleIndices(in: submenu), [2, 10, 11, 12])
    assertNoOrphanSeparators(submenu, "candidates-only full menu")
  }

  func testFooterMenuWithoutAPopoverChangesNothing() throws {
    let menu = try XCTUnwrap(controller.legacyMenuForTesting)
    let before = menu.items.map(\.isHidden)
    var presenterRan = false
    controller.showFooterMenuForTesting(
      anchoredTo: NSView(frame: NSRect(x: 0, y: 0, width: 88, height: 18)),
      headless: false
    ) { _, _, _ in
      presenterRan = true
    }
    XCTAssertFalse(presenterRan, "the menu must not pop without a popover")
    XCTAssertEqual(menu.items.map(\.isHidden), before)
  }

  // MARK: - B8 legacy connection entries

  /// B8 deleted the popover's unreachable 断开/绑定/解绑/声场 commands. The
  /// legacy menu must still own them: the rows keep their selectors and stay
  /// wired to the menu bar controller.
  func testLegacyDisconnectBindAndUnbindKeepTheirSelectors() throws {
    let menu = try XCTUnwrap(controller.legacyMenuForTesting)
    let expected: [(index: Int, title: String, selector: String)] = [
      (8, "断开连接", "disconnectDevice"),
      (9, "绑定设备", "bindDevice"),
      (10, "解绑设备…", "unbindDevice"),
    ]
    for row in expected {
      let item = menu.items[row.index]
      XCTAssertEqual(item.title, row.title, "items[\(row.index)] title")
      XCTAssertEqual(
        item.action.map(NSStringFromSelector),
        row.selector,
        "items[\(row.index)] must keep the legacy selector"
      )
      XCTAssertTrue(
        item.target === controller,
        "items[\(row.index)] must target the menu bar controller"
      )
    }
  }

  func testLegacyDisconnectBindAndUnbindFollowTheSnapshot() throws {
    let menu = try XCTUnwrap(controller.legacyMenuForTesting)
    let disconnect = menu.items[8]
    let bind = menu.items[9]
    let unbind = menu.items[10]

    // Connected and unbound: 断开连接 is live and 绑定设备 is visible but
    // disabled until the snapshot grants canBind.
    controller.applySnapshotForTesting(
      snapshot(connected: true, canDisconnect: true)
    )
    XCTAssertFalse(disconnect.isHidden)
    XCTAssertTrue(disconnect.isEnabled)
    XCTAssertFalse(bind.isHidden)
    XCTAssertFalse(bind.isEnabled)
    XCTAssertTrue(unbind.isHidden)

    // canDisconnect going away disables the row without hiding it.
    controller.applySnapshotForTesting(snapshot(connected: true))
    XCTAssertFalse(disconnect.isHidden)
    XCTAssertFalse(disconnect.isEnabled)

    controller.applySnapshotForTesting(
      snapshot(connected: true, canBind: true)
    )
    XCTAssertFalse(bind.isHidden)
    XCTAssertTrue(bind.isEnabled)

    // Connected and bound: 解绑设备… replaces 绑定设备 and waits for canUnbind.
    controller.applySnapshotForTesting(
      snapshot(connected: true, bound: true, canUnbind: true)
    )
    XCTAssertTrue(bind.isHidden)
    XCTAssertFalse(unbind.isHidden)
    XCTAssertTrue(unbind.isEnabled)

    controller.applySnapshotForTesting(
      snapshot(connected: true, bound: true)
    )
    XCTAssertFalse(unbind.isHidden)
    XCTAssertFalse(unbind.isEnabled)

    // Offline hides the whole pairing region even when the flags stay true.
    controller.applySnapshotForTesting(
      snapshot(bound: true, canBind: true, canUnbind: true)
    )
    XCTAssertTrue(disconnect.isHidden)
    XCTAssertTrue(bind.isHidden)
    XCTAssertTrue(unbind.isHidden)
  }

  /// 声场模式 is legacy-menu only after B8. The menu keeps the three frozen
  /// modes, exactly one checkmark, and ignores ids the controller does not
  /// know.
  func testLegacyAudioProfileMenuKeepsTheThreeModesAndOneCheckmark() throws {
    let menu = try XCTUnwrap(controller.legacyMenuForTesting)
    let profile = menu.items[17]
    XCTAssertEqual(profile.title, "声场模式")
    let submenu = try XCTUnwrap(profile.submenu)
    XCTAssertEqual(submenu.items.map(\.title), ["远端", "衣领", "贴嘴"])
    XCTAssertEqual(
      submenu.items.compactMap { $0.representedObject as? String },
      ["far", "shirt", "close"]
    )
    XCTAssertEqual(
      submenu.items.map(\.state),
      [.off, .on, .off],
      "the initial currentProfile is 衣领"
    )

    // A snapshot profile moves the single checkmark.
    controller.applySnapshotForTesting(snapshot(audioProfile: "far"))
    XCTAssertEqual(submenu.items.map(\.state), [.on, .off, .off])

    // Unknown and empty ids must not clear the existing checkmark.
    controller.applySnapshotForTesting(snapshot(audioProfile: "bogus"))
    XCTAssertEqual(submenu.items.map(\.state), [.on, .off, .off])
    controller.applySnapshotForTesting(snapshot(audioProfile: ""))
    XCTAssertEqual(submenu.items.map(\.state), [.on, .off, .off])
  }
}
